// SPDX-License-Identifier: Apache-2.0
// History restoration semantics adapted from iWebPlus playback-history.js.
import Foundation
import MeowMusicPlatform
import MeowStorage

public actor MusicHistoryService {
    private struct Played: Sendable {
        let songID: String
        let day: String
        let at: Date
        let context: MusicPlayContext
    }
    private let dataDatabase: SQLiteDatabase
    private let songs: MusicSongService
    private let queue: MusicQueueService
    private let store: MusicHistoryStore
    private let scope: String
    private var temporaryPlays: [String: Played] = [:]
    public init(dataDatabase: SQLiteDatabase, songs: MusicSongService, queue: MusicQueueService,
                store: MusicHistoryStore, scope: String = "device") {
        self.dataDatabase = dataDatabase
        self.songs = songs
        self.queue = queue
        self.store = store
        self.scope = scope
    }

    public func archivePlaylist(_ queue: MusicQueueState) throws {
        guard !queue.entries.isEmpty, queue.source?.sourceType != "fm" else { return }
        let ids = Set(queue.entries.map(\.songID) + queue.entries.compactMap { $0.context.similarBasedOnSongId })
        try songs.persistTemporarySync(ids: ids)
        let playlist = MusicHistoryPlaylist(queue: queue)
        try dataDatabase.transactionSync { try MusicHistoryStore.archivePlaylist($0, scope: scope, playlist: playlist) }
        try store.remember(playlist)
    }

    public func recordPlayedSong(songID: String, context: MusicPlayContext = .empty, at: Date = Date()) throws {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        let day = formatter.string(from: at)
        let ids = Set([songID] + [context.similarBasedOnSongId].compactMap { $0 })
        try songs.persistTemporarySync(ids: ids)
        let durable = try dataDatabase.transactionSync { db in
            try MusicHistoryStore.recordSong(db, scope: scope, day: day, songID: songID, at: at, context: context)
            return try ids.isSubset(of: MusicSongStore.filterPersistedSongIDs(db, ids: ids))
        }
        if durable { temporaryPlays.removeValue(forKey: day + ":" + songID) }
        else { temporaryPlays[day + ":" + songID] = .init(songID: songID, day: day, at: at, context: context) }
    }

    public func flushDurableState() throws {
        let playlists = try store.pendingPlaylists()
        try dataDatabase.transactionSync { db in
            for playlist in playlists { try MusicHistoryStore.archivePlaylist(db, scope: scope, playlist: playlist) }
            for play in temporaryPlays.values { try MusicHistoryStore.recordSong(db, scope: scope, day: play.day, songID: play.songID, at: play.at, context: play.context) }
        }
        for playlist in playlists { try store.remember(playlist) }
        let references = Set(temporaryPlays.values.flatMap { [$0.songID] + [$0.context.similarBasedOnSongId].compactMap { $0 } })
        let persisted = try dataDatabase.readSync { try MusicSongStore.filterPersistedSongIDs($0, ids: references) }
        temporaryPlays = temporaryPlays.filter {
            !persisted.contains($0.value.songID) || $0.value.context.similarBasedOnSongId.map { !persisted.contains($0) } == true
        }
    }

    public func playedPlaylists() throws -> [MusicPlayedPlaylist] {
        let saved = try dataDatabase.readSync { try MusicHistoryStore.summaries($0, scope: scope) }
        var rows = Dictionary(uniqueKeysWithValues: saved.map { ($0.id, $0) })
        for playlist in try store.pendingPlaylists() {
            rows[playlist.id] = .init(id: playlist.id, title: playlist.title, count: playlist.queue.entries.count, at: playlist.at.timeIntervalSince1970 * 1000)
        }
        return rows.values.sorted { $0.at > $1.at }
    }

    public func playedSongs() throws -> [MusicPlayedSong] {
        let saved = try dataDatabase.readSync { db in
            try db.query("SELECT day_date,song_id,played_at_ms,context_id FROM music_history_day_songs WHERE scope=? ORDER BY played_at_ms DESC", [.text(scope)]) {
                (try $0.text(0), try $0.text(1), try $0.dateFromMillis(2), try $0.optionalText(3))
            }
        }
        let contexts = try dataDatabase.readSync { try MusicPlayContextStore.loadMap($0, ids: Set(saved.compactMap { $0.3 })) }
        var plays = Dictionary(uniqueKeysWithValues: saved.map {
            ($0.0 + ":" + $0.1, Played(songID: $0.1, day: $0.0, at: $0.2, context: $0.3.flatMap { contexts[$0] } ?? .empty))
        })
        plays.merge(temporaryPlays) { _, current in current }
        return try plays.values.sorted { $0.at > $1.at }.map {
            .init(date: $0.day, at: $0.at.timeIntervalSince1970 * 1000, track: try songs.readSongSync($0.songID),
                displayIdentity: .init(songID: $0.songID, occurrenceID: "", sourceType: $0.context.sourceType ?? "",
                    sourceID: $0.context.sourceId ?? "", hasContext: !$0.context.isEmpty))
        }
    }

    private func playlist(_ id: String) throws -> MusicHistoryPlaylist {
        if let value = try store.pendingPlaylists().first(where: { $0.id == id }) { return value }
        guard let value = try dataDatabase.readSync({ try MusicHistoryStore.playlist($0, scope: scope, id: id) }) else { throw MusicServiceError.notFound }
        return value
    }

    public func historyDetail(id: String) throws -> MusicHistoryDetail {
        let value = try playlist(id)
        let rows = try songs.readSongsSync(Set(value.queue.entries.map(\.songID)))
        return .init(summary: .init(id: id, title: value.title, count: value.queue.entries.count, at: value.at.timeIntervalSince1970 * 1000),
            entries: try value.queue.entries.map {
                guard var song = rows[$0.songID] else { throw MusicServiceError.corruptStorage }
                song.occurrenceID = $0.id
                return song
            }, selectedIndex: value.queue.entries.firstIndex { $0.id == value.queue.currentID } ?? value.queue.entries.indices.first,
            sourceLabel: value.context.sourceType)
    }

    public func restoreHistory(id: String, startIndex: Int?, expectedRevision: Int) async throws -> MusicQueueState {
        let value = try playlist(id)
        let index = startIndex ?? value.queue.entries.firstIndex { $0.id == value.queue.currentID } ?? 0
        let serial = value.queue.entries.compactMap { $0.id.hasPrefix("entry-") ? Int($0.id.dropFirst(6)) : nil }.max() ?? 0
        let currentSerial = try await queue.state().serial
        return try await queue.replaceEntries(value.queue.entries, startIndex: index, source: value.queue.source,
            expectedRevision: expectedRevision, serial: max(serial, currentSerial), priority: value.queue.priority, history: value.queue.history)
    }

    public func removeHistory(id: String) throws {
        try dataDatabase.transactionSync { try MusicHistoryStore.remove($0, scope: scope, id: id) }
        try store.forget(id)
        temporaryPlays = temporaryPlays.filter { $0.value.day != id }
    }

    public func clearHistory(_ category: MusicHistoryCategory) throws {
        try dataDatabase.transactionSync { db in
            let table = category == .songs ? "music_history_days" : "music_history_playlists"
            try db.execute("DELETE FROM \(table) WHERE scope=?", [.text(scope)])
            try MusicPlayContextStore.pruneOrphans(db)
            try MusicSongStore.pruneOrphans(db)
        }
        if category == .songs { temporaryPlays.removeAll() }
        else { try store.forget() }
    }

    public func close() throws {
        guard dataDatabase.isAvailable else {
            temporaryPlays.removeAll()
            return
        }
        try flushDurableState()
    }
}
