import Foundation
import MeowJSON
import MeowRuntime

/// Native rule configuration and presentation snapshots. The borrowed runtime
/// alone compiles and executes rules.
public actor FilmRuleService {
    private let request: @Sendable (String, RuntimeValue) async throws -> RuntimeValue
    private let settingsRepository: FilmSettingsRepository
    private var saved: FilmRuleSet?
    private var savedStorageRevision: Int64?
    public private(set) var revision: RuntimeValue?
    private var tail: Task<Void, Never>?
    private var settingsTail: Task<Void, Never>?
    private var cancellations: [UUID: @Sendable () -> Void] = [:]
    private var preparation: Task<Void, Never>?
    private var closed = false
    private var closing: Task<Void, Never>?

    public init(settingsRepository: FilmSettingsRepository,
                connection: @escaping @Sendable () async throws -> RuntimeHTTPClient) {
        self.settingsRepository = settingsRepository
        let transport = FilmPlaybackTransport(connectionProvider: connection)
        request = { try await transport.call($0, parameters: $1) }
    }

    public func initialize() async throws {
        try await runSettings { try await $0.refresh() }
    }

    public func savedSnapshot() throws -> FilmRuleSet {
        guard !closed else { throw FilmRuleServiceError.closed }
        guard let saved else { throw FilmRuleServiceError.notInitialized }
        return saved
    }

    /// A complete draft uses the revision of its acknowledged native snapshot.
    public func save(_ draft: FilmRuleSet) async throws -> FilmRuleSet {
        try await runSettings { try await $0.saveLocal(draft) }
    }

    /// Merge only this group into the latest native document under its CAS.
    public func save(_ group: FilmRuleGroup, rules: [FilmMatchRule]) async throws -> FilmRuleSet {
        try await runSettings { try await $0.saveGroup(group, rules: rules) }
    }

    private func saveGroup(_ group: FilmRuleGroup, rules: [FilmMatchRule]) async throws -> FilmRuleSet {
        let saved = try await settingsRepository.updateRules(expectedRevision: savedStorageRevision) { current in
            var snapshot = try FilmRuleSettings.ruleSet(from: current)
            snapshot.replace(group, with: rules)
            let normalized = FilmRuleSettings.normalize(snapshot)
            var merged = try FilmRuleSettings.ruleSet(from: current)
            merged.replace(group, with: normalized.rules(in: group))
            return FilmRuleSettings.record(from: merged)
        }
        return try accept(try FilmRuleSettings.ruleSet(from: saved.value), storageRevision: saved.revision)
    }

    /// Defaults are a draft value; requesting them never writes the document.
    public func defaults(_ group: FilmRuleGroup) async throws -> [FilmMatchRule] {
        try available()
        return try FilmRuleSettings.defaults().rules(in: group)
    }

    public func process(_ request: FilmRuleRequest, group: FilmRuleGroup,
                        rules: [FilmMatchRule]) async throws -> FilmRuleResult {
        try await run { service in
            var fields = Self.groupFields(group, rules: rules)
            fields["request"] = Self.value(request)
            return try await service.invoke("rules.group.preview", fields: fields)
        }
    }

    private static func groupFields(_ group: FilmRuleGroup, rules: [FilmMatchRule]) -> RuntimeObject {
        ["group": .string(group.rawValue), "rules": .array(group.isClean ? rules.map { .string($0.pattern) } : rules.map(value))]
    }

    /// Preview goes directly to Node, with no preliminary get or local execution.
    /// A supplied draft never changes the acknowledged saved snapshot.
    public func process(_ request: FilmRuleRequest, draft: FilmRuleSet? = nil) async throws -> FilmRuleResult {
        try await run { service in
            var fields: RuntimeObject = ["request": Self.value(request)]
            fields["rules"] = draft.map(Self.value)
            return try await service.invoke("rules.preview", fields: fields)
        }
    }

    public func close() async {
        if let closing { await closing.value; return }
        closed = true
        let drain = beginPreparation()
        let task = Task { await drain.value }
        closing = task
        await task.value
    }

    private func refresh() async throws {
        let snapshot = try await settingsRepository.readRules()
        let rules = try FilmRuleSettings.ruleSet(from: snapshot.value)
        try Task.checkCancellation()
        _ = try accept(rules, storageRevision: snapshot.revision)
    }

    private func saveLocal(_ draft: FilmRuleSet) async throws -> FilmRuleSet {
        let expected: Int64
        if let savedStorageRevision { expected = savedStorageRevision }
        else { expected = try await settingsRepository.readRules().revision }
        let saved = try await settingsRepository.updateRules(expectedRevision: expected) { _ in
            FilmRuleSettings.record(from: FilmRuleSettings.normalize(draft))
        }
        return try accept(try FilmRuleSettings.ruleSet(from: saved.value), storageRevision: saved.revision)
    }

    private func accept(_ snapshot: FilmRuleSet, storageRevision: Int64) throws -> FilmRuleSet {
        revision = .number(Double(storageRevision))
        saved = snapshot
        savedStorageRevision = storageRevision
        return snapshot
    }

    private func invoke(_ operation: String, fields: RuntimeObject) async throws -> FilmRuleResult {
        let result = try await request(operation, .object(fields))
        func text(_ key: String) throws -> String {
            guard let value = result[key].stringValue else { throw FilmRuleServiceError.invalidResponse }
            return value
        }
        func bool(_ key: String) throws -> Bool {
            guard let value = result[key].boolValue else { throw FilmRuleServiceError.invalidResponse }
            return value
        }
        guard let section = FilmRuleSection(rawValue: try text("section")),
              let errors = result["errors"].arrayValue, let previews = result["previews"].arrayValue else {
            throw FilmRuleServiceError.invalidResponse
        }
        return try FilmRuleResult(section: section, type: text("type"), text: text("text"),
            inputText: text("inputText"), processedText: text("processedText"), matched: bool("matched"),
            matchedRuleIndex: result["matchedRuleIndex"].intValue, rewriteApplied: bool("rewriteApplied"),
            rewrittenText: result["rewrittenText"].stringValue, groupKey: text("groupKey"),
            trailingDigits: text("trailingDigits"), season: result["season"].intValue,
            errors: errors.map { error in
                guard let group = error["group"].stringValue, let index = error["ruleIndex"].intValue,
                      let text = error["text"].stringValue else { throw FilmRuleServiceError.invalidResponse }
                return FilmRuleError(group: group, ruleIndex: index, text: text)
            }, previews: previews.map {
                guard let text = $0.stringValue else { throw FilmRuleServiceError.invalidResponse }
                return text
            })
    }

    private static func value(_ rule: FilmMatchRule) -> RuntimeValue {
        .object(["pattern": .string(rule.pattern), "replace": .string(rule.replace), "flags": .string(rule.flags)])
    }
    private static func value(_ request: FilmRuleRequest) -> RuntimeValue {
        var fields: RuntimeObject = ["section": .string(request.section.rawValue), "text": .string(request.text)]
        fields["query"] = request.query.map(RuntimeValue.string)
        return .object(fields)
    }
    private static func value(_ rules: FilmRuleSet) -> RuntimeValue {
        .object(["episodeCleanRegexRules": .array(rules.episodeCleanRegexRules.map(RuntimeValue.string)),
            "episodeRules": .array(rules.episodeRules.map(value)), "movieRules": .array(rules.movieRules.map(value)),
            "aggregateRegexRules": .array(rules.aggregateRegexRules.map(RuntimeValue.string)),
            "seasonRules": .array(rules.seasonRules.map(value))])
    }

    private func available() throws {
        guard !closed else { throw FilmRuleServiceError.closed }
        guard preparation == nil else { throw FilmRuleServiceError.shuttingDown }
        try Task.checkCancellation()
    }

    /// Native commits have their own FIFO, independent of slow runtime previews.
    /// The next complete draft uses this owner's latest acknowledged revision;
    /// an external owner's edit still conflicts and is never replayed.
    private func runSettings<Value: Sendable>(
        _ operation: @escaping @Sendable (isolated FilmRuleService) async throws -> Value
    ) async throws -> Value {
        try available()
        let previous = settingsTail, id = UUID()
        let work = Task {
            if let previous { await previous.value }
            try self.available()
            return try await operation(self)
        }
        cancellations[id] = { work.cancel() }
        settingsTail = Task { _ = await work.result }
        defer { cancellations.removeValue(forKey: id) }
        return try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
    }

    /// Only real previews share this cancellable runtime tail.
    private func run<Value: Sendable>(
        _ operation: @escaping @Sendable (isolated FilmRuleService) async throws -> Value
    ) async throws -> Value {
        try available()
        let previous = tail
        let id = UUID()
        let work = Task {
            if let previous { await previous.value }
            try Task.checkCancellation()
            return try await operation(self)
        }
        cancellations[id] = { work.cancel() }
        tail = Task { _ = await work.result }
        defer { cancellations.removeValue(forKey: id) }
        return try await withTaskCancellationHandler {
            try await work.value
        } onCancel: {
            work.cancel()
        }
    }

    private func beginPreparation() -> Task<Void, Never> {
        if let preparation { return preparation }
        let accepted = tail, settings = settingsTail
        let drain = Task { await accepted?.value; await settings?.value }
        preparation = drain
        for cancel in cancellations.values { cancel() }
        return drain
    }

}

extension FilmRuleService {
    public func exportTransferFields() async throws -> [String: Any] {
        try await initialize()
        let value = try savedSnapshot()
        return ["episodeCleanRegexRules": value.episodeCleanRegexRules, "episodeRules": Self.encodeMatchRules(value.episodeRules),
            "movieRules": Self.encodeMatchRules(value.movieRules), "aggregateRegexRules": value.aggregateRegexRules,
            "seasonRules": Self.encodeMatchRules(value.seasonRules)]
    }
    public func importTransferFields(_ fields: JSONObject.Fields) async throws {
            try await initialize()
            let current = try await savedSnapshot()
            let next = FilmRuleSet(
                episodeCleanRegexRules: JSONObject.strArray(fields["episodeCleanRegexRules"]) ?? current.episodeCleanRegexRules,
                episodeRules: Self.parseMatchRules(fields["episodeRules"]) ?? current.episodeRules,
                movieRules: Self.parseMatchRules(fields["movieRules"]) ?? current.movieRules,
                aggregateRegexRules: JSONObject.strArray(fields["aggregateRegexRules"]) ?? current.aggregateRegexRules,
                seasonRules: Self.parseMatchRules(fields["seasonRules"]) ?? current.seasonRules
            )
            _ = try await save(next)
    }
    private static func encodeMatchRules(_ rules: [FilmMatchRule]) -> [[String: Any]] {
        rules.map { ["pattern": $0.pattern, "replace": $0.replace, "flags": $0.flags] }
    }

    private static func parseMatchRules(_ raw: Any?) -> [FilmMatchRule]? {
        guard let arr = raw as? [Any] else { return nil }
        return arr.compactMap { item -> FilmMatchRule? in
            guard let obj = JSONObject.dict(item), let pat = JSONObject.str(obj["pattern"]),
                  !pat.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return FilmMatchRule(pattern: pat, replace: JSONObject.str(obj["replace"]) ?? "", flags: JSONObject.str(obj["flags"]) ?? "")
        }
    }


}
