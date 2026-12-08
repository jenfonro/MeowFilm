import Foundation
import MeowJSON
import MeowStorage
import MeowRuntime

public enum FilmSettingsBlock: String, CaseIterable, Sendable {
    case catSources = "cat.sources", panAccounts = "pan.accounts", tmdb, douban
    case rules = "film.rules", preferences = "film.preferences", videoSources = "film.video-sources"
}

public enum FilmSettingsStorageError: Error, Equatable, Sendable {
    case invalidData, conflict, corruptStorage, closed, storageFailure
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

public struct FilmTMDBSettingsRecord: Equatable, Sendable {
    public var apiBase: String, imageBase: String, apiKey: String, accessToken: String
    public var language: String, region: String, includeAdult: Bool
    public init(apiBase: String, imageBase: String, apiKey: String, accessToken: String,
                language: String, region: String, includeAdult: Bool) {
        self.apiBase = apiBase; self.imageBase = imageBase; self.apiKey = apiKey
        self.accessToken = accessToken; self.language = language; self.region = region; self.includeAdult = includeAdult
    }
    public static let defaults = FilmTMDBSettingsRecord(
        apiBase: "https://api.themoviedb.org/3", imageBase: "https://image.tmdb.org",
        apiKey: "", accessToken: "", language: "zh-CN", region: "CN", includeAdult: false
    )
}

public struct FilmDoubanSettingsRecord: Equatable, Sendable {
    public var apiBase: String, searchBase: String, imageBase: String
    public var apiProxy: String, imageProxy: String, cookie: String
    public init(apiBase: String, searchBase: String, imageBase: String,
                apiProxy: String, imageProxy: String, cookie: String) {
        self.apiBase = apiBase; self.searchBase = searchBase; self.imageBase = imageBase
        self.apiProxy = apiProxy; self.imageProxy = imageProxy; self.cookie = cookie
    }
    public static let defaults = FilmDoubanSettingsRecord(
        apiBase: "https://m.douban.com", searchBase: "https://search.douban.com",
        imageBase: "https://img3.doubanio.com", apiProxy: "", imageProxy: "", cookie: ""
    )
}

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

public struct FilmCatScriptRecord: Equatable, Sendable {
    public var installationId: String, name: String, sourceType: String
    public var sourceUrl: String?, localPath: String?, localHash: String?
    public var enabled: Bool, inputRevision: Int64
    public init(installationId: String, name: String, sourceType: String,
                sourceUrl: String?, localPath: String?, localHash: String?,
                enabled: Bool, inputRevision: Int64) {
        self.installationId = installationId; self.name = name; self.sourceType = sourceType
        self.sourceUrl = sourceUrl; self.localPath = localPath; self.localHash = localHash
        self.enabled = enabled; self.inputRevision = inputRevision
    }
}

public struct FilmCatSourcesRecord: Equatable, Sendable {
    public var port: Int
    public var providers: [FilmCatProviderRecord]
    public var mappings: [FilmCatMappingRecord]
    public var scripts: [FilmCatScriptRecord]
    public init(port: Int = 0, providers: [FilmCatProviderRecord] = [],
                mappings: [FilmCatMappingRecord] = [], scripts: [FilmCatScriptRecord] = []) {
        self.port = port; self.providers = providers; self.mappings = mappings; self.scripts = scripts
    }
    public static let empty = FilmCatSourcesRecord()
}

public struct FilmRuleEntryRecord: Equatable, Sendable {
    public var pattern: String, replace: String, flags: String
    public init(pattern: String, replace: String = "", flags: String = "") {
        self.pattern = pattern; self.replace = replace; self.flags = flags
    }
}

public struct FilmRulesRecord: Equatable, Sendable {
    public var episodeCleanRegexRules: [String]
    public var episodeRules: [FilmRuleEntryRecord]
    public var movieRules: [FilmRuleEntryRecord]
    public var aggregateRegexRules: [String]
    public var seasonRules: [FilmRuleEntryRecord]

    public init(episodeCleanRegexRules: [String] = [],
                episodeRules: [FilmRuleEntryRecord] = [],
                movieRules: [FilmRuleEntryRecord] = [],
                aggregateRegexRules: [String] = [],
                seasonRules: [FilmRuleEntryRecord] = []) {
        self.episodeCleanRegexRules = episodeCleanRegexRules
        self.episodeRules = episodeRules
        self.movieRules = movieRules
        self.aggregateRegexRules = aggregateRegexRules
        self.seasonRules = seasonRules
    }
}

public struct FilmPreferencesRecord: Equatable, Sendable {
    public var iosAutoPrepare: Bool, metadataViewProvider: String
    public var ruleOrder: [String], panOrder: [String], keywords: [String], siteCleanKeywords: [String]
    public init(iosAutoPrepare: Bool, metadataViewProvider: String,
                ruleOrder: [String], panOrder: [String], keywords: [String], siteCleanKeywords: [String]) {
        self.iosAutoPrepare = iosAutoPrepare; self.metadataViewProvider = metadataViewProvider
        self.ruleOrder = ruleOrder; self.panOrder = panOrder
        self.keywords = keywords; self.siteCleanKeywords = siteCleanKeywords
    }
    public static let defaults = FilmPreferencesRecord(
        iosAutoPrepare: true, metadataViewProvider: "tmdb",
        ruleOrder: ["quality", "pan", "keyword"], panOrder: ["yidong", "tianyi", "quark", "uc", "baidu"],
        keywords: [], siteCleanKeywords: ["直播", "体育", "短剧", "听书", "舞曲", "哔哩"]
    )
}

// MARK: - Strongly-Typed Repository

/// Single strongly-typed SQLite owner for all native film settings blocks.
/// No `RuntimeValue` or JSON serialization exists in this persistence layer.
public final class FilmSettingsRepository: @unchecked Sendable {
    private static let panProviders: Set<String> = ["baidu", "quark", "uc", "tianyi", "yidong"]

    let database: SQLiteDatabase
    private let changed: @Sendable (RuntimeSettingsChange) -> Void

    public init(database: SQLiteDatabase, changed: @escaping @Sendable (RuntimeSettingsChange) -> Void = { _ in }) {
        self.database = database
        self.changed = changed
    }

    // MARK: - TMDB

    public func readTMDB() async throws -> (value: FilmTMDBSettingsRecord?, revision: Int64) {
        try await mapErrors {
            try await database.snapshot { try Self.loadTMDB($0) }
        }
    }

    public func updateTMDB(
        _ edit: @escaping @Sendable (FilmTMDBSettingsRecord?) throws -> FilmTMDBSettingsRecord
    ) async throws -> (value: FilmTMDBSettingsRecord, revision: Int64) {
        let (result, fields) = try await mapErrors {
            try await database.transaction { db -> ((FilmTMDBSettingsRecord, Int64), [String]) in
                let before = try Self.loadTMDB(db)
                let next = try edit(before.value)
                let effectiveBefore = before.value ?? .defaults
                if effectiveBefore == next {
                    return ((effectiveBefore, before.revision), [])
                }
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
                let nextRevision = try Self.advance(db, block: .tmdb)
                return ((next, nextRevision), Self.tmdbChangedFields(effectiveBefore, next))
            }
        }
        if !fields.isEmpty { changed(.tmdb(fields: fields)) }
        return result
    }

    // MARK: - Douban

    public func readDouban() async throws -> (value: FilmDoubanSettingsRecord?, revision: Int64) {
        try await mapErrors {
            try await database.snapshot { try Self.loadDouban($0) }
        }
    }

    public func updateDouban(
        _ edit: @escaping @Sendable (FilmDoubanSettingsRecord?) throws -> FilmDoubanSettingsRecord
    ) async throws -> (value: FilmDoubanSettingsRecord, revision: Int64) {
        let (result, fields) = try await mapErrors {
            try await database.transaction { db -> ((FilmDoubanSettingsRecord, Int64), [String]) in
                let before = try Self.loadDouban(db)
                let next = try edit(before.value)
                let effectiveBefore = before.value ?? .defaults
                if effectiveBefore == next {
                    return ((effectiveBefore, before.revision), [])
                }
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
                let nextRevision = try Self.advance(db, block: .douban)
                return ((next, nextRevision), Self.doubanChangedFields(effectiveBefore, next))
            }
        }
        if !fields.isEmpty { changed(.douban(fields: fields)) }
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
        refreshedAtMs: Int64?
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
                return try Self.loadPanAccounts(db)
            }
        }
        let action = cookie == nil && username == nil && password == nil && authorization == nil && refreshedAtMs == nil
            ? "clear" : "replace"
        changed(.panAccounts(providers: [provider], action: action))
        return result
    }

    // MARK: - Cat Sources

    public func readCatSources() async throws -> (value: FilmCatSourcesRecord?, revision: Int64) {
        try await mapErrors {
            try await database.snapshot { try Self.loadCatSources($0) }
        }
    }

    public func updateCatSources(
        _ edit: @escaping @Sendable (FilmCatSourcesRecord?) throws -> FilmCatSourcesRecord,
        notify: Bool = true
    ) async throws -> (value: FilmCatSourcesRecord, revision: Int64, change: RuntimeSettingsChange?) {
        let result = try await mapErrors {
            try await database.transaction { db -> (value: FilmCatSourcesRecord, revision: Int64, change: RuntimeSettingsChange?) in
                let before = try Self.loadCatSources(db)
                let next = try edit(before.value)
                if let existing = before.value, existing == next {
                    return (existing, before.revision, nil)
                }
                try Self.saveCatSources(db, value: next, previous: before.value)
                let nextRevision = try Self.advance(db, block: .catSources)
                return (next, nextRevision, Self.catSourcesChange(before.value ?? .empty, next))
            }
        }
        if notify, let change = result.change { changed(change) }
        return result
    }

    // MARK: - Rules

    public func readRules() async throws -> (value: FilmRulesRecord?, revision: Int64) {
        try await mapErrors {
            try await database.snapshot { try Self.loadRules($0) }
        }
    }

    public func updateRules(
        expectedRevision: Int64? = nil,
        _ edit: @escaping @Sendable (FilmRulesRecord?) throws -> FilmRulesRecord
    ) async throws -> (value: FilmRulesRecord, revision: Int64) {
        let (result, groups) = try await mapErrors {
            try await database.transaction { db -> ((FilmRulesRecord, Int64), [String]) in
                let before = try Self.loadRules(db)
                guard expectedRevision == nil || expectedRevision == before.revision else {
                    throw FilmSettingsStorageError.conflict
                }
                let next = try edit(before.value)
                let effectiveBefore = try before.value ?? FilmRuleSettings.record(from: FilmRuleSettings.defaults())
                if effectiveBefore == next {
                    return ((effectiveBefore, before.revision), [])
                }
                try Self.saveRules(db, value: next, previous: before.value)
                let nextRevision = try Self.advance(db, block: .rules)
                return ((next, nextRevision), Self.ruleChangedGroups(effectiveBefore, next))
            }
        }
        if !groups.isEmpty { changed(.filmRules(groups: groups)) }
        return result
    }

    // MARK: - Playback Preferences

    public func readPreferences() async throws -> (value: FilmPreferencesRecord?, revision: Int64) {
        try await mapErrors {
            try await database.snapshot { try Self.loadPreferences($0) }
        }
    }

    public func updatePreferences(
        _ edit: @escaping @Sendable (FilmPreferencesRecord?) throws -> FilmPreferencesRecord
    ) async throws -> (value: FilmPreferencesRecord, revision: Int64) {
        let (result, fields) = try await mapErrors {
            try await database.transaction { db -> ((FilmPreferencesRecord, Int64), [String]) in
                let before = try Self.loadPreferences(db)
                let next = try edit(before.value)
                let effectiveBefore = before.value ?? .defaults
                if effectiveBefore == next {
                    return ((effectiveBefore, before.revision), [])
                }
                try Self.savePreferences(db, value: next, previous: before.value)
                let nextRevision = try Self.advance(db, block: .preferences)
                return ((next, nextRevision), Self.preferenceChangedFields(effectiveBefore, next))
            }
        }
        if !fields.isEmpty { changed(.filmPreferences(fields: fields)) }
        return result
    }

    // MARK: - Video Sources

    public func notifyVideoSourcesChanged(action: String? = nil, keys: [RuntimeVideoSourceKey]? = nil) {
        changed(.filmVideoSources(action: action, keys: keys))
    }

    // MARK: - Private SQL Helpers

    private static func tmdbChangedFields(_ a: FilmTMDBSettingsRecord, _ b: FilmTMDBSettingsRecord) -> [String] {
        [
            ("apiBase", a.apiBase != b.apiBase), ("imageBase", a.imageBase != b.imageBase),
            ("apiKey", a.apiKey != b.apiKey), ("accessToken", a.accessToken != b.accessToken),
            ("language", a.language != b.language), ("region", a.region != b.region),
            ("includeAdult", a.includeAdult != b.includeAdult)
        ].compactMap { $0.1 ? $0.0 : nil }
    }

    private static func doubanChangedFields(_ a: FilmDoubanSettingsRecord, _ b: FilmDoubanSettingsRecord) -> [String] {
        [
            ("apiBase", a.apiBase != b.apiBase), ("searchBase", a.searchBase != b.searchBase),
            ("imageBase", a.imageBase != b.imageBase), ("apiProxy", a.apiProxy != b.apiProxy),
            ("imageProxy", a.imageProxy != b.imageProxy), ("cookie", a.cookie != b.cookie)
        ].compactMap { $0.1 ? $0.0 : nil }
    }

    private static func catSourcesChange(_ a: FilmCatSourcesRecord, _ b: FilmCatSourcesRecord) -> RuntimeSettingsChange? {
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

    private static func ruleChangedGroups(_ a: FilmRulesRecord, _ b: FilmRulesRecord) -> [String] {
        [
            ("episodeCleanRegexRules", a.episodeCleanRegexRules != b.episodeCleanRegexRules),
            ("episodeRules", a.episodeRules != b.episodeRules), ("movieRules", a.movieRules != b.movieRules),
            ("aggregateRegexRules", a.aggregateRegexRules != b.aggregateRegexRules),
            ("seasonRules", a.seasonRules != b.seasonRules)
        ].compactMap { $0.1 ? $0.0 : nil }
    }

    private static func preferenceChangedFields(_ a: FilmPreferencesRecord, _ b: FilmPreferencesRecord) -> [String] {
        [
            ("ruleOrder", a.ruleOrder != b.ruleOrder), ("panOrder", a.panOrder != b.panOrder),
            ("keywords", a.keywords != b.keywords), ("siteCleanKeywords", a.siteCleanKeywords != b.siteCleanKeywords),
            ("metadataViewProvider", a.metadataViewProvider != b.metadataViewProvider)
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

    private static func loadTMDB(_ db: SQLiteConnection) throws -> (value: FilmTMDBSettingsRecord?, revision: Int64) {
        let rev = try revision(db, block: .tmdb)
        guard rev > 0 else { return (nil, 0) }
        guard let row = try db.queryOne(
            "SELECT api_base,image_base,api_key,access_token,language,region,include_adult FROM tmdb_settings WHERE singleton=1",
            map: { c in
                FilmTMDBSettingsRecord(apiBase: try c.text(0), imageBase: try c.text(1), apiKey: try c.text(2),
                    accessToken: try c.text(3), language: try c.text(4), region: try c.text(5), includeAdult: try c.bool(6))
            }
        ) else { throw FilmSettingsStorageError.invalidData }
        return (row, rev)
    }

    private static func loadDouban(_ db: SQLiteConnection) throws -> (value: FilmDoubanSettingsRecord?, revision: Int64) {
        let rev = try revision(db, block: .douban)
        guard rev > 0 else { return (nil, 0) }
        guard let row = try db.queryOne(
            "SELECT api_base,search_base,image_base,api_proxy,image_proxy,cookie FROM douban_settings WHERE singleton=1",
            map: { c in
                FilmDoubanSettingsRecord(apiBase: try c.text(0), searchBase: try c.text(1), imageBase: try c.text(2),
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

    private static func loadCatSources(_ db: SQLiteConnection) throws -> (value: FilmCatSourcesRecord?, revision: Int64) {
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
        let scripts: [FilmCatScriptRecord] = try db.query(
            "SELECT installation_id,name,source_type,source_url,local_path,local_hash,enabled,input_revision FROM cat_scripts ORDER BY position,installation_id"
        ) { c in
            FilmCatScriptRecord(installationId: try c.text(0), name: try c.text(1), sourceType: try c.text(2),
                sourceUrl: try c.optionalText(3), localPath: try c.optionalText(4), localHash: try c.optionalText(5),
                enabled: try c.bool(6), inputRevision: try c.int64(7))
        }
        return (FilmCatSourcesRecord(port: port, providers: providers, mappings: mappings, scripts: scripts), rev)
    }

    private static func saveCatSources(_ db: SQLiteConnection, value: FilmCatSourcesRecord, previous: FilmCatSourcesRecord?) throws {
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
            var prevByID: [String: (pos: Int, script: FilmCatScriptRecord)] = [:]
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

    private static func loadRules(_ db: SQLiteConnection) throws -> (value: FilmRulesRecord?, revision: Int64) {
        let rev = try revision(db, block: .rules)
        guard rev > 0 else { return (nil, 0) }
        var clean: [String] = []
        var episode: [FilmRuleEntryRecord] = []
        var movie: [FilmRuleEntryRecord] = []
        var aggregate: [String] = []
        var season: [FilmRuleEntryRecord] = []
        try db.scan("SELECT group_name,pattern,replacement,flags FROM film_rules ORDER BY group_name,position") { c in
            let group = try c.text(0)
            let pattern = try c.text(1)
            switch group {
            case "episodeCleanRegexRules":
                clean.append(pattern)
            case "aggregateRegexRules":
                aggregate.append(pattern)
            case "episodeRules":
                episode.append(FilmRuleEntryRecord(
                    pattern: pattern,
                    replace: try c.optionalText(2) ?? "",
                    flags: try c.optionalText(3) ?? ""
                ))
            case "movieRules":
                movie.append(FilmRuleEntryRecord(
                    pattern: pattern,
                    replace: try c.optionalText(2) ?? "",
                    flags: try c.optionalText(3) ?? ""
                ))
            case "seasonRules":
                season.append(FilmRuleEntryRecord(
                    pattern: pattern,
                    replace: try c.optionalText(2) ?? "",
                    flags: try c.optionalText(3) ?? ""
                ))
            default:
                throw FilmSettingsStorageError.invalidData
            }
        }
        return (FilmRulesRecord(
            episodeCleanRegexRules: clean,
            episodeRules: episode,
            movieRules: movie,
            aggregateRegexRules: aggregate,
            seasonRules: season
        ), rev)
    }

    private static func saveRules(_ db: SQLiteConnection, value: FilmRulesRecord, previous: FilmRulesRecord?) throws {
        func bumpGroup(_ group: String) throws {
            try db.execute(
                "INSERT INTO film_rule_groups(group_name, row_revision, overridden) VALUES(?, 1, 1) " +
                "ON CONFLICT(group_name) DO UPDATE SET overridden=1, row_revision=film_rule_groups.row_revision+1",
                [.text(group)]
            )
        }
        func upsertRule(_ group: String, position: Int, pattern: String, replacement: String?, flags: String?) throws {
            try db.upsert(
                "film_rules",
                columns: ["group_name", "position", "pattern", "replacement", "flags"],
                values: [.text(group), .integer(position), .text(pattern), .optional(replacement), .optional(flags)],
                key: ["group_name", "position"]
            )
        }
        func syncPatternGroup(_ group: String, prev: [String]?, next: [String]) throws {
            if let prev, prev == next { return }
            try bumpGroup(group)
            for (index, pattern) in next.enumerated() {
                if let prev, index < prev.count, prev[index] == pattern { continue }
                try upsertRule(group, position: index, pattern: pattern, replacement: nil, flags: nil)
            }
            if prev == nil || prev!.count > next.count {
                try db.execute("DELETE FROM film_rules WHERE group_name=? AND position>=?", [.text(group), .integer(next.count)])
            }
        }
        func syncEntryGroup(_ group: String, prev: [FilmRuleEntryRecord]?, next: [FilmRuleEntryRecord]) throws {
            if let prev, prev == next { return }
            try bumpGroup(group)
            for (index, rule) in next.enumerated() {
                if let prev, index < prev.count, prev[index] == rule { continue }
                try upsertRule(group, position: index, pattern: rule.pattern, replacement: rule.replace, flags: rule.flags)
            }
            if prev == nil || prev!.count > next.count {
                try db.execute("DELETE FROM film_rules WHERE group_name=? AND position>=?", [.text(group), .integer(next.count)])
            }
        }

        try syncPatternGroup("episodeCleanRegexRules", prev: previous?.episodeCleanRegexRules, next: value.episodeCleanRegexRules)
        try syncEntryGroup("episodeRules", prev: previous?.episodeRules, next: value.episodeRules)
        try syncEntryGroup("movieRules", prev: previous?.movieRules, next: value.movieRules)
        try syncPatternGroup("aggregateRegexRules", prev: previous?.aggregateRegexRules, next: value.aggregateRegexRules)
        try syncEntryGroup("seasonRules", prev: previous?.seasonRules, next: value.seasonRules)
    }

    private static func loadPreferences(_ db: SQLiteConnection) throws -> (value: FilmPreferencesRecord?, revision: Int64) {
        let rev = try revision(db, block: .preferences)
        guard rev > 0 else { return (nil, 0) }
        guard let row = try db.queryOne(
            "SELECT ios_auto_prepare,metadata_view_provider FROM film_preferences WHERE singleton=1",
            map: { (iosAutoPrepare: try $0.bool(0), provider: try $0.text(1)) }
        ) else { throw FilmSettingsStorageError.invalidData }

        var lists: [String: [String]] = [:]
        try db.scan("SELECT list_kind,item_value FROM film_preference_items ORDER BY list_kind,position") { c in
            lists[try c.text(0), default: []].append(try c.text(1))
        }
        return (FilmPreferencesRecord(
            iosAutoPrepare: row.iosAutoPrepare,
            metadataViewProvider: row.provider,
            ruleOrder: lists["ruleOrder"] ?? [],
            panOrder: lists["panOrder"] ?? [],
            keywords: lists["keywords"] ?? [],
            siteCleanKeywords: lists["siteCleanKeywords"] ?? []
        ), rev)
    }

    private static func savePreferences(_ db: SQLiteConnection, value: FilmPreferencesRecord, previous: FilmPreferencesRecord?) throws {
        guard value.metadataViewProvider == "tmdb" || value.metadataViewProvider == "douban" else {
            throw FilmSettingsStorageError.invalidData
        }
        if previous == nil ||
            previous?.iosAutoPrepare != value.iosAutoPrepare ||
            previous?.metadataViewProvider != value.metadataViewProvider {
            try db.upsert(
                "film_preferences",
                columns: ["singleton", "ios_auto_prepare", "metadata_view_provider"],
                values: [.integer(1), .bool(value.iosAutoPrepare), .text(value.metadataViewProvider)],
                key: ["singleton"]
            )
        }
        let groups: [(String, [String]?, [String])] = [
            ("ruleOrder", previous?.ruleOrder, value.ruleOrder),
            ("panOrder", previous?.panOrder, value.panOrder),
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

    public func exportPreferencesRecord() async throws -> FilmPreferencesRecord {
        try await readPreferences().value ?? .defaults
    }

    public func saveImportedPreferences(
        ruleOrder: [String]?,
        panOrder: [String]?,
        keywords: [String]?,
        siteCleanKeywords: [String]?,
        iosAutoPrepare: Bool?,
        metadataViewProvider: String?
    ) async throws {
        let allowedRules = ["quality", "pan", "keyword"]
        let allowedPans = ["yidong", "tianyi", "quark", "uc", "baidu"]
        _ = try await updatePreferences { current in
            var next = current ?? .defaults
            if let ruleOrder {
                var seen = Set<String>()
                var ordered = ruleOrder.filter { allowedRules.contains($0) && seen.insert($0).inserted }
                ordered += allowedRules.filter { !ordered.contains($0) }
                next.ruleOrder = ordered
            }
            if let panOrder {
                var seen = Set<String>()
                var ordered = panOrder.filter { allowedPans.contains($0) && seen.insert($0).inserted }
                ordered += allowedPans.filter { !ordered.contains($0) }
                next.panOrder = ordered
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
            if let metadataViewProvider, ["tmdb", "douban"].contains(metadataViewProvider) {
                next.metadataViewProvider = metadataViewProvider
            }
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

    public func replaceImportedPanAccounts(_ accounts: [String: ExportedPanAccountRecord?]) async throws {
        for provider in PanProviderID.allCases {
            if Task.isCancelled { return }
            let allowed = Set(PanProvider.all.first { $0.id == provider }!.credentialFields)
            let entry = accounts[provider.rawValue] ?? nil
            let cookie: String? = if allowed.contains(.cookie), let c = entry?.cookie, !c.isEmpty,
                !c.utf8.contains(0), !c.utf8.contains(10), !c.utf8.contains(13) { c } else { nil }
            let username: String? = if allowed.contains(.username), let u = entry?.username, !u.isEmpty,
                !u.utf8.contains(0), !u.utf8.contains(10), !u.utf8.contains(13) { u } else { nil }
            let password: String? = if allowed.contains(.password), let p = entry?.password, !p.isEmpty,
                !p.utf8.contains(0) { p } else { nil }
            let authorization: String? = if allowed.contains(.authorization), let a = entry?.authorization, !a.isEmpty,
                !a.utf8.contains(0), !a.utf8.contains(10), !a.utf8.contains(13) { a } else { nil }
            let refreshedAtMs: Int64? = if allowed.contains(.refreshedAt), let r = entry?.refreshedAtMs,
                (0...9_007_199_254_740_991).contains(r) { r } else { nil }
            let expected = try await readPanRevisions(provider: provider.rawValue)
            _ = try await replacePan(
                provider: provider.rawValue,
                expectedAccountRevision: expected.accountRevision,
                expectedRowRevision: expected.rowRevision,
                cookie: cookie,
                username: username,
                password: password,
                authorization: authorization,
                refreshedAtMs: refreshedAtMs
            )
        }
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
        return ["ruleOrder": value.ruleOrder, "panOrder": value.panOrder, "keywords": value.keywords,
            "siteCleanKeywords": value.siteCleanKeywords, "iosAutoPrepare": value.iosAutoPrepare,
            "metadataViewProvider": value.metadataViewProvider]
    }
    public func importPreferencesTransferFields(_ fields: JSONObject.Fields) async throws {
            try await saveImportedPreferences(
                ruleOrder: JSONObject.strArray(fields["ruleOrder"]),
                panOrder: JSONObject.strArray(fields["panOrder"]),
                keywords: JSONObject.strArray(fields["keywords"]),
                siteCleanKeywords: JSONObject.strArray(fields["siteCleanKeywords"]),
                iosAutoPrepare: JSONObject.bool(fields["iosAutoPrepare"]),
                metadataViewProvider: JSONObject.str(fields["metadataViewProvider"])
            )
    }
    public func exportPanTransferFields() async throws -> [String: Any] {
        let accounts = try await exportPanAccountRecords()
        var accountsObj: [String: Any] = [:]
        for acc in accounts {
            var creds: [String: Any] = [:]
            if let v = acc.cookie, !v.isEmpty { creds["cookie"] = v }
            if let v = acc.username, !v.isEmpty { creds["username"] = v }
            if let v = acc.password, !v.isEmpty { creds["password"] = v }
            if let v = acc.authorization, !v.isEmpty { creds["authorization"] = v }
            if let v = acc.refreshedAtMs { creds["refreshedAt"] = v }
            if !creds.isEmpty { accountsObj[acc.provider] = creds }
        }

        return accountsObj
    }
    public func importPanTransferFields(_ accountsObj: JSONObject.Fields) async throws {
        var map: [String: ExportedPanAccountRecord?] = [:]
        for provider in ["baidu", "quark", "uc", "tianyi", "yidong"] {
            guard let creds = JSONObject.dict(accountsObj[provider]) else {
                map[provider] = nil
                continue
            }
            let cookie = JSONObject.str(creds["cookie"])
            let username = JSONObject.str(creds["username"])
            let password = JSONObject.str(creds["password"])
            let authorization = JSONObject.str(creds["authorization"])
            let refreshedAt = JSONObject.int64(creds["refreshedAt"])
            let hasAny = (cookie?.isEmpty == false) || (username?.isEmpty == false) ||
                (password?.isEmpty == false) || (authorization?.isEmpty == false) || refreshedAt != nil
            map[provider] = hasAny ? ExportedPanAccountRecord(
                provider: provider,
                cookie: cookie,
                username: username,
                password: password,
                authorization: authorization,
                refreshedAtMs: refreshedAt
            ) : nil
        }
        try await replaceImportedPanAccounts(map)

    }
}
