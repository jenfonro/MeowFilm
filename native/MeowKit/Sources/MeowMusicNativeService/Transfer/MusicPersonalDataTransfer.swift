import Foundation
import MeowContracts
import MeowJSON
import MeowMusicPlatform
import MeowStorage

public enum MusicPersonalDataTransfer {
    public struct ImportOutcome: Sendable {
        public let groups: [SettingsTransferGroupResult]
        public let collectionsChanged: Bool
        public let queueChanged: Bool
        public let historyChanged: Bool

        public init(groups: [SettingsTransferGroupResult], collectionsChanged: Bool, queueChanged: Bool, historyChanged: Bool) {
            self.groups = groups
            self.collectionsChanged = collectionsChanged
            self.queueChanged = queueChanged
            self.historyChanged = historyChanged
        }
    }

    public static func exportPersonalData(database: SQLiteDatabase, scope: String = "device") async throws -> [String: Any] {
        try await database.snapshot { db in
            var songIDs = Set<String>()
            var contextIDs = Set<String>()
            func add(_ song: String, _ context: String?) {
                songIDs.insert(song)
                if let context { contextIDs.insert(context) }
            }
            func source(_ value: MusicPlayContext?) -> [String: Any]? {
                guard let value else { return nil }
                var item: [String: Any] = ["id": value.id as Any? ?? NSNull(), "title": value.title as Any? ?? NSNull(),
                    "platform": value.platform as Any? ?? NSNull(), "kind": value.sourceType as Any? ?? NSNull()]
                let extras = contextExtras(value)
                if !extras.isEmpty { item["iosExtras"] = extras }
                return item
            }
            func lists(_ table: String, _ whereClause: String, _ args: [SQLiteValue]) throws -> (priority: [String], history: [String]) {
                var result: [String: [String]] = [:]
                try db.scan("SELECT list_kind,item_value FROM \(table) WHERE \(whereClause) ORDER BY list_kind,position", args) {
                    result[try $0.text(0), default: []].append(try $0.text(1))
                }
                return (result["priority"] ?? [], result["history"] ?? [])
            }
            func entries(_ sql: String, _ args: [SQLiteValue]) throws -> [[String: Any]] {
                try db.query(sql, args) { c in
                    let song = try c.text(1), context = try c.optionalText(2)
                    add(song, context)
                    return ["entryId": try c.text(0), "songRef": song, "contextRef": context as Any? ?? NSNull()]
                }
            }
            var payload: [String: Any] = [:]
            if let queue = try MusicQueueStore.read(db, scope: scope), queue.source?.sourceType != "fm" {
                let qEntries = try db.query("SELECT entry_id,song_id,context_id FROM music_queue_entries WHERE scope=? ORDER BY position", [.text(scope)]) { row -> [String: Any] in
                    let song = try row.text(1), context = try row.optionalText(2)
                    add(song, context)
                    return ["entryId": try row.text(0), "songRef": song, "contextRef": context as Any? ?? NSNull()]
                }
                var result: [String: Any] = ["currentEntryId": queue.currentID as Any? ?? NSNull(), "entries": qEntries,
                    "priority": queue.priority, "history": queue.history]
                if let source = source(queue.source) { result["source"] = source }
                payload["queue"] = result
            }
            var days = try db.query("SELECT day_date,updated_at_ms FROM music_history_days WHERE scope=? ORDER BY day_date DESC", [.text(scope)]) { c -> [String: Any] in
                let day = try c.text(0)
                let rows = try db.query("SELECT song_id,played_at_ms,context_id FROM music_history_day_songs WHERE scope=? AND day_date=? ORDER BY played_at_ms DESC,position DESC", [.text(scope), .text(day)]) { row -> [String: Any] in
                    let song = try row.text(0), context = try row.optionalText(2)
                    add(song, context)
                    return ["songRef": song, "playedAtMs": try row.int64(1), "contextRef": context as Any? ?? NSNull()]
                }
                return ["dayDate": day, "updatedAtMs": try c.int64(1), "songs": rows]
            }
            var playlists = try db.query("SELECT p.playlist_id,p.played_at_ms,p.title,p.current_id,p.source_id,p.source_title,p.source_platform,e.source_type,e.source_source_title,e.source_source_id,e.source_playlist,e.source_seed_entry_id,e.source_remote_session,e.source_daily_branch,e.source_search_keyword,e.context_id FROM music_history_playlists p LEFT JOIN ios_music_history_playlist_extras e ON e.scope=p.scope AND e.playlist_id=p.playlist_id WHERE p.scope=? ORDER BY p.position", [.text(scope)]) { c -> [String: Any] in
                let context = try MusicPlayContext.read(from: c, offset: 4)
                let id = try c.text(0)
                let rows = try entries("SELECT entry_id,song_id,context_id FROM music_history_playlist_entries WHERE scope=? AND playlist_id=? ORDER BY position", [.text(scope), .text(id)])
                let list = try lists("music_history_playlist_lists", "scope=? AND playlist_id=?", [.text(scope), .text(id)])
                var item: [String: Any] = ["playlistId": id, "playedAtMs": try c.int64(1), "title": try c.text(2),
                    "currentEntryId": try c.optionalText(3) as Any? ?? NSNull(), "entries": rows,
                    "priority": list.priority, "history": list.history]
                if let value = source(context) { item["source"] = value }
                if let contextID = try c.optionalText(15) { contextIDs.insert(contextID); item["iosContextRef"] = contextID }
                return item
            }
            var collections = try db.query("SELECT collection_id,name,kind,manual_order,locally_created,rename_conflict FROM music_collections WHERE scope=? AND deleted=0 ORDER BY position,collection_id", [.text(scope)]) { c -> [String: Any] in
                let id = try c.text(0)
                let songs = try db.query("SELECT song_id FROM music_collection_songs WHERE scope=? AND collection_id=? ORDER BY position", [.text(scope), .text(id)]) { row in
                    let song = try row.text(0); add(song, nil); return song
                }
                let bindings = try db.query("SELECT platform,account_id,remote_id,writable,name,system_default FROM music_collection_bindings WHERE scope=? AND collection_id=? ORDER BY binding_index", [.text(scope), .text(id)]) { row in
                    ["platform": try row.text(0), "accountId": try row.text(1), "remoteId": try row.text(2), "writable": try row.bool(3), "name": try row.optionalText(4) as Any? ?? NSNull(), "systemDefault": try row.bool(5)] as [String: Any]
                }
                return ["collectionId": id, "name": try c.text(1), "kind": try c.text(2), "manualOrder": try c.bool(3),
                    "locallyCreated": try c.bool(4), "renameConflict": try c.bool(5), "songRefs": songs, "bindings": bindings]
            }
            let network = try db.query("SELECT platform,remote_id,name,creator,artwork,song_count FROM ios_music_network_references WHERE scope=? AND present=1 ORDER BY position,ref_id", [.text(scope)]) { c in
                ["platform": try c.text(0), "remoteId": try c.text(1), "name": try c.text(2), "creator": try c.text(3), "artwork": try c.text(4), "songCount": try c.int64(5)] as [String: Any]
            }
            let songs = try MusicSongStore.readSongs(db, ids: songIDs)
            let contexts = try MusicPlayContextStore.loadMap(db, ids: contextIDs)
            let orderedSongs = songIDs.sorted().compactMap { id -> (String, MusicSong)? in guard let song = songs[id], !song.sources.isEmpty else { return nil }; return (id, song) }
            var songRefs: [String: String] = [:], songPayload: [String: Any] = [:]
            for (index, pair) in orderedSongs.enumerated() {
                let ref = "s_\(index + 1)"; songRefs[pair.0] = ref
                songPayload[ref] = try encodeSong(pair.1)
            }
            let contextRefs = Dictionary(uniqueKeysWithValues: contextIDs.sorted().enumerated().map { ($0.element, "c_\($0.offset + 1)") })
            func refEntries(_ values: [[String: Any]]) -> [[String: Any]] {
                values.compactMap { value in
                    guard let id = value["songRef"] as? String, let ref = songRefs[id] else { return nil }
                    var item = value; item["songRef"] = ref
                    if let context = item["contextRef"] as? String { item["contextRef"] = contextRefs[context] ?? NSNull() }
                    return item
                }
            }
            let contextPayload = Dictionary(uniqueKeysWithValues: contextRefs.compactMap { id, ref in contexts[id].map { (ref, encodeContext($0)) } })
            for index in days.indices { days[index]["songs"] = refEntries(days[index]["songs"] as! [[String: Any]]) }
            for index in playlists.indices {
                playlists[index]["entries"] = refEntries(playlists[index]["entries"] as! [[String: Any]])
                if let context = playlists[index].removeValue(forKey: "iosContextRef") as? String {
                    playlists[index]["iosContextRef"] = contextRefs[context] ?? NSNull()
                }
            }
            if var queue = payload["queue"] as? [String: Any] { queue["entries"] = refEntries(queue["entries"] as! [[String: Any]]); payload["queue"] = queue }
            for index in collections.indices { collections[index]["songRefs"] = (collections[index]["songRefs"] as! [String]).compactMap { songRefs[$0] } }
            payload["songs"] = songPayload; payload["playContexts"] = contextPayload
            payload["historyDays"] = days; payload["historyPlaylists"] = playlists
            payload["collections"] = collections; payload["networkPlaylists"] = network
            return payload
        }
    }

    public static func importPersonalData(_ fields: JSONObject.Fields, database: SQLiteDatabase, songs: MusicSongService, history: MusicHistoryService, scope: String = "device") async throws -> ImportOutcome {
        try await importPersonalDataSections(fields, database: database, songs: songs, history: history, scope: scope)
    }
}

private func contextExtras(_ value: MusicPlayContext) -> [String: Any] {
    var result: [String: Any] = [:]
    for (key, item) in [("collectionId", value.collectionId), ("provider", value.provider), ("remoteSession", value.remoteSession), ("similarBatchId", value.similarBatchId), ("similarProvider", value.similarProvider)] {
        if let item { result[key] = item }
    }
    return result
}

private func encodeContext(_ value: MusicPlayContext) -> [String: Any] {
    var result: [String: Any] = [:]
    for (key, item) in [("id", value.id), ("title", value.title), ("seedEntryId", value.seedEntryId), ("sourceTitle", value.sourceTitle), ("playlist", value.playlist), ("sourceType", value.sourceType), ("sourceId", value.sourceId), ("searchKeyword", value.searchKeyword), ("dailyBranch", value.dailyBranch)] { if let item { result[key] = item } }
    let extras = contextExtras(value); if !extras.isEmpty { result["iosExtras"] = extras }
    return result
}

private func encodeSong(_ song: MusicSong) throws -> [String: Any] {
    ["title": song.title, "artist": song.artistText, "artists": song.artists, "album": song.album,
     "duration": song.durationSeconds, "baselineDuration": song.baselineDuration as Any? ?? NSNull(),
     "coverUrl": song.coverURL?.absoluteString as Any? ?? NSNull(), "artworkSourceKey": song.artworkSourceKey as Any? ?? NSNull(),
     "artworkSourceImage": song.artworkSourceImage as Any? ?? NSNull(),
     "sources": try song.sources.map { source in
        var item: [String: Any] = ["sourceKey": source.sourceKey, "platform": source.platform]
        for key in ["source", "songmid", "mid", "id", "hash", "name", "singer", "albumName", "duration", "img", "qualityKnown", "artistNames"] {
            if let value = MusicWireCodec.field(key, in: source.musicInfo) {
                let outputKey = key == "source" ? "infoSource" : key == "id" ? "nativeId" : key == "artistNames" ? "artists" : key
                if ["songmid", "mid", "id", "hash"].contains(key) {
                    let id = MusicWireCodec.exactID(value)
                    if !id.isEmpty { item[outputKey] = id }
                } else {
                    item[outputKey] = try treeJSON(value)
                }
            }
        }
        if let extras = source.extras { item["extras"] = try treeJSON(extras) }
        return item
     }]
}

private func treeJSON(_ value: SQLiteTreeValue) throws -> Any {
    switch value {
    case .null: return NSNull()
    case .boolean(let value): return value
    case .exactNumber(let value): return NSDecimalNumber(string: value)
    case .number(let value): return value
    case .text(let value): return value
    case .array(let values): return try values.map(treeJSON)
    case .object(let fields): return try Dictionary(uniqueKeysWithValues: fields.map { ($0.name, try treeJSON($0.value)) })
    }
}
