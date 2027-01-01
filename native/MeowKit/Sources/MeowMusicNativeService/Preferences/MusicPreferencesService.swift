// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import MeowContracts
import MeowJSON
import MeowMusicPlatform
import MeowRuntime
import MeowStorage
import Synchronization

func ensurePlaybackSettingsRow(_ db: SQLiteConnection, scope: String) throws {
    let inserted = try db.execute("INSERT OR IGNORE INTO music_playback_settings(scope) VALUES(?)", [.text(scope)])
    guard inserted == 1 else { return }
    for (kind, values) in [("qualityOrder", MusicQualityPolicy.groups), ("qualityEnabled", MusicQualityPolicy.groups),
                           ("spatialOrder", MusicQualityPolicy.spatialTypes), ("spatialEnabled", MusicQualityPolicy.spatialTypes),
                           ("officialEnabled", MusicAccountPlatform.allCases.map(\.rawValue)),
                           ("lyricPriorityOrder", MusicLyricPriority.allCases.map(\.rawValue)),
                           ("metadataPlatforms", MusicPlatformID.allCases.map(\.rawValue)), ("metadataEnabled", MusicPlatformID.allCases.map(\.rawValue))] {
        for (position, value) in values.enumerated() {
            try db.execute("INSERT INTO music_playback_lists(scope,list_kind,position,item_value) VALUES(?,?,?,?)",
                [.text(scope), .text(kind), .integer(position), .text(value)])
        }
    }
}

public struct MusicSearchPreferencesSnapshot: Equatable, Sendable {
    public let preferences: MusicSearchPreferences
    public let revision: Int
}

public struct MusicSearchPreferences: Codable, Equatable, Sendable {
    public struct Kind: Codable, Equatable, Sendable {
        public var platforms: [MusicPlatformID]
        public var order: [MusicPlatformID]
        public var pages: Int
        public var concurrency: Int
        public var cacheMinutes: Int
        public init(platforms: [MusicPlatformID] = MusicPlatformID.allCases,
                    order: [MusicPlatformID]? = nil,
                    pages: Int = 1,
                    concurrency: Int = 1, cacheMinutes: Int = 60) {
            var seenOrder = Set<MusicPlatformID>()
            let rawOrder = (order ?? platforms) + platforms + MusicPlatformID.allCases
            self.order = rawOrder.filter { seenOrder.insert($0).inserted }
            let enabledSet = Set(platforms)
            self.platforms = self.order.filter { enabledSet.contains($0) }
            self.pages = pages
            self.concurrency = concurrency
            self.cacheMinutes = cacheMinutes
        }
    }
    public var searchPlaylists: Bool
    public var songs: Kind
    public var playlists: Kind
    public var songPlatforms: [MusicPlatformID] { songs.platforms }
    public var playlistPlatforms: [MusicPlatformID] { playlists.platforms }
    public var effectivePlaylistPlatforms: [MusicPlatformID] { searchPlaylists ? playlists.platforms : [] }
    public init(searchPlaylists: Bool = true, songs: Kind = .init(), playlists: Kind = .init()) {
        self.searchPlaylists = searchPlaylists
        self.songs = songs
        self.playlists = playlists
    }
}

public final class MusicPreferencesService: Sendable {
    private let dataDatabase: SQLiteDatabase
    private let songs: MusicSongService
    private let scope: String
    private struct State {
        var homeSelection: MusicHomeSourceSelection?
        var metadata: MusicMetadataPreferences?
        var playback: MusicPlaybackPreferences?
    }
    private let state = Mutex(State())
    public var cachedHomeSourceSelection: MusicHomeSourceSelection? { state.withLock { $0.homeSelection } }
    public var cachedMetadataPreferences: MusicMetadataPreferences? { state.withLock { $0.metadata } }
    public var cachedPlaybackPreferences: MusicPlaybackPreferences? { state.withLock { $0.playback } }

    private let homeSourceInvalidation = Mutex<(@Sendable () async throws -> Void)?>(nil)
    private let playbackPolicyInvalidation = Mutex<(@Sendable ([MusicAccountPlatform], Bool) async -> Void)?>(nil)
    private let changeObservers = Mutex<[UUID: AsyncStream<Void>.Continuation]>([:])

    private func cache(_ value: MusicPlaybackPreferences) {
        state.withLock {
            if let current = $0.playback, current.revision > value.revision { return }
            $0.playback = value
        }
    }

    private func cache(_ value: MusicHomeSourceSelection) {
        state.withLock {
            if let current = $0.homeSelection, current.revision > value.revision { return }
            $0.homeSelection = value
        }
    }

    private func cache(_ value: MusicMetadataPreferences) {
        state.withLock {
            if let current = $0.metadata, current.revision > value.revision { return }
            $0.metadata = value
        }
    }

    public func changes() -> AsyncStream<Void> {
        let id = UUID()
        return AsyncStream { continuation in
            changeObservers.withLock { $0[id] = continuation }
            continuation.onTermination = { [weak self] _ in
                guard let self else { return }
                self.changeObservers.withLock { $0.removeValue(forKey: id) }
            }
        }
    }
    private func notifyChanged() {
        let active = changeObservers.withLock { Array($0.values) }
        for continuation in active { continuation.yield(()) }
    }
    func setHomeSourceInvalidation(_ handler: (@Sendable () async throws -> Void)?) {
        homeSourceInvalidation.withLock { $0 = handler }
    }
    func setPlaybackPolicyInvalidation(_ handler: (@Sendable ([MusicAccountPlatform], Bool) async -> Void)?) {
        playbackPolicyInvalidation.withLock { $0 = handler }
    }
    public init(dataDatabase: SQLiteDatabase, songs: MusicSongService, scope: String = "device") {
        self.dataDatabase = dataDatabase
        self.songs = songs
        self.scope = scope
    }

    static func lists(_ db: SQLiteConnection, scope: String) throws -> [String: [String]] {
        var lists: [String: [String]] = [:]
        try db.scan("SELECT list_kind,item_value FROM music_playback_lists WHERE scope=? ORDER BY list_kind,position", [.text(scope)]) {
            lists[try $0.text(0), default: []].append(try $0.text(1))
        }
        return lists
    }

    private static func writeList(_ db: SQLiteConnection, scope: String, kind: String, values: [String]) throws {
        try ensurePlaybackSettingsRow(db, scope: scope)
        try db.execute("DELETE FROM music_playback_lists WHERE scope=? AND list_kind=?", [.text(scope), .text(kind)])
        for (position, value) in values.enumerated() {
            try db.execute("INSERT INTO music_playback_lists(scope,list_kind,position,item_value) VALUES(?,?,?,?)",
                [.text(scope), .text(kind), .integer(position), .text(value)])
        }
    }

    private func readPlayback(_ db: SQLiteConnection) throws -> MusicPlaybackPreferences {
        var value = MusicPlaybackPreferences()
        if let row = try db.queryOne("SELECT revision,mode,lyrics_enabled,show_main_lyric,show_translation,show_romanization,quality_request FROM music_playback_settings WHERE scope=?", [.text(scope)], map: {
            (try $0.integer(0), try $0.integer(1), try $0.bool(2), try $0.bool(3), try $0.bool(4), try $0.bool(5), try $0.optionalText(6))
        }) {
            guard let mode = MusicPlaybackMode(rawValue: row.1) else { throw MusicServiceError.corruptStorage }
            value.revision = row.0
            value.mode = mode
            value.lyricsEnabled = row.2
            value.showMainLyric = row.3
            value.showTranslation = row.4
            value.showRomanization = row.5
            value.requestQuality = row.6 ?? "auto"
        }
        let lists = try Self.lists(db, scope: scope)
        value.qualityOrder = lists["qualityOrder"] ?? value.qualityOrder
        value.qualityEnabled = lists["qualityEnabled"] ?? (lists["qualityOrder"] == nil ? value.qualityEnabled : [])
        value.spatialOrder = lists["spatialOrder"] ?? value.spatialOrder
        value.spatialEnabled = lists["spatialEnabled"] ?? (lists["spatialOrder"] == nil ? value.spatialEnabled : [])
        if let platforms = lists["officialEnabled"] ?? (lists["qualityOrder"] == nil ? nil : []) {
            value.officialSources = try platforms.map {
                guard let platform = MusicAccountPlatform(rawValue: $0) else { throw MusicServiceError.corruptStorage }
                return platform
            }
        }
        return value
    }

    public func playbackPreferences() async throws -> MusicPlaybackPreferences {
        let value = try await dataDatabase.snapshot { [self] db in try readPlayback(db) }
        cache(value)
        return value
    }

    func playbackPreferencesSync() throws -> MusicPlaybackPreferences {
        let value = try dataDatabase.readSync { try SQLiteDatabase.readSnapshot($0, readPlayback) }
        cache(value)
        return value
    }

    private func advanceRevision(_ db: SQLiteConnection, expected: Int) throws {
        try ensurePlaybackSettingsRow(db, scope: scope)
        guard try db.execute("UPDATE music_playback_settings SET revision=revision+1 WHERE scope=? AND revision=?",
            [.text(scope), .integer(expected)]) == 1 else { throw MusicServiceError.staleRevision }
    }

    public func updatePlaybackPreferences(_ change: MusicSettingsChange) async throws -> MusicPlaybackPreferences {
        let (previous, value) = try await dataDatabase.transaction { [self] db in try applyPlaybackChange(db, change: change) }
        cache(value)
        let disabledOfficial = previous.officialSources.filter { !value.officialSources.contains($0) }
        let sourcePolicyChanged = !previous.sourcePolicyMatches(value)
        if !disabledOfficial.isEmpty || sourcePolicyChanged {
            let handler = playbackPolicyInvalidation.withLock { $0 }
            await handler?(disabledOfficial, sourcePolicyChanged)
        }
        SyncOutboxWriter.notifyReady(domain: "music_settings")
        return value
    }

    func updatePlaybackPreferencesSync(_ change: MusicSettingsChange) throws -> MusicPlaybackPreferences {
        let (previous, value) = try dataDatabase.transactionSync { db in try applyPlaybackChange(db, change: change) }
        cache(value)
        let disabledOfficial = previous.officialSources.filter { !value.officialSources.contains($0) }
        let sourcePolicyChanged = !previous.sourcePolicyMatches(value)
        if !disabledOfficial.isEmpty || sourcePolicyChanged {
            if let handler = playbackPolicyInvalidation.withLock({ $0 }) {
                Task { await handler(disabledOfficial, sourcePolicyChanged) }
            }
        }
        SyncOutboxWriter.notifyReady(domain: "music_settings")
        return value
    }

    private func applyPlaybackChange(_ db: SQLiteConnection, change: MusicSettingsChange) throws -> (previous: MusicPlaybackPreferences, updated: MusicPlaybackPreferences) {
        for (values, allowed) in [(change.qualityOrder, MusicQualityPolicy.groups), (change.qualityEnabled, MusicQualityPolicy.groups),
                                  (change.spatialOrder, MusicQualityPolicy.spatialTypes), (change.spatialEnabled, MusicQualityPolicy.spatialTypes)] {
            if let values {
                guard Set(values).count == values.count, Set(values).isSubset(of: Set(allowed)) else { throw MusicServiceError.invalidRequest }
            }
        }
        if let order = change.qualityOrder {
            guard Set(order) == Set(MusicQualityPolicy.groups) else { throw MusicServiceError.invalidRequest }
        }
        if let order = change.spatialOrder {
            guard Set(order) == Set(MusicQualityPolicy.spatialTypes) else { throw MusicServiceError.invalidRequest }
        }
        if let platforms = change.officialSources {
            guard Set(platforms).count == platforms.count else { throw MusicServiceError.invalidRequest }
        }
        if let request = change.requestQuality {
            guard request == "auto" || MusicQualityPolicy.qualities.contains(request) else { throw MusicServiceError.invalidRequest }
        }

        let previous = try readPlayback(db)
        try advanceRevision(db, expected: change.ifRevision)
        if let mode = change.mode { try db.execute("UPDATE music_playback_settings SET mode=? WHERE scope=?", [.integer(mode.rawValue), .text(scope)]) }
        if let lyrics = change.lyricsEnabled { try db.execute("UPDATE music_playback_settings SET lyrics_enabled=? WHERE scope=?", [.bool(lyrics), .text(scope)]) }
        if let quality = change.requestQuality { try db.execute("UPDATE music_playback_settings SET quality_request=? WHERE scope=?", [.text(quality), .text(scope)]) }
        for (column, setting) in [("show_main_lyric", change.showMainLyric), ("show_translation", change.showTranslation),
                                  ("show_romanization", change.showRomanization)] {
            if let setting { try db.execute("UPDATE music_playback_settings SET \(column)=? WHERE scope=?", [.bool(setting), .text(scope)]) }
        }
        for (kind, values) in [("qualityOrder", change.qualityOrder), ("qualityEnabled", change.qualityEnabled),
                               ("spatialOrder", change.spatialOrder), ("spatialEnabled", change.spatialEnabled),
                               ("officialEnabled", change.officialSources?.map(\.rawValue))] {
            if let values { try Self.writeList(db, scope: scope, kind: kind, values: values) }
        }
        try SyncOutboxWriter.recordUpsert(db, domain: "music_settings", entityKey: "singleton")
        return (previous, try readPlayback(db))
    }

    public func homeSourceSelection() async throws -> MusicHomeSourceSelection {
        let value = try await dataDatabase.read { [self] db in try readHomeSelection(db) }
        cache(value)
        return value
    }

    func homeSourceSelectionSync() throws -> MusicHomeSourceSelection {
        let value = try dataDatabase.readSync { db in try readHomeSelection(db) }
        cache(value)
        return value
    }

    private func readHomeSelection(_ db: SQLiteConnection) throws -> MusicHomeSourceSelection {
        try db.queryOne("SELECT platform,revision FROM music_catalog_source WHERE scope=?", [.text(scope)]) {
            guard let platform = MusicPlatformID(rawValue: try $0.text(0)) else { throw MusicServiceError.corruptStorage }
            return .init(selected: platform, revision: try $0.integer(1), available: [.netease, .kugou])
        } ?? .init(selected: .netease, revision: 0, available: [.netease, .kugou])
    }

    public func selectHomeSource(_ platform: MusicPlatformID, ifRevision: Int) async throws -> MusicHomeSourceSelection {
        let (value, changed) = try await dataDatabase.transaction { [self] db -> (MusicHomeSourceSelection, Bool) in
            let existing = try readHomeSelection(db)
            guard existing.revision == ifRevision else { throw MusicServiceError.staleRevision }
            guard existing.selected != platform else { return (existing, false) }
            return (try applyHomeSelection(db, platform: platform, ifRevision: ifRevision), true)
        }
        cache(value)
        if changed {
            let invalidate = homeSourceInvalidation.withLock { $0 }
            try await invalidate?()
            notifyChanged()
            SyncOutboxWriter.notifyReady(domain: "music_settings")
        }
        return value
    }

    private func applyHomeSelection(_ db: SQLiteConnection, platform: MusicPlatformID, ifRevision: Int) throws -> MusicHomeSourceSelection {
        guard platform.supportsHome else { throw MusicServiceError.unsupported }

        try db.execute("INSERT OR IGNORE INTO music_catalog_source(scope) VALUES(?)", [.text(scope)])
        guard try db.execute("UPDATE music_catalog_source SET platform=?,revision=revision+1 WHERE scope=? AND revision=?",
            [.text(platform.rawValue), .text(scope), .integer(ifRevision)]) == 1 else { throw MusicServiceError.staleRevision }
        try SyncOutboxWriter.recordUpsert(db, domain: "music_settings", entityKey: "singleton")
        return try readHomeSelection(db)
    }

    static func readMetadata(_ db: SQLiteConnection, scope: String) throws -> MusicMetadataPreferences {
        let lists = try lists(db, scope: scope)
        func platforms(_ raw: [String]) throws -> [MusicPlatformID] {
            try raw.map {
                guard let value = MusicPlatformID(rawValue: $0) else { throw MusicServiceError.corruptStorage }
                return value
            }
        }
        return .init(revision: try db.queryOne("SELECT revision FROM music_playback_settings WHERE scope=?", [.text(scope)]) { try $0.integer(0) } ?? 0,
            platforms: try platforms(lists["metadataPlatforms"] ?? MusicPlatformID.allCases.map(\.rawValue)),
            enabledPlatforms: Set(try platforms(lists["metadataEnabled"] ?? (lists["metadataPlatforms"] == nil ? MusicPlatformID.allCases.map(\.rawValue) : []))),
            lyricPriorityOrder: try lists["lyricPriorityOrder"]?.map {
                guard let item = MusicLyricPriority(rawValue: $0) else { throw MusicServiceError.corruptStorage }
                return item
            } ?? MusicLyricPriority.allCases)
    }

    public func metadataPreferences() async throws -> MusicMetadataPreferences {
        let value = try await dataDatabase.snapshot { [self] db in try Self.readMetadata(db, scope: scope) }
        cache(value)
        return value
    }

    func metadataPreferencesSync() throws -> MusicMetadataPreferences {
        let value = try dataDatabase.readSync { try SQLiteDatabase.readSnapshot($0) { try Self.readMetadata($0, scope: scope) } }
        cache(value)
        return value
    }

    public func updateMetadataPreferences(_ change: MusicMetadataPreferencesChange) async throws -> MusicMetadataPreferences {
        let result = try await dataDatabase.transaction { [self] db in try applyMetadataChange(db, change: change) }
        cache(result)
        if change.platforms != nil || change.enabledPlatforms != nil { try await songs.reprojectArtwork(metadataPolicy: result) }
        notifyChanged()
        SyncOutboxWriter.notifyReady(domain: "music_settings")
        return result
    }

    private func applyMetadataChange(_ db: SQLiteConnection, change: MusicMetadataPreferencesChange) throws -> MusicMetadataPreferences {
        if let platforms = change.platforms {
            guard platforms.count == MusicPlatformID.allCases.count, Set(platforms) == Set(MusicPlatformID.allCases) else { throw MusicServiceError.invalidRequest }
        }

        try advanceRevision(db, expected: change.ifRevision)
        if let order = change.lyricPriorityOrder {
            guard order.count == MusicLyricPriority.allCases.count, Set(order) == Set(MusicLyricPriority.allCases) else { throw MusicServiceError.invalidRequest }
            try Self.writeList(db, scope: scope, kind: "lyricPriorityOrder", values: order.map(\.rawValue))
        }
        if let platforms = change.platforms { try Self.writeList(db, scope: scope, kind: "metadataPlatforms", values: platforms.map(\.rawValue)) }
        if let enabled = change.enabledPlatforms {
            try Self.writeList(db, scope: scope, kind: "metadataEnabled", values: MusicPlatformID.allCases.filter(enabled.contains).map(\.rawValue))
        }
        try SyncOutboxWriter.recordUpsert(db, domain: "music_settings", entityKey: "singleton")
        return try Self.readMetadata(db, scope: scope)
    }

    public func searchPreferences() async throws -> MusicSearchPreferencesSnapshot {
        try await dataDatabase.snapshot { [self] db in try readSearch(db) }
    }

    private func readSearch(_ db: SQLiteConnection) throws -> MusicSearchPreferencesSnapshot {
        guard let row = try db.queryOne("SELECT revision,songs_pages,songs_concurrency,songs_cache_minutes,playlists_pages,playlists_concurrency,playlists_cache_minutes FROM music_search_policy WHERE scope=?", [.text(scope)], map: { c in
            try (0..<7).map { try c.integer(Int32($0)) }
        }) else { return .init(preferences: .init(), revision: 0) }
        var enabledPlatforms: [String: [MusicPlatformID]] = [:]
        var orderedPlatforms: [String: [MusicPlatformID]] = [:]
        try db.scan("SELECT target_kind,list_kind,platform FROM music_search_policy_platforms WHERE scope=? AND list_kind IN ('order','enabled') ORDER BY target_kind,list_kind,position", [.text(scope)]) {
            guard let platform = MusicPlatformID(rawValue: try $0.text(2)) else { throw MusicServiceError.corruptStorage }
            let target = try $0.text(0)
            if try $0.text(1) == "order" { orderedPlatforms[target, default: []].append(platform) }
            else { enabledPlatforms[target, default: []].append(platform) }
        }
        guard let enabled = try db.queryOne("SELECT search_playlists FROM ios_music_search_policy_extras WHERE scope=?", [.text(scope)], map: { try $0.bool(0) }) else { throw MusicServiceError.corruptStorage }
        return .init(preferences: .init(searchPlaylists: enabled,
            songs: .init(platforms: enabledPlatforms["songs"] ?? [], order: orderedPlatforms["songs"], pages: row[1], concurrency: row[2], cacheMinutes: row[3]),
            playlists: .init(platforms: enabledPlatforms["playlists"] ?? [], order: orderedPlatforms["playlists"], pages: row[4], concurrency: row[5], cacheMinutes: row[6])), revision: row[0])
    }

    public func updateSearchPreferences(_ value: MusicSearchPreferences, expectedRevision: Int) async throws -> MusicSearchPreferencesSnapshot {
        let result = try await dataDatabase.transaction { [self] db in try applySearch(db, value: value, expectedRevision: expectedRevision) }
        SyncOutboxWriter.notifyReady(domain: "music_settings")
        return result
    }

    private func applySearch(_ db: SQLiteConnection, value: MusicSearchPreferences, expectedRevision: Int) throws -> MusicSearchPreferencesSnapshot {
        let normalized = MusicSearchPreferences(
            searchPlaylists: value.searchPlaylists,
            songs: .init(platforms: value.songs.platforms, order: value.songs.order, pages: value.songs.pages, concurrency: value.songs.concurrency, cacheMinutes: value.songs.cacheMinutes),
            playlists: .init(platforms: value.playlists.platforms, order: value.playlists.order, pages: value.playlists.pages, concurrency: value.playlists.concurrency, cacheMinutes: value.playlists.cacheMinutes)
        )
        for kind in [normalized.songs, normalized.playlists] {
            guard kind.pages >= 1, kind.concurrency >= 1, (1...1440).contains(kind.cacheMinutes),
                  Set(kind.platforms).count == kind.platforms.count else { throw MusicServiceError.invalidRequest }
        }

        let revision = try db.queryOne("SELECT revision FROM music_search_policy WHERE scope=?", [.text(scope)]) { try $0.integer(0) } ?? 0
        guard revision == expectedRevision else { throw MusicServiceError.staleRevision }
        try db.upsert("music_search_policy", columns: ["scope", "revision", "songs_pages", "songs_concurrency", "songs_cache_minutes", "playlists_pages", "playlists_concurrency", "playlists_cache_minutes"],
            values: [.text(scope), .integer(revision + 1), .integer(normalized.songs.pages), .integer(normalized.songs.concurrency), .integer(normalized.songs.cacheMinutes),
                .integer(normalized.playlists.pages), .integer(normalized.playlists.concurrency), .integer(normalized.playlists.cacheMinutes)], key: ["scope"])
        try db.upsert("ios_music_search_policy_extras", columns: ["scope", "search_playlists"], values: [.text(scope), .bool(normalized.searchPlaylists)], key: ["scope"])
        for (kind, item) in [("songs", normalized.songs), ("playlists", normalized.playlists)] {
            try db.execute("DELETE FROM music_search_policy_platforms WHERE scope=? AND target_kind=? AND list_kind IN ('order','enabled')", [.text(scope), .text(kind)])
            for (position, platform) in item.order.enumerated() {
                try db.execute("INSERT INTO music_search_policy_platforms(scope,target_kind,list_kind,position,platform) VALUES(?,?,'order',?,?)",
                    [.text(scope), .text(kind), .integer(position), .text(platform.rawValue)])
            }
            for (position, platform) in item.platforms.enumerated() {
                try db.execute("INSERT INTO music_search_policy_platforms(scope,target_kind,list_kind,position,platform) VALUES(?,?,'enabled',?,?)",
                    [.text(scope), .text(kind), .integer(position), .text(platform.rawValue)])
            }
        }
        try SyncOutboxWriter.recordUpsert(db, domain: "music_settings", entityKey: "singleton")
        return .init(preferences: normalized, revision: expectedRevision + 1)
    }

    public func playbackFeedbackSettings() async throws -> MusicPlaybackFeedbackSettings {
        try await dataDatabase.snapshot { [self] db in try readFeedback(db) }
    }

    func playbackFeedbackSettingsSync() throws -> MusicPlaybackFeedbackSettings {
        try dataDatabase.readSync { db in try SQLiteDatabase.readSnapshot(db) { db in try readFeedback(db) } }
    }

    private func readFeedback(_ db: SQLiteConnection) throws -> MusicPlaybackFeedbackSettings {
        var platforms = Dictionary(uniqueKeysWithValues: MusicAccountPlatform.allCases.map { ($0, MusicPlaybackFeedbackSetting()) })
        try db.scan("SELECT platform,enabled FROM music_feedback_platforms WHERE scope=?", [.text(scope)]) {
            guard let platform = MusicAccountPlatform(rawValue: try $0.text(0)) else { throw MusicServiceError.corruptStorage }
            platforms[platform] = .init(enabled: try $0.bool(1))
        }
        return .init(revision: try readPlayback(db).revision, platforms: platforms)
    }

    public func setPlaybackFeedback(platform: MusicAccountPlatform, enabled: Bool, expectedRevision: Int) async throws -> MusicPlaybackFeedbackSettings {
        let result = try await dataDatabase.transaction { [self] db in try applyFeedback(db, platform: platform, enabled: enabled, expectedRevision: expectedRevision) }
        SyncOutboxWriter.notifyReady(domain: "music_settings")
        return result
    }

    func setPlaybackFeedbackSync(platform: MusicAccountPlatform, enabled: Bool, expectedRevision: Int) throws -> MusicPlaybackFeedbackSettings {
        let result = try dataDatabase.transactionSync { db in try applyFeedback(db, platform: platform, enabled: enabled, expectedRevision: expectedRevision) }
        SyncOutboxWriter.notifyReady(domain: "music_settings")
        return result
    }

    private func applyFeedback(_ db: SQLiteConnection, platform: MusicAccountPlatform, enabled: Bool, expectedRevision: Int) throws -> MusicPlaybackFeedbackSettings {
        try advanceRevision(db, expected: expectedRevision)
        try db.upsert("music_feedback_platforms", columns: ["scope", "platform", "enabled"],
            values: [.text(scope), .text(platform.rawValue), .bool(enabled)], key: ["scope", "platform"])
        try SyncOutboxWriter.recordUpsert(db, domain: "music_settings", entityKey: "singleton")
        return try readFeedback(db)
    }

    public func rememberedFM(scope fmScope: String) async throws -> MusicHomeAction {
        try await dataDatabase.read { [self] db in try readFM(db, fmScope: fmScope) }
    }

    func rememberedFMSync(scope fmScope: String) throws -> MusicHomeAction {
        try dataDatabase.readSync { db in try readFM(db, fmScope: fmScope) }
    }

    private func readFM(_ db: SQLiteConnection, fmScope: String) throws -> MusicHomeAction {
        try db.queryOne("SELECT provider,mode,submode,rule_id,tab_tag_id FROM ios_music_fm_selections WHERE scope=? AND fm_scope=?", [.text(scope), .text(fmScope)]) { c in
            if try c.text(0) == "rule" { return .ruleFM(ruleID: try c.text(3), tabTagID: try c.text(4), sourceName: "") }
            guard let mode = MusicHomeAction.FMMode(rawValue: try c.text(1)) else { throw MusicServiceError.corruptStorage }
            return .fm(mode: mode, submode: try c.text(2), entry: nil)
        } ?? .fm(mode: .default, submode: "", entry: nil)
    }

    public func saveFMSelection(_ action: MusicHomeAction, scope fmScope: String) async throws {
        try await dataDatabase.transaction { [self] db in try applyFM(db, action: action, fmScope: fmScope) }
    }

    func saveFMSelectionSync(_ action: MusicHomeAction, scope fmScope: String) throws {
        try dataDatabase.transactionSync { db in try applyFM(db, action: action, fmScope: fmScope) }
    }

    private func applyFM(_ db: SQLiteConnection, action: MusicHomeAction, fmScope: String) throws {
        let values: [SQLiteValue]
        switch action {
        case .fm(let mode, let submode, _): values = [.text(""), .text(mode.rawValue), .text(submode), .null, .null]
        case .ruleFM(let rule, let tab, _): values = [.text("rule"), .null, .text(""), .text(rule), .text(tab)]
        default: throw MusicServiceError.invalidRequest
        }

        try ensurePlaybackSettingsRow(db, scope: scope)
        try db.upsert("ios_music_fm_selections", columns: ["scope", "fm_scope", "provider", "mode", "submode", "rule_id", "tab_tag_id"],
            values: [.text(scope), .text(fmScope)] + values, key: ["scope", "fm_scope"])
    }

    public func exportPlaybackTransferFields() async throws -> (playback: [String: Any], online: [String: Any]) {
        let value = try await playbackPreferences()
        return (["mode": value.mode.rawValue, "showTranslation": value.showTranslation, "showMainLyric": value.showMainLyric, "showRomanization": value.showRomanization, "qualityRequest": value.requestQuality,
            "qualityOrder": value.qualityOrder, "qualityEnabled": value.qualityEnabled, "spatialOrder": value.spatialOrder,
            "spatialEnabled": value.spatialEnabled, "officialPlatforms": MusicAccountPlatform.allCases.map(\.rawValue),
            "officialEnabled": value.officialSources.map(\.rawValue)], ["lyricsEnabled": value.lyricsEnabled])
    }

    public func importPlaybackTransferFields(_ fields: JSONObject.Fields, online: JSONObject.Fields?) async throws -> SettingsTransferGroupResult {
        let current = try await playbackPreferences()
        let mode = fields.int("mode").flatMap(MusicPlaybackMode.init(rawValue:))
        let order = fields.stringArray("qualityOrder").map { JSONObject.normalizeSubset($0, allowed: MusicQualityPolicy.groups, appendMissing: true) }
        let spatial = fields.stringArray("spatialOrder").map { JSONObject.normalizeSubset($0, allowed: MusicQualityPolicy.spatialTypes, appendMissing: true) }
        let requestQuality = fields.string("qualityRequest").flatMap { (MusicQualityPolicy.qualities + ["auto"]).contains($0) ? $0 : nil }
        var invalid = 0
        for key in ["mode"] where fields[key] != nil && mode == nil { invalid += 1 }
        for key in ["qualityOrder", "qualityEnabled", "spatialOrder", "spatialEnabled", "officialPlatforms", "officialEnabled"] where fields[key] != nil && fields.stringArray(key) == nil { invalid += 1 }
        if let values = fields.stringArray("qualityOrder"), values.contains(where: { !MusicQualityPolicy.groups.contains($0) }) { invalid += 1 }
        if let values = fields.stringArray("qualityEnabled"), values.contains(where: { !MusicQualityPolicy.groups.contains($0) }) { invalid += 1 }
        if let values = fields.stringArray("spatialOrder"), values.contains(where: { !MusicQualityPolicy.spatialTypes.contains($0) }) { invalid += 1 }
        if let values = fields.stringArray("spatialEnabled"), values.contains(where: { !MusicQualityPolicy.spatialTypes.contains($0) }) { invalid += 1 }
        if let raw = online?["lyricsEnabled"], JSONObject.bool(raw) == nil { invalid += 1 }
        for key in ["showTranslation", "showMainLyric", "showRomanization"] where fields[key] != nil && fields.bool(key) == nil { invalid += 1 }
        if fields["qualityRequest"] != nil && requestQuality == nil { invalid += 1 }
        var desired = current
        if let mode { desired.mode = mode }
        if let order { desired.qualityOrder = order }
        if let values = fields.stringArray("qualityEnabled") { desired.qualityEnabled = JSONObject.normalizeSubset(values, allowed: order ?? current.qualityOrder, appendMissing: false) }
        if let spatial { desired.spatialOrder = spatial }
        if let values = fields.stringArray("spatialEnabled") { desired.spatialEnabled = JSONObject.normalizeSubset(values, allowed: spatial ?? current.spatialOrder, appendMissing: false) }
        if let enabled = online?.bool("lyricsEnabled") { desired.lyricsEnabled = enabled }
        desired.showMainLyric = fields.bool("showMainLyric") ?? current.showMainLyric
        desired.showRomanization = fields.bool("showRomanization") ?? current.showRomanization
        if let translated = fields.bool("showTranslation") { desired.showTranslation = translated }
        if let values = fields.stringArray("officialEnabled") {
            desired.officialSources = JSONObject.normalizeSubset(values, allowed: MusicAccountPlatform.allCases.map(\.rawValue), appendMissing: false).compactMap(MusicAccountPlatform.init(rawValue:))
            if values.contains(where: { MusicAccountPlatform(rawValue: $0) == nil }) { invalid += 1 }
        }
        if let requestQuality { desired.requestQuality = requestQuality }
        let businessChanged = desired.mode != current.mode || desired.requestQuality != current.requestQuality ||
            desired.qualityOrder != current.qualityOrder || desired.qualityEnabled != current.qualityEnabled ||
            desired.spatialOrder != current.spatialOrder || desired.spatialEnabled != current.spatialEnabled ||
            desired.lyricsEnabled != current.lyricsEnabled || desired.showTranslation != current.showTranslation ||
            desired.showMainLyric != current.showMainLyric || desired.showRomanization != current.showRomanization ||
            desired.officialSources != current.officialSources
        if businessChanged {
            _ = try await updatePlaybackPreferences(.init(ifRevision: current.revision, mode: mode,
            qualityEnabled: fields.stringArray("qualityEnabled").map { JSONObject.normalizeSubset($0, allowed: order ?? current.qualityOrder, appendMissing: false) }, qualityOrder: order,
            spatialEnabled: fields.stringArray("spatialEnabled").map { JSONObject.normalizeSubset($0, allowed: spatial ?? current.spatialOrder, appendMissing: false) }, spatialOrder: spatial,
            lyricsEnabled: online?.bool("lyricsEnabled"), showTranslation: fields.bool("showTranslation"),
            showMainLyric: fields.bool("showMainLyric"), showRomanization: fields.bool("showRomanization"),
            officialSources: fields.stringArray("officialEnabled").map {
                JSONObject.normalizeSubset($0, allowed: MusicAccountPlatform.allCases.map(\.rawValue), appendMissing: false).compactMap(MusicAccountPlatform.init(rawValue:))
            },
            requestQuality: requestQuality))
        }
        let after = try await playbackPreferences()
        return SettingsTransferGroupResult(domain: "music", group: "playback", applied: after != current ? 1 : 0,
            unchanged: after == current && invalid == 0 ? 1 : 0, unadopted: invalid, touched: after != current)
    }

    public func exportMetadataTransferFields() async throws -> [String: Any] {
        let value = try await metadataPreferences()
        return ["lyricPriorityOrder": value.lyricPriorityOrder.map(\.rawValue), "metadataPlatforms": value.platforms.map(\.rawValue), "metadataEnabled": value.platforms.filter(value.enabledPlatforms.contains).map(\.rawValue)]
    }

    public func importMetadataTransferFields(_ fields: JSONObject.Fields) async throws -> SettingsTransferGroupResult {
        let current = try await metadataPreferences()
        var invalid = 0
        for key in ["metadataPlatforms", "metadataEnabled"] where fields[key] != nil && fields.stringArray(key) == nil { invalid += 1 }
        let order = fields.stringArray("metadataPlatforms").map {
            JSONObject.normalizeSubset($0, allowed: MusicPlatformID.allCases.map(\.rawValue), appendMissing: true).compactMap(MusicPlatformID.init(rawValue:))
        }
        let enabled = fields.stringArray("metadataEnabled").map { Set($0.compactMap(MusicPlatformID.init(rawValue:))) }
        if let values = fields.stringArray("metadataPlatforms"), values.contains(where: { MusicPlatformID(rawValue: $0) == nil }) { invalid += 1 }
        if let values = fields.stringArray("metadataEnabled"), values.contains(where: { MusicPlatformID(rawValue: $0) == nil }) { invalid += 1 }
        var priorities: [MusicLyricPriority]?
        if fields["lyricPriorityOrder"] != nil {
            if let raw = fields.stringArray("lyricPriorityOrder"), raw.count == MusicLyricPriority.allCases.count,
               Set(raw) == Set(MusicLyricPriority.allCases.map(\.rawValue)) {
                priorities = raw.compactMap(MusicLyricPriority.init(rawValue:))
            } else { invalid += 1 }
        }
        let platformsAfter = order ?? current.platforms
        let enabledAfter = enabled ?? current.enabledPlatforms
        let businessChanged = (priorities ?? current.lyricPriorityOrder) != current.lyricPriorityOrder || platformsAfter != current.platforms || enabledAfter != current.enabledPlatforms
        if businessChanged {
            _ = try await updateMetadataPreferences(.init(ifRevision: current.revision, platforms: order, enabledPlatforms: enabled, lyricPriorityOrder: priorities))
        }
        let after = try await metadataPreferences()
        return SettingsTransferGroupResult(domain: "music", group: "metadata", applied: after != current ? 1 : 0,
            unchanged: after == current && invalid == 0 ? 1 : 0, unadopted: invalid, touched: after != current)
    }

    public func exportSearchTransferFields() async throws -> (search: [String: Any], searchPlaylists: Bool) {
        let value = try await searchPreferences().preferences
        func kind(_ value: MusicSearchPreferences.Kind) -> [String: Any] {
            ["order": value.order.map(\.rawValue), "enabled": value.platforms.map(\.rawValue),
                "pages": value.pages, "concurrency": value.concurrency, "cacheMinutes": value.cacheMinutes]
        }
        return (["songs": kind(value.songs), "playlists": kind(value.playlists)], value.searchPlaylists)
    }

    public func importSearchTransferFields(_ fields: JSONObject.Fields, searchPlaylists: Bool?) async throws -> SettingsTransferGroupResult {
        let current = try await searchPreferences()
        var unadopted = 0
        func kind(_ name: String, current: MusicSearchPreferences.Kind) -> MusicSearchPreferences.Kind {
            guard let raw = fields[name] else { return current }
            guard let fields = JSONObject.dict(raw) else { unadopted += 1; return current }
            for key in ["order", "enabled"] where fields[key] != nil {
                guard let values = fields.stringArray(key) else { unadopted += 1; continue }
                if values.contains(where: { MusicPlatformID(rawValue: $0) == nil }) { unadopted += 1 }
            }
            let bounds: [(String, (Int) -> Bool)] = [("pages", { $0 >= 1 }), ("concurrency", { $0 >= 1 }), ("cacheMinutes", { (1...1440).contains($0) })]
            for (key, valid) in bounds {
                if fields[key] != nil && fields.int(key).map(valid) != true { unadopted += 1 }
            }
            let importedOrder: [MusicPlatformID]? = fields.stringArray("order").map { $0.compactMap(MusicPlatformID.init(rawValue:)) }
            let importedEnabled: [MusicPlatformID]? = fields.stringArray("enabled").map { $0.compactMap(MusicPlatformID.init(rawValue:)) }
            let platforms = importedEnabled ?? current.platforms
            let order: [MusicPlatformID]? = importedOrder ?? (importedEnabled == nil ? current.order : nil)
            let pages = fields.int("pages").flatMap { $0 >= 1 ? $0 : nil } ?? current.pages
            let concurrency = fields.int("concurrency").flatMap { $0 >= 1 ? $0 : nil } ?? current.concurrency
            let cacheMinutes = fields.int("cacheMinutes").flatMap { (1...1440).contains($0) ? $0 : nil } ?? current.cacheMinutes
            return MusicSearchPreferences.Kind(
                platforms: platforms,
                order: order,
                pages: pages,
                concurrency: concurrency,
                cacheMinutes: cacheMinutes
            )
        }
        _ = try await updateSearchPreferences(.init(searchPlaylists: searchPlaylists ?? current.preferences.searchPlaylists,
            songs: kind("songs", current: current.preferences.songs), playlists: kind("playlists", current: current.preferences.playlists)), expectedRevision: current.revision)
        let after = try await searchPreferences()
        let changed = after.preferences != current.preferences
        return SettingsTransferGroupResult(domain: "music", group: "search", applied: changed ? 1 : 0,
            unchanged: changed || unadopted > 0 ? 0 : 1, unadopted: unadopted, touched: changed)
    }

    public func exportFeedbackTransferFields() async throws -> [String: Any] {
        let value = try await playbackFeedbackSettings()
        return ["enabled": MusicAccountPlatform.allCases.filter { value.platforms[$0]?.enabled == true }.map(\.rawValue)]
    }

    public func importFeedbackTransferFields(_ fields: JSONObject.Fields) async throws -> SettingsTransferGroupResult {
        guard let enabled = fields.stringArray("enabled") else {
            return SettingsTransferGroupResult(domain: "music", group: "feedback", unadopted: fields["enabled"] == nil ? 0 : 1)
        }
        var changed = false
        for platform in MusicAccountPlatform.allCases {
            let current = try await playbackFeedbackSettings()
            if current.platforms[platform]?.enabled != enabled.contains(platform.rawValue) {
                _ = try await setPlaybackFeedback(platform: platform, enabled: enabled.contains(platform.rawValue), expectedRevision: current.revision)
                changed = true
            }
        }
        return SettingsTransferGroupResult(domain: "music", group: "feedback", applied: changed ? 1 : 0,
            unchanged: changed ? 0 : 1, touched: changed)
    }

    public func importHomeTransferField(_ raw: String) async throws -> SettingsTransferGroupResult {
        guard let platform = MusicPlatformID(rawValue: raw), platform.supportsHome else {
            return SettingsTransferGroupResult(domain: "music", group: "homeSource", unadopted: 1)
        }
        let current = try await homeSourceSelection()
        guard current.selected != platform else {
            return SettingsTransferGroupResult(domain: "music", group: "homeSource", unchanged: 1)
        }
        _ = try await selectHomeSource(platform, ifRevision: current.revision)
        return SettingsTransferGroupResult(domain: "music", group: "homeSource", applied: 1, touched: true)
    }
}
