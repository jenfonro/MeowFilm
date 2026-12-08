import Foundation

public enum FilmRuleSection: String, Codable, CaseIterable, Sendable {
    case episode, movie, search, season
}

public enum FilmRuleGroup: String, Codable, CaseIterable, Sendable {
    case episodeClean, episode, movie, search, season

    public var isClean: Bool { self == .episodeClean || self == .search }
    public var section: FilmRuleSection {
        switch self {
        case .episodeClean, .episode: return .episode
        case .movie: return .movie
        case .search: return .search
        case .season: return .season
        }
    }
    public var title: String {
        switch self {
        case .episodeClean: return "剧集列表净化规则"
        case .episode: return "集数匹配规则"
        case .movie: return "电影匹配规则"
        case .search: return "搜索净化设置"
        case .season: return "原始标题季度提取"
        }
    }
}

public struct FilmMatchRule: Codable, Equatable, Sendable {
    public var pattern: String
    public var replace: String
    public var flags: String

    public init(pattern: String, replace: String = "", flags: String = "") {
        self.pattern = pattern
        self.replace = replace
        self.flags = flags
    }

    private enum CodingKeys: String, CodingKey { case pattern, replace, flags }
    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        pattern = try fields.decode(String.self, forKey: .pattern)
        replace = fields.contains(.replace) ? try fields.decode(String.self, forKey: .replace) : ""
        flags = fields.contains(.flags) ? try fields.decode(String.self, forKey: .flags) : ""
    }
}

/// A value snapshot of the native rules settings document.
public struct FilmRuleSet: Codable, Equatable, Sendable {
    public var episodeCleanRegexRules: [String]
    public var episodeRules: [FilmMatchRule]
    public var movieRules: [FilmMatchRule]
    public var aggregateRegexRules: [String]
    public var seasonRules: [FilmMatchRule]

    public init(episodeCleanRegexRules: [String] = [], episodeRules: [FilmMatchRule] = [],
                movieRules: [FilmMatchRule] = [], aggregateRegexRules: [String] = [],
                seasonRules: [FilmMatchRule] = []) {
        self.episodeCleanRegexRules = episodeCleanRegexRules
        self.episodeRules = episodeRules
        self.movieRules = movieRules
        self.aggregateRegexRules = aggregateRegexRules
        self.seasonRules = seasonRules
    }
}

extension FilmRuleSet {
    public func rules(in group: FilmRuleGroup) -> [FilmMatchRule] {
        switch group {
        case .episodeClean: return episodeCleanRegexRules.map { .init(pattern: $0) }
        case .episode: return episodeRules
        case .movie: return movieRules
        case .search: return aggregateRegexRules.map { .init(pattern: $0) }
        case .season: return seasonRules
        }
    }

    public mutating func replace(_ group: FilmRuleGroup, with rules: [FilmMatchRule]) {
        switch group {
        case .episodeClean: episodeCleanRegexRules = rules.map(\.pattern)
        case .episode: episodeRules = rules
        case .movie: movieRules = rules
        case .search: aggregateRegexRules = rules.map(\.pattern)
        case .season: seasonRules = rules
        }
    }
}

public struct FilmRuleRequest: Codable, Equatable, Sendable {
    public var section: FilmRuleSection
    public var text: String
    public var query: String?

    public init(section: FilmRuleSection, text: String, query: String? = nil) {
        self.section = section
        self.text = text
        self.query = query
    }
}

public struct FilmRuleError: Codable, Equatable, Sendable {
    public let group: String
    /// One-based index in episodeClean, episode, movie or search.
    public let ruleIndex: Int
    public let text: String
}

public struct FilmRuleResult: Codable, Equatable, Sendable {
    public let section: FilmRuleSection
    /// The shared program returns "", "success" or "error".
    public let type: String
    public let text: String
    public let inputText: String
    public let processedText: String
    public let matched: Bool
    public let matchedRuleIndex: Int?
    public let rewriteApplied: Bool
    /// nil is no rewrite; an empty string is a failed rewrite.
    public let rewrittenText: String?
    public let groupKey: String
    public let trailingDigits: String
    public let season: Int?
    public let errors: [FilmRuleError]
    public let previews: [String]
}

public enum FilmRuleServiceError: Error, Equatable, Sendable {
    case closed
    case shuttingDown
    case notInitialized
    case invalidResponse
}

extension FilmRuleServiceError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .closed: return "规则服务已关闭"
        case .shuttingDown: return "规则服务正在停止"
        case .notInitialized: return "规则尚未加载"
        case .invalidResponse: return "规则服务返回无效结果"
        }
    }
}

/// Native normalization and defaults for the rule settings document.
/// Regex compilation, validation and execution belong to the Node owner.
public extension FilmRuleSet {
    private static func trim(_ value: String) -> String { FilmInputWhitespace.trim(value) }

    static func normalize(_ rules: FilmRuleSet) -> FilmRuleSet {
        func clean(_ rows: [String]) -> [String] {
            rows.map(trim).filter { !$0.isEmpty }
        }
        func matches(_ rows: [FilmMatchRule]) -> [FilmMatchRule] {
            rows.map { row in
                var next = row
                next.pattern = trim(row.pattern)
                return next
            }.filter { !$0.pattern.isEmpty }
        }
        return .init(episodeCleanRegexRules: clean(rules.episodeCleanRegexRules),
            episodeRules: matches(rules.episodeRules), movieRules: matches(rules.movieRules),
            aggregateRegexRules: clean(rules.aggregateRegexRules),
            seasonRules: matches(rules.seasonRules))
    }

    static func defaults() throws -> FilmRuleSet {
        guard let url = Bundle.main.url(forResource: "defaults", withExtension: "json") else {
            throw CocoaError(.fileNoSuchFile)
        }
        return try JSONDecoder().decode(FilmRuleSet.self, from: Data(contentsOf: url))
    }
}
