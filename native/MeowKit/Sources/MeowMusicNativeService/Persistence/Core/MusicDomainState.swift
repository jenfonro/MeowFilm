import Foundation
import MeowMusicPlatform

enum MusicDomainSection: Hashable, Sendable {
    case library, queue, history, playback, catalogSource
}

struct MusicDomainState: Sendable {
    var revision: Int
    var library: MusicLibraryState
    var queue: MusicQueueState
    var playback: MusicPlaybackSettingsState
    var history: MusicHistoryState
    var catalogSource: MusicCatalogSourceState
    var persistedSections: Set<MusicDomainSection>
    let songRows: MusicSongRepositoryService

    init(snapshot: MusicLibrarySnapshot, runID: String, songs: MusicSongRepositoryService) {
        revision = snapshot.revision
        songRows = songs
        var persisted = Set<MusicDomainSection>()
        if let lib = snapshot.library {
            library = lib
            persisted.insert(.library)
        } else {
            library = .default
        }
        if var q = snapshot.queue {
            if q.runID != runID {
                q.history = []
                q.failed = []
                q.runID = runID
            }
            queue = q
            persisted.insert(.queue)
        } else {
            var q = MusicQueueState.default
            q.runID = runID
            queue = q
        }
        if let pb = snapshot.playback {
            playback = pb
            persisted.insert(.playback)
        } else {
            playback = .default
        }
        if let hist = snapshot.history {
            history = hist
            persisted.insert(.history)
        } else {
            history = .default
        }
        if let cat = snapshot.catalogSource {
            catalogSource = cat
            persisted.insert(.catalogSource)
        } else {
            catalogSource = .default
        }
        persistedSections = persisted
        if playback.positionOccurrenceID != queue.currentID {
            resetPosition()
        }
    }

    mutating func resetPosition() {
        playback.positionOccurrenceID = queue.currentID
        playback.positionSeconds = 0
    }

    var persistedPlayback: MusicPlaybackSettingsState {
        var value = playback
        value.positionSeconds = 0
        return value
    }

    func song(_ id: String) throws -> MusicSongRecord {
        guard let record = try songRows.song(id: id) else { throw MusicServiceError.notFound }
        return record
    }

    func projectSongs(_ ids: [String]) throws -> [String: MusicSongRecord] {
        let unique = Set(ids.filter { !$0.isEmpty })
        if unique.isEmpty { return [:] }
        let rows = try songRows.songs(ids: unique)
        var result: [String: MusicSongRecord] = [:]
        result.reserveCapacity(unique.count)
        for id in unique {
            guard let record = rows[id] else { throw MusicServiceError.notFound }
            result[id] = record
        }
        return result
    }

    func referenceSongs(_ ids: [String]) throws -> [String: MusicSongRecord] {
        do { return try projectSongs(ids) }
        catch MusicServiceError.notFound { throw MusicServiceError.corruptStorage }
    }

    func queueSongs() throws -> [String: MusicSongRecord] {
        var ids = queue.entries.map(\.songID)
        if let similar = queue.similar {
            if let ret = similar.returnQueue { ids += ret.entries.map(\.songID) }
            if let seedID = similar.seedSongID { ids.append(seedID) }
            ids += similar.batches.compactMap(\.basedOnSongID)
        }
        return try referenceSongs(ids)
    }
}

