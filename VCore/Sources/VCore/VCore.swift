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

    private var event = "message"
    public init() {}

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
