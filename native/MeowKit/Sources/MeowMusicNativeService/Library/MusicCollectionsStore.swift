import Foundation
import MeowMusicPlatform
import MeowRuntime
import MeowStorage

func ensureLibraryStateRow(_ db: SQLiteConnection, scope: String) throws {
    try db.execute("INSERT OR IGNORE INTO music_library_state(scope) VALUES(?)", [.text(scope)])
}

enum MusicCollectionsStore {
    static func ensureFavorites(_ db: SQLiteConnection, scope: String) throws {
        try ensureLibraryStateRow(db, scope: scope)
        try db.execute("INSERT OR IGNORE INTO music_collections(scope,collection_id,position,name,kind) VALUES(?,'favorites',0,'我的收藏','favorites')", [.text(scope)])
    }

    static func collection(_ db: SQLiteConnection, scope: String, id: String) throws -> MusicCollection? {
        guard var value = try db.queryOne("SELECT collection_id,name,kind,revision,manual_order,deleted,locally_created,rename_conflict FROM music_collections WHERE scope=? AND collection_id=?",
            [.text(scope), .text(id)], map: { c in
                MusicCollection(id: try c.text(0), title: try c.text(1), kind: try c.text(2), revision: try c.integer(3),
                    manualOrder: try c.bool(4), deleted: try c.bool(5), locallyCreated: try c.bool(6), renameConflict: try c.bool(7))
            }) else { return nil }
        value.order = try db.query("SELECT song_id FROM music_collection_songs WHERE scope=? AND collection_id=? ORDER BY position", [.text(scope), .text(id)]) { try $0.text(0) }
        value.artwork = try db.queryOne("SELECT s.cover_url FROM music_collection_songs c JOIN music_songs s ON s.song_id=c.song_id WHERE c.scope=? AND c.collection_id=? ORDER BY c.position LIMIT 1",
            [.text(scope), .text(id)]) { MusicArtworkURL.normalized(try $0.text(0)) } ?? nil
        return value
    }

    static func collections(_ db: SQLiteConnection, scope: String) throws -> [MusicCollection] {
        let ids = try db.query("SELECT collection_id FROM music_collections WHERE scope=? AND deleted=0 ORDER BY position", [.text(scope)]) { try $0.text(0) }
        var values = try ids.map { id -> MusicCollection in
            guard let value = try collection(db, scope: scope, id: id) else { throw MusicServiceError.corruptStorage }
            return value
        }
        values += try networkCollections(db, scope: scope)
        return values
    }

    static func networkCollections(_ db: SQLiteConnection, scope: String, id: String? = nil) throws -> [MusicCollection] {
        let clause = id == nil ? "" : " AND ref_id=?"
        let values: [SQLiteValue] = [.text(scope)] + (id.map { [.text($0)] } ?? [])
        return try db.query("SELECT ref_id,platform,remote_id,name,creator,artwork,revision FROM ios_music_network_references WHERE scope=? AND present=1\(clause) ORDER BY position", values) {
            guard let platform = MusicPlatformID(rawValue: try $0.text(1)) else { throw MusicServiceError.corruptStorage }
            return .init(id: try $0.text(0), title: try $0.text(3), kind: "network", revision: try $0.integer(6),
                artwork: MusicArtworkURL.normalized(try $0.text(5)), networkReference: .init(platform: platform, remoteID: try $0.text(2), creator: try $0.text(4)))
        }
    }

    static func save(_ db: SQLiteConnection, scope: String, collection: MusicCollection, expectedRevision: Int?) throws {
        try ensureLibraryStateRow(db, scope: scope)
        let previous = try self.collection(db, scope: scope, id: collection.id)
        if let expectedRevision {
            guard previous?.revision == expectedRevision else { throw MusicServiceError.revisionConflict }
            guard try db.execute("UPDATE music_collections SET name=?,kind=?,revision=?,manual_order=?,deleted=?,locally_created=?,rename_conflict=? WHERE scope=? AND collection_id=? AND revision=?",
                [.text(collection.title), .text(collection.kind), .integer(collection.revision), .bool(collection.manualOrder), .bool(collection.deleted),
                    .bool(collection.locallyCreated), .bool(collection.renameConflict), .text(scope), .text(collection.id), .integer(expectedRevision)]) == 1 else { throw MusicServiceError.revisionConflict }
        } else {
            try db.execute("INSERT INTO music_collections(scope,collection_id,position,name,kind,revision,manual_order,deleted,locally_created,rename_conflict) VALUES(?,?,(SELECT coalesce(max(position)+1,0) FROM music_collections WHERE scope=?),?,?,?,?,?,?,?)",
                [.text(scope), .text(collection.id), .text(scope), .text(collection.title), .text(collection.kind), .integer(collection.revision),
                    .bool(collection.manualOrder), .bool(collection.deleted), .bool(collection.locallyCreated), .bool(collection.renameConflict)])
        }
        var prefix = 0
        let previousOrder = previous?.order ?? []
        while prefix < previousOrder.count && prefix < collection.order.count && previousOrder[prefix] == collection.order[prefix] { prefix += 1 }
        try db.execute("DELETE FROM music_collection_songs WHERE scope=? AND collection_id=? AND position>=?", [.text(scope), .text(collection.id), .integer(prefix)])
        for position in prefix..<collection.order.count {
            try db.execute("INSERT INTO music_collection_songs(scope,collection_id,position,song_id) VALUES(?,?,?,?)",
                [.text(scope), .text(collection.id), .integer(position), .text(collection.order[position])])
        }
        let before = Set(previousOrder), after = Set(collection.order)
        let hasWritableBinding = try db.queryOne("SELECT EXISTS(SELECT 1 FROM music_collection_bindings WHERE scope=? AND collection_id=? AND writable=1)", [.text(scope), .text(collection.id)]) { try $0.bool(0) } ?? false
        for id in before.symmetricDifference(after) {
            if hasWritableBinding || after.contains(id) {
                try db.upsert("music_collection_intents", columns: ["scope", "collection_id", "intent_key", "present", "pending", "origin"],
                    values: [.text(scope), .text(collection.id), .text(id), .bool(after.contains(id)), .bool(true), .text("local")], key: ["scope", "collection_id", "intent_key"])
                try db.execute("DELETE FROM music_collection_intent_acks WHERE scope=? AND collection_id=? AND intent_key=?", [.text(scope), .text(collection.id), .text(id)])
            } else { try db.execute("DELETE FROM music_collection_intents WHERE scope=? AND collection_id=? AND intent_key=?", [.text(scope), .text(collection.id), .text(id)]) }
        }
        try db.execute("UPDATE music_library_state SET library_revision=library_revision+1 WHERE scope=?", [.text(scope)])
        try MusicSyncStore.localMutation(db, scope: scope, collectionID: collection.id, orderOnly: before == after && previous?.title == collection.title && previous?.deleted == collection.deleted)
        if collection.deleted {
            try SyncOutboxWriter.recordDelete(db, domain: "music_collection", entityKey: collection.id)
        } else {
            try SyncOutboxWriter.recordUpsert(db, domain: "music_collection", entityKey: collection.id)
        }
    }

    static func networkID(_ reference: MusicNetworkPlaylistReference) -> String {
        "network:" + MusicWireCodec.canonicalStrings([reference.platform.rawValue, reference.remoteID])
    }

    static func saveNetwork(_ db: SQLiteConnection, scope: String, collection: MusicPublicBrowseCollection) throws -> (MusicCollection, Bool) {
        try ensureLibraryStateRow(db, scope: scope)
        let reference = MusicNetworkPlaylistReference(platform: collection.platform, remoteID: collection.nativeID, creator: collection.creator)
        let id = networkID(reference)
        let accountPlatform = collection.platform.accountPlatform
        let accountID = try accountPlatform.flatMap { platform in
            try db.queryOne("SELECT a.account_id FROM music_library_accounts a JOIN ios_music_sync_selections s ON s.scope=a.scope AND s.platform=a.platform AND s.section='automatic' AND s.account_id=a.account_id AND s.playlists=1 WHERE a.scope=? AND a.platform=?", [.text(scope), .text(platform.rawValue)]) { try $0.text(0) }
        }
        let previous = try db.queryOne("SELECT revision,present,rel_account_id,rel_baseline FROM ios_music_network_references WHERE scope=? AND ref_id=?", [.text(scope), .text(id)]) {
            (try $0.integer(0), try $0.bool(1), try $0.optionalText(2), try $0.optionalBool(3))
        }
        let revision = previous.map { $0.0 + ($0.1 ? 0 : 1) } ?? 1
        let pending = accountID != nil && !(previous?.2 == accountID && previous?.3 == true)
        try db.execute("INSERT INTO ios_music_network_references(scope,ref_id,position,platform,remote_id,name,creator,artwork,song_count,revision,present,pending,intent_account_id,intent_present) VALUES(?,?,(SELECT coalesce(max(position)+1,0) FROM ios_music_network_references WHERE scope=?),?,?,?,?,?,?,?,1,?,?,?) ON CONFLICT(scope,ref_id) DO UPDATE SET present=1,pending=excluded.pending,intent_account_id=excluded.intent_account_id,intent_present=excluded.intent_present,revision=excluded.revision",
            [.text(scope), .text(id), .text(scope), .text(collection.platform.rawValue), .text(collection.nativeID), .text(collection.title), .text(collection.creator), .text(collection.artwork?.absoluteString ?? ""), .integer(collection.count ?? 0), .integer(revision), .bool(pending), .optional(pending ? accountID : nil), pending ? .bool(true) : .null])
        let schedulesSync = previous?.1 != true && pending
        if schedulesSync { try MusicSyncStore.localMutation(db, scope: scope, collectionID: id, relationshipPlatform: accountPlatform) }
        return (.init(id: id, title: collection.title, kind: "network", revision: revision, artwork: collection.artwork, networkReference: reference), schedulesSync)
    }

    static func removeNetwork(_ db: SQLiteConnection, scope: String, collection: MusicCollection) throws -> Bool {
        try ensureLibraryStateRow(db, scope: scope)
        guard let reference = collection.networkReference else { throw MusicServiceError.invalidRequest }
        let row = try db.queryOne("SELECT rel_account_id,rel_baseline FROM ios_music_network_references WHERE scope=? AND ref_id=? AND revision=? AND present=1", [.text(scope), .text(collection.id), .integer(collection.revision)]) { (try $0.optionalText(0), try $0.optionalBool(1)) }
        guard let row else { throw MusicServiceError.revisionConflict }
        let fenced = try db.queryOne("SELECT 1 FROM ios_music_sync_fences WHERE scope=? AND local_id=? LIMIT 1", [.text(scope), .text(collection.id)]) { _ in true } == true
        if let account = reference.platform.accountPlatform, let relAccount = row.0, row.1 == true {
            guard try db.execute("UPDATE ios_music_network_references SET present=0,pending=1,intent_account_id=?,intent_present=0,revision=revision+1 WHERE scope=? AND ref_id=? AND revision=?", [.text(relAccount), .text(scope), .text(collection.id), .integer(collection.revision)]) == 1 else { throw MusicServiceError.revisionConflict }
            try MusicSyncStore.localMutation(db, scope: scope, collectionID: collection.id, relationshipPlatform: account)
            return true
        } else if fenced {
            try db.execute("UPDATE ios_music_network_references SET present=0,revision=revision+1,pending=0,intent_account_id=NULL,intent_present=NULL WHERE scope=? AND ref_id=?", [.text(scope), .text(collection.id)])
            return false
        } else {
            try db.execute("DELETE FROM ios_music_network_references WHERE scope=? AND ref_id=? AND revision=?", [.text(scope), .text(collection.id), .integer(collection.revision)])
            return false
        }
    }

}
