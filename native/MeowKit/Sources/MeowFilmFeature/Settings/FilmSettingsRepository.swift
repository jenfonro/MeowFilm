import Foundation
import MeowContracts
import MeowJSON
import MeowStorage
import MeowRuntime

public enum FilmSettingsBlock: String, CaseIterable, Sendable {
    case catSources = "cat.sources", panAccounts = "pan.accounts", tmdb, douban
    case rules = "film.rules", preferences = "film.preferences", videoSources = "film.video-sources"
}

public enum FilmSettingsStorageError: Error, LocalizedError, Equatable, Sendable {
    case invalidData, invalidPanCredentials, conflict, corruptStorage, closed, storageFailure

    public var errorDescription: String? {
        switch self {
        case .invalidData: return "配置数据格式无效"
        case .invalidPanCredentials: return "网盘凭据不得包含换行符"
        case .conflict: return "本地配置已被其他操作修改"
        case .corruptStorage: return "本地配置数据已损坏"
        case .closed: return "本地配置存储已关闭"
        case .storageFailure: return "本地配置读写失败"
        }
    }
}

/// Shared ECMAScript whitespace (25 code points) used by film settings normalizers.
enum FilmInputWhitespace {
    static let characterSet = CharacterSet(charactersIn:
        "\u{0009}\u{000a}\u{000b}\u{000c}\u{000d}\u{0020}\u{00a0}\u{1680}" +
        "\u{2000}\u{2001}\u{2002}\u{2003}\u{2004}\u{2005}\u{2006}\u{2007}\u{2008}\u{2009}\u{200a}" +
        "\u{2028}\u{2029}\u{202f}\u{205f}\u{3000}\u{feff}")

    static func trim(_ value: String) -> String {
        value.trimmingCharacters(in: characterSet)
    }
}

// MARK: - Strongly-Typed Setting Records (Zero JSON / RuntimeValue AST)

public struct FilmPanAccountRecord: Equatable, Sendable {
    public var provider: String
    public var accountRevision: Int64, rowRevision: Int64
    public var cookie: String?, username: String?, password: String?, authorization: String?
    public var refreshedAtMs: Int64?
    public init(provider: String, accountRevision: Int64, rowRevision: Int64,
                cookie: String? = nil, username: String? = nil, password: String? = nil,
                authorization: String? = nil, refreshedAtMs: Int64? = nil) {
        self.provider = provider; self.accountRevision = accountRevision; self.rowRevision = rowRevision
        self.cookie = cookie; self.username = username; self.password = password
        self.authorization = authorization; self.refreshedAtMs = refreshedAtMs
    }
}

public struct FilmCatProviderRecord: Equatable, Sendable {
    public var provider: String, enabled: Bool
    public init(provider: String, enabled: Bool) { self.provider = provider; self.enabled = enabled }
}

public struct FilmCatMappingRecord: Equatable, Sendable {
    public var provider: String, aliases: [String]
    public init(provider: String, aliases: [String]) { self.provider = provider; self.aliases = aliases }
}

public struct CatSourcesSettings: Equatable, Sendable {
    public var port: Int
    public var providers: [FilmCatProviderRecord]
    public var mappings: [FilmCatMappingRecord]
    public var scripts: [CatSourceConfiguration]
    public init(port: Int = 0, providers: [FilmCatProviderRecord] = [],
                mappings: [FilmCatMappingRecord] = [], scripts: [CatSourceConfiguration] = []) {
        self.port = port; self.providers = providers; self.mappings = mappings; self.scripts = scripts
    }
    static let empty = CatSourcesSettings()
}

// MARK: - Strongly-Typed Repository

/// Single strongly-typed SQLite owner for all native film settings blocks.
/// No `RuntimeValue` or JSON serialization exists in this persistence layer.
public final class FilmSettingsRepository: @unchecked Sendable {
    private static let panProviders: Set<String> = ["baidu", "quark", "uc", "tianyi", "yidong"]

    let database: SQLiteDatabase
    private let changed: @Sendable (RuntimeSettingsChange) async -> RuntimeSettingsDelivery

    public init(database: SQLiteDatabase, changed: @escaping @Sendable (RuntimeSettingsChange) async -> RuntimeSettingsDelivery = { _ in .runtimeNotStarted }) {
        self.database = database
        self.changed = changed
    }

    // MARK: - TMDB

    public func readTMDB() async throws -> (value: FilmTMDBSettings?, revision: Int64) {
        return try await mapErrors {
            try await database.snapshot { try Self.loadTMDB($0) }
        }
    }

    public func updateTMDB(
        _ edit: @escaping @Sendable (FilmTMDBSettings?) throws -> FilmTMDBSettings
    ) async throws -> (value: FilmTMDBSettings, revision: Int64) {
        let (result, fields) = try await updateSingletonOwner(block: .tmdb, load: Self.loadTMDB,
            defaults: { .defaults }, edit: edit, changedFields: Self.tmdbChangedFields) { db, next, _ in
                try db.execute(
                    "INSERT INTO tmdb_settings(singleton,api_base,image_base,api_key,access_token,language,region,include_adult,row_revision) " +
                    "VALUES(1,?,?,?,?,?,?,?,1) ON CONFLICT(singleton) DO UPDATE SET " +
                    "api_base=excluded.api_base,image_base=excluded.image_base,api_key=excluded.api_key," +
                    "access_token=excluded.access_token,language=excluded.language,region=excluded.region," +
                    "include_adult=excluded.include_adult,row_revision=tmdb_settings.row_revision+1",
                    [
                        .text(next.apiBase), .text(next.imageBase), .text(next.apiKey),
                        .text(next.accessToken), .text(next.language), .text(next.region),
                        .bool(next.includeAdult)
                    ]
                )
                try SyncOutboxWriter.recordUpsert(db, domain: "film_scraper", entityKey: "singleton")
        }
        if !fields.isEmpty {
            await changed(.tmdb(fields: fields))
            SyncOutboxWriter.notifyReady(domain: "film_scraper")
        }
        return result
    }

    // MARK: - Douban

    public func readDouban() async throws -> (value: FilmDoubanSettings?, revision: Int64) {
        try await mapErrors {
            try await database.snapshot { try Self.loadDouban($0) }
        }
    }

    public func updateDouban(
        _ edit: @escaping @Sendable (FilmDoubanSettings?) throws -> FilmDoubanSettings
    ) async throws -> (value: FilmDoubanSettings, revision: Int64) {
        let (result, fields) = try await updateSingletonOwner(block: .douban, load: Self.loadDouban,
            defaults: { .defaults }, edit: edit, changedFields: Self.doubanChangedFields) { db, next, _ in
                try db.execute(
                    "INSERT INTO douban_settings(singleton,api_base,search_base,image_base,api_proxy,image_proxy,cookie,row_revision) " +
                    "VALUES(1,?,?,?,?,?,?,1) ON CONFLICT(singleton) DO UPDATE SET " +
                    "api_base=excluded.api_base,search_base=excluded.search_base,image_base=excluded.image_base," +
                    "api_proxy=excluded.api_proxy,image_proxy=excluded.image_proxy,cookie=excluded.cookie," +
                    "row_revision=douban_settings.row_revision+1",
                    [
                        .text(next.apiBase), .text(next.searchBase), .text(next.imageBase),
                        .text(next.apiProxy), .text(next.imageProxy), .text(next.cookie)
                    ]
                )
                try SyncOutboxWriter.recordUpsert(db, domain: "film_scraper", entityKey: "singleton")
        }
        if !fields.isEmpty {
            await changed(.douban(fields: fields))
            SyncOutboxWriter.notifyReady(domain: "film_scraper")
        }
        return result
    }

    // MARK: - Pan Accounts

    public func readPanAccounts() async throws -> (accounts: [FilmPanAccountRecord], revision: Int64) {
        try await mapErrors {
            try await database.snapshot { try Self.loadPanAccounts($0) }
        }
    }

    public func readPanRevisions(provider: String) async throws -> (accountRevision: Int64, rowRevision: Int64) {
        guard Self.panProviders.contains(provider) else { throw FilmSettingsStorageError.invalidData }
        return try await mapErrors {
            try await database.read { db in
                guard let row = try db.queryOne(
                    "SELECT account_revision, row_revision FROM pan_accounts WHERE provider=?",
                    [.text(provider)],
                    map: { (accountRevision: try $0.int64(0), rowRevision: try $0.int64(1)) }
                ) else {
                    throw FilmSettingsStorageError.corruptStorage
                }
                return row
            }
        }
    }

    public func replacePan(
        provider: String,
        expectedAccountRevision: Int64,
        expectedRowRevision: Int64,
        cookie: String?,
        username: String?,
        password: String?,
        authorization: String?,
        refreshedAtMs: Int64?,
        notify: Bool = true
    ) async throws -> (accounts: [FilmPanAccountRecord], revision: Int64) {
        guard Self.panProviders.contains(provider),
              expectedAccountRevision >= 0, expectedRowRevision >= 0 else {
            throw FilmSettingsStorageError.invalidData
        }
        let result = try await mapErrors {
            try await database.transaction { db -> ([FilmPanAccountRecord], Int64) in
                guard try db.execute(
                    "UPDATE pan_accounts SET account_revision=account_revision+1, row_revision=row_revision+1," +
                    "cookie=?, username=?, password=?, authorization=?, refreshed_at_ms=? " +
                    "WHERE provider=? AND account_revision=? AND row_revision=?",
                    [
                        .optional(cookie), .optional(username), .optional(password),
                        .optional(authorization), refreshedAtMs.map(SQLiteValue.integer) ?? .null,
                        .text(provider), .integer(expectedAccountRevision), .integer(expectedRowRevision)
                    ]
                ) == 1 else {
                    throw FilmSettingsStorageError.conflict
                }
                _ = try Self.advance(db, block: .panAccounts)
                let cleared = cookie == nil && username == nil && password == nil && authorization == nil && refreshedAtMs == nil
                if cleared {
                    try SyncOutboxWriter.recordDelete(db, domain: "film_pan_accounts", entityKey: provider)
                } else {
                    try SyncOutboxWriter.recordUpsert(db, domain: "film_pan_accounts", entityKey: provider)
                }
                return try Self.loadPanAccounts(db)
            }
        }
        let action = cookie == nil && username == nil && password == nil && authorization == nil && refreshedAtMs == nil
            ? "clear" : "replace"
        if notify { await changed(.panAccounts(providers: [provider], action: action)) }
        SyncOutboxWriter.notifyReady(domain: "film_pan_accounts")
        return result
    }

    // MARK: - Cat Sources

    public func readCatSources() async throws -> (value: CatSourcesSettings?, revision: Int64) {
        try await mapErrors {
            try await database.snapshot { try Self.loadCatSources($0) }
        }
    }

    public func updateCatSources(
        _ edit: @escaping @Sendable (CatSourcesSettings?) throws -> CatSourcesSettings,
        notify: Bool = true
    ) async throws -> (value: CatSourcesSettings, revision: Int64, change: RuntimeSettingsChange?) {
        let result = try await mapErrors {
            try await database.transaction { db -> (value: CatSourcesSettings, revision: Int64, change: RuntimeSettingsChange?, wroteOutbox: Bool) in
                let before = try Self.loadCatSources(db)
                let next = try edit(before.value)
                if let existing = before.value, existing == next {
                    return (existing, before.revision, nil, false)
                }
                try Self.saveCatSources(db, value: next, previous: before.value)
                let nextRevision = try Self.advance(db, block: .catSources)
                let previous = before.value ?? .empty
                let prevNetworkByID = Dictionary(
                    uniqueKeysWithValues: previous.scripts
                        .filter { $0.sourceType == "network" }
                        .map { ($0.installationId, $0) }
                )
                let nextNetworkByID = Dictionary(
                    uniqueKeysWithValues: next.scripts
                        .filter { $0.sourceType == "network" }
                        .map { ($0.installationId, $0) }
                )
                var wroteOutbox = false
                for (id, script) in nextNetworkByID where prevNetworkByID[id] != script {
                    try SyncOutboxWriter.recordUpsert(db, domain: "film_cat_sources", entityKey: id)
                    wroteOutbox = true
                }
                for id in prevNetworkByID.keys where nextNetworkByID[id] == nil {
                    try SyncOutboxWriter.recordDelete(db, domain: "film_cat_sources", entityKey: id)
                    wroteOutbox = true
                }
                let metaChanged = previous.port != next.port ||
                    previous.providers != next.providers ||
                    previous.mappings != next.mappings
                if metaChanged && !SyncOutboxWriter.isApplyingRemote {
                    let ts = SyncOutboxWriter.nowMillis()
                    let inserted = try db.execute(
                        """
                        INSERT INTO sync_outbox_events(domain, entity_key, op, state, available_at_ms, updated_at_ms)
                        SELECT 'film_cat_sources', '__shared_meta__', 'upsert', 'pending', 0, ?
                        WHERE EXISTS (
                            SELECT 1 FROM sync_profile
                            WHERE singleton = 1 AND enabled = 1 AND mode = 'server' AND server_role = 'admin'
                        )
                        """,
                        [.integer(ts)]
                    )
                    if inserted > 0 { wroteOutbox = true }
                }
                return (next, nextRevision, Self.catSourcesChange(previous, next), wroteOutbox)
            }
        }
        if notify, let change = result.change { await changed(change) }
        if result.wroteOutbox { SyncOutboxWriter.notifyReady(domain: "film_cat_sources") }
        return (result.value, result.revision, result.change)
    }

    // MARK: - Rules

    public func readRules() async throws -> (value: FilmRuleSet?, revision: Int64) {
        try await mapErrors {
            try await database.snapshot { try Self.loadRules($0) }
        }
    }

    public func updateRules(
        expectedRevision: Int64? = nil,
        _ edit: @escaping @Sendable (FilmRuleSet?) throws -> FilmRuleSet
    ) async throws -> (value: FilmRuleSet, revision: Int64) {
        let (result, groups) = try await updateSingletonOwner(block: .rules, expectedRevision: expectedRevision, load: Self.loadRules,
            defaults: { try FilmRuleSet.defaults() }, edit: edit, changedFields: Self.ruleChangedGroups) { db, next, previous in
            try Self.saveRules(db, value: next, previous: previous)
            try SyncOutboxWriter.recordUpsert(db, domain: "film_preferences", entityKey: "singleton")
        }
        if !groups.isEmpty {
            await changed(.filmRules(groups: groups))
            SyncOutboxWriter.notifyReady(domain: "film_preferences")
        }
        return result
    }

    // MARK: - Playback Preferences

    public func readPreferences() async throws -> (value: FilmPlaybackPreferences?, revision: Int64) {
        try await mapErrors {
            try await database.snapshot { try Self.loadPreferences($0) }
        }
    }

    public func updatePreferences(
        _ edit: @escaping @Sendable (FilmPlaybackPreferences?) throws -> FilmPlaybackPreferences
    ) async throws -> (value: FilmPlaybackPreferences, revision: Int64) {
        let (result, fields) = try await updateSingletonOwner(block: .preferences, load: Self.loadPreferences,
            defaults: { .defaults }, edit: edit, changedFields: Self.preferenceChangedFields) { db, next, previous in
            try Self.savePreferences(db, value: next, previous: previous)
            try SyncOutboxWriter.recordUpsert(db, domain: "film_preferences", entityKey: "singleton")
        }
        if !fields.isEmpty {
            await changed(.filmPreferences(fields: fields))
            SyncOutboxWriter.notifyReady(domain: "film_preferences")
        }
        return result
    }

    // MARK: - Video Sources

    public func notifyVideoSourcesChanged(action: String? = nil, keys: [RuntimeVideoSourceKey]? = nil) async {
        await changed(.filmVideoSources(action: action, keys: keys))
    }

    // MARK: - Private SQL Helpers

    private func updateSingletonOwner<Value: Equatable & Sendable>(
        block: FilmSettingsBlock, expectedRevision: Int64? = nil,
        load: @escaping @Sendable (SQLiteConnection) throws -> (value: Value?, revision: Int64),
        defaults: @escaping @Sendable () throws -> Value,
        edit: @escaping @Sendable (Value?) throws -> Value,
        changedFields: @escaping @Sendable (Value, Value) -> [String],
        save: @escaping @Sendable (SQLiteConnection, Value, Value?) throws -> Void
    ) async throws -> ((value: Value, revision: Int64), [String]) {
        try await mapErrors {
            try await database.transaction { db in
                let before = try load(db)
                guard expectedRevision == nil || expectedRevision == before.revision else {
                    throw FilmSettingsStorageError.conflict
                }
                let next = try edit(before.value), effectiveBefore = try before.value ?? defaults()
                guard next != effectiveBefore else { return ((effectiveBefore, before.revision), []) }
                try save(db, next, before.value)
                let revision = try db.commitOwnerRevision(block.rawValue, expectedRevision: before.revision)
                return ((next, revision), changedFields(effectiveBefore, next))
            }
        }
    }

    private static func tmdbChangedFields(_ a: FilmTMDBSettings, _ b: FilmTMDBSettings) -> [String] {
        [
            ("apiBase", a.apiBase != b.apiBase), ("imageBase", a.imageBase != b.imageBase),
            ("apiKey", a.apiKey != b.apiKey), ("accessToken", a.accessToken != b.accessToken),
            ("language", a.language != b.language), ("region", a.region != b.region),
            ("includeAdult", a.includeAdult != b.includeAdult)
        ].compactMap { $0.1 ? $0.0 : nil }
    }

    private static func doubanChangedFields(_ a: FilmDoubanSettings, _ b: FilmDoubanSettings) -> [String] {
        [
            ("apiBase", a.apiBase != b.apiBase), ("searchBase", a.searchBase != b.searchBase),
            ("imageBase", a.imageBase != b.imageBase), ("apiProxy", a.apiProxy != b.apiProxy),
            ("imageProxy", a.imageProxy != b.imageProxy), ("cookie", a.cookie != b.cookie)
        ].compactMap { $0.1 ? $0.0 : nil }
    }

    private static func catSourcesChange(_ a: CatSourcesSettings, _ b: CatSourcesSettings) -> RuntimeSettingsChange? {
        let sections = [
            ("port", a.port != b.port), ("providers", a.providers != b.providers),
            ("mappings", a.mappings != b.mappings), ("scripts", a.scripts != b.scripts)
        ].compactMap { $0.1 ? $0.0 : nil }
        guard !sections.isEmpty else { return nil }
        let scriptIDs = Set(a.scripts.map(\.installationId) + b.scripts.map(\.installationId)).sorted()
        let scripts = scriptIDs.filter { id in
            a.scripts.first(where: { $0.installationId == id }) != b.scripts.first(where: { $0.installationId == id }) ||
                a.scripts.firstIndex(where: { $0.installationId == id }) != b.scripts.firstIndex(where: { $0.installationId == id })
        }
        let providerIDs = Set(a.providers.map(\.provider) + b.providers.map(\.provider) +
            a.mappings.map(\.provider) + b.mappings.map(\.provider)).sorted()
        let providers = providerIDs.filter { id in
            a.providers.first(where: { $0.provider == id }) != b.providers.first(where: { $0.provider == id }) ||
                a.mappings.filter({ $0.provider == id }) != b.mappings.filter({ $0.provider == id })
        }
        return .catSources(sections: sections, scripts: scripts.isEmpty ? nil : scripts,
            providers: providers.isEmpty ? nil : providers)
    }

    private static func ruleChangedGroups(_ a: FilmRuleSet, _ b: FilmRuleSet) -> [String] {
        [
            ("episodeCleanRegexRules", a.episodeCleanRegexRules != b.episodeCleanRegexRules),
            ("episodeRules", a.episodeRules != b.episodeRules), ("movieRules", a.movieRules != b.movieRules),
            ("aggregateRegexRules", a.aggregateRegexRules != b.aggregateRegexRules),
            ("seasonRules", a.seasonRules != b.seasonRules)
        ].compactMap { $0.1 ? $0.0 : nil }
    }

    private static func preferenceChangedFields(_ a: FilmPlaybackPreferences, _ b: FilmPlaybackPreferences) -> [String] {
        [
            ("ruleOrder", a.ruleOrder != b.ruleOrder), ("panOrder", a.panOrder != b.panOrder),
            ("keywords", a.keywords != b.keywords), ("siteCleanKeywords", a.siteCleanKeywords != b.siteCleanKeywords),
            ("metadataViewProvider", a.metadataViewProvider != b.metadataViewProvider),
            ("historyFastStart", a.historyFastStart != b.historyFastStart)
        ].compactMap { $0.1 ? $0.0 : nil }
    }

    private static func revision(_ db: SQLiteConnection, block: FilmSettingsBlock) throws -> Int64 {
        let rev = try db.ownerRevision(block.rawValue)
        guard rev >= 0 else { throw FilmSettingsStorageError.invalidData }
        return rev
    }

    private static func advance(_ db: SQLiteConnection, block: FilmSettingsBlock) throws -> Int64 {
        let current = try db.ownerRevision(block.rawValue)
        return try db.commitOwnerRevision(block.rawValue, expectedRevision: current)
    }

    private static func loadTMDB(_ db: SQLiteConnection) throws -> (value: FilmTMDBSettings?, revision: Int64) {
        let rev = try revision(db, block: .tmdb)
        guard rev > 0 else { return (nil, 0) }
        guard let row = try db.queryOne(
            "SELECT api_base,image_base,api_key,access_token,language,region,include_adult FROM tmdb_settings WHERE singleton=1",
            map: { c in
                FilmTMDBSettings(apiBase: try c.text(0), imageBase: try c.text(1), apiKey: try c.text(2),
                    accessToken: try c.text(3), language: try c.text(4), region: try c.text(5), includeAdult: try c.bool(6))
            }
        ) else { throw FilmSettingsStorageError.invalidData }
        return (row, rev)
    }

    private static func loadDouban(_ db: SQLiteConnection) throws -> (value: FilmDoubanSettings?, revision: Int64) {
        let rev = try revision(db, block: .douban)
        guard rev > 0 else { return (nil, 0) }
        guard let row = try db.queryOne(
            "SELECT api_base,search_base,image_base,api_proxy,image_proxy,cookie FROM douban_settings WHERE singleton=1",
            map: { c in
                FilmDoubanSettings(apiBase: try c.text(0), searchBase: try c.text(1), imageBase: try c.text(2),
                    apiProxy: try c.text(3), imageProxy: try c.text(4), cookie: try c.text(5))
            }
        ) else { throw FilmSettingsStorageError.invalidData }
        return (row, rev)
    }

    private static func loadPanAccounts(_ db: SQLiteConnection) throws -> (accounts: [FilmPanAccountRecord], revision: Int64) {
        let rev = try revision(db, block: .panAccounts)
        guard rev > 0 else { return ([], 0) }
        let rows: [FilmPanAccountRecord] = try db.query(
            "SELECT provider,account_revision,row_revision,cookie,username,password,authorization,refreshed_at_ms FROM pan_accounts ORDER BY provider"
        ) { c in
            FilmPanAccountRecord(provider: try c.text(0), accountRevision: try c.int64(1), rowRevision: try c.int64(2),
                cookie: try c.optionalText(3), username: try c.optionalText(4), password: try c.optionalText(5),
                authorization: try c.optionalText(6), refreshedAtMs: try c.optionalInt64(7))
        }
        return (rows.filter { $0.accountRevision > 0 }, rev)
    }

    private static func loadCatSources(_ db: SQLiteConnection) throws -> (value: CatSourcesSettings?, revision: Int64) {
        let rev = try revision(db, block: .catSources)
        guard rev > 0 else { return (nil, 0) }
        let port = try db.queryOne("SELECT port FROM cat_settings WHERE singleton=1") { try $0.integer(0) } ?? 0
        let providers: [FilmCatProviderRecord] = try db.query("SELECT provider,enabled FROM cat_providers ORDER BY position,provider") { c in
            FilmCatProviderRecord(provider: try c.text(0), enabled: try c.bool(1))
        }
        var aliasesByMapping: [Int: [String]] = [:]
        try db.scan("SELECT mapping_position,alias FROM cat_mapping_aliases ORDER BY mapping_position,position") { c in
            aliasesByMapping[try c.integer(0), default: []].append(try c.text(1))
        }
        let mappings: [FilmCatMappingRecord] = try db.query("SELECT position,provider FROM cat_mappings ORDER BY position") { c in
            FilmCatMappingRecord(provider: try c.text(1), aliases: aliasesByMapping[try c.integer(0)] ?? [])
        }
        let scripts: [CatSourceConfiguration] = try db.query(
            "SELECT installation_id,name,source_type,source_url,local_path,local_hash,enabled,input_revision FROM cat_scripts ORDER BY position,installation_id"
        ) { c in
            CatSourceConfiguration(installationId: try c.text(0), name: try c.text(1), sourceType: try c.text(2),
                sourceUrl: try c.optionalText(3), localPath: try c.optionalText(4), localHash: try c.optionalText(5),
                enabled: try c.bool(6), inputRevision: try c.int64(7))
        }
        return (CatSourcesSettings(port: port, providers: providers, mappings: mappings, scripts: scripts), rev)
    }

    private static func saveCatSources(_ db: SQLiteConnection, value: CatSourcesSettings, previous: CatSourcesSettings?) throws {
        guard (0...65535).contains(value.port) else { throw FilmSettingsStorageError.invalidData }
        try db.upsert("cat_settings", columns: ["singleton", "port"], values: [.integer(1), .integer(value.port)], key: ["singleton"])

        let sortedProviders = value.providers.sorted { $0.provider < $1.provider }
        if previous == nil || previous?.providers.sorted(by: { $0.provider < $1.provider }) != sortedProviders {
            let nextProviders = Set(sortedProviders.map(\.provider))
            guard nextProviders.count == sortedProviders.count else { throw FilmSettingsStorageError.invalidData }
            if let prevProviders = previous?.providers {
                for old in prevProviders where !nextProviders.contains(old.provider) {
                    try db.execute("DELETE FROM cat_providers WHERE provider=?", [.text(old.provider)])
                }
            }
            for (index, item) in sortedProviders.enumerated() {
                guard !item.provider.isEmpty else { throw FilmSettingsStorageError.invalidData }
                try db.upsert(
                    "cat_providers",
                    columns: ["provider", "position", "enabled"],
                    values: [.text(item.provider), .integer(index), .bool(item.enabled)],
                    key: ["provider"]
                )
            }
        }

        if previous == nil || previous?.mappings != value.mappings {
            try db.execute("DELETE FROM cat_mappings WHERE position>=?", [.integer(value.mappings.count)])
            for (position, mapping) in value.mappings.enumerated() {
                guard !mapping.provider.isEmpty else { throw FilmSettingsStorageError.invalidData }
                try db.upsert(
                    "cat_mappings",
                    columns: ["position", "provider"],
                    values: [.integer(position), .text(mapping.provider)],
                    key: ["position"]
                )
                try db.execute(
                    "DELETE FROM cat_mapping_aliases WHERE mapping_position=? AND position>=?",
                    [.integer(position), .integer(mapping.aliases.count)]
                )
                for (aliasPos, alias) in mapping.aliases.enumerated() {
                    try db.upsert(
                        "cat_mapping_aliases",
                        columns: ["mapping_position", "position", "alias"],
                        values: [.integer(position), .integer(aliasPos), .text(alias)],
                        key: ["mapping_position", "position"]
                    )
                }
            }
        }

        if previous == nil || previous?.scripts != value.scripts {
            var prevByID: [String: (pos: Int, script: CatSourceConfiguration)] = [:]
            if let prevScripts = previous?.scripts {
                for (index, item) in prevScripts.enumerated() { prevByID[item.installationId] = (index, item) }
            }
            let nextIDs = Set(value.scripts.map(\.installationId))
            guard nextIDs.count == value.scripts.count else { throw FilmSettingsStorageError.invalidData }
            for oldID in prevByID.keys where !nextIDs.contains(oldID) {
                try db.execute("DELETE FROM cat_scripts WHERE installation_id=?", [.text(oldID)])
            }
            for (index, script) in value.scripts.enumerated() {
                if let old = prevByID[script.installationId], old.pos == index, old.script == script { continue }
                try db.upsert(
                    "cat_scripts",
                    columns: [
                        "installation_id", "position", "name", "source_type",
                        "source_url", "local_path", "local_hash", "enabled", "input_revision"
                    ],
                    values: [
                        .text(script.installationId), .integer(index), .text(script.name), .text(script.sourceType),
                        .optional(script.sourceUrl), .optional(script.localPath), .optional(script.localHash),
                        .bool(script.enabled), .integer(script.inputRevision)
                    ],
                    key: ["installation_id"]
                )
            }
        }
    }

    private static func loadRules(_ db: SQLiteConnection) throws -> (value: FilmRuleSet?, revision: Int64) {
        let rev = try revision(db, block: .rules)
        guard rev > 0 else { return (nil, 0) }
        var groups: [FilmRuleGroup: [FilmMatchRule]] = [:]
        try db.scan("SELECT group_name,pattern,replacement,flags FROM film_rules ORDER BY group_name,position") { c in
            guard let group = Self.ruleGroup(storageKey: try c.text(0)) else { throw FilmSettingsStorageError.invalidData }
            groups[group, default: []].append(FilmMatchRule(pattern: try c.text(1),
                replace: group.isClean ? "" : try c.optionalText(2) ?? "",
                flags: group.isClean ? "" : try c.optionalText(3) ?? ""))
        }
        var result = FilmRuleSet()
        for group in FilmRuleGroup.allCases { result.replace(group, with: groups[group] ?? []) }
        return (result, rev)
    }

    private static func ruleGroup(storageKey: String) -> FilmRuleGroup? {
        FilmRuleGroup.allCases.first { ruleStorageKey($0) == storageKey }
    }
    private static func ruleStorageKey(_ group: FilmRuleGroup) -> String {
        switch group {
        case .episodeClean: "episodeCleanRegexRules"
        case .episode: "episodeRules"
        case .movie: "movieRules"
        case .search: "aggregateRegexRules"
        case .season: "seasonRules"
        }
    }

    private static func saveRules(_ db: SQLiteConnection, value: FilmRuleSet, previous: FilmRuleSet?) throws {
        for group in FilmRuleGroup.allCases {
            let next = value.rules(in: group), previous = previous?.rules(in: group)
            if previous == next { continue }
            let key = ruleStorageKey(group)
            try db.execute(
                "INSERT INTO film_rule_groups(group_name, row_revision, overridden) VALUES(?, 1, 1) " +
                "ON CONFLICT(group_name) DO UPDATE SET overridden=1, row_revision=film_rule_groups.row_revision+1", [.text(key)])
            for (index, rule) in next.enumerated() {
                if let previous, previous.indices.contains(index), previous[index] == rule { continue }
                try db.upsert("film_rules", columns: ["group_name", "position", "pattern", "replacement", "flags"],
                    values: [.text(key), .integer(index), .text(rule.pattern),
                             group.isClean ? .null : .text(rule.replace), group.isClean ? .null : .text(rule.flags)],
                    key: ["group_name", "position"])
            }
            if previous == nil || previous!.count > next.count {
                try db.execute("DELETE FROM film_rules WHERE group_name=? AND position>=?", [.text(key), .integer(next.count)])
            }
        }
    }

    private static func loadPreferences(_ db: SQLiteConnection) throws -> (value: FilmPlaybackPreferences?, revision: Int64) {
        let rev = try revision(db, block: .preferences)
        guard rev > 0 else { return (nil, 0) }
        guard let row = try db.queryOne(
            "SELECT ios_auto_prepare,metadata_view_provider,history_fast_start FROM film_preferences WHERE singleton=1",
            map: { (iosAutoPrepare: try $0.bool(0), provider: try $0.text(1), historyFastStart: try $0.bool(2)) }
        ) else { throw FilmSettingsStorageError.invalidData }

        var lists: [String: [String]] = [:]
        try db.scan("SELECT list_kind,item_value FROM film_preference_items ORDER BY list_kind,position") { c in
            lists[try c.text(0), default: []].append(try c.text(1))
        }
        guard let provider = FilmMetadataProvider(rawValue: row.provider) else { throw FilmSettingsStorageError.invalidData }
        return (FilmPlaybackPreferences(
            ruleOrder: try (lists["ruleOrder"] ?? []).map { guard let value = FilmPreferenceDimension(rawValue: $0) else { throw FilmSettingsStorageError.invalidData }; return value },
            panOrder: try (lists["panOrder"] ?? []).map { guard let value = FilmPanProvider(rawValue: $0) else { throw FilmSettingsStorageError.invalidData }; return value },
            keywords: lists["keywords"] ?? [],
            siteCleanKeywords: lists["siteCleanKeywords"] ?? [], iosAutoPrepare: row.iosAutoPrepare,
            historyFastStart: row.historyFastStart, metadataViewProvider: provider
        ), rev)
    }

    private static func savePreferences(_ db: SQLiteConnection, value: FilmPlaybackPreferences, previous: FilmPlaybackPreferences?) throws {
        if previous == nil ||
            previous?.iosAutoPrepare != value.iosAutoPrepare ||
            previous?.metadataViewProvider != value.metadataViewProvider ||
            previous?.historyFastStart != value.historyFastStart {
            try db.upsert(
                "film_preferences",
                columns: ["singleton", "ios_auto_prepare", "metadata_view_provider", "history_fast_start"],
                values: [.integer(1), .bool(value.iosAutoPrepare), .text(value.metadataViewProvider.rawValue), .bool(value.historyFastStart)],
                key: ["singleton"]
            )
        }
        let groups: [(String, [String]?, [String])] = [
            ("ruleOrder", previous?.ruleOrder.map(\.rawValue), value.ruleOrder.map(\.rawValue)),
            ("panOrder", previous?.panOrder.map(\.rawValue), value.panOrder.map(\.rawValue)),
            ("keywords", previous?.keywords, value.keywords),
            ("siteCleanKeywords", previous?.siteCleanKeywords, value.siteCleanKeywords)
        ]
        for (kind, prevItems, items) in groups {
            if let prevItems, prevItems == items { continue }
            if prevItems == nil || prevItems!.count > items.count {
                try db.execute("DELETE FROM film_preference_items WHERE list_kind=? AND position>=?", [.text(kind), .integer(items.count)])
            }
            for (index, item) in items.enumerated() {
                if let prevItems, index < prevItems.count, prevItems[index] == item { continue }
                try db.upsert(
                    "film_preference_items",
                    columns: ["list_kind", "position", "item_value"],
                    values: [.text(kind), .integer(index), .text(item)],
                    key: ["list_kind", "position"]
                )
            }
        }
    }

    private static func translateSQLiteError(_ error: SQLiteStorageError) -> FilmSettingsStorageError {
        switch error {
        case .constraint, .invalidValue: return .invalidData
        case .conflict: return .conflict
        case .corrupt, .invalidSchema: return .corruptStorage
        case .closed: return .closed
        default: return .storageFailure
        }
    }

    private func mapErrors<T>(_ action: () async throws -> T) async throws -> T {
        do {
            return try await action()
        } catch let error as SQLiteStorageError {
            throw Self.translateSQLiteError(error)
        }
    }

    public func exportPreferencesRecord() async throws -> FilmPlaybackPreferences {
        try await readPreferences().value ?? .defaults
    }

    public func saveImportedPreferences(
        ruleOrder: [String]?,
        panOrder: [String]?,
        keywords: [String]?,
        siteCleanKeywords: [String]?,
        iosAutoPrepare: Bool?,
        metadataViewProvider: String?,
        historyFastStart: Bool? = nil
    ) async throws {
        let allowedRules = ["quality", "pan", "keyword"]
        let allowedPans = ["yidong", "tianyi", "quark", "uc", "baidu"]
        _ = try await updatePreferences { current in
            var next = current ?? .defaults
            if let ruleOrder {
                var seen = Set<String>()
                var ordered = ruleOrder.filter { allowedRules.contains($0) && seen.insert($0).inserted }
                ordered += allowedRules.filter { !ordered.contains($0) }
                next.ruleOrder = ordered.compactMap(FilmPreferenceDimension.init(rawValue:))
            }
            if let panOrder {
                var seen = Set<String>()
                var ordered = panOrder.filter { allowedPans.contains($0) && seen.insert($0).inserted }
                ordered += allowedPans.filter { !ordered.contains($0) }
                next.panOrder = ordered.compactMap(FilmPanProvider.init(rawValue:))
            }
            if let keywords {
                var seen = Set<Data>()
                next.keywords = keywords
                    .map(FilmInputWhitespace.trim)
                    .filter { !$0.isEmpty && seen.insert(Data($0.lowercased().utf8)).inserted }
            }
            if let siteCleanKeywords {
                var seen = Set<Data>()
                next.siteCleanKeywords = siteCleanKeywords
                    .map(FilmInputWhitespace.trim)
                    .filter { !$0.isEmpty && seen.insert(Data($0.lowercased().utf8)).inserted }
            }
            if let iosAutoPrepare {
                next.iosAutoPrepare = iosAutoPrepare
            }
            if let metadataViewProvider, let provider = FilmMetadataProvider(rawValue: metadataViewProvider) {
                next.metadataViewProvider = provider
            }
            if let historyFastStart { next.historyFastStart = historyFastStart }
            return next
        }
    }

    public func exportPanAccountRecords() async throws -> [ExportedPanAccountRecord] {
        let snap = try await readPanAccounts()
        guard snap.revision > 0 else { return [] }
        return snap.accounts.map { r in
            ExportedPanAccountRecord(
                provider: r.provider,
                cookie: r.cookie,
                username: r.username,
                password: r.password,
                authorization: r.authorization,
                refreshedAtMs: r.refreshedAtMs
            )
        }
    }

    @discardableResult public func replaceImportedPanAccounts(_ accounts: [String: ExportedPanAccountRecord?]) async throws -> (providers: [String], delivery: RuntimeSettingsDelivery) {
        let providers = PanProviderID.allCases.map(\.rawValue)
        guard Set(accounts.keys).isSubset(of: Set(providers)) else { throw FilmSettingsStorageError.invalidData }
        let changedProviders = try await mapErrors {
            try await database.transaction { db -> [String] in
                let existing = Dictionary(uniqueKeysWithValues: try Self.loadPanAccounts(db).accounts.map { ($0.provider, $0) })
                var changed: [String] = []
                for provider in providers where accounts.keys.contains(provider) {
                    let entry = accounts[provider] ?? nil
                    let current = existing[provider]
                    let allowed = Set(PanProvider.all.first { $0.id.rawValue == provider }!.credentialFields)
                    for (field, value) in [(PanCredentialField.cookie, entry?.cookie), (.username, entry?.username), (.password, entry?.password), (.authorization, entry?.authorization)] {
                        guard allowed.contains(field), let value else { continue }
                        if value.utf8.contains(0) || field != .password && (value.utf8.contains(10) || value.utf8.contains(13)) {
                            throw FilmSettingsStorageError.invalidPanCredentials
                        }
                    }
                    func clean(_ field: PanCredentialField, _ value: String?) -> String? {
                        guard allowed.contains(field), let value, !value.utf8.contains(0) else { return nil }
                        let cleaned = field == .password ? value : FilmInputWhitespace.trim(value)
                        return cleaned.isEmpty ? nil : cleaned
                    }
                    let cookie = clean(.cookie, entry?.cookie), username = clean(.username, entry?.username)
                    let password = clean(.password, entry?.password), authorization = clean(.authorization, entry?.authorization)
                    let refreshed = allowed.contains(.refreshedAt) ? entry?.refreshedAtMs : nil
                    guard current?.cookie != cookie || current?.username != username || current?.password != password || current?.authorization != authorization || current?.refreshedAtMs != refreshed else { continue }
                    let oldIdentity: String?
                    let newIdentity: String?
                    switch provider {
                    case "tianyi":
                        oldIdentity = (current?.username?.isEmpty == false || current?.password?.isEmpty == false)
                            ? "account:\(current?.username ?? "")" : current?.cookie.map { "cookie:\($0)" }
                        newIdentity = (username?.isEmpty == false || password?.isEmpty == false)
                            ? "account:\(username ?? "")" : cookie.map { "cookie:\($0)" }
                    case "yidong": oldIdentity = Self.mobileAccount(current?.authorization); newIdentity = Self.mobileAccount(authorization)
                    default: oldIdentity = current?.cookie; newIdentity = cookie
                    }
                    let identityChanged = oldIdentity != newIdentity
                    let accountRevision = (current?.accountRevision ?? 0) + (identityChanged ? 1 : 0)
                    let rowRevision = (current?.rowRevision ?? 0) + 1
                    try db.execute("INSERT INTO pan_accounts(provider,account_revision,row_revision,cookie,username,password,authorization,refreshed_at_ms) VALUES(?,?,?,?,?,?,?,?) ON CONFLICT(provider) DO UPDATE SET account_revision=excluded.account_revision,row_revision=excluded.row_revision,cookie=excluded.cookie,username=excluded.username,password=excluded.password,authorization=excluded.authorization,refreshed_at_ms=excluded.refreshed_at_ms", [.text(provider), .integer(accountRevision), .integer(rowRevision), .optional(cookie), .optional(username), .optional(password), .optional(authorization), refreshed.map(SQLiteValue.integer) ?? .null])
                    changed.append(provider)
                }
                if !changed.isEmpty { _ = try Self.advance(db, block: .panAccounts) }
                return changed
            }
        }
        let delivery = changedProviders.isEmpty ? RuntimeSettingsDelivery.runtimeNotStarted : await changed(.panAccounts(providers: changedProviders))
        return (changedProviders, delivery)
    }

    private static func mobileAccount(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let value = Data(base64Encoded: raw).flatMap { String(data: $0, encoding: .utf8) } ?? raw
        let parts = value.split(separator: ":", omittingEmptySubsequences: false)
        return parts.count == 3 ? String(parts[1]) : nil
    }

}

public struct ExportedPanAccountRecord: Equatable, Sendable {
    public let provider: String
    public let cookie: String?
    public let username: String?
    public let password: String?
    public let authorization: String?
    public let refreshedAtMs: Int64?

    public init(provider: String, cookie: String? = nil, username: String? = nil,
                password: String? = nil, authorization: String? = nil, refreshedAtMs: Int64? = nil) {
        self.provider = provider
        self.cookie = cookie
        self.username = username
        self.password = password
        self.authorization = authorization
        self.refreshedAtMs = refreshedAtMs
    }
}

extension FilmSettingsRepository {
    public func exportPreferencesTransferFields() async throws -> [String: Any] {
        let value = try await exportPreferencesRecord()
        return ["ruleOrder": value.ruleOrder.map(\.rawValue), "panOrder": value.panOrder.map(\.rawValue), "keywords": value.keywords,
            "siteCleanKeywords": value.siteCleanKeywords, "iosAutoPrepare": value.iosAutoPrepare,
            "metadataViewProvider": value.metadataViewProvider.rawValue, "historyFastStart": value.historyFastStart]
    }
    public func importPreferencesTransferFields(_ fields: JSONObject.Fields) async throws -> SettingsTransferGroupResult {
        let current = try await exportPreferencesRecord()
        var unadopted = 0
        func array(_ key: String) -> [String]? {
            guard let raw = fields[key] else { return nil }
            guard let values = JSONObject.strArray(raw) else { unadopted += 1; return nil }
            return values
        }
        let ruleOrder = array("ruleOrder"), panOrder = array("panOrder"), keywords = array("keywords"), clean = array("siteCleanKeywords")
        let autoPrepare: Bool?
        if let raw = fields["iosAutoPrepare"] { autoPrepare = JSONObject.bool(raw); if autoPrepare == nil { unadopted += 1 } }
        else { autoPrepare = nil }
        let metadata: String?
        if let raw = fields["metadataViewProvider"] { metadata = JSONObject.str(raw); if metadata == nil { unadopted += 1 } }
        else { metadata = nil }
        let fastStart: Bool?
        if let raw = fields["historyFastStart"] { fastStart = JSONObject.bool(raw); if fastStart == nil { unadopted += 1 } }
        else { fastStart = nil }
        if ruleOrder != nil || panOrder != nil || keywords != nil || clean != nil || autoPrepare != nil || metadata != nil || fastStart != nil {
            try await saveImportedPreferences(ruleOrder: ruleOrder, panOrder: panOrder, keywords: keywords,
                siteCleanKeywords: clean, iosAutoPrepare: autoPrepare, metadataViewProvider: metadata, historyFastStart: fastStart)
        }
        let after = try await exportPreferencesRecord()
        let changed = current != after
        return SettingsTransferGroupResult(domain: "film", group: "preferences", applied: changed ? 1 : 0,
            unchanged: changed ? 0 : (unadopted == 0 ? 1 : 0), unadopted: unadopted, touched: changed)
    }
    public func exportPanTransferFields() async throws -> [String: Any] {
        let accounts = try await exportPanAccountRecords()
        var accountsObj: [String: Any] = [:]
        for provider in PanProviderID.allCases.map(\.rawValue) {
            guard let acc = accounts.first(where: { $0.provider == provider }) else {
                accountsObj[provider] = NSNull()
                continue
            }
            var creds: [String: Any] = [:]
            if let v = acc.cookie, !v.isEmpty { creds["cookie"] = v }
            if let v = acc.username, !v.isEmpty { creds["username"] = v }
            if let v = acc.password, !v.isEmpty { creds["password"] = v }
            if let v = acc.authorization, !v.isEmpty { creds["authorization"] = v }
            if let v = acc.refreshedAtMs { creds["refreshedAt"] = v }
            accountsObj[provider] = creds.isEmpty ? NSNull() : creds
        }

        return accountsObj
    }
    public func importPanTransferFields(_ accountsObj: JSONObject.Fields) async throws -> SettingsTransferGroupResult {
        let providers = Set(PanProviderID.allCases.map(\.rawValue))
        var unadopted = 0
        var unchanged = 0
        var map: [String: ExportedPanAccountRecord?] = [:]
        let current = Dictionary(uniqueKeysWithValues: try await readPanAccounts().accounts.map { ($0.provider, $0) })
        func text(_ fields: JSONObject.Fields, _ key: String, trim: Bool = true) -> (Bool, String?, Bool) {
            guard let raw = fields[key] else { return (false, nil, true) }
            if raw is NSNull { return (true, nil, true) }
            guard let value = JSONObject.str(raw) else { return (true, nil, false) }
            guard !value.utf8.contains(0), key == "password" || (!value.utf8.contains(10) && !value.utf8.contains(13)) else {
                return (true, nil, false)
            }
            let cleaned = trim ? FilmInputWhitespace.trim(value) : value
            return (true, cleaned.isEmpty ? nil : cleaned, true)
        }
        for (provider, raw) in accountsObj {
            let rowUnadoptedBefore = unadopted
            guard providers.contains(provider) else { unadopted += 1; continue }
            if raw is NSNull {
                let old = current[provider]
                if old?.cookie == nil && old?.username == nil && old?.password == nil && old?.authorization == nil && old?.refreshedAtMs == nil { unchanged += 1 }
                else { map.updateValue(nil, forKey: provider) }
                continue
            }
            guard let fields = JSONObject.dict(raw) else { unadopted += 1; continue }
            let acceptedFields: Set<String>
            switch provider {
            case "baidu", "quark", "uc": acceptedFields = ["cookie"]
            case "yidong": acceptedFields = ["authorization", "refreshedAt"]
            case "tianyi": acceptedFields = ["cookie", "username", "password"]
            default: unadopted += 1; continue
            }
            var hasFields = false
            var hasUnknownField = false
            for (key, _) in fields {
                hasFields = true
                if !acceptedFields.contains(key) { hasUnknownField = true }
            }
            guard !hasUnknownField else { unadopted += 1; continue }
            if (provider == "tianyi" || provider == "yidong") && !hasFields {
                unadopted += 1
                continue
            }
            let old = current[provider]
            var cookie = old?.cookie, username = old?.username, password = old?.password
            var authorization = old?.authorization, refreshed = old?.refreshedAtMs
            switch provider {
            case "baidu", "quark", "uc":
                let (has, value, valid) = text(fields, "cookie")
                if !valid { unadopted += 1 }
                else if has, let value { cookie = value }
                else if !has || fields["cookie"] is NSNull || value == nil { unadopted += 1 }
            case "yidong":
                let (hasAuth, newAuth, authValid) = text(fields, "authorization")
                let hasDate = fields["refreshedAt"] != nil
                var newDate: Int64?
                if let rawDate = fields["refreshedAt"], !(rawDate is NSNull) {
                    guard let value = JSONObject.int64(rawDate), (0...9_007_199_254_740_991).contains(value) else {
                        unadopted += 1
                        continue
                    }
                    newDate = value
                }
                if hasAuth {
                    guard authValid, let newAuth, let nextAccount = Self.mobileAccount(newAuth) else {
                        unadopted += 1
                        continue
                    }
                    if hasDate || Self.mobileAccount(authorization) != nextAccount { refreshed = newDate }
                    authorization = newAuth
                } else if hasDate {
                    guard authorization != nil else { unadopted += 1; continue }
                    refreshed = newDate
                }
            case "tianyi":
                let (hasCookie, newCookie, cookieValid) = text(fields, "cookie")
                let (hasUser, newUser, userValid) = text(fields, "username")
                let (hasPass, newPass, passValid) = text(fields, "password", trim: false)
                guard cookieValid, userValid, passValid,
                    !hasCookie || newCookie != nil, !hasUser || newUser != nil, !hasPass || newPass != nil else {
                    unadopted += 1
                    continue
                }
                let hasCurPair = !(old?.username ?? "").isEmpty && !(old?.password ?? "").isEmpty
                let sameUser = hasCurPair && newUser == old?.username
                if let newUser, let newPass {
                    username = newUser; password = newPass
                    if hasCookie || !sameUser || newPass != old?.password { cookie = newCookie }
                } else if hasPass || (hasUser && (!sameUser || !hasCookie)) ||
                    (!hasUser && hasCurPair && hasCookie && newCookie != old?.cookie) {
                    unadopted += 1
                    continue
                } else if let newCookie {
                    cookie = newCookie
                }
            default: unadopted += 1
            }
            let desired = ExportedPanAccountRecord(provider: provider, cookie: cookie, username: username,
                password: password, authorization: authorization, refreshedAtMs: refreshed)
            if old?.cookie == desired.cookie && old?.username == desired.username && old?.password == desired.password &&
                old?.authorization == desired.authorization && old?.refreshedAtMs == desired.refreshedAtMs {
                if unadopted == rowUnadoptedBefore { unchanged += 1 }
            }
            else { map[provider] = desired }
        }
        let result = try await replaceImportedPanAccounts(map)
        let warnings: [String]
        if case .failed(let reason) = result.delivery { warnings = ["RUNTIME_SETTINGS_NOT_APPLIED_\(reason)"] }
        else { warnings = [] }
        return SettingsTransferGroupResult(domain: "pan", group: "accounts", applied: result.providers.count,
            unchanged: unchanged, unadopted: unadopted, warnings: warnings, touched: !result.providers.isEmpty)
    }
}
