// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import MeowMusicPlatform
import MeowStorage
import Synchronization

/// Mutable song facts live in SQLite or the bounded LRU temporary pool guarded by a mutex;
/// reads execute concurrently on `dataDatabase.read` while mutations run on `dataDatabase.write`.
public final class MusicSongService: @unchecked Sendable {
    private struct TemporaryPool {
        static let capacity = 2_048
        var songs: [String: MusicSong] = [:]
        var sourceOwners: [String: String] = [:]
        var lastAccess: [String: UInt64] = [:]
        var accessClock: UInt64 = 0
        var pinnedIDs: Set<String> = []
        var failedImages: [String: Set<URL>] = [:]
        var closed = false

        mutating func touch(_ id: String) {
            accessClock &+= 1
            lastAccess[id] = accessClock
        }

        mutating func set(_ song: MusicSong) {
            let id = song.songID
            if let existing = songs[id] {
                for source in existing.sources where !song.sources.contains(where: { $0.sourceKey == source.sourceKey }) {
                    if sourceOwners[source.sourceKey] == id { sourceOwners.removeValue(forKey: source.sourceKey) }
                }
            }
            songs[id] = song
            for source in song.sources { sourceOwners[source.sourceKey] = id }
            touch(id)
        }

        mutating func remove(_ id: String) {
            guard let song = songs.removeValue(forKey: id) else {
                lastAccess.removeValue(forKey: id)
                return
            }
            lastAccess.removeValue(forKey: id)
            for source in song.sources where sourceOwners[source.sourceKey] == id {
                sourceOwners.removeValue(forKey: source.sourceKey)
            }
        }

        mutating func evictIfNeeded(protected: Set<String>) {
            guard songs.count > Self.capacity else { return }
            let overflow = songs.count - Self.capacity
            let keep = protected.union(pinnedIDs)
            var candidates = songs.keys.filter { !keep.contains($0) }
            if candidates.isEmpty { return }
            candidates.sort { (lastAccess[$0] ?? 0) < (lastAccess[$1] ?? 0) }
            for id in candidates.prefix(overflow) {
                remove(id)
            }
        }

        mutating func removeAll() {
            songs.removeAll()
            sourceOwners.removeAll()
            lastAccess.removeAll()
            pinnedIDs.removeAll()
            failedImages.removeAll()
        }
    }

    private struct TemporaryUndoLog {
        var previousSongs: [String: MusicSong?] = [:]
        var previousLastAccess: [String: UInt64?] = [:]
        var previousOwners: [String: String?] = [:]

        mutating func captureSong(_ id: String, from pool: TemporaryPool) {
            if previousSongs[id] == nil {
                previousSongs[id] = .some(pool.songs[id])
                previousLastAccess[id] = .some(pool.lastAccess[id])
            }
        }

        mutating func captureOwner(_ sourceKey: String, from pool: TemporaryPool) {
            if previousOwners[sourceKey] == nil {
                previousOwners[sourceKey] = .some(pool.sourceOwners[sourceKey])
            }
        }

        func apply(to pool: inout TemporaryPool) {
            for (id, value) in previousSongs {
                if let value { pool.songs[id] = value }
                else { pool.songs.removeValue(forKey: id) }
            }
            for (id, value) in previousLastAccess {
                if let value { pool.lastAccess[id] = value }
                else { pool.lastAccess.removeValue(forKey: id) }
            }
            for (key, value) in previousOwners {
                if let value { pool.sourceOwners[key] = value }
                else { pool.sourceOwners.removeValue(forKey: key) }
            }
        }
    }

    public let dataDatabase: SQLiteDatabase
    public let runID = UUID().uuidString.lowercased()
    private let temporaryPool = Mutex<TemporaryPool>(TemporaryPool())
    private let scope: String
    private let observers = Mutex<(closed: Bool, items: [UUID: AsyncStream<Set<String>>.Continuation])>((false, [:]))

    public init(dataDatabase: SQLiteDatabase, scope: String = "device") {
        self.dataDatabase = dataDatabase
        self.scope = scope
    }

    public func updatePinnedSongIDs(_ ids: Set<String>) {
        temporaryPool.withLock { pool in
            pool.pinnedIDs = ids
        }
    }

    public func readSong(_ id: String) async throws -> MusicSong {
        guard let song = try await readSongs([id])[id] else { throw MusicServiceError.notFound }
        return song
    }

    func readSongSync(_ id: String) throws -> MusicSong {
        guard let song = try readSongsSync([id])[id] else { throw MusicServiceError.notFound }
        return song
    }

    public func readSongs(_ ids: Set<String>) async throws -> [String: MusicSong] {
        try await dataDatabase.read { [self] db in try readSongs(db, ids: ids) }
    }

    func readSongsSync(_ ids: Set<String>) throws -> [String: MusicSong] {
        try dataDatabase.readSync { db in try readSongs(db, ids: ids) }
    }

    private func readSongs(_ db: SQLiteConnection, ids: Set<String>) throws -> [String: MusicSong] {
        try temporaryPool.withLock { guard !$0.closed else { throw MusicServiceError.closed } }
        var rows = try MusicSongStore.readSongs(db, ids: ids)
        let missing = ids.filter { rows[$0] == nil }
        if !missing.isEmpty {
            try temporaryPool.withLock { pool in
                guard !pool.closed else { throw MusicServiceError.closed }
                for id in missing {
                    if let song = pool.songs[id] {
                        pool.touch(id)
                        rows[id] = song
                    }
                }
            }
        }
        return rows
    }

    public func repositoryTracks(songIDs: Set<String>) async throws -> [String: MusicSong] { try await readSongs(songIDs) }

    public func filterPersistedSongIDs(_ db: SQLiteConnection, ids: Set<String>) throws -> Set<String> {
        try MusicSongStore.filterPersistedSongIDs(db, ids: ids)
    }

    func matchingSongs(_ song: MusicSong) async throws -> [MusicSong] {
        try await dataDatabase.read { [self] db in
            let tempSnapshot = try temporaryPool.withLock { pool -> (songs: [String: MusicSong], owners: [String: String]) in
                guard !pool.closed else { throw MusicServiceError.closed }
                return (pool.songs, pool.sourceOwners)
            }
            var ids = Set<String>()
            for source in song.sources {
                if let id = tempSnapshot.owners[source.sourceKey] { ids.insert(id) }
                if let id = try db.queryOne("SELECT song_id FROM music_song_sources WHERE source_key=?", [.text(source.sourceKey)], map: { try $0.text(0) }) { ids.insert(id) }
            }
            if ids.isEmpty, let key = song.recording.lookupKey {
                ids.formUnion(try db.query("SELECT song_id FROM music_songs WHERE match_key=?", [.text(key)]) { try $0.text(0) })
                ids.formUnion(tempSnapshot.songs.values.filter { $0.recording.lookupKey == key }.map(\.songID))
            }
            return try ids.sorted().compactMap { id in
                guard let existing = try MusicSongStore.read(db, id: id) ?? tempSnapshot.songs[id] else { throw MusicServiceError.corruptStorage }
                return song.sources.contains(where: { incoming in existing.sources.contains { $0.sourceKey == incoming.sourceKey } }) || existing.recording.matches(song.recording) ? existing : nil
            }
        }
    }

    func songsMatchingQuery(_ query: String) async throws -> [MusicSong] {
        try await dataDatabase.read { [self] db in
            let tempSongs = try temporaryPool.withLock { pool -> [MusicSong] in
                guard !pool.closed else { throw MusicServiceError.closed }
                return Array(pool.songs.values)
            }
            let normalized = MusicRecordingIdentity.normalize(query)
            let ids = try db.query("SELECT song_id FROM music_songs WHERE search_query=?", [.text(normalized)]) { try $0.text(0) }
            let saved = try MusicSongStore.readSongs(db, ids: Set(ids))
            return Array(saved.values) + tempSongs.filter { MusicRecordingIdentity.normalize($0.title + " " + $0.artistText) == normalized }
        }
    }

    @discardableResult
    public func adoptSongs(_ input: [MusicSong], authoritative: Bool = false, durable: Bool = false,
                           metadataPolicy: MusicMetadataPreferences) async throws -> [MusicSong] {
        try await dataDatabase.write { [self] db in try adoptSongs(db, input: input, authoritative: authoritative, durable: durable, metadataPolicy: metadataPolicy) }
    }

    @discardableResult
    func adoptSongsSync(_ input: [MusicSong], authoritative: Bool = false, durable: Bool = false,
                           metadataPolicy: MusicMetadataPreferences) throws -> [MusicSong] {
        try dataDatabase.writeSync { db in try adoptSongs(db, input: input, authoritative: authoritative, durable: durable, metadataPolicy: metadataPolicy) }
    }

    private func adoptSongs(_ db: SQLiteConnection, input: [MusicSong], authoritative: Bool, durable: Bool,
                            metadataPolicy: MusicMetadataPreferences) throws -> [MusicSong] {
        try temporaryPool.withLock { guard !$0.closed else { throw MusicServiceError.closed } }
        var undo = TemporaryUndoLog()
        do {
            let rows = try SQLiteDatabase.transaction(db, commit: { try $0() }) {
                try adoptInTransaction($0, songs: input, authoritative: authoritative, durable: durable, metadataPolicy: metadataPolicy, undo: &undo)
            }
            try didCommit(db, ids: Set(rows.map(\.songID)))
            return rows
        } catch {
            temporaryPool.withLock { pool in undo.apply(to: &pool) }
            throw error
        }
    }

    public func adoptInTransaction(_ db: SQLiteConnection, songs input: [MusicSong], authoritative: Bool = false,
                                   durable: Bool = false, metadataPolicy: MusicMetadataPreferences) throws -> [MusicSong] {
        var undo = TemporaryUndoLog()
        return try adoptInTransaction(db, songs: input, authoritative: authoritative, durable: durable, metadataPolicy: metadataPolicy, undo: &undo)
    }

    private func adoptInTransaction(_ db: SQLiteConnection, songs input: [MusicSong], authoritative: Bool,
                                    durable: Bool, metadataPolicy: MusicMetadataPreferences,
                                    undo: inout TemporaryUndoLog) throws -> [MusicSong] {
        try temporaryPool.withLock { guard !$0.closed else { throw MusicServiceError.closed } }
        guard db.isInTransaction else { throw MusicServiceError.storageConflict }
        var accepted: [String: MusicSong] = [:]
        var owners = temporaryPool.withLock { $0.sourceOwners }
        let explicitIDs = Set(input.compactMap { $0.songID.isEmpty ? nil : $0.songID })
        var persistedIDs = explicitIDs.isEmpty ? Set<String>() : try MusicSongStore.filterPersistedSongIDs(db, ids: explicitIDs)
        func existing(_ id: String) throws -> MusicSong? {
            if let song = accepted[id] { return song }
            if let song = try MusicSongStore.read(db, id: id) {
                persistedIDs.insert(id)
                return song
            }
            return temporaryPool.withLock { pool in
                guard let song = pool.songs[id] else { return nil }
                pool.touch(id)
                return song
            }
        }
        var result: [MusicSong] = []
        for proposed in input {
            for source in proposed.sources where owners[source.sourceKey] == nil {
                owners[source.sourceKey] = try db.queryOne("SELECT song_id FROM music_song_sources WHERE source_key=?", [.text(source.sourceKey)]) { try $0.text(0) }
            }
            let sourceOwners = Set(proposed.sources.compactMap { owners[$0.sourceKey] })
            guard sourceOwners.count <= 1 else { throw MusicServiceError.songIDConflict }
            let known = sourceOwners.first
            let explicit = proposed.songID.isEmpty ? nil : try existing(proposed.songID)
            var id = known ?? explicit?.songID
            if id == nil, let key = proposed.recording.lookupKey {
                let indexed = try db.query("SELECT song_id FROM music_songs WHERE match_key=? ORDER BY song_id", [.text(key)]) { try $0.text(0) }
                var sourceMatches = Set<String>()
                for source in proposed.sources {
                    for (column, field) in [("songmid", "songmid"), ("mid", "mid"), ("native_id", "id"), ("hash", "hash")] {
                        let value = MusicWireCodec.exactID(MusicWireCodec.field(field, in: source.musicInfo))
                        guard !value.isEmpty else { continue }
                        sourceMatches.formUnion(try db.query("SELECT song_id FROM music_song_sources WHERE platform=? AND \(column)=?", [.text(source.platform), .text(value)]) { try $0.text(0) })
                    }
                }
                let persistedCandidates = Set(indexed).union(sourceMatches)
                let tempMatches = temporaryPool.withLock { $0.songs.values.filter { $0.recording.lookupKey == key }.map(\.songID) }
                let candidates = persistedCandidates.union(tempMatches)
                    .union(accepted.values.filter { $0.recording.lookupKey == key }.map(\.songID))
                let matches = try candidates.sorted().filter { candidate in
                    guard let song = try existing(candidate) else { return false }
                    return song.recording.matches(proposed.recording)
                }
                if matches.count == 1 { id = matches[0] }
            }
            let songID = id ?? UUID().uuidString.lowercased()
            let previous = try existing(songID)
            var merged = previous ?? proposed
            merged.songID = songID
            merged.occurrenceID = nil
            merged.sourcePosition = nil
            do {
                let primaryUpdates = authoritative && previous?.sources.first?.sourceKey == proposed.sources.first?.sourceKey
                if previous == nil || (primaryUpdates && !proposed.title.isEmpty) || merged.title.isEmpty { merged.title = MusicWireCodec.durableString(proposed.title) }
                if previous == nil || (primaryUpdates && !proposed.artistText.isEmpty) || merged.artistText.isEmpty { merged.artistText = MusicWireCodec.durableString(proposed.artistText) }
                if previous == nil || (primaryUpdates && !proposed.album.isEmpty) || merged.album.isEmpty { merged.album = MusicWireCodec.durableString(proposed.album) }
                if previous == nil || (primaryUpdates && !proposed.artists.isEmpty) || merged.artists.isEmpty { merged.artists = proposed.artists.map(MusicWireCodec.durableString) }
                if previous == nil || (primaryUpdates && proposed.durationSeconds > 0) || merged.durationSeconds <= 0 { merged.durationSeconds = proposed.durationSeconds }
                for var source in proposed.sources where owners[source.sourceKey] == nil || owners[source.sourceKey] == songID {
                    source.musicInfo = MusicWireCodec.durableTree(source.musicInfo)
                    source.extras = source.extras.map(MusicWireCodec.durableTree)
                    if let index = merged.sources.firstIndex(where: { $0.sourceKey == source.sourceKey }) {
                        if authoritative && !proposed.title.isEmpty { merged.sources[index] = source }
                        else {
                            merged.sources[index].musicInfo = MusicWireCodec.mergeObjectTrees(merged.sources[index].musicInfo, adding: source.musicInfo)!
                            merged.sources[index].extras = MusicWireCodec.mergeObjectTrees(merged.sources[index].extras, adding: source.extras)
                        }
                    } else { merged.sources.append(source) }
                }
            }
            if merged.sources.count > 1 { merged.sources = [merged.sources[0]] + merged.sources.dropFirst().sorted { $0.sourceKey < $1.sourceKey } }
            if merged.baselineDuration == nil { merged.baselineDuration = proposed.recording.duration }
            let failed = temporaryPool.withLock { $0.failedImages[songID] ?? [] }
            projectArtwork(&merged, policy: metadataPolicy, failedURLs: failed, force: false)
            if durable || persistedIDs.contains(songID) {
                try MusicSongStore.upsert(db, song: merged)
                persistedIDs.insert(songID)
            } else {
                temporaryPool.withLock { pool in
                    undo.captureSong(songID, from: pool)
                    if let existingTemp = pool.songs[songID] {
                        for source in existingTemp.sources { undo.captureOwner(source.sourceKey, from: pool) }
                    }
                    for source in merged.sources { undo.captureOwner(source.sourceKey, from: pool) }
                    pool.set(merged)
                }
            }
            for source in merged.sources { owners[source.sourceKey] = songID }
            accepted[songID] = merged
            var projected = merged
            projected.sourcePosition = proposed.sourcePosition
            projected.occurrenceID = proposed.occurrenceID
            result.append(projected)
        }
        let needsEviction = temporaryPool.withLock { $0.songs.count > TemporaryPool.capacity }
        if needsEviction {
            let queueSongIDs = Set(try db.query("SELECT DISTINCT song_id FROM music_queue_entries WHERE scope=?", [.text(scope)]) { try $0.text(0) })
            let protected = Set(accepted.keys).union(queueSongIDs)
            temporaryPool.withLock { pool in
                guard pool.songs.count > TemporaryPool.capacity else { return }
                let overflow = pool.songs.count - TemporaryPool.capacity
                let keep = protected.union(pool.pinnedIDs)
                var candidates = pool.songs.keys.filter { !keep.contains($0) }
                guard !candidates.isEmpty else { return }
                candidates.sort { (pool.lastAccess[$0] ?? 0) < (pool.lastAccess[$1] ?? 0) }
                for evictedID in candidates.prefix(overflow) {
                    undo.captureSong(evictedID, from: pool)
                    if let song = pool.songs[evictedID] {
                        for source in song.sources { undo.captureOwner(source.sourceKey, from: pool) }
                    }
                    pool.remove(evictedID)
                }
            }
        }
        return result
    }

    func didCommit(_ db: SQLiteConnection, ids: Set<String>) throws {
        let persisted = try MusicSongStore.filterPersistedSongIDs(db, ids: ids)
        if !persisted.isEmpty {
            temporaryPool.withLock { pool in
                for id in persisted { pool.remove(id) }
            }
        }
        notifyObservers(ids)
    }

    private func projectArtwork(_ song: inout MusicSong, policy: MusicMetadataPreferences, failedURLs: Set<URL>, force: Bool) {
        let available = song.sources.filter { source in
            MusicPlatformID(rawValue: source.platform).map(policy.enabledPlatforms.contains) == true &&
                MusicArtworkURL.normalized(source.text("img")).map { !failedURLs.contains($0) } == true
        }
        let retained = force ? nil : available.first { $0.sourceKey == song.artworkSourceKey }
        let selected = retained ?? policy.platforms.lazy.compactMap { platform in available.first { $0.platform == platform.rawValue } }.first
        song.artworkSourceKey = selected?.sourceKey
        song.coverURL = selected.flatMap { MusicArtworkURL.normalized(MusicWireCodec.durableString($0.text("img"))) }
    }

    public func reprojectArtwork(metadataPolicy: MusicMetadataPreferences) async throws {
        try await dataDatabase.write { [self] db in try reprojectArtwork(db, metadataPolicy: metadataPolicy) }
    }

    func reprojectArtworkSync(metadataPolicy: MusicMetadataPreferences) throws {
        try dataDatabase.writeSync { db in try reprojectArtwork(db, metadataPolicy: metadataPolicy) }
    }

    private func reprojectArtwork(_ db: SQLiteConnection, metadataPolicy: MusicMetadataPreferences) throws {
        let (tempKeys, failedBySong) = try temporaryPool.withLock { pool -> (Set<String>, [String: Set<URL>]) in
            guard !pool.closed else { throw MusicServiceError.closed }
            return (Set(pool.songs.keys), pool.failedImages)
        }
        let persistedIDs = Set(try db.query("SELECT song_id FROM music_songs") { try $0.text(0) })
        let persistedSongs = persistedIDs.isEmpty ? [:] : try MusicSongStore.readSongs(db, ids: persistedIDs)
        var updated: [String: MusicSong] = [:]
        var changedIDs = Set<String>()
        try SQLiteDatabase.transaction(db, commit: { try $0() }) { db in
            for id in persistedIDs.union(tempKeys) {
                let tempSong = temporaryPool.withLock { $0.songs[id] }
                guard var song = persistedSongs[id] ?? tempSong else { throw MusicServiceError.notFound }
                let oldCover = song.coverURL
                let oldSourceKey = song.artworkSourceKey
                projectArtwork(&song, policy: metadataPolicy, failedURLs: failedBySong[id] ?? [], force: true)
                if song.coverURL != oldCover || song.artworkSourceKey != oldSourceKey {
                    changedIDs.insert(id)
                    if persistedSongs[id] != nil {
                        try MusicSongStore.updateArtwork(db, songID: id, coverURL: song.coverURL, sourceKey: song.artworkSourceKey)
                    } else {
                        updated[id] = song
                    }
                }
            }
        }
        if !updated.isEmpty {
            temporaryPool.withLock { pool in
                for (_, song) in updated where pool.songs[song.songID] != nil {
                    pool.set(song)
                }
            }
        }
        if !changedIDs.isEmpty {
            notifyObservers(changedIDs)
        }
    }

    public func failedArtwork(songID: String, url: URL) async throws -> URL? {
        try await dataDatabase.write { [self] db in
            let tempSong = try temporaryPool.withLock { pool -> MusicSong? in
                guard !pool.closed else { throw MusicServiceError.closed }
                return pool.songs[songID]
            }
            guard var song = try MusicSongStore.read(db, id: songID) ?? tempSong else { throw MusicServiceError.notFound }
            guard song.coverURL == url else { return song.coverURL }
            let failed = temporaryPool.withLock { pool -> Set<URL> in
                pool.failedImages[songID, default: []].insert(url)
                return pool.failedImages[songID] ?? []
            }
            projectArtwork(&song, policy: try MusicPreferencesService.readMetadata(db, scope: scope), failedURLs: failed, force: true)
            try saveArtwork(db, song: song)
            return song.coverURL
        }
    }

    public func succeededArtwork(songID: String, url: URL) async throws {
        try await dataDatabase.write { [self] db in
            let tempSong = try temporaryPool.withLock { pool -> MusicSong? in
                guard !pool.closed else { throw MusicServiceError.closed }
                _ = pool.failedImages[songID]?.remove(url)
                return pool.songs[songID]
            }
            guard var song = try MusicSongStore.read(db, id: songID) ?? tempSong else { throw MusicServiceError.notFound }
            guard song.coverURL != url, song.sources.contains(where: { MusicArtworkURL.normalized($0.text("img")) == url }) else { return }
            song.coverURL = url
            song.artworkSourceKey = song.sources.first { MusicArtworkURL.normalized($0.text("img")) == url }?.sourceKey
            try saveArtwork(db, song: song)
        }
    }

    /// Backfills missing/zero track duration from decoded playback media and propagates to observers.
    public func recordMeasuredDuration(songID: String, durationSeconds: Double) async throws {
        guard durationSeconds.isFinite, durationSeconds > 0 else { return }
        try await dataDatabase.write { [self] db in
            let tempSong = try temporaryPool.withLock { pool -> MusicSong? in
                guard !pool.closed else { throw MusicServiceError.closed }
                return pool.songs[songID]
            }
            guard var song = try MusicSongStore.read(db, id: songID) ?? tempSong else { return }
            guard song.durationSeconds <= 0 else { return }
            song.durationSeconds = durationSeconds
            if song.baselineDuration == nil { song.baselineDuration = durationSeconds }
            let updatedTemp = temporaryPool.withLock { pool -> Bool in
                guard pool.songs[songID] != nil else { return false }
                pool.set(song)
                return true
            }
            if !updatedTemp {
                try SQLiteDatabase.transaction(db, commit: { try $0() }) {
                    try MusicSongStore.updateDuration($0, songID: songID, duration: durationSeconds)
                }
            }
            notifyObservers([songID])
        }
    }

    /// Promotes any in-memory temporary songs referenced by `ids` into durable `music_songs` inside an open write lane.
    func persistTemporaryInTransaction(_ db: SQLiteConnection, ids: Set<String>) throws {
        let targets = try temporaryPool.withLock { pool -> [MusicSong] in
            guard !pool.closed else { throw MusicServiceError.closed }
            return ids.compactMap { pool.songs[$0] }
        }
        guard db.isInTransaction else { throw MusicServiceError.storageConflict }
        guard !targets.isEmpty else { return }
        for song in targets {
            try MusicSongStore.upsert(db, song: song)
        }
    }

    func persistTemporarySync(ids: Set<String>) throws {
        guard !ids.isEmpty else { return }
        try dataDatabase.writeSync { db in
            let targets = try temporaryPool.withLock { pool -> [MusicSong] in
                guard !pool.closed else { throw MusicServiceError.closed }
                return ids.compactMap { pool.songs[$0] }
            }
            guard !targets.isEmpty else { return }
            try SQLiteDatabase.transaction(db, commit: { try $0() }) { tx in
                for song in targets {
                    try MusicSongStore.upsert(tx, song: song)
                }
            }
            try didCommit(db, ids: Set(targets.map(\.songID)))
        }
    }

    private func saveArtwork(_ db: SQLiteConnection, song: MusicSong) throws {
        let updatedTemp = temporaryPool.withLock { pool -> Bool in
            guard pool.songs[song.songID] != nil else { return false }
            pool.set(song)
            return true
        }
        if !updatedTemp {
            try SQLiteDatabase.transaction(db, commit: { try $0() }) {
                try MusicSongStore.updateArtwork($0, songID: song.songID, coverURL: song.coverURL, sourceKey: song.artworkSourceKey)
            }
        }
        notifyObservers([song.songID])
    }

    private func notifyObservers(_ ids: Set<String>) {
        let active = observers.withLock { Array($0.items.values) }
        for observer in active { observer.yield(ids) }
    }

    public func songChanges() -> AsyncStream<Set<String>> {
        let id = UUID()
        let stream = AsyncStream<Set<String>>.makeStream()
        stream.continuation.onTermination = { [weak self] _ in
            self?.observers.withLock { _ = $0.items.removeValue(forKey: id) }
        }
        let closed = observers.withLock { state in
            guard !state.closed else { return true }
            state.items[id] = stream.continuation
            return false
        }
        if closed { stream.continuation.finish() }
        return stream.stream
    }

    public func close() async throws {
        let retireInMemoryState: @Sendable () -> Void = { [self] in
            temporaryPool.withLock { pool in
                pool.closed = true
                pool.removeAll()
            }
            let active = observers.withLock { state -> [AsyncStream<Set<String>>.Continuation] in
                state.closed = true
                let list = Array(state.items.values)
                state.items.removeAll()
                return list
            }
            for observer in active { observer.finish() }
        }
        guard dataDatabase.isAvailable else {
            retireInMemoryState()
            return
        }
        try await dataDatabase.write { _ in retireInMemoryState() }
    }
}
