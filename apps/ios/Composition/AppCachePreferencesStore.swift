import Foundation
import MeowJSON
import Combine
import MeowDebug
import MeowStorage
import MeowContracts
import MeowPlayback
import MeowFilmFeature

struct AppCacheInitialSettings: Sendable, Equatable {
    let imageCacheLimitMb: Int
    let filmVideoCacheLimitMb: Int
    let explicitFilmVideoMemoryBufferMb: Int?
    let storageRevision: Int64
}

@MainActor
final class AppCachePreferencesStore: ObservableObject {
    nonisolated static let ownerKey = "app.cache"
    nonisolated static let maximumLimitMegabytes = 1_048_576
    static let presetMegabytes = [0, 128, 256, 512, 1024, 2048]
    static let filmVideoPresetMegabytes = [0, 256, 512, 1024, 2048, 4096, 8192]
    nonisolated static let defaultFilmVideoMemoryBufferMb = 256
    nonisolated static let minimumFilmVideoMemoryBufferMb = 32
    nonisolated static let maximumFilmVideoMemoryBufferMb = 4096
    static let filmVideoMemoryBufferPresetMegabytes = [64, 128, 256, 512, 1024]

    @Published private(set) var imageCacheLimitMb: Int = 0
    @Published private(set) var filmVideoCacheLimitMb: Int = 1024
    @Published private(set) var filmVideoCacheStoredBytes: Int64 = 0
    @Published private(set) var filmVideoMemoryBufferMb = defaultFilmVideoMemoryBufferMb
    private(set) var explicitFilmVideoMemoryBufferMb: Int?
    var onFilmVideoBufferPolicyChanged: ((PlaybackVideoBufferPolicy) -> Void)?
    var filmVideoBufferPolicy: PlaybackVideoBufferPolicy {
        PlaybackVideoBufferPolicy(diskCacheEnabled: filmVideoCacheLimitMb > 0, memoryBufferBytes: Int64(filmVideoMemoryBufferMb) * 1_048_576)
    }
    @Published private(set) var persistenceError: String?

    private var database: SQLiteDatabase?
    private var artworkByteCache: SQLiteArtworkByteCache?
    private var filmVideoDiskCache: FilmVideoDiskCache?
    private var storageRevision: Int64 = 0
    private var closed = false

    nonisolated static func readSettings(_ db: SQLiteConnection) throws -> AppCacheInitialSettings {
        let loaded = try db.queryOne(
            "SELECT image_cache_limit_mb, film_video_cache_limit_mb, film_video_memory_buffer_mb FROM app_cache_settings WHERE singleton = 1",
            [],
            map: { c -> (Int, Int, Int?) in (try c.integer(0), try c.integer(1), try c.optionalInteger(2)) }
        ) ?? (0, 1024, nil)
        guard (0...maximumLimitMegabytes).contains(loaded.0),
              (0...maximumLimitMegabytes).contains(loaded.1) else {
            throw SQLiteStorageError.invalidValue
        }
        if let memoryMb = loaded.2, !(minimumFilmVideoMemoryBufferMb...maximumFilmVideoMemoryBufferMb).contains(memoryMb) {
            throw SQLiteStorageError.invalidValue
        }
        let revision = try db.ownerRevision(ownerKey)
        return AppCacheInitialSettings(
            imageCacheLimitMb: loaded.0,
            filmVideoCacheLimitMb: loaded.1,
            explicitFilmVideoMemoryBufferMb: loaded.2,
            storageRevision: revision
        )
    }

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

    private func applyLoadedSettings(_ loaded: AppCacheInitialSettings) {
        storageRevision = loaded.storageRevision
        imageCacheLimitMb = loaded.imageCacheLimitMb
        filmVideoCacheLimitMb = loaded.filmVideoCacheLimitMb
        explicitFilmVideoMemoryBufferMb = loaded.explicitFilmVideoMemoryBufferMb
        filmVideoMemoryBufferMb = loaded.explicitFilmVideoMemoryBufferMb ?? Self.defaultFilmVideoMemoryBufferMb
        persistenceError = nil
        onFilmVideoBufferPolicyChanged?(filmVideoBufferPolicy)
    }

    func bind(
        database: SQLiteDatabase,
        artworkByteCache: SQLiteArtworkByteCache,
        filmVideoDiskCache: FilmVideoDiskCache,
        initialSettings: AppCacheInitialSettings? = nil
    ) async throws {
        guard !closed else { return }
        self.database = database
        self.artworkByteCache = artworkByteCache
        self.filmVideoDiskCache = filmVideoDiskCache
        if let initialSettings {
            applyLoadedSettings(initialSettings)
            return
        }
        try await reload()
    }

    func reload() async throws {
        guard !closed, let database else { throw SQLiteStorageError.closed }
        do {
            let loaded = try await database.snapshot { db in
                try Self.readSettings(db)
            }
            guard !closed else { return }
            applyLoadedSettings(loaded)
            if let artworkByteCache {
                await artworkByteCache.setLimitMegabytes(loaded.imageCacheLimitMb)
            }
            if let filmVideoDiskCache {
                try await filmVideoDiskCache.updateLimit(megabytes: loaded.filmVideoCacheLimitMb)
            }
        } catch {
            persistenceError = error.localizedDescription
            throw error
        }
    }

    func refreshFilmVideoCacheStatistics() async {
        guard !closed, let filmVideoDiskCache else { return }
        do {
            let stats = try await filmVideoDiskCache.statistics()
            guard !closed else { return }
            filmVideoCacheStoredBytes = stats.storedBytes
        } catch {
            DebugRuntime.logError(.storage, sub: "cachePreferences", event: "filmVideoStats.error", error: error)
        }
    }

    func saveImageCacheLimitMb(_ mb: Int) async throws {
        guard !closed, let database else {
            throw SQLiteStorageError.closed
        }
        guard (0...Self.maximumLimitMegabytes).contains(mb) else {
            throw SQLiteStorageError.invalidValue
        }
        let expectedRevision = storageRevision
        let nextRevision: Int64
        do {
            nextRevision = try await database.transaction { db in
                let next = try db.commitOwnerRevision(Self.ownerKey, expectedRevision: expectedRevision)
                try db.execute("""
                    INSERT INTO app_cache_settings(singleton, image_cache_limit_mb) VALUES(1, ?)
                    ON CONFLICT(singleton) DO UPDATE SET image_cache_limit_mb = excluded.image_cache_limit_mb
                    """, [.integer(Int64(mb))])
                return next
            }
        } catch {
            persistenceError = error.localizedDescription
            throw error
        }
        guard !closed else { return }
        storageRevision = nextRevision
        imageCacheLimitMb = mb
        persistenceError = nil
        await artworkByteCache?.setLimitMegabytes(mb)
    }

    func saveFilmVideoCacheLimitMb(_ mb: Int) async throws {
        guard !closed, let database, let filmVideoDiskCache else { throw SQLiteStorageError.closed }
        guard (0...Self.maximumLimitMegabytes).contains(mb) else { throw SQLiteStorageError.invalidValue }
        let expectedRevision = storageRevision
        let nextRevision = try await database.transaction { db in
            let next = try db.commitOwnerRevision(Self.ownerKey, expectedRevision: expectedRevision)
            try db.execute("""
                INSERT INTO app_cache_settings(singleton, film_video_cache_limit_mb) VALUES(1, ?)
                ON CONFLICT(singleton) DO UPDATE SET film_video_cache_limit_mb = excluded.film_video_cache_limit_mb
                """, [.integer(Int64(mb))])
            return next
        }
        guard !closed else { return }
        storageRevision = nextRevision
        try await filmVideoDiskCache.updateLimit(megabytes: mb)
        filmVideoCacheLimitMb = mb
        filmVideoCacheStoredBytes = try await filmVideoDiskCache.statistics().storedBytes
        persistenceError = nil
        onFilmVideoBufferPolicyChanged?(filmVideoBufferPolicy)
    }

    func saveFilmVideoMemoryBufferMb(_ mb: Int) async throws {
        guard !closed, let database else { throw SQLiteStorageError.closed }
        guard (Self.minimumFilmVideoMemoryBufferMb...Self.maximumFilmVideoMemoryBufferMb).contains(mb) else { throw SQLiteStorageError.invalidValue }
        let expectedRevision = storageRevision
        let nextRevision = try await database.transaction { db in
            let next = try db.commitOwnerRevision(Self.ownerKey, expectedRevision: expectedRevision)
            try db.execute("INSERT INTO app_cache_settings(singleton, film_video_memory_buffer_mb) VALUES(1, ?) ON CONFLICT(singleton) DO UPDATE SET film_video_memory_buffer_mb=excluded.film_video_memory_buffer_mb", [.integer(Int64(mb))])
            return next
        }
        guard !closed else { return }
        storageRevision = nextRevision
        filmVideoMemoryBufferMb = mb
        explicitFilmVideoMemoryBufferMb = mb
        onFilmVideoBufferPolicyChanged?(filmVideoBufferPolicy)
        persistenceError = nil
    }

    func clearFilmVideoCache() async throws {
        guard !closed, let filmVideoDiskCache else { throw SQLiteStorageError.closed }
        try await filmVideoDiskCache.clear()
        filmVideoCacheStoredBytes = try await filmVideoDiskCache.statistics().storedBytes
    }

    func close() async {
        closed = true
        storageRevision = 0
        database = nil
        artworkByteCache = nil
        filmVideoDiskCache = nil
    }
}

extension AppCachePreferencesStore {
    func importTransferFields(_ fields: JSONObject.Fields) async throws -> SettingsTransferGroupResult {
        let image = fields.int("imageCacheLimitMb")
        let video = fields.int("filmVideoCacheLimitMb")
        let memory = fields.int("filmVideoMemoryBufferMb")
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
        if fields["filmVideoMemoryBufferMb"] != nil {
            if let memory, (Self.minimumFilmVideoMemoryBufferMb...Self.maximumFilmVideoMemoryBufferMb).contains(memory) {
                if memory == filmVideoMemoryBufferMb { unchanged += 1 } else { try await saveFilmVideoMemoryBufferMb(memory); applied += 1 }
            } else { unadopted += 1 }
        }
        return SettingsTransferGroupResult(domain: "general", group: "cache", applied: applied, unchanged: unchanged, unadopted: unadopted, touched: applied > 0)
    }
}
