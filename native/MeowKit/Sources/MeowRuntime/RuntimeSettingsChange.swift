import Foundation

public struct RuntimeVideoSourceKey: Sendable, Equatable {
    public let installationId: String
    public let siteKey: String
    public init(installationId: String, siteKey: String) {
        self.installationId = installationId
        self.siteKey = siteKey
    }
}

public struct RuntimeSettingsChange: Sendable, Equatable {
    public let block: String
    private let details: RuntimeObject

    private init(block: String, details: RuntimeObject = [:]) {
        self.block = block
        self.details = details
    }

    public var runtimeValue: RuntimeValue {
        var fields = details
        fields["block"] = .string(block)
        return .object(fields)
    }

    public static func catSources(sections: [String]? = nil, scripts: [String]? = nil, providers: [String]? = nil) -> Self {
        Self(block: "cat.sources", details: fields(("sections", sections), ("scripts", scripts), ("providers", providers)))
    }
    public static func novelSources(sections: [String]? = nil, sources: [String]? = nil) -> Self {
        Self(block: "novel.sources", details: fields(("sections", sections), ("sources", sources)))
    }
    public static func panAccounts(providers: [String]? = nil, action: String? = nil) -> Self {
        var value = fields(("providers", providers)); if let action, !action.isEmpty { value["action"] = .string(action) }
        return Self(block: "pan.accounts", details: value)
    }
    public static func tmdb(fields values: [String]? = nil) -> Self { Self(block: "tmdb", details: fields(("fields", values))) }
    public static func douban(fields values: [String]? = nil) -> Self { Self(block: "douban", details: fields(("fields", values))) }
    public static func filmRules(groups: [String]? = nil) -> Self { Self(block: "film.rules", details: fields(("groups", groups))) }
    public static func filmPreferences(fields values: [String]? = nil) -> Self { Self(block: "film.preferences", details: fields(("fields", values))) }
    public static func filmVideoSources(action: String? = nil, keys: [RuntimeVideoSourceKey]? = nil) -> Self {
        var value = RuntimeObject()
        if let action, !action.isEmpty { value["action"] = .string(action) }
        if let keys, !keys.isEmpty { value["keys"] = .array(keys.map { .object(["installationId": .string($0.installationId), "siteKey": .string($0.siteKey)]) }) }
        return Self(block: "film.video-sources", details: value)
    }

    private static func fields(_ entries: (String, [String]?)...) -> RuntimeObject {
        var result = RuntimeObject()
        for (key, value) in entries { if let value, !value.isEmpty { result[key] = .array(value.map(RuntimeValue.string)) } }
        return result
    }
}

public enum RuntimeCallTimeout: Sendable, Equatable {
    case standard
    case seconds(TimeInterval)
    case unlimited
}
