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
    private var rateLimitedUntil: [MusicPlatformID: Date] = [:]
    private var closed = false
    private static let rateLimitCooldown: TimeInterval = 30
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
        guard let key = song.recording.lookupKey, song.recording.duration != nil else { return [] }
        var result: [MusicSong] = []
        for platform in platforms where force || !song.sources.contains(where: { $0.platform == platform.rawValue }) {
            if !force, let until = rateLimitedUntil[platform], until > Date() { continue }
            let query = MusicRecordingIdentity.normalize(song.title + " " + song.artistText)
            let previous = try cacheDatabase.readSync { try MusicSongMatchStore.observations($0, songID: song.songID) }
            if !force, previous.contains(where: {
                $0.platform == platform.rawValue && $0.scope == .recording && $0.failureCode == nil &&
                    Date().timeIntervalSince1970 * 1000 - $0.checkedAt < 30 * 24 * 60 * 60 * 1000
            }) { continue }
            let observation = begin(platform: platform.rawValue, query: query)
            let page: MusicSongPage
            do { page = try await search(platform: platform, query: query) }
            catch {
                let failure = MusicServiceError.sanitized(error)
                if failure == .rateLimited {
                    rateLimitedUntil[platform] = Date().addingTimeInterval(Self.rateLimitCooldown)
                }
                let failed = observation.result(.failed, checkedAt: Date().timeIntervalSince1970 * 1000, failure: failure)
                try cacheDatabase.transactionSync { try MusicSongMatchStore.record($0, songID: song.songID, observation: failed, sourceKeys: []) }
                if MusicSourceFailureClassifier.mayTryAnother(failure) || MusicSourceFailureClassifier.isContentFailure(failure) || failure == .verificationRequired || failure.isAuthenticationFailure {
                    DebugRuntime.logError(.musicPlayback, sub: "matcher", event: "discover.platform_failed", error: error)
                    continue
                }
                throw error
            }
            let latest = try cacheDatabase.readSync { try MusicSongMatchStore.observations($0, songID: song.songID) }
            if latest.contains(where: { $0.platform == platform.rawValue && $0.isNewer(than: observation) }) { continue }
            let adopted = try songs.adoptSongsSync(page.items, authoritative: true, durable: false, metadataPolicy: preferences.metadataPreferencesSync())
            let matches = adopted.filter { $0.recording.lookupKey == key && $0.recording.matches(song.recording) }
            let keys = matches.flatMap { $0.sources.filter { $0.platform == platform.rawValue }.map(\.sourceKey) }
            try cacheDatabase.transactionSync { db in
                try MusicSongMatchStore.record(db, songID: song.songID, observation: observation.result(keys.isEmpty ? .notFound : .found,
                    scope: .recording, checkedAt: Date().timeIntervalSince1970 * 1000), sourceKeys: keys)
            }
            result.append(contentsOf: matches)
        }
        return result
    }

    @discardableResult
    public func recordSearchPage(_ page: MusicSongPage, observation: MusicSearchObservation) throws -> [MusicSong] {
        guard !closed else { throw MusicServiceError.closed }
        let policy = try preferences.metadataPreferencesSync()
        var result: [MusicSong] = []
        for input in page.items {
            let matches = try songs.matchingSongs(input)
            let observations = try matches.flatMap { song in
                try cacheDatabase.readSync { try MusicSongMatchStore.observations($0, songID: song.songID) }
            }
            if observations.contains(where: { $0.platform == observation.platform && $0.isNewer(than: observation) }) {
                result += matches
                continue
            }
            result += try songs.adoptSongsSync([input], authoritative: true, metadataPolicy: policy)
        }
        let found = Set(result.map(\.songID))
        let known = try songs.songsMatchingQuery(observation.query)
        for song in result + known where found.contains(song.songID) || dedicated(observation, song: song) {
            let keys = found.contains(song.songID) ? song.sources.filter { $0.platform == observation.platform }.map(\.sourceKey) : []
            let scope: MusicSearchObservation.Scope = dedicated(observation, song: song) ? .recording : .page
            let outcome: MusicSearchObservation.Outcome = keys.isEmpty ? (scope == .recording ? .notFound : .incomplete) : .found
            let finished = observation.result(outcome, scope: scope, checkedAt: Date().timeIntervalSince1970 * 1000)
            try cacheDatabase.transactionSync { try MusicSongMatchStore.record($0, songID: song.songID, observation: finished, sourceKeys: keys) }
        }
        return result
    }

    private func recordSearchPage(_ page: MusicSongPage, observation: MusicSearchObservation, songID: String) throws {
        let song = try songs.readSongSync(songID)
        guard dedicated(observation, song: song) else { return }
        let previous = try cacheDatabase.readSync { try MusicSongMatchStore.observations($0, songID: songID) }
        guard !previous.contains(where: { $0.platform == observation.platform && $0.isNewer(than: observation) }) else { return }
        let matches = page.items.filter { song.recording.matches($0.recording) }
        let adopted = try songs.adoptSongsSync(matches, authoritative: true, metadataPolicy: preferences.metadataPreferencesSync())
        let keys = adopted.flatMap { $0.sources.filter { $0.platform == observation.platform }.map(\.sourceKey) }
        let current = observation.result(keys.isEmpty ? .notFound : .found, scope: .recording)
        try cacheDatabase.transactionSync { try MusicSongMatchStore.record($0, songID: songID, observation: current, sourceKeys: keys) }
    }

    public func observeSearchPages(_ pages: [MusicSongPage], references: [MusicReference]) throws {
        guard !closed else { throw MusicServiceError.closed }
        for page in pages {
            guard let observation = page.observation else { continue }
            for reference in references {
                try recordSearchPage(page, observation: observation, songID: reference.id)
            }
        }
    }

    public func clear() throws {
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
