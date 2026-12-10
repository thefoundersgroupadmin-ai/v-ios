import Foundation

/// A setup code from your assistant server: vapp://setup?base=<http(s) url>&key=<key>.
public struct Setup: Equatable {
    public let base: String
    public let key: String
    public init(base: String, key: String) { self.base = base; self.key = key }
    public var host: String { URL(string: base)?.host ?? base }

    /// Only a vapp://setup link with an http(s) base that has a host and a non-empty key.
    public static func parse(_ url: URL) -> Setup? {
        guard url.scheme == "vapp", url.host == "setup",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              let base = items.first(where: { $0.name == "base" })?.value,
              let key = items.first(where: { $0.name == "key" })?.value, !key.isEmpty,
              let b = URL(string: base), b.scheme == "https" || b.scheme == "http", b.host != nil else { return nil }
        return Setup(base: base, key: key)
    }
}

/// The assistant's answer stream (SSE): `event: <name>` then `data: <one-line JSON>`. Comments
/// (": ping") and unknown events are skipped, so new events never break old builds.
public struct AnswerStream {
    public enum Event: Equatable {
        /// `say` is the sentence spelled for the voice ("five pounds" for "£5"); nil: speak the text.
        case sentence(String, say: String? = nil, filler: Bool = false) // filler: "Let me check.", not an answer yet
        case error(String)
        case done(String)
        case confirm(ConfirmCard)
        /// V did something internal (a note, a fact, a tag); its echo also comes as a sentence.
        case did(id: String, until: Date)
    }

    // Limits, so a broken or hostile server can't fill the phone's memory or talk forever.
    public static let maxLine = 16_384      // bytes in one line (one event's data)
    public static let maxTotal = 262_144    // bytes in one answer
    public static let maxSentences = 120
    public static let tooLong = "The answer was too long, so V stopped it."

    private var event = "message"
    private var line: [UInt8] = []
    private var total = 0
    private var sentences = 0
    public init() {}

    /// Feed the stream byte by byte; lines end at \n (a trailing \r is dropped). Past a limit the
    /// answer ends with an error event.
    public mutating func push(_ byte: UInt8) -> Event? {
        total += 1
        if total > Self.maxTotal { return .error(Self.tooLong) }
        guard byte == 10 else {
            if line.count >= Self.maxLine { return .error(Self.tooLong) }
            line.append(byte)
            return nil
        }
        if line.last == 13 { line.removeLast() }
        let text = String(decoding: line, as: UTF8.self)
        line.removeAll(keepingCapacity: true)
        let e = feed(text)
        if case .sentence = e {
            sentences += 1
            if sentences > Self.maxSentences { return .error(Self.tooLong) }
        }
        return e
    }

    /// Feed one line; returns an event when a data line completes one.
    public mutating func feed(_ line: String) -> Event? {
        if line.isEmpty || line.hasPrefix(":") { return nil }
        if line.hasPrefix("event:") {
            event = line.dropFirst(6).trimmingCharacters(in: .whitespaces)
            return nil
        }
        guard line.hasPrefix("data:") else { return nil }
        defer { event = "message" }
        let json = (try? JSONSerialization.jsonObject(with: Data(line.dropFirst(5).utf8))) as? [String: Any] ?? [:]
        switch event {
        case "sentence":
            guard let t = json["text"] as? String, !t.isEmpty else { return nil }
            let say = json["say"] as? String
            return .sentence(t, say: say?.isEmpty == false ? say : nil,
                             filler: json["filler"] as? Bool ?? (json["filler"] as? String == "true"))
        case "error":
            return .error(json["text"] as? String ?? "The assistant hit an error.")
        case "done":
            return .done(json["turnId"] as? String ?? "")
        case "confirm":
            return ConfirmCard(json).map { .confirm($0) }
        case "did":
            guard let id = json["id"] as? String, !id.isEmpty, id.count <= 64,
                  id.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }),
                  let u = json["undoUntil"] as? String, let until = parseInstant(u) else { return nil }
            return .did(id: id, until: until)
        default:
            return nil
        }
    }
}

/// An action waiting for the owner (`event: confirm`): V shows it, reads it aloud and runs it only on a
/// tap (Face ID when locked), never by voice. It is sent back as POST /assistant/confirm/{id} {"hash"}.
public struct ConfirmCard: Equatable, Identifiable {
    public let id: String
    public let hash: String
    public let expiresAt: Date
    public let title: String
    public let recipient: String?
    public let channel: String?
    public let preview: String?
    public let untrusted: Bool

    /// A card needs an id, a 64-hex hash, an RFC 3339 expiry and a title; anything else is dropped.
    public init?(_ json: [String: Any]) {
        guard let id = json["id"] as? String, !id.isEmpty, id.count <= 64,
              id.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }),
              let hash = json["hash"] as? String, hash.count == 64, hash.allSatisfy(\.isHexDigit),
              let exp = json["expiresAt"] as? String, let at = parseInstant(exp),
              let card = json["card"] as? [String: Any],
              let title = card["title"] as? String, !title.isEmpty else { return nil }
        func text(_ k: String) -> String? { (card[k] as? String).flatMap { $0.isEmpty ? nil : $0 } }
        self.id = id; self.hash = hash; self.expiresAt = at; self.title = title
        recipient = text("recipient"); channel = text("channel"); preview = text("preview")
        untrusted = card["untrusted"] as? Bool ?? false
    }

    /// What V says before the owner taps.
    public var spoken: String {
        var s = title
        if let r = recipient { s += " to \(r)" }
        if let c = channel { s += " by \(c)" }
        if let p = preview { s += ": \(p)" }
        return s + (s.last.map { ".!?".contains($0) } == true ? "" : ".") + " Tap to confirm."
    }

    public func expired(at now: Date = Date()) -> Bool { now >= expiresAt }
}

/// Which of the phone's own facts a question needs, from its words (the server never asks for them).
public enum PhoneNeed: String, CaseIterable {
    case calendar, reminders, contacts, location

    private var words: [String] {
        switch self {
        case .calendar: ["calendar", "schedule", "diary", "appointment", "appointments", "meeting", "meetings", "free", "busy", "my day"]
        case .reminders: ["remind", "reminder", "reminders", "to do", "shopping", "list"]
        case .contacts: ["number", "phone", "email", "contact"]
        case .location: ["near", "nearby", "where am i", "weather", "directions"]
        }
    }

    private static func plain(_ text: String) -> [String] {
        text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }

    public static func needed(by question: String) -> [PhoneNeed] {
        let said = " " + plain(question).joined(separator: " ") + " "
        return allCases.filter { $0.words.contains { said.contains(" \($0) ") } }
    }

    /// Words that could be someone's name, to look up one by one.
    public static func possibleNames(in question: String) -> [String] {
        plain(question).filter { $0.count >= 3 && !["will", "may", "the", "what", "number", "phone", "email", "contact"].contains($0) }
    }

    /// At most 8 KB as JSON: the longest list loses its last item until it fits.
    public static func trimmed(_ phone: [String: Any], limit: Int = 8192) -> [String: Any] {
        var out = phone
        while let d = try? JSONSerialization.data(withJSONObject: out), d.count > limit {
            let lists = out.compactMapValues { $0 as? [Any] }.filter { !$0.value.isEmpty }
            guard let longest = lists.max(by: { $0.value.count < $1.value.count }) else { break }
            out[longest.key] = Array(longest.value.dropLast())
        }
        return out
    }
}

/// "Hey V", found in what the phone's own speech recognition heard.
public enum WakeWord {
    /// What was said after the last "Hey V" ("" if nothing yet); nil when it wasn't said.
    public static func after(_ text: String) -> String? {
        guard let r = text.range(of: #"\b(?:hey|hay)[,.!]?\s*(?:v|vee|vi)\b(?!['’])[,.!?:]*\s*(?!.*\b(?:hey|hay)[,.!]?\s*(?:v|vee|vi)\b)"#,
                                 options: [.regularExpression, .caseInsensitive]) else { return nil }
        return String(text[r.upperBound...])
    }
}

/// One finished question and answer of the conversation all of the owner's devices share
/// (GET /assistant/conversation, oldest first). Shown only: never spoken, never acted on.
public struct SharedTurn: Equatable, Identifiable {
    public let id: Int
    public let turnId: String
    public let device: String
    public let question: String
    public let answer: String

    /// "On your Mac" for a turn from another device; nil for this device's own or an unknown one.
    public func label(on this: String) -> String? {
        guard device != this else { return nil }
        return ["mac": "On your Mac", "iphone": "On your iPhone"][device]
    }

    /// Whether the newer list has lost turns to a forget or a clear, not just slid on past its oldest.
    // shortcut: forgetting only the oldest listed turn is missed if a new one arrived too; fix when the server says what went.
    public static func forgotten(from old: [SharedTurn], to new: [SharedTurn]) -> Bool {
        if new.count < old.count { return true }
        let kept = Set(new.map(\.id)), oldest = new.map(\.id).min() ?? 0
        return old.contains { $0.id > oldest && !kept.contains($0.id) }
    }

    /// nil when the reply isn't a conversation; a turn missing a part is dropped, the rest are kept.
    public static func parse(_ data: Data) -> [SharedTurn]? {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let rows = json["turns"] as? [[String: Any]] else { return nil }
        return rows.compactMap { r in
            guard let id = r["id"] as? Int, let q = r["question"] as? String, let a = r["answer"] as? String else { return nil }
            return SharedTurn(id: id, turnId: r["turnId"] as? String ?? "", device: r["device"] as? String ?? "", question: q, answer: a)
        }
    }
}

/// A phone-alert link, `vapp://alert/<kind>`: the alert app opens it on a tap. Any web page or message
/// can open a vapp:// link too, so only the five alert kinds are accepted and each becomes a fixed,
/// read-only question that V shows first and asks only when the owner taps.
public enum AlertLink {
    public static let questions: [String: String] = [
        "hot_reply": "Who replied, and who should I answer first?",
        "approval": "What is waiting for my approval?",
        "callback": "Which callbacks are due?",
        "missed_call": "Who called that I missed?",
        "daily_brief": "Give me my brief.",
    ]

    public static func question(_ url: URL) -> String? {
        guard url.scheme == "vapp", url.host == "alert", url.query == nil, url.fragment == nil,
              url.pathComponents.count == 2 else { return nil }
        return questions[url.lastPathComponent]
    }
}

/// An RFC 3339 time with or without fractional seconds (Go's RFC3339 and RFC3339Nano).
public func parseInstant(_ s: String) -> Date? {
    let plain = ISO8601DateFormatter()
    if let d = plain.date(from: s) { return d }
    let frac = ISO8601DateFormatter()
    frac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return frac.date(from: s)
}
