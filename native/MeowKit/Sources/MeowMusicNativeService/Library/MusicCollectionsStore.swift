import Foundation
import MeowMusicPlatform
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
        guard var value = try db.queryOne("SELECT collection_id,name,kind,revision,manual_order,deleted,locally_created FROM music_collections WHERE scope=? AND collection_id=?",
            [.text(scope), .text(id)], map: { c in
                MusicCollection(id: try c.text(0), title: try c.text(1), kind: try c.text(2), revision: try c.integer(3),
                    manualOrder: try c.bool(4), deleted: try c.bool(5), locallyCreated: try c.bool(6))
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
            guard try db.execute("UPDATE music_collections SET name=?,kind=?,revision=?,manual_order=?,deleted=?,locally_created=? WHERE scope=? AND collection_id=? AND revision=?",
                [.text(collection.title), .text(collection.kind), .integer(collection.revision), .bool(collection.manualOrder), .bool(collection.deleted),
                    .bool(collection.locallyCreated), .text(scope), .text(collection.id), .integer(expectedRevision)]) == 1 else { throw MusicServiceError.revisionConflict }
        } else {
            try db.execute("INSERT INTO music_collections(scope,collection_id,position,name,kind,revision,manual_order,deleted,locally_created) VALUES(?,?,(SELECT coalesce(max(position)+1,0) FROM music_collections WHERE scope=?),?,?,?,?,?,?)",
                [.text(scope), .text(collection.id), .text(scope), .text(collection.title), .text(collection.kind), .integer(collection.revision),
                    .bool(collection.manualOrder), .bool(collection.deleted), .bool(collection.locallyCreated)])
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
        for id in before.symmetricDifference(after) {
            try db.upsert("music_collection_intents", columns: ["scope", "collection_id", "intent_key", "present", "pending", "origin"],
                values: [.text(scope), .text(collection.id), .text(id), .bool(after.contains(id)), .bool(true), .text("local")], key: ["scope", "collection_id", "intent_key"])
            try db.execute("DELETE FROM music_collection_intent_acks WHERE scope=? AND collection_id=? AND intent_key=?", [.text(scope), .text(collection.id), .text(id)])
        }
        try db.execute("UPDATE music_library_state SET library_revision=library_revision+1 WHERE scope=?", [.text(scope)])
        try MusicSyncStore.localMutation(db, scope: scope, collectionID: collection.id, orderOnly: before == after)
    }

    static func networkID(_ reference: MusicNetworkPlaylistReference) -> String {
        "network:" + MusicWireCodec.canonicalStrings([reference.platform.rawValue, reference.remoteID])
    }

    static func saveNetwork(_ db: SQLiteConnection, scope: String, collection: MusicPublicBrowseCollection) throws -> MusicCollection {
        try ensureLibraryStateRow(db, scope: scope)
        let reference = MusicNetworkPlaylistReference(platform: collection.platform, remoteID: collection.nativeID, creator: collection.creator)
        let id = networkID(reference)
        let previous = try db.queryOne("SELECT revision,present FROM ios_music_network_references WHERE scope=? AND ref_id=?", [.text(scope), .text(id)]) { (try $0.integer(0), try $0.bool(1)) }
        let revision = previous.map { $0.0 + ($0.1 ? 0 : 1) } ?? 1
        try db.execute("INSERT INTO ios_music_network_references(scope,ref_id,position,platform,remote_id,name,creator,artwork,song_count,revision,present,pending) VALUES(?,?,(SELECT coalesce(max(position)+1,0) FROM ios_music_network_references WHERE scope=?),?,?,?,?,?,?,?,1,?) ON CONFLICT(scope,ref_id) DO UPDATE SET present=1,pending=CASE WHEN present=0 THEN excluded.pending ELSE pending END,revision=excluded.revision",
            [.text(scope), .text(id), .text(scope), .text(collection.platform.rawValue), .text(collection.nativeID), .text(collection.title),
                .text(collection.creator), .text(collection.artwork?.absoluteString ?? ""), .integer(collection.count ?? 0), .integer(revision), .bool(collection.platform.accountPlatform != nil)])
        if previous?.1 != true { try MusicSyncStore.localMutation(db, scope: scope, collectionID: id, relationshipPlatform: collection.platform.accountPlatform) }
        return .init(id: id, title: collection.title, kind: "network", revision: revision, artwork: collection.artwork, networkReference: reference)
    }

    static func removeNetwork(_ db: SQLiteConnection, scope: String, collection: MusicCollection) throws {
        try ensureLibraryStateRow(db, scope: scope)
        guard collection.networkReference != nil else { throw MusicServiceError.invalidRequest }
        guard try db.execute("UPDATE ios_music_network_references SET present=0,pending=1,revision=revision+1 WHERE scope=? AND ref_id=? AND revision=? AND present=1",
            [.text(scope), .text(collection.id), .integer(collection.revision)]) == 1 else { throw MusicServiceError.revisionConflict }
        try MusicSyncStore.localMutation(db, scope: scope, collectionID: collection.id, relationshipPlatform: collection.networkReference?.platform.accountPlatform)
    }
}
