// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import MeowMusicPlatform
import MeowStorage
import Synchronization

/// Mutable song facts and observers are confined to the borrowed database write lane.
public final class MusicSongService: @unchecked Sendable {
    public let dataDatabase: SQLiteDatabase
    public let runID = UUID().uuidString.lowercased()
    private var temporary: [String: MusicSong] = [:]
    private var tempSourceOwners: [String: String] = [:]
    private var failedImages: [String: Set<URL>] = [:]
    private let scope: String
    private var closed = false
    private let observers = Mutex<(closed: Bool, items: [UUID: AsyncStream<Set<String>>.Continuation])>((false, [:]))

    public init(dataDatabase: SQLiteDatabase, scope: String = "device") {
        self.dataDatabase = dataDatabase
        self.scope = scope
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
        try await dataDatabase.write { [self] db in try readSongs(db, ids: ids) }
    }

    func readSongsSync(_ ids: Set<String>) throws -> [String: MusicSong] {
        try dataDatabase.writeSync { db in try readSongs(db, ids: ids) }
    }

    private func readSongs(_ db: SQLiteConnection, ids: Set<String>) throws -> [String: MusicSong] {
        guard !closed else { throw MusicServiceError.closed }
        var rows = try MusicSongStore.readSongs(db, ids: ids)
        for id in ids where rows[id] == nil { rows[id] = temporary[id] }
        return rows
    }

    public func repositoryTracks(songIDs: Set<String>) async throws -> [String: MusicSong] { try await readSongs(songIDs) }

    public func filterPersistedSongIDs(_ db: SQLiteConnection, ids: Set<String>) throws -> Set<String> {
        try MusicSongStore.filterPersistedSongIDs(db, ids: ids)
    }

    func matchingSongs(_ song: MusicSong) throws -> [MusicSong] {
        try dataDatabase.writeSync { db in
            guard !closed else { throw MusicServiceError.closed }
            var ids = Set<String>()
            for source in song.sources {
                if let id = tempSourceOwners[source.sourceKey] { ids.insert(id) }
                if let id = try db.queryOne("SELECT song_id FROM music_song_sources WHERE source_key=?", [.text(source.sourceKey)], map: { try $0.text(0) }) { ids.insert(id) }
            }
            if ids.isEmpty, let key = song.recording.lookupKey {
                ids.formUnion(try db.query("SELECT song_id FROM music_songs WHERE match_key=?", [.text(key)]) { try $0.text(0) })
                ids.formUnion(temporary.values.filter { $0.recording.lookupKey == key }.map(\.songID))
            }
            return try ids.sorted().compactMap { id in
                guard let existing = try MusicSongStore.read(db, id: id) ?? temporary[id] else { throw MusicServiceError.corruptStorage }
                return song.sources.contains(where: { incoming in existing.sources.contains { $0.sourceKey == incoming.sourceKey } }) || existing.recording.matches(song.recording) ? existing : nil
            }
        }
    }

    func songsMatchingQuery(_ query: String) throws -> [MusicSong] {
        try dataDatabase.writeSync { db in
            guard !closed else { throw MusicServiceError.closed }
            let normalized = MusicRecordingIdentity.normalize(query)
            let ids = try db.query("SELECT song_id FROM music_songs WHERE search_query=?", [.text(normalized)]) { try $0.text(0) }
            let saved = try MusicSongStore.readSongs(db, ids: Set(ids))
            return Array(saved.values) + temporary.values.filter { MusicRecordingIdentity.normalize($0.title + " " + $0.artistText) == normalized }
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
        guard !closed else { throw MusicServiceError.closed }
        let oldTemporary = temporary, oldOwners = tempSourceOwners
        do {
            let rows = try SQLiteDatabase.transaction(db, commit: { try $0() }) {
                try adoptInTransaction($0, songs: input, authoritative: authoritative, durable: durable, metadataPolicy: metadataPolicy)
            }
            try didCommit(db, ids: Set(rows.map(\.songID)))
            return rows
        } catch {
            temporary = oldTemporary
            tempSourceOwners = oldOwners
            throw error
        }
    }

    public func adoptInTransaction(_ db: SQLiteConnection, songs input: [MusicSong], authoritative: Bool = false,
                                   durable: Bool = false, metadataPolicy: MusicMetadataPreferences) throws -> [MusicSong] {
        guard !closed else { throw MusicServiceError.closed }
        guard db.isInTransaction else { throw MusicServiceError.storageConflict }
        var accepted: [String: MusicSong] = [:]
        var owners = tempSourceOwners
        func existing(_ id: String) throws -> MusicSong? { try accepted[id] ?? MusicSongStore.read(db, id: id) ?? temporary[id] }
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
                let candidates = Set(indexed).union(sourceMatches).union(temporary.values.filter { $0.recording.lookupKey == key }.map(\.songID))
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
                if previous == nil || primaryUpdates || merged.title.isEmpty { merged.title = MusicWireCodec.durableString(proposed.title) }
                if previous == nil || primaryUpdates || merged.artistText.isEmpty { merged.artistText = MusicWireCodec.durableString(proposed.artistText) }
                if previous == nil || primaryUpdates || merged.album.isEmpty { merged.album = MusicWireCodec.durableString(proposed.album) }
                if previous == nil || primaryUpdates || merged.artists.isEmpty { merged.artists = proposed.artists.map(MusicWireCodec.durableString) }
                if previous == nil || primaryUpdates || merged.durationSeconds <= 0 { merged.durationSeconds = proposed.durationSeconds }
                for var source in proposed.sources where owners[source.sourceKey] == nil || owners[source.sourceKey] == songID {
                    source.musicInfo = MusicWireCodec.durableTree(source.musicInfo)
                    source.extras = source.extras.map(MusicWireCodec.durableTree)
                    if let index = merged.sources.firstIndex(where: { $0.sourceKey == source.sourceKey }) {
                        if authoritative { merged.sources[index] = source }
                        else {
                            merged.sources[index].musicInfo = MusicWireCodec.mergeObjectTrees(merged.sources[index].musicInfo, adding: source.musicInfo)!
                            merged.sources[index].extras = MusicWireCodec.mergeObjectTrees(merged.sources[index].extras, adding: source.extras)
                        }
                    } else { merged.sources.append(source) }
                }
            }
            if merged.sources.count > 1 { merged.sources = [merged.sources[0]] + merged.sources.dropFirst().sorted { $0.sourceKey < $1.sourceKey } }
            if merged.baselineDuration == nil { merged.baselineDuration = proposed.recording.duration }
            projectArtwork(&merged, policy: metadataPolicy, force: false)
            let persisted = try MusicSongStore.filterPersistedSongIDs(db, ids: [songID]).contains(songID)
            if durable || persisted { try MusicSongStore.upsert(db, song: merged) }
            else {
                temporary[songID] = merged
                for source in merged.sources { tempSourceOwners[source.sourceKey] = songID }
            }
            for source in merged.sources { owners[source.sourceKey] = songID }
            accepted[songID] = merged
            var projected = merged
            projected.sourcePosition = proposed.sourcePosition
            projected.occurrenceID = proposed.occurrenceID
            result.append(projected)
        }
        return result
    }

    func didCommit(_ db: SQLiteConnection, ids: Set<String>) throws {
        let persisted = try MusicSongStore.filterPersistedSongIDs(db, ids: ids)
        for id in persisted {
            if let song = temporary.removeValue(forKey: id) {
                for source in song.sources { tempSourceOwners.removeValue(forKey: source.sourceKey) }
            }
        }
        notifyObservers(ids)
    }

    private func projectArtwork(_ song: inout MusicSong, policy: MusicMetadataPreferences, force: Bool) {
        let available = song.sources.filter { source in
            MusicPlatformID(rawValue: source.platform).map(policy.enabledPlatforms.contains) == true &&
                MusicArtworkURL.normalized(source.text("img")).map { !(failedImages[song.songID] ?? []).contains($0) } == true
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
        guard !closed else { throw MusicServiceError.closed }
        let ids = try db.query("SELECT song_id FROM music_songs") { try $0.text(0) }
        var updated: [String: MusicSong] = [:]
        try SQLiteDatabase.transaction(db, commit: { try $0() }) { db in
            for id in Set(ids).union(temporary.keys) {
                guard var song = try MusicSongStore.read(db, id: id) ?? temporary[id] else { throw MusicServiceError.notFound }
                projectArtwork(&song, policy: metadataPolicy, force: true)
                if temporary[id] == nil { try MusicSongStore.upsert(db, song: song) }
                else { updated[id] = song }
            }
        }
        temporary.merge(updated) { _, new in new }
        notifyObservers(Set(ids).union(updated.keys))
    }

    public func failedArtwork(songID: String, url: URL) async throws -> URL? {
        try await dataDatabase.write { [self] db in
            guard !closed else { throw MusicServiceError.closed }
            guard var song = try MusicSongStore.read(db, id: songID) ?? temporary[songID] else { throw MusicServiceError.notFound }
            guard song.coverURL == url else { return song.coverURL }
            failedImages[songID, default: []].insert(url)
            projectArtwork(&song, policy: try MusicPreferencesService.readMetadata(db, scope: scope), force: true)
            try saveArtwork(db, song: song)
            return song.coverURL
        }
    }

    public func succeededArtwork(songID: String, url: URL) async throws {
        try await dataDatabase.write { [self] db in
            guard !closed else { throw MusicServiceError.closed }
            _ = failedImages[songID]?.remove(url)
            guard var song = try MusicSongStore.read(db, id: songID) ?? temporary[songID] else { throw MusicServiceError.notFound }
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
            guard !closed else { throw MusicServiceError.closed }
            guard var song = try MusicSongStore.read(db, id: songID) ?? temporary[songID] else { return }
            guard song.durationSeconds <= 0 else { return }
            song.durationSeconds = durationSeconds
            if song.baselineDuration == nil { song.baselineDuration = durationSeconds }
            if temporary[songID] != nil {
                temporary[songID] = song
            } else {
                try SQLiteDatabase.transaction(db, commit: { try $0() }) {
                    try MusicSongStore.upsert($0, song: song)
                }
            }
            notifyObservers([songID])
        }
    }

    /// Promotes any in-memory temporary songs referenced by `ids` into durable `music_songs` inside an open write lane.
    func persistTemporaryInTransaction(_ db: SQLiteConnection, ids: Set<String>) throws {
        guard !closed else { throw MusicServiceError.closed }
        guard db.isInTransaction else { throw MusicServiceError.storageConflict }
        let targets = ids.compactMap { temporary[$0] }
        guard !targets.isEmpty else { return }
        for song in targets {
            try MusicSongStore.upsert(db, song: song)
        }
    }

    func persistTemporarySync(ids: Set<String>) throws {
        guard !ids.isEmpty else { return }
        try dataDatabase.writeSync { db in
            guard !closed else { throw MusicServiceError.closed }
            let targets = ids.compactMap { temporary[$0] }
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
        if temporary[song.songID] != nil { temporary[song.songID] = song }
        else { try SQLiteDatabase.transaction(db, commit: { try $0() }) { try MusicSongStore.upsert($0, song: song) } }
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
        try await dataDatabase.write { [self] _ in
            closed = true
            temporary.removeAll()
            tempSourceOwners.removeAll()
            failedImages.removeAll()
            let active = observers.withLock { state -> [AsyncStream<Set<String>>.Continuation] in
                state.closed = true
                let list = Array(state.items.values)
                state.items.removeAll()
                return list
            }
            for observer in active { observer.finish() }
        }
    }
}
