import Foundation
import MeowDebug
import MeowMusicPlatform

/// Owns permanent song identity and process-local uncollected songs. All mutable
/// fields are confined to the borrowed SQLite write lane, including observers.
public final class MusicSongRepositoryService: @unchecked Sendable {
    let database: MusicNativeLibraryDatabase
    let runID = UUID().uuidString.lowercased()
    let enabledPlatforms: Set<MusicPublicBrowsePlatform>
    private var temporary: [String: MusicSongRecord] = [:]
    private var observers: [UUID: AsyncStream<Set<String>>.Continuation] = [:]
    private var closed = false

    public init(database: MusicNativeLibraryDatabase,
                enabledPlatforms: Set<MusicPublicBrowsePlatform> = Set(MusicPublicBrowsePlatform.allCases)) {
        self.database = database; self.enabledPlatforms = enabledPlatforms
    }
    private func access<T>(_ body: () throws -> T) throws -> T {
        try database.withSongAccess { try musicRequire(!closed, .closed); return try body() }
    }
    func song(id: String) throws -> MusicSongRecord? {
        try access { try database.song(id: id) ?? temporary[id] }
    }
    func songs(ids: Set<String>) throws -> [String: MusicSongRecord] {
        try access {
            var result = try database.songs(ids: ids)
            for id in ids where result[id] == nil { result[id] = temporary[id] }
            return result
        }
    }
    func containsSong(id: String) throws -> Bool { try song(id: id) != nil }
    func containsSongs(ids: Set<String>) throws -> Set<String> { Set(try songs(ids: ids).keys) }
    func sourceOwners(keys: Set<String>) throws -> [String: String] {
        try access {
            var result = try database.sourceOwners(keys: keys)
            for song in temporary.values {
                for source in song.sources where keys.contains(source.sourceKey) && result[source.sourceKey] == nil {
                    result[source.sourceKey] = song.songID
                }
            }
            return result
        }
    }
    func allSongIDs() throws -> [String] { try access { Array(Set(try database.allSongIDs()).union(temporary.keys)).sorted() } }
    func querySongIDs(query: String) throws -> [String] {
        try access {
            let permanent = try database.querySongIDs(query: query)
            return Array(Set(permanent).union(temporary.values.filter {
                MusicRecordingIdentity.normalize($0.title + " " + $0.artist) == query
            }.map(\.songID))).sorted()
        }
    }
    func platformEnabled(_ id: String) -> Bool {
        MusicPublicBrowsePlatform(rawValue: id).map(enabledPlatforms.contains) ?? false
    }
    /// The only persistent song store. Sources keep their first registered
    /// owner; new sources match one candidate against its fixed baseline.
    func registerSongs(_ input: [MusicSongRecord],
                       writer: MusicNativeLibraryDatabase.Writer, playback preferences: MusicPlaybackSettingsState, durable: Bool = false,
                       authoritative: Bool = false,
                       acceptObservation: ((String) -> Bool)? = nil,
                       project: ((String, MusicSongRecord) -> Void)? = nil) throws -> [String] {
        guard !input.isEmpty else { return [] }
        let proposedInput = try input.map(MusicModel.cleanSong)
        var sourceOwners = try sourceOwners(keys: Set(proposedInput.flatMap { $0.sources.map(\.sourceKey) }))
        let indexedMatches = try writer.matchingSongIDs(sources: proposedInput.flatMap(\.sources).filter {
            sourceOwners[$0.sourceKey] == nil
        })
        let evidenceByInput = proposedInput.map { raw -> MusicRecordingIdentity? in
            guard !raw.sources.isEmpty else { return nil }
            return MusicModel.descriptor(raw)
        }
        let matchKeys = Set(proposedInput.indices.compactMap { index -> String? in
            guard proposedInput[index].sources.allSatisfy({ sourceOwners[$0.sourceKey] == nil }) else { return nil }
            return evidenceByInput[index]?.lookupKey
        })
        var candidateIDs = try writer.candidateIDs(matchKeys: matchKeys)
        for song in temporary.values {
            if let key = MusicModel.descriptor(song).lookupKey, matchKeys.contains(key) { candidateIDs[key, default: []].append(song.songID) }
        }
        var result: [String] = []
        var previous: (input: MusicSongRecord, id: String)?
        for (inputIndex, raw) in input.enumerated() {
            if acceptObservation == nil, let previous, previous.input == raw {
                guard let row = try song(id: previous.id) else { throw MusicServiceError.notFound }
                project?(previous.id, row)
                result.append(previous.id)
                continue
            }
            let proposed = proposedInput[inputIndex], incoming = proposed.sources
            let explicit = proposed.songID
            if !authoritative, !explicit.isEmpty, let stored = try song(id: explicit) {
                if durable { try saveRepositorySong(stored, writer: writer, durable: true) }
                project?(explicit, stored)
                result.append(explicit)
                previous = (raw, explicit)
                continue
            }
            let owners = incoming.map { sourceOwners[$0.sourceKey] }
            let knownOwner = owners.compactMap { $0 }.first
            let evidence = evidenceByInput[inputIndex] ?? MusicModel.descriptor(proposed)
            let id: String
            if let knownOwner { id = knownOwner }
            else if try !explicit.isEmpty && containsSong(id: explicit) { id = explicit }
            else {
                let indexedIDs = incoming.reduce(into: Set<String>()) { ids, source in
                    ids.formUnion(indexedMatches[source.sourceKey] ?? [])
                }
                let candidates = indexedIDs.union(evidence.lookupKey.map { Set(candidateIDs[$0, default: []]) } ?? [])
                let matches = try candidates.sorted().filter { candidate in
                    guard let stored = try self.song(id: candidate) else { return false }
                    return MusicModel.descriptor(stored).matches(evidence)
                }
                id = matches.count == 1 ? matches[0] : UUID().uuidString.lowercased()
            }

            let existing = try song(id: id)
            if let existing, acceptObservation?(id) == false {
                project?(id, existing)
                result.append(id)
                continue
            }
            var merged = existing ?? proposed
            merged.songID = id
            let ownedSources = zip(incoming, owners).compactMap { source, owner in owner == nil || owner == id ? source : nil }
            let changedArtwork = ownedSources.filter { inc in
                existing?.sources.first { $0.sourceKey == inc.sourceKey }?.img != inc.img
            }
            merged = MusicModel.mergeCleanSources(merged, adding: ownedSources, preferIncoming: authoritative)
            let currentPrimary = existing?.sources.first?.sourceKey
            let incomingPrimary = incoming.first?.sourceKey
            let updatesPrimary = authoritative && currentPrimary == incomingPrimary
            if existing != nil {
                if proposed.title != merged.title && (updatesPrimary || (!proposed.title.isEmpty && merged.title.isEmpty)) {
                    merged.title = proposed.title
                }
                if proposed.artist != merged.artist && (updatesPrimary || (!proposed.artist.isEmpty && merged.artist.isEmpty)) {
                    merged.artist = proposed.artist
                }
                if proposed.album != merged.album && (updatesPrimary || (!proposed.album.isEmpty && merged.album.isEmpty)) {
                    merged.album = proposed.album
                }
                if proposed.duration != merged.duration && (updatesPrimary || (proposed.duration != nil && merged.duration == nil)) {
                    merged.duration = proposed.duration
                }
                if proposed.artistNames != merged.artistNames && (updatesPrimary || (!proposed.artistNames.isEmpty && merged.artistNames.isEmpty)) {
                    merged.artistNames = proposed.artistNames
                }
                if proposed.artworkSourceImage != merged.artworkSourceImage && (updatesPrimary || (proposed.artworkSourceImage != nil && merged.artworkSourceImage == nil)) {
                    merged.artworkSourceImage = proposed.artworkSourceImage
                }
            }
            if merged.baselineDuration == nil, let duration = evidence.duration {
                merged.baselineDuration = duration
            }
            selectSongArtwork(&merged, playback: preferences, freshSources: authoritative ? changedArtwork : [])
            if existing == nil || merged != existing {
                try saveRepositorySong(merged, writer: writer, durable: durable)
                for source in ownedSources { sourceOwners[source.sourceKey] = id }
            }
            if durable { try saveRepositorySong(merged, writer: writer, durable: true) }
            project?(id, merged)
            result.append(id)
            if let matchKey = MusicModel.descriptor(merged).lookupKey, !matchKey.isEmpty {
                var list = candidateIDs[matchKey, default: []]
                if !list.contains(id) {
                    list.append(id)
                    candidateIDs[matchKey] = list
                }
            }
            previous = incoming.isEmpty ? nil : (raw, id)
        }
        return result
    }

    func saveRepositorySong(_ song: MusicSongRecord, writer: MusicNativeLibraryDatabase.Writer, durable: Bool = false) throws {
        let previous = temporary[song.songID]
        writer.onRollback.append { [self] in temporary[song.songID] = previous }
        if try durable || database.containsSong(id: song.songID) {
            let evidence = MusicModel.descriptor(song)
            let query = MusicRecordingIdentity.normalize(song.title + " " + song.artist)
            try writer.saveSong(song, matchKey: evidence.lookupKey, searchQuery: query)
            temporary.removeValue(forKey: song.songID)
        } else {
            temporary[song.songID] = song
            writer.changedSongIDs.insert(song.songID)
        }
    }
    /// New sources do not rotate a chosen image. Only a fresh result for the
    /// selected source or an explicit metadata-policy change can replace it.
    func selectSongArtwork(_ song: inout MusicSongRecord,
                           playback: MusicPlaybackSettingsState,
                           freshSources: [MusicSongSourceRecord] = [],
                           force: Bool = false,
                           failedURLs: Set<String> = []) {
        let savedOrder = playback.metadataPlatforms
        let savedEnabled = playback.metadataEnabled
        let order = savedOrder + savedEnabled.filter { !savedOrder.contains($0) }
        let enabled = Set(savedEnabled)
        let rows = song.sources.filter {
            enabled.contains($0.platform) && platformEnabled($0.platform) &&
                !failedURLs.contains($0.img ?? "")
        }
        let selected = song.artworkSourceKey ?? ""
        if !force, !selected.isEmpty, rows.contains(where: { $0.sourceKey == selected }) {
            if let fresh = freshSources.first(where: { $0.sourceKey == selected }) {
                song.coverURL = MusicModel.publicURLString(fresh.img ?? "")
            }
            if !song.coverURL.isEmpty { return }
        }
        let preferred = order.lazy.compactMap { platform in
            rows.first { $0.platform == platform && !($0.img ?? "").isEmpty }
        }.first
        if let row = preferred {
            song.artworkSourceKey = row.sourceKey
            song.coverURL = MusicModel.publicURLString(row.img ?? "")
        } else {
            song.artworkSourceKey = nil
            song.coverURL = ""
        }
    }
    public func repositoryTracks(songIDs: Set<String>) async throws -> [String: MusicRemoteTrack] {
        Dictionary(uniqueKeysWithValues: try songs(ids: songIDs).map { id, song in
            (id, MusicModel.track(song, .init(kind: .library, id: id)))
        })
    }
    public func sourceSongLookup(sourceKeys: Set<String>) async throws -> [String: MusicRemoteTrack] {
        let owners = try sourceOwners(keys: sourceKeys)
        let tracks = try await repositoryTracks(songIDs: Set(owners.values))
        return Dictionary(uniqueKeysWithValues: owners.compactMap { key, id in tracks[id].map { (key, $0) } })
    }
    public func adoptCollectionTracks(_ tracks: [MusicNativeTrackData]) async throws -> [MusicRemoteTrack] {
        let input = try tracks.map(MusicModel.normalize)
        var changed = Set<String>()
        let rows = try database.withTransaction(commit: { try $0() }) { writer in
            let preferences = try database.readSnapshot().playback ?? .default
            var projected: [String: MusicSongRecord] = [:]
            let ids = try registerSongs(input, writer: writer, playback: preferences, durable: true,
                authoritative: true, project: { projected[$0] = $1 })
            changed = writer.changedSongIDs
            return try ids.map { id -> MusicRemoteTrack in
                guard let row = projected[id] else { throw MusicServiceError.notFound }
                return MusicModel.track(row, .init(kind: .library, id: id))
            }
        }
        publishChanges(changed)
        return rows
    }
    public func songMetadataChanges() async throws -> AsyncStream<Set<String>> {
        try access {
            let id = UUID(), stream = AsyncStream<Set<String>>.makeStream(bufferingPolicy: .bufferingNewest(1))
            observers[id] = stream.continuation
            stream.continuation.onTermination = { [weak self] _ in self?.removeObserver(id) }
            return stream.stream
        }
    }
    public func songChanges() async throws -> AsyncStream<Set<String>> { try await songMetadataChanges() }
    private func removeObserver(_ id: UUID) {
        if Thread.isMainThread {
            Task { [weak self] in
                guard let self else { return }
                do {
                    try await self.database.withSongAccessAsync { [self] in _ = self.observers.removeValue(forKey: id) }
                } catch {
                    DebugRuntime.logError(.storage, sub: "music.songs", event: "observer.remove.error", error: error)
                }
            }
        } else {
            do { try database.withSongAccess { _ = observers.removeValue(forKey: id) } }
            catch { DebugRuntime.logError(.storage, sub: "music.songs", event: "observer.remove.error", error: error) }
        }
    }
    func publishChanges(_ ids: Set<String>) {
        guard !ids.isEmpty else { return }
        do {
            try database.withSongAccess {
                for observer in observers.values {
                    if case .dropped(let previous) = observer.yield(ids) { observer.yield(previous.union(ids)) }
                }
            }
        } catch { /* The database has already closed. */ }
    }
    public func close() async throws {
        try await database.withSongAccessAsync { [self] in
            self.closed = true; self.temporary.removeAll()
            for observer in self.observers.values { observer.finish() }; self.observers.removeAll()
        }
    }
}
