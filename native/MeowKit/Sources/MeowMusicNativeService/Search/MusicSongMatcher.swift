// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import MeowDebug
import MeowMusicPlatform
import MeowStorage

public actor MusicSongMatcher {
    private let cacheDatabase: SQLiteDatabase
    private let songs: MusicSongService
    private let preferences: MusicPreferencesService
    private let catalog: MusicPlatformCatalog
    private let scope: String
    private var order: UInt64 = 0
    private var pending: [String: Task<MusicSongPage, Error>] = [:]
    private var closed = false
    public init(cacheDatabase: SQLiteDatabase, songs: MusicSongService, preferences: MusicPreferencesService,
                catalog: MusicPlatformCatalog, scope: String = "device") {
        self.cacheDatabase = cacheDatabase
        self.songs = songs
        self.preferences = preferences
        self.catalog = catalog
        self.scope = scope
    }

    public func discover(_ song: MusicSong, platforms: [MusicPlatformID], force: Bool = false) async throws -> [MusicSong] {
        guard !closed else { throw MusicServiceError.closed }
        guard let key = song.recording.lookupKey else { return [] }
        var result: [MusicSong] = []
        for platform in platforms where force || !song.sources.contains(where: { $0.platform == platform.rawValue }) {
            let query = MusicRecordingIdentity.normalize(song.title + " " + song.artistText)
            let previous = cacheDatabase.isAvailable
                ? try await cacheDatabase.read { try MusicSongMatchStore.observations($0, songID: song.songID) }
                : []
            if !force, let cached = previous.first(where: { $0.platform == platform.rawValue && $0.scope == .recording }) {
                let age = Date().timeIntervalSince1970 * 1000 - cached.checkedAt
                let ttl: Double = cached.outcome == .found ? 7 * 24 * 60 * 60 * 1000 : 24 * 60 * 60 * 1000
                if cached.failureCode == nil && [.found, .notFound].contains(cached.outcome) && age < ttl { continue }
            }
            let observation = begin(platform: platform.rawValue, query: query)
            let page: MusicSongPage
            do { page = try await search(platform: platform, query: query) }
            catch {
                let failure = MusicServiceError.sanitized(error)
                let failed = observation.result(.failed, checkedAt: Date().timeIntervalSince1970 * 1000, failure: failure)
                if cacheDatabase.isAvailable {
                    try await cacheDatabase.transaction { try MusicSongMatchStore.record($0, songID: song.songID, observation: failed, sourceKeys: []) }
                }
                if MusicSourceFailureClassifier.mayTryAnother(failure) || MusicSourceFailureClassifier.isContentFailure(failure) || failure == .verificationRequired || failure.isAuthenticationFailure {
                    DebugRuntime.logError(.musicPlayback, sub: "matcher", event: "discover.platform_failed", error: error)
                    continue
                }
                throw error
            }
            let latest = cacheDatabase.isAvailable
                ? try await cacheDatabase.read { try MusicSongMatchStore.observations($0, songID: song.songID) }
                : []
            if latest.contains(where: { $0.platform == platform.rawValue && $0.isNewer(than: observation) }) { continue }
            let policy = try await preferences.metadataPreferences()
            let adopted = try await songs.adoptSongs(page.items, authoritative: true, durable: false, metadataPolicy: policy)
            let matches = adopted.filter { $0.recording.lookupKey == key && $0.recording.matches(song.recording) }
            let keys = matches.flatMap { $0.sources.filter { $0.platform == platform.rawValue }.map(\.sourceKey) }
            if cacheDatabase.isAvailable {
                try await cacheDatabase.transaction { db in
                    try MusicSongMatchStore.record(db, songID: song.songID, observation: observation.result(keys.isEmpty ? .notFound : .found,
                        scope: .recording, checkedAt: Date().timeIntervalSince1970 * 1000), sourceKeys: keys)
                }
            }
            result.append(contentsOf: matches)
        }
        return result
    }

    @discardableResult
    public func recordSearchPage(_ page: MusicSongPage, observation: MusicSearchObservation) async throws -> [MusicSong] {
        guard !closed else { throw MusicServiceError.closed }
        let policy = try await preferences.metadataPreferences()
        let result = page.items.isEmpty ? [] : try await songs.adoptSongs(page.items, authoritative: true, metadataPolicy: policy)
        let found = Set(result.map(\.songID))
        let known = try await songs.songsMatchingQuery(observation.query)
        let checkedAt = Date().timeIntervalSince1970 * 1000
        var recordedIDs = Set<String>()
        var records: [(songID: String, observation: MusicSearchObservation, sourceKeys: [String])] = []
        for song in result + known {
            let isFound = found.contains(song.songID)
            let isDedicated = dedicated(observation, song: song)
            guard isFound || isDedicated else { continue }
            guard recordedIDs.insert(song.songID).inserted else { continue }
            let keys = isFound ? song.sources.filter { $0.platform == observation.platform }.map(\.sourceKey) : []
            let scope: MusicSearchObservation.Scope = isDedicated ? .recording : .page
            let outcome: MusicSearchObservation.Outcome = keys.isEmpty ? (scope == .recording ? .notFound : .incomplete) : .found
            let finished = observation.result(outcome, scope: scope, checkedAt: checkedAt)
            records.append((song.songID, finished, keys))
        }
        if cacheDatabase.isAvailable, !records.isEmpty {
            try await cacheDatabase.transaction { db in
                for entry in records {
                    try MusicSongMatchStore.record(db, songID: entry.songID, observation: entry.observation, sourceKeys: entry.sourceKeys)
                }
            }
        }
        return result
    }

    public func clear() throws {
        guard cacheDatabase.isAvailable else { return }
        try cacheDatabase.transactionSync { try MusicSongMatchStore.clear($0) }
    }

    private func search(platform: MusicPlatformID, query: String) async throws -> MusicSongPage {
        guard !closed else { throw MusicServiceError.closed }
        let key = MusicWireCodec.canonicalStrings([scope, platform.rawValue, query])
        if let task = pending[key] { return try await task.value }
        let catalog = self.catalog
        let task = Task { try await catalog.search(platform: platform, query: query) }
        pending[key] = task
        defer { pending.removeValue(forKey: key) }
        return try await task.value
    }

    public func close() async {
        closed = true
        for task in Array(pending.values) { _ = await task.result }
    }

    public func debugStats() throws -> DebugJSONValue {
        guard cacheDatabase.isAvailable else {
            return .object(["available": .bool(false), "songCount": .int(0), "storedBytes": .integer(0), "memorySongCount": .int(0)])
        }
        let stats = try cacheDatabase.readSync { try MusicSongMatchStore.stats($0) }
        return .object(["songCount": .int(stats.0), "storedBytes": .integer(stats.1), "memorySongCount": .int(0)])
    }

    private func begin(platform: String, query: String) -> MusicSearchObservation {
        order += 1
        let at = Date().timeIntervalSince1970 * 1000
        return .init(startedAt: at, order: order, checkedAt: at, platform: platform, query: query, scope: .recording, outcome: .incomplete)
    }

    private func dedicated(_ observation: MusicSearchObservation, song: MusicSong) -> Bool {
        observation.scope == .recording || observation.page == 1 &&
            MusicRecordingIdentity.normalize(observation.query) == MusicRecordingIdentity.normalize(song.title + " " + song.artistText)
    }
}
