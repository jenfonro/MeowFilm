import Foundation
import MeowContracts
import MeowJSON
import MeowMusicPlatform
import MeowRuntime
import MeowStorage

struct MusicTransferImportContext {
    let songMap: [String: String]
    let contexts: [String: MusicPlayContext]
}

extension MusicPersonalDataTransfer {
    static func importPersonalDataSections(
        _ fields: JSONObject.Fields,
        database: SQLiteDatabase,
        songs: MusicSongService,
        history: MusicHistoryService,
        scope: String
    ) async throws -> ImportOutcome {
        let outcome = try await database.transaction { db in
            var groups: [SettingsTransferGroupResult] = []
            var collectionChanged = false
            var notifyCollections = false
            let songMap = try parseAndAdoptSongs(fields, db: db, songs: songs)
            let contexts = parsePlayContexts(fields, songMap: songMap)
            let importCtx = MusicTransferImportContext(songMap: songMap, contexts: contexts)
            if let result = try importCollections(fields, db: db, scope: scope, context: importCtx) {
                groups.append(result.group)
                collectionChanged = result.changed
                notifyCollections = result.notify
            }
            if let result = try importNetworkPlaylists(fields, db: db, scope: scope) {
                groups.append(result)
            }
            let playback = try importPlaybackSections(fields, db: db, scope: scope, context: importCtx, history: history)
            groups.append(contentsOf: playback.groups)
            try MusicPlayContextStore.pruneOrphans(db)
            try MusicSongStore.pruneOrphans(db)
            return (groups, collectionChanged, notifyCollections, playback.queueChanged, playback.historyChanged, playback.clearSongs, playback.clearPlaylists)
        }
        if outcome.5 { try await history.clearHistory(.songs) }
        if outcome.6 { try await history.clearHistory(.playlists) }
        if outcome.2 { SyncOutboxWriter.notifyReady(domain: "music_collection") }
        return ImportOutcome(groups: outcome.0, collectionsChanged: outcome.1, queueChanged: outcome.3, historyChanged: outcome.4)
    }

    private static func parseAndAdoptSongs(_ fields: JSONObject.Fields, db: SQLiteConnection, songs: MusicSongService) throws -> [String: String] {
        guard let rows = fields.fields("songs") else { return [:] }
        var refs: [String] = [], parsed: [MusicSong] = []
        for (ref, raw) in rows {
            guard let row = raw as? JSONObject.Fields, let sources = row["sources"] as? [Any] else { continue }
            var online: [MusicSongSource] = []
            for item in sources {
                guard let source = item as? JSONObject.Fields,
                      let key = source["sourceKey"] as? String, let platform = source["platform"] as? String else { continue }
                var info = JSONObject.Fields()
                for (name, value) in source where !["sourceKey", "platform", "extras"].contains(name) {
                    info[name == "infoSource" ? "source" : name == "nativeId" ? "id" : name == "artists" ? "artistNames" : name] = value
                }
                let musicInfo = try tree(info)
                let extras = try source.fields("extras").map(tree)
                online.append(MusicSongSource(sourceKey: key, platform: platform, musicInfo: musicInfo, extras: extras))
            }
            guard !online.isEmpty else { continue }
            let song = MusicSong(songID: ref, title: row["title"] as? String ?? "", artists: strings(row["artists"]),
                artistText: row["artist"] as? String ?? "", album: row["album"] as? String ?? "",
                durationSeconds: number(row["duration"]) ?? 0, baselineDuration: number(row["baselineDuration"]),
                coverURL: (row["coverUrl"] as? String).flatMap(URL.init(string:)),
                artworkSourceKey: row["artworkSourceKey"] as? String, artworkSourceImage: row["artworkSourceImage"] as? String, sources: online)
            refs.append(ref); parsed.append(song)
        }
        let policy = try MusicPreferencesService.readMetadata(db, scope: "device")
        let adopted = try songs.adoptInTransaction(db, songs: parsed, durable: true, metadataPolicy: policy)
        return Dictionary(uniqueKeysWithValues: zip(refs, adopted).map { ($0.0, $0.1.songID) })
    }

    private static func parsePlayContexts(_ fields: JSONObject.Fields, songMap: [String: String]) -> [String: MusicPlayContext] {
        guard let rows = fields.fields("playContexts") else { return [:] }
        var result: [String: MusicPlayContext] = [:]
        for (ref, raw) in rows {
            guard let row = raw as? JSONObject.Fields else { continue }
            let extra = row.fields("iosExtras")
            let basedRef = (extra?["similarBasedOnSongId"] ?? extra?["similarBasedOnSongID"]) as? String
            result[ref] = MusicPlayContext(id: row["id"] as? String, title: row["title"] as? String,
                seedEntryId: row["seedEntryId"] as? String, collectionId: extra?["collectionId"] as? String,
                sourceTitle: row["sourceTitle"] as? String, playlist: row["playlist"] as? String,
                sourceType: row["sourceType"] as? String, sourceId: row["sourceId"] as? String,
                platform: extra?["platform"] as? String, searchKeyword: row["searchKeyword"] as? String,
                dailyBranch: row["dailyBranch"] as? String, provider: extra?["provider"] as? String,
                remoteSession: extra?["remoteSession"] as? String, similarBatchId: extra?["similarBatchId"] as? String,
                similarBasedOnSongId: basedRef.flatMap { songMap[$0] }, similarProvider: extra?["similarProvider"] as? String)
        }
        return result
    }

    private static func importCollections(_ fields: JSONObject.Fields, db: SQLiteConnection, scope: String, context: MusicTransferImportContext) throws -> (group: SettingsTransferGroupResult, changed: Bool, notify: Bool)? {
        guard let raw = fields["collections"], !(raw is NSNull) else { return nil }
        guard let rows = raw as? [Any] else { return (group: .init(domain: "personalData", group: "music.collections", unadopted: 1, touched: true), changed: false, notify: false) }
        var changed = false
        var notify = false
        try db.execute("INSERT OR IGNORE INTO music_library_state(scope) VALUES(?)", [.text(scope)])
        if rows.isEmpty {
            let deleted = try db.query("SELECT collection_id FROM music_collections WHERE scope=? AND kind!='favorites'", [.text(scope)]) { try $0.text(0) }
            try db.execute("DELETE FROM music_collections WHERE scope=? AND kind!='favorites'", [.text(scope)])
            for id in deleted { try SyncOutboxWriter.recordDelete(db, domain: "music_collection", entityKey: id) }
            try db.execute("DELETE FROM music_collection_songs WHERE scope=? AND collection_id='favorites'", [.text(scope)])
            try SyncOutboxWriter.recordUpsert(db, domain: "music_collection", entityKey: "favorites")
            notify = try db.queryOne("SELECT enabled FROM sync_profile WHERE singleton=1", []) { try $0.bool(0) } ?? false
            changed = true
        }
        for rawRow in rows {
            guard let row = rawRow as? JSONObject.Fields, let id = row["collectionId"] as? String,
                  let name = row["name"] as? String else { continue }
            let kind = row["kind"] as? String ?? "playlist"
            if kind == "favorites" { try MusicCollectionsStore.ensureFavorites(db, scope: scope) }
            let position = try db.queryOne("SELECT coalesce(max(position)+1,0) FROM music_collections WHERE scope=?", [.text(scope)]) { try $0.integer(0) } ?? 0
            try db.execute("INSERT INTO music_collections(scope,collection_id,position,name,kind,manual_order,locally_created,rename_conflict,deleted) VALUES(?,?,?,?,?,?,?,?,0) ON CONFLICT(scope,collection_id) DO UPDATE SET name=excluded.name,kind=excluded.kind,manual_order=excluded.manual_order,locally_created=excluded.locally_created,rename_conflict=excluded.rename_conflict,deleted=0", [.text(scope), .text(id), .integer(position), .text(name), .text(kind), .bool(row["manualOrder"] as? Bool ?? false), .bool(row["locallyCreated"] as? Bool ?? true), .bool(row["renameConflict"] as? Bool ?? false)])
            let existingSongs = try db.query("SELECT song_id FROM music_collection_songs WHERE scope=? AND collection_id=? ORDER BY position", [.text(scope), .text(id)]) { try $0.text(0) }
            try db.execute("DELETE FROM music_collection_songs WHERE scope=? AND collection_id=?", [.text(scope), .text(id)])
            var seen = Set<String>(); var orderedSongs: [String] = []
            for songID in existingSongs + strings(row["songRefs"]).compactMap({ context.songMap[$0] }) where seen.insert(songID).inserted {
                orderedSongs.append(songID)
            }
            for (pos, songID) in orderedSongs.enumerated() {
                try db.execute("INSERT INTO music_collection_songs(scope,collection_id,position,song_id) VALUES(?,?,?,?)", [.text(scope), .text(id), .integer(pos), .text(songID)])
            }
            try db.execute("DELETE FROM music_collection_bindings WHERE scope=? AND collection_id=?", [.text(scope), .text(id)])
            for (index, binding) in ((row["bindings"] as? [Any]) ?? []).enumerated() {
                guard let binding = binding as? JSONObject.Fields, let platform = binding["platform"] as? String, let account = binding["accountId"] as? String, let remote = binding["remoteId"] as? String else { continue }
                try db.execute("INSERT INTO music_collection_bindings(scope,collection_id,binding_index,platform,account_id,remote_id,writable,name,system_default) VALUES(?,?,?,?,?,?,?,?,?)", [.text(scope), .text(id), .integer(index), .text(platform), .text(account), .text(remote), .bool(binding["writable"] as? Bool ?? false), .optional(binding["name"] as? String), .bool(binding["systemDefault"] as? Bool ?? false)])
            }
            try db.execute("INSERT INTO sync_outbox_events(domain,entity_key,op,state,available_at_ms,updated_at_ms) SELECT 'music_collection',?,'upsert','pending',0,? WHERE EXISTS(SELECT 1 FROM sync_profile WHERE singleton=1 AND enabled=1)", [.text(id), .integer(SyncOutboxWriter.nowMillis())])
            let syncEnabled = try db.queryOne("SELECT enabled FROM sync_profile WHERE singleton=1", []) { try $0.bool(0) } ?? false
            notify = notify || syncEnabled
            changed = true
        }
        return (group: .init(domain: "personalData", group: "music.collections", applied: rows.count, touched: changed), changed: changed, notify: notify)
    }

    private static func importNetworkPlaylists(_ fields: JSONObject.Fields, db: SQLiteConnection, scope: String) throws -> SettingsTransferGroupResult? {
        guard let raw = fields["networkPlaylists"], !(raw is NSNull) else { return nil }
        guard let rows = raw as? [Any] else { return .init(domain: "personalData", group: "music.networkPlaylists", unadopted: 1, touched: true) }
        try db.execute("INSERT OR IGNORE INTO music_library_state(scope) VALUES(?)", [.text(scope)])
        if rows.isEmpty { try db.execute("UPDATE ios_music_network_references SET present=0 WHERE scope=?", [.text(scope)]) }
        for (position, value) in rows.enumerated() {
            guard let row = value as? JSONObject.Fields, let platformRaw = row["platform"] as? String,
                  let platform = MusicPlatformID(rawValue: platformRaw), let remoteID = row["remoteId"] as? String else { continue }
            let ref = MusicNetworkPlaylistReference(platform: platform, remoteID: remoteID)
            let id = MusicCollectionsStore.networkID(ref)
            try db.execute("INSERT INTO ios_music_network_references(scope,ref_id,position,platform,remote_id,name,creator,artwork,song_count,revision,present,pending,rel_account_id,rel_baseline,rel_relation_id,rel_locator,intent_account_id,intent_present) VALUES(?,?,?,?,?,?,?,?,?,1,1,0,NULL,NULL,NULL,NULL,NULL,NULL) ON CONFLICT(scope,ref_id) DO UPDATE SET position=excluded.position,platform=excluded.platform,remote_id=excluded.remote_id,name=excluded.name,creator=excluded.creator,artwork=excluded.artwork,song_count=excluded.song_count,present=1,pending=0,rel_account_id=NULL,rel_baseline=NULL,rel_relation_id=NULL,rel_locator=NULL,intent_account_id=NULL,intent_present=NULL", [.text(scope), .text(id), .integer(position), .text(platformRaw), .text(remoteID), .text(row["name"] as? String ?? ""), .text(row["creator"] as? String ?? ""), .text(row["artwork"] as? String ?? ""), .integer(Int(number(row["songCount"]) ?? 0))])
        }
        return .init(domain: "personalData", group: "music.networkPlaylists", applied: rows.count, touched: true)
    }
}

private func strings(_ value: Any?) -> [String] { (value as? [Any] ?? []).compactMap { $0 as? String } }
private func number(_ value: Any?) -> Double? {
    if let number = value as? JSONNumber { return number.exactDouble }
    if let value = value as? NSNumber { return value.doubleValue }
    return nil
}
private func tree(_ value: Any) throws -> SQLiteTreeValue {
    if value is NSNull { return .null }
    if let value = value as? String { return .text(value) }
    if let value = value as? Bool { return .boolean(value) }
    if let value = value as? JSONNumber { return try MusicWireCodec.decodeTree(Data(value.literal.utf8)) }
    if let value = value as? NSNumber { return .number(value.doubleValue) }
    if let value = value as? [Any] { return .array(try value.map(tree)) }
    if let fields = value as? JSONObject.Fields { return .object(try fields.map { SQLiteTreeField($0.key, try tree($0.value)) }) }
    throw MusicServiceError.invalidImport
}
