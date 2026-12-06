import Foundation

/// Validation errors never contain an offending header name or value.
public enum PlaybackHTTPHeaderError: Error, Equatable, LocalizedError, Sendable {
    case invalidHeaders
    public var errorDescription: String? { "媒体请求头无效" }
}

/// Centralized RFC 9110 header validation, transport-managed header stripping,
/// and deterministic case-insensitive merging for external playback sources.
public enum PlaybackHTTPHeaderPolicy {
    private static let headerNameBytes = Set(
        "!#$%&'*+-.^_`|~0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ".utf8)

    private static let transportManagedHeaders: Set<String> = [
        "host",
        "connection",
        "keep-alive",
        "te",
        "trailer",
        "transfer-encoding",
        "upgrade",
        "expect",
        "range",
        "accept-encoding",
        "if-range",
        "content-length",
    ]

    public static func isValidName(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.allSatisfy { headerNameBytes.contains($0) }
    }

    public static func isValidValue(_ value: String) -> Bool {
        value.utf8.allSatisfy { $0 == 9 || ($0 >= 32 && $0 != 127) }
    }

    public static func normalize(_ sources: [[String: String]?], explicitCookie: String? = nil) throws -> [String: String] {
        var normalized: [String: String] = [:]
        for source in sources {
            guard let source else { continue }
            for name in source.keys.sorted() {
                guard let value = source[name] else { continue }
                guard isValidName(name), isValidValue(value) else {
                    throw PlaybackHTTPHeaderError.invalidHeaders
                }
                let key = name.lowercased()
                guard !transportManagedHeaders.contains(key) else { continue }
                normalized[key] = value
            }
        }
        if let explicitCookie {
            guard isValidValue(explicitCookie) else {
                throw PlaybackHTTPHeaderError.invalidHeaders
            }
            if !explicitCookie.isEmpty {
                normalized["cookie"] = explicitCookie
            }
        }
        return normalized
    }

    public static func normalize(_ headers: [String: String]?, explicitCookie: String? = nil) throws -> [String: String] {
        try normalize([headers], explicitCookie: explicitCookie)
    }
}

/// Immutable HTTP request context for one native media instance, not a cookie jar,
/// UI snapshot, log payload or persistent credential store.
public struct PlaybackVideoRequestContext: Sendable, CustomStringConvertible,
    CustomDebugStringConvertible, CustomReflectable {
    public static let empty = try! PlaybackVideoRequestContext()

    /// Native adapter access only. Lowercase names, unchanged values, including
    /// the explicit Cookie request value. The receiver must not log these fields.
    public let headers: [String: String]
    public var cookie: String? { headers["cookie"] }

    public init(headers: [String: String] = [:], cookie: String? = nil) throws {
        self.headers = try PlaybackHTTPHeaderPolicy.normalize(headers, explicitCookie: cookie)
    }

    public var description: String { "PlaybackVideoRequestContext(redacted)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [:]) }
}
