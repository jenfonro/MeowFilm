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

    private enum PlatformDiscoveryOutcome: Sendable {
        case succeeded(index: Int, platform: MusicPlatformID, observation: MusicSearchObservation, page: MusicSongPage)
        case failed(index: Int, observation: MusicSearchObservation)
        var index: Int {
            switch self {
            case .succeeded(let index, _, _, _), .failed(let index, _): return index
            }
        }
    }

    public func discover(_ song: MusicSong, platforms: [MusicPlatformID], force: Bool = false) async throws -> [MusicSong] {
        guard !closed else { throw MusicServiceError.closed }
        guard let key = song.recording.lookupKey else { return [] }
        let query = MusicRecordingIdentity.normalize(song.title + " " + song.artistText)
        let songID = song.songID
        let previous = cacheDatabase.isAvailable
            ? try await cacheDatabase.read { try MusicSongMatchStore.observations($0, songID: songID) }
            : []
        guard !closed else { throw MusicServiceError.closed }
        let now = Date().timeIntervalSince1970 * 1000
        var seenPlatforms = Set<MusicPlatformID>()
        var targetPlatforms: [MusicPlatformID] = []
        for platform in platforms {
            guard seenPlatforms.insert(platform).inserted else { continue }
            guard force || !song.sources.contains(where: { $0.platform == platform.rawValue }) else { continue }
            if !force, let cached = previous.first(where: { $0.platform == platform.rawValue && $0.scope == .recording }) {
                let age = now - cached.checkedAt
                let ttl: Double = cached.outcome == .found ? 7 * 24 * 60 * 60 * 1000 : 24 * 60 * 60 * 1000
                if cached.failureCode == nil && [.found, .notFound].contains(cached.outcome) && age < ttl { continue }
            }
            targetPlatforms.append(platform)
        }
        guard !targetPlatforms.isEmpty else { return [] }
        let jobs: [(index: Int, platform: MusicPlatformID, observation: MusicSearchObservation)] = targetPlatforms.enumerated().map { index, platform in
            (index, platform, begin(platform: platform.rawValue, query: query))
        }
        var outcomes: [PlatformDiscoveryOutcome] = []
        outcomes.reserveCapacity(jobs.count)
        try await withThrowingTaskGroup(of: PlatformDiscoveryOutcome.self) { group in
            var nextIndex = 0
            var inFlight = 0
            while nextIndex < jobs.count || inFlight > 0 {
                while inFlight < 4 && nextIndex < jobs.count {
                    try Task.checkCancellation()
                    let job = jobs[nextIndex]
                    nextIndex += 1
                    inFlight += 1
                    group.addTask {
                        do {
                            let page = try await self.search(platform: job.platform, query: query)
                            return .succeeded(index: job.index, platform: job.platform, observation: job.observation, page: page)
                        } catch {
                            if error is CancellationError { throw error }
                            let failure = MusicServiceError.sanitized(error)
                            if MusicSourceFailureClassifier.mayTryAnother(failure) || MusicSourceFailureClassifier.isContentFailure(failure) || failure == .verificationRequired || failure.isAuthenticationFailure {
                                DebugRuntime.logError(.musicPlayback, sub: "matcher", event: "discover.platform_failed", error: error)
                                let failed = job.observation.result(.failed, checkedAt: Date().timeIntervalSince1970 * 1000, failure: failure)
                                return .failed(index: job.index, observation: failed)
                            }
                            throw error
                        }
                    }
                }
                if let outcome = try await group.next() {
                    inFlight -= 1
                    outcomes.append(outcome)
                } else {
                    break
                }
            }
        }
        guard !closed else { throw MusicServiceError.closed }
        outcomes.sort { $0.index < $1.index }
        let hasSucceeded = outcomes.contains {
            if case .succeeded = $0 { return true }
            return false
        }
        let latest = (hasSucceeded && cacheDatabase.isAvailable)
            ? try await cacheDatabase.read { try MusicSongMatchStore.observations($0, songID: songID) }
            : []
        guard !closed else { throw MusicServiceError.closed }
        var allItems: [MusicSong] = []
        var slices: [(platform: MusicPlatformID, observation: MusicSearchObservation, range: Range<Int>)] = []
        var recordsToPersist: [(observation: MusicSearchObservation, sourceKeys: [String])] = []
        for outcome in outcomes {
            switch outcome {
            case .failed(_, let failedObservation):
                recordsToPersist.append((failedObservation, []))
            case .succeeded(_, let platform, let observation, let page):
                if latest.contains(where: { $0.platform == platform.rawValue && $0.isNewer(than: observation) }) { continue }
                let start = allItems.count
                allItems.append(contentsOf: page.items)
                slices.append((platform, observation, start..<allItems.count))
            }
        }
        var result: [MusicSong] = []
        if !slices.isEmpty {
            let adopted: [MusicSong]
            if allItems.isEmpty {
                adopted = []
            } else {
                let policy = try await preferences.metadataPreferences()
                adopted = try await songs.adoptSongs(allItems, authoritative: true, durable: false, metadataPolicy: policy)
            }
            let checkedAt = Date().timeIntervalSince1970 * 1000
            for slice in slices {
                let sliceAdopted = adopted[slice.range]
                let matches = sliceAdopted.filter { $0.recording.lookupKey == key && $0.recording.matches(song.recording) }
                let keys = matches.flatMap { $0.sources.filter { $0.platform == slice.platform.rawValue }.map(\.sourceKey) }
                let finished = slice.observation.result(keys.isEmpty ? .notFound : .found, scope: .recording, checkedAt: checkedAt)
                recordsToPersist.append((finished, keys))
                result.append(contentsOf: matches)
            }
        }
        if cacheDatabase.isAvailable && !recordsToPersist.isEmpty {
            let batch = recordsToPersist
            try await cacheDatabase.transaction { db in
                for entry in batch {
                    try MusicSongMatchStore.record(db, songID: songID, observation: entry.observation, sourceKeys: entry.sourceKeys)
                }
            }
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
