import Foundation
import MeowMusicPlatform
import MeowStorage

struct MusicHistoryPlaylist: Sendable {
    var id: String
    var at: Date
    var title: String
    var context: MusicPlayContext
    var queue: MusicQueueState
    init(queue: MusicQueueState, id: String = UUID().uuidString.lowercased(), at: Date = Date()) {
        self.id = id
        self.at = at
        self.title = queue.source?.title ?? queue.source?.sourceTitle ?? "播放列表"
        self.context = queue.entries.first?.context ?? .empty
        self.queue = queue
    }
}

public final class MusicHistoryStore: @unchecked Sendable {
    private let dataDatabase: SQLiteDatabase
    private var temporaryPlaylists: [String: MusicHistoryPlaylist] = [:]

    public init(dataDatabase: SQLiteDatabase) { self.dataDatabase = dataDatabase }

    func remember(_ playlist: MusicHistoryPlaylist) throws {
        try dataDatabase.writeSync { db in
            let ids = Set(playlist.queue.entries.map(\.songID) + playlist.queue.entries.compactMap { $0.context.similarBasedOnSongId } + [playlist.context.similarBasedOnSongId].compactMap { $0 })
            let persisted = try MusicSongStore.filterPersistedSongIDs(db, ids: ids)
            if ids.isSubset(of: persisted) { temporaryPlaylists.removeValue(forKey: playlist.id) }
            else { temporaryPlaylists[playlist.id] = playlist }
        }
    }

    func pendingPlaylists() throws -> [MusicHistoryPlaylist] {
        try dataDatabase.writeSync { _ in Array(temporaryPlaylists.values) }
    }

    func forget(_ id: String? = nil) throws {
        try dataDatabase.writeSync { _ in
            if let id { temporaryPlaylists.removeValue(forKey: id) }
            else { temporaryPlaylists.removeAll() }
        }
    }

    static func archivePlaylist(_ db: SQLiteConnection, scope: String, playlist: MusicHistoryPlaylist) throws {
        let referenced = Set(playlist.queue.entries.map(\.songID) + playlist.queue.entries.compactMap { $0.context.similarBasedOnSongId } + [playlist.context.similarBasedOnSongId].compactMap { $0 })
        let persistedSongIDs = try MusicSongStore.filterPersistedSongIDs(db, ids: referenced)
        let entries = playlist.queue.entries.filter { persistedSongIDs.contains($0.songID) }
        guard !entries.isEmpty else {
            try remove(db, scope: scope, id: playlist.id)
            return
        }
        let entryIDs = Set(entries.map(\.id))
        let source = playlist.queue.source ?? .empty
        let context = MusicQueueStore.sanitized(playlist.context, persistedSongIDs: persistedSongIDs)
        let contextID = try MusicPlayContextStore.upsert(db, context: context)
        try db.upsert("music_history_playlists", columns: ["scope", "playlist_id", "position", "played_at_ms", "title", "current_id"] + MusicPlayContext.sourceColumns(prefix: "source_"),
            values: [.text(scope), .text(playlist.id), .integer(Int(playlist.at.timeIntervalSince1970 * 1000)), .epochMillis(playlist.at), .text(playlist.title),
                .optional(playlist.queue.currentID.flatMap { entryIDs.contains($0) ? $0 : nil })] + source.sourceSQLiteValues, key: ["scope", "playlist_id"])
        try db.upsert("ios_music_history_playlist_extras", columns: ["scope", "playlist_id"] + MusicPlayContext.sourceExtrasColumns(prefix: "source_") + ["context_id"],
            values: [.text(scope), .text(playlist.id)] + source.sourceExtrasSQLiteValues + [.optional(contextID)], key: ["scope", "playlist_id"])
        try db.execute("DELETE FROM music_history_playlist_entries WHERE scope=? AND playlist_id=?", [.text(scope), .text(playlist.id)])
        for (position, entry) in entries.enumerated() {
            let entryContext = MusicQueueStore.sanitized(entry.context, persistedSongIDs: persistedSongIDs)
            let entryContextID = try MusicPlayContextStore.upsert(db, context: entryContext)
            try db.execute("INSERT INTO music_history_playlist_entries(scope,playlist_id,entry_id,position,song_id,context_id) VALUES(?,?,?,?,?,?)",
                [.text(scope), .text(playlist.id), .text(entry.id), .integer(position), .text(entry.songID), .optional(entryContextID)])
        }
        try db.execute("DELETE FROM music_history_playlist_lists WHERE scope=? AND playlist_id=?", [.text(scope), .text(playlist.id)])
        for (kind, values) in [("priority", playlist.queue.priority), ("history", playlist.queue.history)] {
            for (position, value) in values.filter(entryIDs.contains).enumerated() {
                try db.execute("INSERT INTO music_history_playlist_lists(scope,playlist_id,list_kind,position,item_value) VALUES(?,?,?,?,?)",
                    [.text(scope), .text(playlist.id), .text(kind), .integer(position), .text(value)])
            }
        }
        try MusicPlayContextStore.pruneOrphans(db)
    }

    static func playlist(_ db: SQLiteConnection, scope: String, id: String) throws -> MusicHistoryPlaylist? {
        guard let header = try db.queryOne("SELECT p.played_at_ms,p.title,p.current_id,p.source_id,p.source_title,p.source_platform,e.source_type,e.source_source_title,e.source_source_id,e.source_playlist,e.source_seed_entry_id,e.source_remote_session,e.source_daily_branch,e.source_search_keyword,e.context_id FROM music_history_playlists p LEFT JOIN ios_music_history_playlist_extras e ON e.scope=p.scope AND e.playlist_id=p.playlist_id WHERE p.scope=? AND p.playlist_id=?",
            [.text(scope), .text(id)], map: { c in
                (try c.dateFromMillis(0), try c.text(1), try c.optionalText(2), try MusicPlayContext.readSource(from: c, offset: 3), try c.optionalText(14))
            }) else { return nil }
        let raw = try db.query("SELECT entry_id,song_id,context_id FROM music_history_playlist_entries WHERE scope=? AND playlist_id=? ORDER BY position", [.text(scope), .text(id)]) {
            (try $0.text(0), try $0.text(1), try $0.optionalText(2))
        }
        let contexts = try MusicPlayContextStore.loadMap(db, ids: Set(raw.compactMap { $0.2 } + [header.4].compactMap { $0 }))
        var lists: [String: [String]] = [:]
        try db.scan("SELECT list_kind,item_value FROM music_history_playlist_lists WHERE scope=? AND playlist_id=? ORDER BY list_kind,position", [.text(scope), .text(id)]) {
            lists[try $0.text(0), default: []].append(try $0.text(1))
        }
        var playlist = MusicHistoryPlaylist(queue: .init(currentID: header.2, source: header.3,
            entries: raw.map { .init(id: $0.0, songID: $0.1, context: $0.2.flatMap { contexts[$0] } ?? .empty) },
            priority: lists["priority"] ?? [], history: lists["history"] ?? []), id: id, at: header.0)
        playlist.title = header.1
        playlist.context = header.4.flatMap { contexts[$0] } ?? .empty
        return playlist
    }

    static func recordSong(_ db: SQLiteConnection, scope: String, day: String, songID: String, at: Date, context: MusicPlayContext) throws {
        let persistedSongIDs = try MusicSongStore.filterPersistedSongIDs(db, ids: Set([songID] + [context.similarBasedOnSongId].compactMap { $0 }))
        guard persistedSongIDs.contains(songID) else { return }
        let contextID = try MusicPlayContextStore.upsert(db, context: MusicQueueStore.sanitized(context, persistedSongIDs: persistedSongIDs))
        try db.upsert("music_history_days", columns: ["scope", "day_date", "position", "day_id", "updated_at_ms"],
            values: [.text(scope), .text(day), .integer(Int(at.timeIntervalSince1970 * 1000)), .text(day), .epochMillis(at)], key: ["scope", "day_date"])
        try db.upsert("music_history_day_songs", columns: ["scope", "day_date", "song_id", "position", "played_at_ms", "context_id"],
            values: [.text(scope), .text(day), .text(songID), .integer(Int(at.timeIntervalSince1970 * 1000)), .epochMillis(at), .optional(contextID)], key: ["scope", "day_date", "song_id"])
        try MusicPlayContextStore.pruneOrphans(db)
    }

    static func remove(_ db: SQLiteConnection, scope: String, id: String) throws {
        try db.execute("DELETE FROM music_history_playlists WHERE scope=? AND playlist_id=?", [.text(scope), .text(id)])
        try db.execute("DELETE FROM music_history_days WHERE scope=? AND day_id=?", [.text(scope), .text(id)])
        try MusicPlayContextStore.pruneOrphans(db)
        try MusicSongStore.pruneOrphans(db)
    }

    static func summaries(_ db: SQLiteConnection, scope: String) throws -> [MusicPlayedPlaylist] {
        try db.query("SELECT p.playlist_id,p.title,count(e.entry_id),p.played_at_ms FROM music_history_playlists p JOIN music_history_playlist_entries e ON e.scope=p.scope AND e.playlist_id=p.playlist_id WHERE p.scope=? GROUP BY p.playlist_id ORDER BY p.position DESC", [.text(scope)]) {
            .init(id: try $0.text(0), title: try $0.text(1), count: try $0.integer(2), at: Double(try $0.int64(3)))
        }
    }
}
