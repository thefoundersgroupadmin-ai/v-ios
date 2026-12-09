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
        case sentence(String)
        case error(String)
        case done(String)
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
            return .sentence(t)
        case "error":
            return .error(json["text"] as? String ?? "The assistant hit an error.")
        case "done":
            return .done(json["turnId"] as? String ?? "")
        default:
            return nil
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
