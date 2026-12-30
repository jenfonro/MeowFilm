import Foundation
import MeowJSON
import Combine
import MeowStorage
import MeowContracts
import MeowFilmFeature

@MainActor
final class AppCachePreferencesStore: ObservableObject {
    nonisolated static let ownerKey = "app.cache"
    static let maximumLimitMegabytes = 1_048_576
    static let presetMegabytes = [0, 128, 256, 512, 1024, 2048]
    static let filmVideoPresetMegabytes = [0, 256, 512, 1024, 2048, 4096, 8192]

    @Published private(set) var imageCacheLimitMb: Int = 0
    @Published private(set) var filmVideoCacheLimitMb: Int = 1024
    @Published private(set) var filmVideoCacheStoredBytes: Int64 = 0
    @Published private(set) var persistenceError: String?

    private var database: SQLiteDatabase?
    private var artworkByteCache: SQLiteArtworkByteCache?
    private var filmVideoDiskCache: FilmVideoDiskCache?
    private var closed = false

    static func displayTitle(for megabytes: Int) -> String {
        switch megabytes {
        case ...0:
            return "不限制"
        case 1024:
            return "1 GB"
        case 2048:
            return "2 GB"
        case 4096:
            return "4 GB"
        case 8192:
            return "8 GB"
        default:
            return "\(megabytes) MB"
        }
    }

    static func filmVideoDisplayTitle(for megabytes: Int) -> String {
        megabytes == 0 ? "关闭" : displayTitle(for: megabytes)
    }

    func bind(database: SQLiteDatabase, artworkByteCache: SQLiteArtworkByteCache, filmVideoDiskCache: FilmVideoDiskCache) async throws {
        guard !closed else { return }
        self.database = database
        self.artworkByteCache = artworkByteCache
        self.filmVideoDiskCache = filmVideoDiskCache
        do {
            let loaded = try await database.read { db in
                try db.queryOne(
                    "SELECT image_cache_limit_mb, film_video_cache_limit_mb FROM app_cache_settings WHERE singleton = 1",
                    [],
                    map: { (Int(try $0.int64(0)), Int(try $0.int64(1))) }
                ) ?? (0, 1024)
            }
            guard !closed else { return }
            guard (0...Self.maximumLimitMegabytes).contains(loaded.0), (0...Self.maximumLimitMegabytes).contains(loaded.1) else { throw SQLiteStorageError.invalidValue }
            imageCacheLimitMb = loaded.0
            filmVideoCacheLimitMb = loaded.1
            persistenceError = nil
            await artworkByteCache.setLimitMegabytes(loaded.0)
            try await filmVideoDiskCache.updateLimit(megabytes: loaded.1)
            filmVideoCacheStoredBytes = try await filmVideoDiskCache.statistics().storedBytes
        } catch {
            persistenceError = error.localizedDescription
            throw error
        }
    }

    func saveImageCacheLimitMb(_ mb: Int) async throws {
        guard !closed, let database else {
            throw SQLiteStorageError.closed
        }
        guard (0...Self.maximumLimitMegabytes).contains(mb) else {
            throw SQLiteStorageError.invalidValue
        }
        do {
            try await database.transaction { db in
                let rev = try db.ownerRevision(Self.ownerKey)
            try db.commitOwnerRevision(Self.ownerKey, expectedRevision: rev)
            try db.execute("""
                INSERT INTO app_cache_settings(singleton, image_cache_limit_mb) VALUES(1, ?)
                ON CONFLICT(singleton) DO UPDATE SET image_cache_limit_mb = excluded.image_cache_limit_mb
                """, [.integer(Int64(mb))])
            }
        } catch {
            persistenceError = error.localizedDescription
            throw error
        }
        guard !closed else { return }
        imageCacheLimitMb = mb
        persistenceError = nil
        await artworkByteCache?.setLimitMegabytes(mb)
    }

    func saveFilmVideoCacheLimitMb(_ mb: Int) async throws {
        guard !closed, let database, let filmVideoDiskCache else { throw SQLiteStorageError.closed }
        guard (0...Self.maximumLimitMegabytes).contains(mb) else { throw SQLiteStorageError.invalidValue }
        try await database.transaction { db in
            let rev = try db.ownerRevision(Self.ownerKey)
            try db.commitOwnerRevision(Self.ownerKey, expectedRevision: rev)
            try db.execute("""
                INSERT INTO app_cache_settings(singleton, film_video_cache_limit_mb) VALUES(1, ?)
                ON CONFLICT(singleton) DO UPDATE SET film_video_cache_limit_mb = excluded.film_video_cache_limit_mb
                """, [.integer(Int64(mb))])
        }
        try await filmVideoDiskCache.updateLimit(megabytes: mb)
        filmVideoCacheLimitMb = mb
        filmVideoCacheStoredBytes = try await filmVideoDiskCache.statistics().storedBytes
        persistenceError = nil
    }

    func clearFilmVideoCache() async throws {
        guard !closed, let filmVideoDiskCache else { throw SQLiteStorageError.closed }
        try await filmVideoDiskCache.clear()
        filmVideoCacheStoredBytes = try await filmVideoDiskCache.statistics().storedBytes
    }

    func close() async {
        closed = true
        database = nil
        artworkByteCache = nil
        filmVideoDiskCache = nil
    }
}

extension AppCachePreferencesStore {
    func importTransferFields(_ fields: JSONObject.Fields) async throws -> SettingsTransferGroupResult {
        let image = fields.int("imageCacheLimitMb")
        let video = fields.int("filmVideoCacheLimitMb")
        var applied = 0, unchanged = 0, unadopted = 0
        if fields["imageCacheLimitMb"] != nil {
            if let image, (0...Self.maximumLimitMegabytes).contains(image) {
                if image == imageCacheLimitMb { unchanged += 1 } else { try await saveImageCacheLimitMb(image); applied += 1 }
            } else { unadopted += 1 }
        }
        if fields["filmVideoCacheLimitMb"] != nil {
            if let video, (0...Self.maximumLimitMegabytes).contains(video) {
                if video == filmVideoCacheLimitMb { unchanged += 1 } else { try await saveFilmVideoCacheLimitMb(video); applied += 1 }
            } else { unadopted += 1 }
        }
        return SettingsTransferGroupResult(domain: "general", group: "cache", applied: applied, unchanged: unchanged, unadopted: unadopted, touched: applied > 0)
    }
}
