// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import MeowMusicPlatform
import MeowStorage

public actor MusicCollectionService {
    private let dataDatabase: SQLiteDatabase
    private let songs: MusicSongService
    private let preferences: MusicPreferencesService
    private let queue: MusicQueueService
    private let history: MusicHistoryService
    private let sync: MusicLibrarySyncService
    private let scope: String
    public init(dataDatabase: SQLiteDatabase, songs: MusicSongService, preferences: MusicPreferencesService,
                queue: MusicQueueService, history: MusicHistoryService, sync: MusicLibrarySyncService, scope: String = "device") {
        self.dataDatabase = dataDatabase
        self.songs = songs
        self.preferences = preferences
        self.queue = queue
        self.history = history
        self.sync = sync
        self.scope = scope
    }

    public func collections() throws -> [MusicCollection] {
        try dataDatabase.transactionSync { db in
            try MusicCollectionsStore.ensureFavorites(db, scope: scope)
            return try MusicCollectionsStore.collections(db, scope: scope)
        }
    }

    private func collection(_ requested: MusicCollection, db: SQLiteConnection) throws -> MusicCollection {
        guard let row = try MusicCollectionsStore.collection(db, scope: scope, id: requested.id), !row.deleted else { throw MusicServiceError.notFound }
        guard row.revision == requested.revision else { throw MusicServiceError.staleRevision }
        return row
    }

    public func collectionReferences(in requested: MusicCollection) throws -> [MusicReference] {
        try dataDatabase.readSync { db in try collection(requested, db: db).order.map { .init(kind: .library, id: $0) } }
    }

    public func tracks(in requested: MusicCollection) throws -> [MusicSong] {
        let ids = try collectionReferences(in: requested).map(\.id)
        let rows = try songs.readSongsSync(Set(ids))
        return try ids.map {
            guard let value = rows[$0] else { throw MusicServiceError.corruptStorage }
            return value
        }
    }

    public func collectionMembership(for references: [MusicReference]) async throws -> [String: Set<String>] {
        let resolved = try await queue.resolveReferences(references)
        return try dataDatabase.readSync { db in
            var result = Dictionary(uniqueKeysWithValues: Set(resolved.map(\.songID)).map { ($0, Set<String>()) })
            for id in result.keys {
                result[id] = Set(try db.query("SELECT s.collection_id FROM music_collection_songs s JOIN music_collections c ON c.scope=s.scope AND c.collection_id=s.collection_id WHERE s.scope=? AND s.song_id=? AND c.deleted=0", [.text(scope), .text(id)]) { try $0.text(0) })
            }
            return result
        }
    }

    private func promote(_ input: [MusicSong], db: SQLiteConnection) throws -> [String] {
        let policy = try MusicPreferencesService.readMetadata(db, scope: scope)
        let rows = try songs.adoptInTransaction(db, songs: input, durable: true, metadataPolicy: policy)
        var seen = Set<String>()
        return rows.map(\.songID).filter { seen.insert($0).inserted }
    }

    private func didCommit(_ ids: Set<String>) async throws {
        try dataDatabase.writeSync { try songs.didCommit($0, ids: ids) }
        try await queue.flushDurableState()
        try await history.flushDurableState()
        await sync.notifyLocalMutation()
    }

    public func createPlaylist(name: String, references: [MusicReference] = []) async throws -> MusicCollection {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw MusicServiceError.invalidRequest }
        let input = try await queue.resolveReferences(references)
        let saved = try dataDatabase.transactionSync { db in
            try MusicCollectionsStore.ensureFavorites(db, scope: scope)
            let next = try db.queryOne("SELECT next_id FROM music_library_state WHERE scope=?", [.text(scope)]) { try $0.integer(0) }!
            try db.execute("UPDATE music_library_state SET next_id=next_id+1 WHERE scope=?", [.text(scope)])
            let row = MusicCollection(id: "playlist:\(next)", title: name, order: try promote(input, db: db), revision: 1, manualOrder: true, locallyCreated: true)
            try MusicCollectionsStore.save(db, scope: scope, collection: row, expectedRevision: nil)
            return row
        }
        try await didCommit(Set(saved.order))
        return saved
    }

    public func editPlaylist(_ requested: MusicCollection, name: String? = nil, references: [MusicReference]? = nil, order: [String]? = nil) async throws -> MusicCollection {
        let input: [MusicSong]?
        if let references { input = try await queue.resolveReferences(references) }
        else { input = nil }
        let saved = try dataDatabase.transactionSync { db in
            var row = try collection(requested, db: db)
            guard row.canEdit else { throw MusicServiceError.unsupported }
            if let name {
                guard row.kind != "favorites" else { throw MusicServiceError.favoritesProtected }
                guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw MusicServiceError.invalidRequest }
                if row.title != name { row.renameConflict = false }
                row.title = name
            }
            if let input { row.order = try promote(input, db: db) }
            if let order {
                guard order.count == row.order.count, Set(order).count == order.count, Set(order) == Set(row.order) else { throw MusicServiceError.invalidRequest }
                row.order = order
            }
            row.manualOrder = true
            row.revision += 1
            try MusicCollectionsStore.save(db, scope: scope, collection: row, expectedRevision: requested.revision)
            return row
        }
        try await didCommit(Set(saved.order))
        return saved
    }

    public func changeCollectionMembership(_ requested: MusicCollection, adding: [MusicReference], removing: [MusicReference]) async throws -> MusicCollection {
        let added = try await queue.resolveReferences(adding)
        let removed = Set(try await queue.resolveReferences(removing).map(\.songID))
        let saved = try dataDatabase.transactionSync { db in
            var row = try collection(requested, db: db)
            guard row.canEdit else { throw MusicServiceError.unsupported }
            let addedIDs = try promote(added, db: db)
            guard removed.isDisjoint(with: addedIDs) else { throw MusicServiceError.invalidRequest }
            row.order.removeAll { removed.contains($0) }
            var seen = Set(row.order)
            row.order += addedIDs.filter { seen.insert($0).inserted }
            row.revision += 1
            row.manualOrder = true
            try MusicCollectionsStore.save(db, scope: scope, collection: row, expectedRevision: requested.revision)
            return row
        }
        try await didCommit(Set(saved.order))
        return saved
    }

    public func removePlaylist(_ requested: MusicCollection) async throws {
        try dataDatabase.transactionSync { db in
            var row = try collection(requested, db: db)
            guard row.kind != "favorites" else { throw MusicServiceError.favoritesProtected }
            row.deleted = true
            row.revision += 1
            try MusicCollectionsStore.save(db, scope: scope, collection: row, expectedRevision: requested.revision)
        }
        await sync.notifyLocalMutation()
    }

    public func saveNetworkPlaylist(_ collection: MusicPublicBrowseCollection, intent: MusicQueueAuthorization) async throws -> MusicCollection {
        guard collection.kind == .playlist else { throw MusicServiceError.unsupported }
        let (value, schedulesSync) = try intent.perform { try dataDatabase.transactionSync { try MusicCollectionsStore.saveNetwork($0, scope: scope, collection: collection) } }
        if schedulesSync { await sync.notifyLocalMutation() }
        return value
    }

    public func removeNetworkPlaylist(_ requested: MusicCollection, intent: MusicQueueAuthorization) async throws {
        let schedulesSync = try intent.perform {
            try dataDatabase.transactionSync { db in
                guard let current = try MusicCollectionsStore.networkCollections(db, scope: scope, id: requested.id).first,
                      current == requested else { throw MusicServiceError.revisionConflict }
                return try MusicCollectionsStore.removeNetwork(db, scope: scope, collection: requested)
            }
        }
        if schedulesSync { await sync.notifyLocalMutation() }
    }

    public func saveRemoteCollection(songs input: [MusicSong], title: String, reference: MusicNetworkPlaylistReference?, intent: MusicQueueAuthorization) async throws -> MusicCollection {
        guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw MusicServiceError.invalidRequest }
        if let reference {
            return try await saveNetworkPlaylist(.init(platform: reference.platform, nativeID: reference.remoteID, title: title,
                creator: reference.creator, artwork: input.first?.coverURL, count: input.count), intent: intent)
        }
        let saved = try intent.perform {
            try dataDatabase.transactionSync { db in
                try MusicCollectionsStore.ensureFavorites(db, scope: scope)
                let next = try db.queryOne("SELECT next_id FROM music_library_state WHERE scope=?", [.text(scope)]) { try $0.integer(0) }!
                try db.execute("UPDATE music_library_state SET next_id=next_id+1 WHERE scope=?", [.text(scope)])
                let row = MusicCollection(id: "playlist:\(next)", title: title, order: try promote(input, db: db), revision: 1, manualOrder: true, locallyCreated: true)
                try MusicCollectionsStore.save(db, scope: scope, collection: row, expectedRevision: nil)
                return row
            }
        }
        try await didCommit(Set(saved.order))
        return saved
    }
}
