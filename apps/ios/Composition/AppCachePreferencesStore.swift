import Foundation
import MeowJSON
import Combine
import MeowStorage

@MainActor
final class AppCachePreferencesStore: ObservableObject {
    nonisolated static let ownerKey = "app.cache"
    static let maximumLimitMegabytes = 1_048_576
    static let presetMegabytes = [0, 128, 256, 512, 1024, 2048]

    @Published private(set) var imageCacheLimitMb: Int = 0
    @Published private(set) var persistenceError: String?

    private var database: SQLiteDatabase?
    private var artworkByteCache: SQLiteArtworkByteCache?
    private var closed = false

    static func displayTitle(for megabytes: Int) -> String {
        switch megabytes {
        case ...0:
            return "不限制"
        case 1024:
            return "1 GB"
        case 2048:
            return "2 GB"
        default:
            return "\(megabytes) MB"
        }
    }

    func bind(database: SQLiteDatabase, artworkByteCache: SQLiteArtworkByteCache) async throws {
        guard !closed else { return }
        self.database = database
        self.artworkByteCache = artworkByteCache
        let loaded = try await database.read { db in
            try db.queryOne(
                "SELECT image_cache_limit_mb FROM app_cache_settings WHERE singleton = 1",
                [],
                map: { Int(try $0.int64(0)) }
            ) ?? 0
        }
        guard !closed else { return }
        let normalized = min(Self.maximumLimitMegabytes, max(0, loaded))
        imageCacheLimitMb = normalized
        persistenceError = nil
        await artworkByteCache.setLimitMegabytes(normalized)
    }

    func saveImageCacheLimitMb(_ mb: Int) async throws {
        guard !closed, let database else {
            throw SQLiteStorageError.closed
        }
        guard (0...Self.maximumLimitMegabytes).contains(mb) else {
            throw SQLiteStorageError.invalidValue
        }
        try await database.transaction { db in
            let rev = try db.ownerRevision(Self.ownerKey)
            try db.commitOwnerRevision(Self.ownerKey, expectedRevision: rev)
            try db.execute("""
                INSERT INTO app_cache_settings(singleton, image_cache_limit_mb) VALUES(1, ?)
                ON CONFLICT(singleton) DO UPDATE SET image_cache_limit_mb = excluded.image_cache_limit_mb
                """, [.integer(Int64(mb))])
        }
        guard !closed else { return }
        imageCacheLimitMb = mb
        persistenceError = nil
        await artworkByteCache?.setLimitMegabytes(mb)
    }

    func close() async {
        closed = true
        database = nil
        artworkByteCache = nil
    }
}

extension AppCachePreferencesStore {
    func importTransferFields(_ fields: JSONObject.Fields) async throws {
        if let limit = fields.int("imageCacheLimitMb"), (0...Self.maximumLimitMegabytes).contains(limit) {
            try await saveImageCacheLimitMb(limit)
        }
    }
}
