import Foundation

/// Pure string encoding and typed conversion between `FilmRuleSet` and `FilmRulesRecord`.
/// Regex compilation, validation and execution belong to the Node owner.
enum FilmRuleSettings {
    static func ruleSet(from record: FilmRulesRecord?) throws -> FilmRuleSet {
        guard let record else { return try defaults() }
        return FilmRuleSet(
            episodeCleanRegexRules: record.episodeCleanRegexRules,
            episodeRules: record.episodeRules.map { FilmMatchRule(pattern: $0.pattern, replace: $0.replace, flags: $0.flags) },
            movieRules: record.movieRules.map { FilmMatchRule(pattern: $0.pattern, replace: $0.replace, flags: $0.flags) },
            aggregateRegexRules: record.aggregateRegexRules,
            seasonRules: record.seasonRules.map { FilmMatchRule(pattern: $0.pattern, replace: $0.replace, flags: $0.flags) }
        )
    }

    static func record(from rules: FilmRuleSet) -> FilmRulesRecord {
        FilmRulesRecord(
            episodeCleanRegexRules: rules.episodeCleanRegexRules,
            episodeRules: rules.episodeRules.map { FilmRuleEntryRecord(pattern: $0.pattern, replace: $0.replace, flags: $0.flags) },
            movieRules: rules.movieRules.map { FilmRuleEntryRecord(pattern: $0.pattern, replace: $0.replace, flags: $0.flags) },
            aggregateRegexRules: rules.aggregateRegexRules,
            seasonRules: rules.seasonRules.map { FilmRuleEntryRecord(pattern: $0.pattern, replace: $0.replace, flags: $0.flags) }
        )
    }

    static func trim(_ value: String) -> String { FilmInputWhitespace.trim(value) }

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
