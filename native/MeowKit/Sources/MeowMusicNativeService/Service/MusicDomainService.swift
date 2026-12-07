import Foundation
import MeowMusicPlatform

/// Common value projection and SQLite transaction mechanics. Each domain actor
/// owns its own mailbox and snapshot; the database revision is the only CAS.
protocol MusicDomainService: Actor {
    var database: MusicNativeLibraryDatabase { get }
    var songs: MusicSongRepositoryService { get }
    nonisolated var enabledPlatforms: Set<MusicPublicBrowsePlatform> { get }
    var runID: String { get }
    var closed: Bool { get }
    var activeSongWriter: MusicNativeLibraryDatabase.Writer? { get set }
    var cachedState: (revision: Int, state: MusicDomainState)? { get set }
    var sessionPosition: (occurrenceID: String?, seconds: Double) { get set }
    func projectSession(_ state: inout MusicDomainState)
    func didCommit(_ state: MusicDomainState, sections: Set<MusicDomainSection>, songs: Set<String>)
}

extension MusicDomainService {
    nonisolated func now() -> Date { Date() }
    func check() throws { try musicRequire(!closed, .closed) }
    nonisolated func platformEnabled(_ id: String) -> Bool {
        MusicPublicBrowsePlatform(rawValue: id).map(enabledPlatforms.contains) ?? false
    }
    nonisolated func requirePlatform(_ id: String) throws { try musicRequire(platformEnabled(id), .unsupported) }
    nonisolated static func officialEnabled(_ platform: String, _ playback: MusicPlaybackSettingsState) -> Bool {
        MusicModel.officialSources(playback).contains { $0.rawValue == platform }
    }
    func didCommit(_ state: MusicDomainState, sections: Set<MusicDomainSection>, songs changed: Set<String>) {
        songs.publishChanges(changed)
    }
    func projectSession(_ state: inout MusicDomainState) {}
    func read() throws -> MusicDomainState {
        try check()
        do {
            let currentRevision = try database.readRevision()
            var state: MusicDomainState
            if let cached = cachedState, cached.revision == currentRevision {
                state = cached.state
            } else {
                let snapshot = try database.readSnapshot()
                state = MusicDomainState(snapshot: snapshot, runID: runID, songs: songs)
                cachedState = (snapshot.revision, state)
            }
            projectSession(&state)
            if sessionPosition.occurrenceID == state.queue.currentID {
                state.playback.positionOccurrenceID = sessionPosition.occurrenceID
                state.playback.positionSeconds = sessionPosition.seconds
            } else {
                state.resetPosition()
            }
            return state
        } catch { throw error }
    }

    func transaction<T>(_ sections: Set<MusicDomainSection>,
                        _ change: (inout MusicDomainState) throws -> T) throws -> T {
        try check()
        let original = try read()
        let originalRevision = original.revision
        var draft = original
        var changedSongs = Set<String>()
        var persistedChanged = Set<MusicDomainSection>()
        var committedRevision = originalRevision
        let value: T = try database.withTransaction(commit: { try $0() }) { writer in
            try musicRequire(try writer.readRevision() == originalRevision, .storageConflict)
            activeSongWriter = writer
            defer { activeSongWriter = nil }
            let result = try change(&draft)
            persistedChanged = sections.union([.library]).filter { section in
                switch section {
                case .library: return draft.library != original.library
                case .queue: return draft.queue != original.queue
                case .playback: return draft.persistedPlayback != original.persistedPlayback
                case .history: return draft.history != original.history
                case .catalogSource: return draft.catalogSource != original.catalogSource
                }
            }
            if persistedChanged.contains(.library) {
                try writer.applyLibraryChanges(
                    from: original.persistedSections.contains(.library) ? original.library : nil,
                    to: draft.library
                )
            }
            if persistedChanged.contains(.queue) {
                try writer.applyQueueChanges(
                    from: original.persistedSections.contains(.queue) ? original.queue : nil,
                    to: draft.queue
                )
            }
            if persistedChanged.contains(.history) {
                try writer.applyHistoryChanges(
                    from: original.persistedSections.contains(.history) ? original.history : nil,
                    to: draft.history
                )
            }
            if persistedChanged.contains(.playback) {
                try writer.applyPlaybackChanges(
                    from: original.persistedSections.contains(.playback) ? original.persistedPlayback : nil,
                    to: draft.persistedPlayback
                )
            }
            if persistedChanged.contains(.catalogSource) {
                try writer.saveCatalogSource(draft.catalogSource)
            }
            changedSongs = writer.changedSongIDs
            committedRevision += writer.changed ? 1 : 0
            return result
        }
        let positionChanged = draft.playback.positionOccurrenceID != original.playback.positionOccurrenceID ||
            draft.playback.positionSeconds != original.playback.positionSeconds
        if persistedChanged.isEmpty && changedSongs.isEmpty {
            if positionChanged {
                sessionPosition = (draft.playback.positionOccurrenceID, draft.playback.positionSeconds)
            }
            return value
        }
        let nextRevision = committedRevision
        draft.revision = nextRevision
        draft.persistedSections.formUnion(persistedChanged)
        cachedState = (nextRevision, draft)
        sessionPosition = (draft.playback.positionOccurrenceID, draft.playback.positionSeconds)
        didCommit(draft, sections: persistedChanged, songs: changedSongs)
        return value
    }

    func song(_ ref: MusicReference, _ state: MusicDomainState) throws -> MusicSongRecord {
        switch ref.kind {
        case .library: return try repositorySong(ref.id, state)
        case .queue:
            guard let row = state.queue.entries.first(where: { $0.id == ref.id }) else { throw MusicServiceError.notFound }
            return try entrySong(row, state)
        }
    }


    func repositorySong(_ id: String, _ state: MusicDomainState) throws -> MusicSongRecord { try state.song(id) }
    func repositorySongMap(_ ids: [String], _ state: MusicDomainState) throws -> [String: MusicSongRecord] { try state.projectSongs(ids) }
    func repositorySongs(_ ids: [String], _ state: MusicDomainState) throws -> [MusicSongRecord] {
        let batch = try state.projectSongs(ids)
        return try ids.map { id in guard let song = batch[id] else { throw MusicServiceError.notFound }; return song }
    }
    func entrySong(_ entry: MusicQueueEntryRecord, _ state: MusicDomainState) throws -> MusicSongRecord { try state.song(entry.songID) }
    func registeredSongID(_ value: MusicNativeTrackData) throws -> String {
        let key = try MusicModel.sourceKey(fromTrackData: value)
        guard let id = try songs.sourceOwners(keys: [key])[key] else { throw MusicServiceError.notFound }; return id
    }
    func repositoryTrack(_ song: MusicSongRecord, occurrence: String? = nil, sourcePosition: Int? = nil) throws -> MusicRemoteTrack {
        let current = try repositorySong(song.songID, read())
        return MusicModel.track(current, .init(kind: .library, id: current.songID, occurrence: occurrence), sourcePosition: sourcePosition)
    }
    func registerSongs(_ input: [MusicSongRecord], library: inout MusicLibraryState, authoritative: Bool = false,
                       playback: MusicPlaybackSettingsState? = nil,
                       acceptObservation: ((String) -> Bool)? = nil,
                       project: ((String, MusicSongRecord) -> Void)? = nil) throws -> [String] {
        guard let writer = activeSongWriter else { throw MusicServiceError.storageConflict }
        return try songs.registerSongs(input, writer: writer, playback: playback ?? read().playback,
            authoritative: authoritative, acceptObservation: acceptObservation, project: project)
    }
    func adoptSongs(_ input: [MusicSongRecord], authoritative: Bool = false) throws -> [MusicSongRecord] {
        try transaction([.library]) { state in
            var projected: [String: MusicSongRecord] = [:]
            let ids = try registerSongs(input, library: &state.library, authoritative: authoritative,
                playback: state.playback, project: { projected[$0] = $1 })
            return try ids.map { id in guard let row = projected[id] else { throw MusicServiceError.notFound }; return row }
        }
    }
    func saveRepositorySong(_ song: MusicSongRecord) throws {
        guard let writer = activeSongWriter else { throw MusicServiceError.storageConflict }
        try songs.saveRepositorySong(song, writer: writer)
    }
    func selectSongArtwork(_ song: inout MusicSongRecord, playback: MusicPlaybackSettingsState,
                           freshSources: [MusicSongSourceRecord] = [], force: Bool = false, failedURLs: Set<String> = []) {
        songs.selectSongArtwork(&song, playback: playback, freshSources: freshSources, force: force, failedURLs: failedURLs)
    }
    func bindQueueSource(_ source: MusicRemoteQueueSource) async -> MusicRemoteQueueSource {
        let authorization = source.authorization
        await source.bindSongRepository(adopt: { [weak self] tracks, intent in
            guard let self else { throw MusicServiceError.closed }
            return try await self.adoptQueueTracks(tracks, authorization: authorization, intent: intent)
        }, project: { [weak self] references in
            guard let self else { throw MusicServiceError.closed }
            return try await self.projectQueueTracks(references, authorization: authorization)
        })
        return source
    }

    func adoptQueueTracks(_ tracks: [MusicNativeTrackData], authorization: MusicQueueAuthorization, intent: MusicQueueAuthorization) throws -> [MusicQueueTrackReference] {
        try check()
        var normalized: [MusicSongRecord] = [], recommendations: [Data?] = []
        var previous: (track: MusicNativeTrackData, song: MusicSongRecord, recommendation: Data?)?
        for track in tracks {
            if let previous, previous.track.platform == track.platform, previous.track.data == track.data {
                normalized.append(previous.song); recommendations.append(previous.recommendation)
            } else {
                let song = try MusicModel.normalize(track)
                let recommendation = try MusicWireCodec.extractRecommendationBytes(from: track.data)
                normalized.append(song); recommendations.append(recommendation)
                previous = (track, song, recommendation)
            }
        }
        return try authorization.perform {
            try intent.perform {
                let songs = try adoptSongs(normalized, authoritative: true)
                return tracks.indices.map { i in
                    .init(songID: songs[i].songID, occurrenceID: UUID().uuidString.lowercased(),
                          platform: tracks[i].platform, sourceKey: normalized[i].sources[0].sourceKey,
                          sourcePosition: tracks[i].sourcePosition, recommendation: recommendations[i])
                }
            }
        }
    }

    func projectQueueTracks(_ references: [MusicQueueTrackReference],   authorization: MusicQueueAuthorization) throws -> [MusicNativeTrackData] {
        try check(); try authorization.check()
        let state = try read()
        let songs = try state.songRows.songs(ids: Set(references.map(\.songID)))
        var previous: (reference: MusicQueueTrackReference, data: Data)?
        return try references.map { reference in
            if let previous, previous.reference.songID == reference.songID,
               previous.reference.sourceKey == reference.sourceKey,
               previous.reference.recommendation == reference.recommendation {
                return .init(platform: reference.platform, data: previous.data, sourcePosition: reference.sourcePosition)
            }
            guard let song = songs[reference.songID] else { throw MusicServiceError.notFound }
            guard let source = song.sources.first(where: { $0.sourceKey == reference.sourceKey }) else {
                throw MusicServiceError.notFound
            }
            let data = try MusicWireCodec.buildMusicInfoData(source, recommendation: reference.recommendation)
            previous = (reference, data)
            return .init(platform: reference.platform, data: data, sourcePosition: reference.sourcePosition)
        }
    }

    func metadataReferencePage(_ page: MusicQueueReferencePage) throws -> MusicBrowsePage {
        let state = try read()
        let songs = try state.songRows.songs(ids: Set(page.items.map(\.songID)))
        return .init(items: try page.items.map { reference in
            guard let song = songs[reference.songID] else { throw MusicServiceError.notFound }
            return MusicModel.track(
                song,
                .init(kind: .library, id: reference.songID, occurrence: reference.occurrenceID),
                sourcePosition: reference.sourcePosition
            )
        }, cursor: page.cursor, dailyStyle: page.dailyStyle)
    }

    func nextID(_ d: MusicDomainState, direction: MusicDirection, reason: MusicAdvanceReason = .manual, preview: Bool = false) -> String? {
        let q = d.queue, rows = q.entries, current = q.currentID ?? "", mode = d.playback.mode
        let failed = Set(q.failed)
        let valid = rows.map(\.id).filter { !failed.contains($0) }
        let validSet = Set(valid)
        if rows.isEmpty || valid.isEmpty { return nil }
        if direction == .previous && mode == 2 { return q.history.reversed().first { $0 != current && validSet.contains($0) } }
        if direction == .next, let priority = q.priority.first(where: validSet.contains) { return priority }
        if direction == .next && mode == 3 && reason == .ended && valid.contains(current) { return current }
        if mode == 2 {
            let options = valid.filter { $0 != current }
            guard !options.isEmpty else { return valid.first }
            if preview { return options.first }
            let n = Double.random(in: 0..<1)
            return options[Int(min(max(n, 0), 0.9999999999) * Double(options.count))]
        }
        let step = direction == .next ? 1 : -1
        let start = rows.firstIndex { $0.id == current } ?? (step == 1 ? -1 : rows.count)
        for offset in 1...rows.count {
            var i = start + offset * step
            i = (i % rows.count + rows.count) % rows.count
            let id = rows[i].id
            if validSet.contains(id) { return id }
        }
        return nil
    }

    func stateDTO(_ d: MusicDomainState) -> MusicPlaybackState {
        let policy = MusicModel.policy(d.playback)
        let sourceTitle = MusicModel.firstText(d.queue.source?.title, d.queue.source?.sourceTitle)
        let next = nextID(d, direction: .next, preview: true)
        let previous = nextID(d, direction: .previous, preview: true)
        let priority = Set(d.queue.priority)
        let hasPriority = next.map { priority.contains($0) } ?? false
        let randomNext = d.playback.mode == MusicPlaybackMode.shuffle.rawValue && !hasPriority
        return .init(
            revision: d.queue.revision,
            settingsRevision: d.playback.revision,
            mode: MusicPlaybackMode(rawValue: d.playback.mode) ?? .loop,
            qualityEnabled: policy.enabled,
            qualityOrder: policy.order,
            spatialEnabled: policy.spatial,
            spatialOrder: policy.spatialOrder,
            lyricsEnabled: d.playback.lyricsEnabled,
            showTranslation: d.playback.showTranslation,
            officialSources: MusicModel.officialSources(d.playback),
            currentId: d.queue.currentID.flatMap { $0.isEmpty ? nil : $0 },
            total: d.queue.entries.count,
            position: d.playback.positionSeconds,
            canNext: next != nil,
            canPrevious: previous != nil,
            nextPreviewID: randomNext ? nil : next,
            previousPreviewID: previous,
            sourceCollectionID: d.queue.source?.id.flatMap { $0.isEmpty ? nil : $0 },
            requestQuality: d.playback.qualityRequest ?? "flac",
            queueSourceTitle: sourceTitle.isEmpty ? nil : sourceTitle
        )
    }

    func collection(_ id: String, _ d: MusicDomainState) throws -> MusicCollectionRecord {
        guard let c = d.library.collections.first(where: { $0.id == id && !$0.deleted }) else {
            throw MusicServiceError.notFound
        }
        try musicRequire((id == "favorites") == (c.kind == "favorites"), .favoritesProtected)
        return c
    }

    func collectionDTO(_ c: MusicCollectionRecord) -> MusicCollection {
        .init(id: c.id, title: c.name, kind: c.kind, count: c.order.count, revision: c.revision)
    }

    func sharedSongMetadata(_ song: MusicSongRecord) async throws -> MusicSongRecord { try await sharedSongMetadata([song])[0] }
    func sharedSongMetadata(_ songs: [MusicSongRecord]) async throws -> [MusicSongRecord] { try adoptSongs(songs) }
    func currentSongMetadata(_ song: MusicSongRecord) throws -> MusicSongRecord { try repositorySong(song.songID, read()) }
    func projectSongMetadata(_ songs: [MusicSongRecord]) async throws -> [MusicSongRecord] {
        let state = try read()
        return try songs.map { try repositorySong($0.songID, state) }
    }
    func metadataPage(_ value: MusicNativeTrackPage) async throws -> MusicBrowsePage {
        let candidates = try value.items.map { $0.platform.isEmpty ? nil : try MusicModel.normalize($0) }
        let songs = try adoptSongs(candidates.compactMap { $0 }, authoritative: true)
        return .init(items: try displayTracks(value.items, candidates: candidates, songs: songs),
            cursor: value.cursor, dailyStyle: value.dailyStyle)
    }
    func displayTracks(_ tracks: [MusicNativeTrackData], candidates: [MusicSongRecord?], songs: [MusicSongRecord]) throws -> [MusicRemoteTrack] {
        var adopted = songs.makeIterator()
        return try zip(tracks, candidates).map { track, candidate in
            guard candidate != nil, let song = adopted.next() else { return MusicModel.displayTrack(track) }
            return try repositoryTrack(song, occurrence: UUID().uuidString, sourcePosition: track.sourcePosition)
        }
    }
    private static var hopByHopHeaders: Set<String> { [
        "host", "connection", "keep-alive", "proxy-connection", "te", "trailer", "transfer-encoding", "upgrade", "content-length"
    ] }
    // Official account quality names are not LX capabilities. Keep their
    // grouping local to playback without rewriting the durable library schema.
    static func officialQualities(_ values: [String], _ prefs: MusicPlaybackSettingsState) -> [String] {
        let policy = MusicModel.policy(prefs)
        return values.enumerated().filter {
            guard MusicSourceQualityPolicy.qualities.contains($0.element) else { return false }
            let group = MusicSourceQualityPolicy.group($0.element)
            guard policy.enabled.contains(group) else { return false }
            return group != "spatial" || policy.spatial.contains($0.element)
        }.sorted {
            let leftGroup = MusicSourceQualityPolicy.group($0.element)
            let rightGroup = MusicSourceQualityPolicy.group($1.element)
            let left = policy.order.firstIndex(of: leftGroup) ?? 100
            let right = policy.order.firstIndex(of: rightGroup) ?? 100
            if left != right { return left < right }
            if leftGroup == "spatial" {
                return (policy.spatialOrder.firstIndex(of: $0.element) ?? 100) <
                    (policy.spatialOrder.firstIndex(of: $1.element) ?? 100)
            }
            return $0.offset < $1.offset
        }.map { $0.element }
    }

    func target(_ song: MusicSongRecord, _ key: String) throws -> (MusicNativeSource, MusicSongSourceRecord) {
        guard let row = song.sources.first(where: { $0.sourceKey == key }),
              let source = MusicModel.sources(song).first(where: { $0.sourceKey == key }) else {
            throw MusicServiceError.targetChanged
        }
        return (source, row)
    }

    func validate(_ source: MusicScriptSource, site: String, quality: String? = nil, action: String = "musicUrl") throws -> MusicScriptCapability {
        try musicRequire(source.isCandidate && source.generation >= 0 &&
            (source.state == .ready ? source.generation > 0 : source.generation == 0), .sourceUnavailable)
        guard let cap = source.capabilities.first(where: { $0.siteID == site }), cap.actions.contains(action),
              quality == nil || cap.qualities.contains(quality!) else { throw MusicServiceError.sourceUnavailable }
        return cap
    }

    func sameSource(_ current: MusicScriptSource, _ previous: MusicScriptSource) throws {
        try musicRequire(current.isCandidate && current.installationID == previous.installationID &&
            current.generation == previous.generation && current.identity == previous.identity, .targetChanged)
    }

    func pinScript(_ current: MusicScriptSource, selection: MusicPlaybackSelection) throws {
        try musicRequire(current.isCandidate && current.installationID == selection.installationId &&
            current.identity == selection.scriptIdentity &&
            (current.generation == selection.generation ||
             selection.generation == 0 && current.state == .ready && current.generation > 0), .targetChanged)
    }

    func executedScript(_ executed: MusicScriptSource, from previous: MusicScriptSource) throws {
        try musicRequire(executed.state == .ready && executed.generation > 0 &&
            executed.installationID == previous.installationID && executed.identity == previous.identity &&
            (previous.generation == 0 || executed.generation == previous.generation), .targetChanged)
    }

    func media(_ value: MusicNativeAudio) throws -> MusicNativeAudio {
        try value.playbackAuthorization?.check()
        let url = value.url
        try musicRequire(["https", "http"].contains(url.scheme?.lowercased() ?? "") &&
            url.host?.isEmpty == false, .invalidMediaCandidate)
        var headers: [String: String] = [:]
        var seen = Set<String>()
        for (rawKey, rawVal) in value.headers {
            let key = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
            let lower = key.lowercased()
            if Self.hopByHopHeaders.contains(lower) { continue }
            try musicRequire(!key.isEmpty && key.utf8.allSatisfy({ $0 > 32 && $0 < 127 }) &&
                seen.insert(lower).inserted &&
                !rawVal.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }), .invalidMediaCandidate)
            headers[key] = rawVal
        }
        if let expires = value.expiresAt { try musicRequire(expires > now() && expires.timeIntervalSince1970.isFinite, .invalidMediaCandidate) }
        return .init(url: url, headers: headers, expiresAt: value.expiresAt, fileCachePolicy: value.fileCachePolicy,
                     delivery: value.delivery, playbackAuthorization: value.playbackAuthorization, duration: value.duration)
    }

    func sourceExcluded(_ song: MusicSongRecord, provider: String, platform: String) throws -> Bool {
        let provider = MusicSourceExclusion.providerID(provider, platform: platform)
        return try read().playback.sourceExclusions.contains {
            $0.songID == song.songID && $0.provider == provider && $0.platform == platform
        }
    }

    func admitSource(_ song: MusicSongRecord, selection: MusicPlaybackSelection) throws {
        try musicRequire(!recordingSourceExclusions(song).contains(selection.sourceKey), .sourceUnavailable)
        try musicRequire(!sourceExcluded(song, provider: selection.installationId, platform: selection.siteId), .sourceUnavailable)
    }

    func recordingSourceExclusions(_ song: MusicSongRecord) throws -> Set<String> {
        var keys = Set(try read().playback.recordingExclusions.filter { $0.songID == song.songID }.map(\.sourceKey))
        // Single-recording guard: preserve valid exclusions on multi-recording songs
        // (including sources.first), only releasing the primary key if every recording
        // would otherwise be excluded.
        if let primary = song.sources.first?.sourceKey,
           song.sources.allSatisfy({ keys.contains($0.sourceKey) }) {
            keys.remove(primary)
        }
        return keys
    }

}
