import Foundation
import MeowContracts
import MeowJSON
import MeowMusicPlatform
import MeowStorage

extension MusicPersonalDataTransfer {
    static func importPlaybackSections(
        _ fields: JSONObject.Fields,
        db: SQLiteConnection,
        scope: String,
        context: MusicTransferImportContext,
        history: MusicHistoryService
    ) throws -> (groups: [SettingsTransferGroupResult], queueChanged: Bool, historyChanged: Bool, clearSongs: Bool, clearPlaylists: Bool) {
        var groups: [SettingsTransferGroupResult] = []
        var queueChanged = false
        var historyChanged = false
        var clearSongs = false
        var clearPlaylists = false
        func unadopted(_ name: String) {
            groups.append(.init(domain: "personalData", group: "music.\(name)", unadopted: 1,
                unadoptedReasons: ["Music transfer record could not be adopted by this importer"], touched: true))
        }
        func text(_ fields: JSONObject.Fields, _ key: String) -> String? { fields[key] as? String }
        func millis(_ value: Any?) -> Int64? { (value as? JSONNumber)?.exactDouble.flatMap { $0.isFinite && $0.rounded() == $0 ? Int64(exactly: $0) : nil } }
        func source(_ value: Any?) -> MusicPlayContext? {
            guard let value = value as? JSONObject.Fields else { return .empty }
            let kind = text(value, "kind")
            if kind == "fm" { return nil }
            var result = MusicPlayContext(id: text(value, "id"), title: text(value, "title"), sourceType: kind, platform: text(value, "platform"))
            if let extras = value["iosExtras"] as? JSONObject.Fields {
                result.sourceTitle = text(extras, "sourceTitle"); result.sourceId = text(extras, "sourceId")
                result.playlist = text(extras, "playlist"); result.seedEntryId = text(extras, "seedEntryId")
                result.remoteSession = text(extras, "remoteSession"); result.dailyBranch = text(extras, "dailyBranch")
                result.searchKeyword = text(extras, "searchKeyword")
            }
            return result
        }
        func mappedEntries(_ raw: Any?) -> ([MusicQueueEntry], Int) {
            guard let values = raw as? [Any] else { return ([], 1) }
            var result: [MusicQueueEntry] = [], skipped = 0
            for item in values {
                guard let fields = item as? JSONObject.Fields, let ref = text(fields, "songRef"), let song = context.songMap[ref] else { skipped += 1; continue }
                let playContext = (text(fields, "iosContextRef") ?? text(fields, "contextRef")).flatMap { context.contexts[$0] } ?? .empty
                result.append(.init(id: text(fields, "entryId") ?? UUID().uuidString.lowercased(), songID: song, context: playContext))
            }
            return (result, skipped)
        }
        if let raw = fields["queue"], !(raw is NSNull) {
            if let q = raw as? JSONObject.Fields, let src = source(q["source"]), let rawEntries = q["entries"] as? [Any] {
            let (entries, skipped) = mappedEntries(rawEntries)
            let priority = q["priority"] as? [String] ?? [], listHistory = q["history"] as? [String] ?? []
            try ensureQueueStateRow(db, scope: scope)
            let revision = try db.queryOne("SELECT revision,serial FROM music_queue_state WHERE scope=?", [.text(scope)]) { (try $0.integer(0), try $0.integer(1)) }!
            let current = text(q, "currentEntryId").flatMap { id in entries.contains(where: { $0.id == id }) ? id : nil }
            try db.execute("UPDATE music_queue_state SET current_id=?,serial=?,revision=?,source_id=?,source_title=?,source_platform=? WHERE scope=?",
                [.optional(current), .integer(revision.1 + 1), .integer(revision.0 + 1)] + src.sourceSQLiteValues + [.text(scope)])
            try db.upsert("ios_music_queue_extras", columns: ["scope", "run_id"] + MusicPlayContext.sourceExtrasColumns(prefix: "source_"), values: [.text(scope), .null] + src.sourceExtrasSQLiteValues, key: ["scope"])
            try db.execute("DELETE FROM music_queue_entries WHERE scope=?", [.text(scope)])
            try db.execute("DELETE FROM music_queue_list_items WHERE scope=?", [.text(scope)])
            try db.execute("DELETE FROM ios_music_queue_similar_state WHERE scope=?", [.text(scope)])
            for (i, entry) in entries.enumerated() {
                let cid = try MusicPlayContextStore.upsert(db, context: entry.context)
                try db.execute("INSERT INTO music_queue_entries(scope,entry_id,position,song_id,context_id) VALUES(?,?,?,?,?)", [.text(scope), .text(entry.id), .integer(i), .text(entry.songID), .optional(cid)])
            }
            for (kind, items) in [("priority", priority), ("history", listHistory)] {
                for (i, item) in items.enumerated() { try db.execute("INSERT INTO music_queue_list_items(scope,list_kind,position,item_value) VALUES(?,?,?,?)", [.text(scope), .text(kind), .integer(i), .text(item)]) }
            }
            if skipped > 0 { unadopted("queue") }; queueChanged = true
            } else { unadopted("queue") }
        }
        if let raw = fields["historyDays"], !(raw is NSNull) {
            if let days = raw as? [Any] {
            if days.isEmpty {
                try db.execute("DELETE FROM music_history_day_songs WHERE scope=?", [.text(scope)])
                try db.execute("DELETE FROM music_history_days WHERE scope=?", [.text(scope)]); historyChanged = true; clearSongs = true
            } else {
                for item in days {
                    guard let day = item as? JSONObject.Fields, let date = text(day, "dayDate"), date.count == 10,
                          let updated = millis(day["updatedAtMs"]), let plays = day["songs"] as? [Any] else { unadopted("historyDays"); continue }
                    var songs: [String: (Int64, String?)] = [:]
                    for row in try db.query("SELECT song_id,played_at_ms,context_id FROM music_history_day_songs WHERE scope=? AND day_date=?", [.text(scope), .text(date)], map: { (try $0.text(0), try $0.int64(1), try $0.optionalText(2)) }) { songs[row.0] = (row.1, row.2) }
                    for play in plays {
                        guard let p = play as? JSONObject.Fields, let ref = text(p, "songRef"), let song = context.songMap[ref], let at = millis(p["playedAtMs"]) else { continue }
                        let cid: String?
                        if let contextRef = (text(p, "iosContextRef") ?? text(p, "contextRef")), let playContext = context.contexts[contextRef] {
                            cid = try MusicPlayContextStore.upsert(db, context: playContext)
                        } else {
                            cid = nil
                        }
                        if songs[song] == nil || songs[song]!.0 < at { songs[song] = (at, cid) }
                    }
                    try db.upsert("music_history_days", columns: ["scope", "day_date", "position", "day_id", "updated_at_ms"], values: [.text(scope), .text(date), .integer(updated), .text(date), .integer(updated)], key: ["scope", "day_date"])
                    try db.execute("DELETE FROM music_history_day_songs WHERE scope=? AND day_date=?", [.text(scope), .text(date)])
                    for (position, row) in songs.sorted(by: { $0.value.0 > $1.value.0 }).enumerated() {
                        try db.execute("INSERT INTO music_history_day_songs(scope,day_date,song_id,position,played_at_ms,context_id) VALUES(?,?,?,?,?,?)", [.text(scope), .text(date), .text(row.key), .integer(position), .integer(row.value.0), .optional(row.value.1)])
                    }
                    historyChanged = true
                }
            }
            } else { unadopted("historyDays") }
        }
        if let raw = fields["historyPlaylists"], !(raw is NSNull) {
            if let playlists = raw as? [Any] {
            if playlists.isEmpty {
                try db.execute("DELETE FROM ios_music_history_playlist_extras WHERE scope=?", [.text(scope)])
                try db.execute("DELETE FROM music_history_playlist_lists WHERE scope=?", [.text(scope)])
                try db.execute("DELETE FROM music_history_playlist_entries WHERE scope=?", [.text(scope)])
                try db.execute("DELETE FROM music_history_playlists WHERE scope=?", [.text(scope)]); historyChanged = true; clearPlaylists = true
            } else {
                for item in playlists {
                    guard let p = item as? JSONObject.Fields, let id = text(p, "playlistId"), let at = millis(p["playedAtMs"]),
                          let src = source(p["source"]), let title = text(p, "title"), let rawEntries = p["entries"] as? [Any] else { unadopted("historyPlaylists"); continue }
                    let old = try db.queryOne("SELECT played_at_ms FROM music_history_playlists WHERE scope=? AND playlist_id=?", [.text(scope), .text(id)], map: { try $0.int64(0) })
                    guard old == nil || at > old! else { continue }
                    let (entries, skipped) = mappedEntries(rawEntries)
                    try db.upsert("music_history_playlists", columns: ["scope", "playlist_id", "position", "played_at_ms", "title", "current_id"] + MusicPlayContext.sourceColumns(prefix: "source_"),
                        values: [.text(scope), .text(id), .integer(at), .integer(at), .text(title), .optional(text(p, "currentEntryId"))] + src.sourceSQLiteValues, key: ["scope", "playlist_id"])
                    let playlistContext = (text(p, "iosContextRef") ?? text(p, "contextRef")).flatMap { context.contexts[$0] } ?? .empty
                    let contextID = try MusicPlayContextStore.upsert(db, context: playlistContext)
                    try db.upsert("ios_music_history_playlist_extras", columns: ["scope", "playlist_id"] + MusicPlayContext.sourceExtrasColumns(prefix: "source_") + ["context_id"],
                        values: [.text(scope), .text(id)] + src.sourceExtrasSQLiteValues + [.optional(contextID)], key: ["scope", "playlist_id"])
                    try db.execute("DELETE FROM music_history_playlist_entries WHERE scope=? AND playlist_id=?", [.text(scope), .text(id)])
                    try db.execute("DELETE FROM music_history_playlist_lists WHERE scope=? AND playlist_id=?", [.text(scope), .text(id)])
                    for (position, entry) in entries.enumerated() {
                        let cid = try MusicPlayContextStore.upsert(db, context: entry.context)
                        try db.execute("INSERT INTO music_history_playlist_entries(scope,playlist_id,entry_id,position,song_id,context_id) VALUES(?,?,?,?,?,?)", [.text(scope), .text(id), .text(entry.id), .integer(position), .text(entry.songID), .optional(cid)])
                    }
                    for (kind, values) in [("priority", p["priority"] as? [String] ?? []), ("history", p["history"] as? [String] ?? [])] {
                        for (position, value) in values.enumerated() { try db.execute("INSERT INTO music_history_playlist_lists(scope,playlist_id,list_kind,position,item_value) VALUES(?,?,?,?,?)", [.text(scope), .text(id), .text(kind), .integer(position), .text(value)]) }
                    }
                    if skipped > 0 { unadopted("historyPlaylists") }; historyChanged = true
                }
            }
            } else { unadopted("historyPlaylists") }
        }
        return (groups, queueChanged, historyChanged, clearSongs, clearPlaylists)
    }
}
