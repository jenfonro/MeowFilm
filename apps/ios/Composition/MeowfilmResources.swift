import Foundation
import MeowAudio
import MeowContracts
import MeowDebug
import MeowStorage
import MeowMusicFeature
import MeowMusicPlatform
import MeowMusicNativeService
import MeowFilmFeature
import MeowRuntime
import MeowNovelFeature
import MeowUI

/// Filesystem preparation is off MainActor. Music and Cat borrow the App's
/// script session; their installations and private data belong to Node.
public struct ValidatedStorageBundle: Sendable {
    public let dataRoot: URL
    public let tempDirectory: AppTempDirectory
    public let database: SQLiteDatabase
    public let cacheDatabase: SQLiteDatabase
    public func close() async {
        await Self.close(database)
        await Self.close(cacheDatabase)
    }

    static func close(_ database: SQLiteDatabase) async {
        do { try await database.close() }
        catch { DebugRuntime.logError(.lifecycle, sub: "storage", event: "close.failed", error: error) }
    }
}

struct MeowfilmResources: Sendable {
    let dataRoot: URL
    let tempDirectory: AppTempDirectory
    var tempRoot: URL { tempDirectory.rootURL }
    let database: SQLiteDatabase
    let cacheDatabase: SQLiteDatabase
    let music: MusicNativeApplication
    let accountSessions: MusicAccountSessionService
    let accountTransfers: MusicAccountTransferService
    let musicAudioCache: NativeMusicAudioFileCache?
    let musicPresentationCache: MusicNativePresentationCache
    let artworkByteCache: SQLiteArtworkByteCache
    let filmVideoDiskCache: FilmVideoDiskCache
    let filmVideoLoopbackProxy: FilmVideoLoopbackProxy
    let musicPlatform: MusicPlatformClient
    let scriptSession: RuntimeSession
    let filmSettings: FilmSettingsRepository
    let panAccountService: PanAccountService
    let filmRules: FilmRuleService
    let filmSourceSettings: FilmSourceService
    let filmMetadata: FilmTMDBService
    let filmDoubanSettings: FilmDoubanSettingsService
    let novelSources: NovelSourceConfiguration
    let novelLibrary: NovelLibrary
    let novelRules: NovelRuleProcessor
    let novelRuntime: NovelRuntime

    init(validatedBundle: ValidatedStorageBundle, debugHandshake: DebugNodeHandshake? = nil) throws {
        try Task.checkCancellation()
        let root = validatedBundle.dataRoot
        self.dataRoot = root
        self.tempDirectory = validatedBundle.tempDirectory
        let database = validatedBundle.database
        let cacheDatabase = validatedBundle.cacheDatabase
        self.database = database
        self.cacheDatabase = cacheDatabase
        var resources = root.appendingPathComponent("resources-v1", isDirectory: true)
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        #if os(iOS)
        var backupValues = URLResourceValues()
        backupValues.isExcludedFromBackup = true
        try resources.setResourceValues(backupValues)
        #endif
        let initialCacheLimits = try database.readSync { db in
            try db.queryOne(
                "SELECT image_cache_limit_mb, film_video_cache_limit_mb FROM app_cache_settings WHERE singleton = 1",
                [],
                map: { (Int(try $0.int64(0)), Int(try $0.int64(1))) }
            ) ?? (0, 1024)
        }
        artworkByteCache = SQLiteArtworkByteCache(database: cacheDatabase, limitMegabytes: initialCacheLimits.0)
        var filmVideoDirectory = resources.appendingPathComponent("film-video", isDirectory: true)
        try FileManager.default.createDirectory(at: filmVideoDirectory, withIntermediateDirectories: true)
        #if os(iOS)
        var filmVideoValues = URLResourceValues(); filmVideoValues.isExcludedFromBackup = true
        try filmVideoDirectory.setResourceValues(filmVideoValues)
        #endif
        let filmVideoDiskCache = try FilmVideoDiskCache(database: cacheDatabase, directory: filmVideoDirectory, limitMb: initialCacheLimits.1)
        self.filmVideoDiskCache = filmVideoDiskCache
        self.filmVideoLoopbackProxy = FilmVideoLoopbackProxy(cache: filmVideoDiskCache)
        musicPresentationCache = MusicNativePresentationCache(database: cacheDatabase)
        musicAudioCache = NativeMusicAudioFileCache(database: cacheDatabase,
            rootURL: resources.appendingPathComponent("music-audio", isDirectory: true), validator: AudioFileValidator())
        let scriptSession = RuntimeSession(launcher: MeowfilmScriptRuntime.launcher(
            dataRoot: root,
            debugHandshake: debugHandshake
        ))
        self.scriptSession = scriptSession
        let filmSettings = FilmSettingsRepository(database: database) { [scriptSession] change in
            await scriptSession.notifySettingsChangedWithStatus(change)
        }
        self.filmSettings = filmSettings
        let connection: @Sendable () async throws -> RuntimeHTTPClient = {
            return try await scriptSession.connection()
        }
        novelSources = NovelSourceConfiguration(database: database, notifySettingsChanged: { [scriptSession] change in
            await scriptSession.notifySettingsChanged(change)
        })
        novelLibrary = NovelLibrary(database: database)
        let novelRuntime = NovelRuntime(connection: connection)
        self.novelRuntime = novelRuntime
        novelRules = NovelRuleProcessor(runtime: novelRuntime)
        musicPlatform = MusicPlatformClient(connection: connection)
        filmMetadata = FilmTMDBService(settingsRepository: filmSettings, connection: connection)
        filmDoubanSettings = FilmDoubanSettingsService(settingsRepository: filmSettings)
        filmRules = FilmRuleService(settingsRepository: filmSettings, connection: connection)
        let panAccountService = PanAccountService(settingsRepository: filmSettings, connection: connection,
            notifySettingsChanged: { [scriptSession] change in await scriptSession.notifySettingsChangedWithStatus(change) })
        self.panAccountService = panAccountService
        filmSourceSettings = FilmSourceService(transport: CatScriptTransport(connectionProvider: connection),
            database: database,
            settingsRepository: filmSettings,
            runtimeSourceRoot: root.appendingPathComponent("cat"),
            observeConnection: { await scriptSession.connectionIfStarted() },
            notifySettingsChanged: { [scriptSession] change in await scriptSession.notifySettingsChangedWithStatus(change) })
        let accountSessions = MusicAccountSessionService(database: database, cacheDatabase: cacheDatabase, platformClient: musicPlatform)
        self.accountSessions = accountSessions
        let accountTransfers = MusicAccountTransferService(sessions: accountSessions)
        self.accountTransfers = accountTransfers
        music = MusicNativeApplication(dataDatabase: database, cacheDatabase: cacheDatabase, connection: connection,
            accountSessions: accountSessions, accountTransfers: accountTransfers,
            audioFileCache: musicAudioCache, presentationCache: musicPresentationCache)
    }

    static func openValidatedDatabases(dataRootOverride: URL? = nil) async -> Result<ValidatedStorageBundle, StorageStartupDiagnosis> {
        let requested = dataRootOverride?.standardizedFileURL
            ?? URL.applicationSupportDirectory.appendingPathComponent("meowfilm", isDirectory: true)
        let root: URL
        let temp: AppTempDirectory
        do {
            try FileManager.default.createDirectory(at: requested, withIntermediateDirectories: true)
            root = try SQLiteDatabase.canonicalSystemBaseURL(requested)
            DebugRuntime.current?.session.updateDataRoot(root)
            temp = try AppTempDirectory(dataRoot: root)
        } catch {
            // Filesystem preparation is not evidence that the permanent database is damaged.
            return .failure(StorageStartupDiagnosis(dataRoot: requested,
                cacheErrorCode: (error as? SQLiteStorageError)?.code ?? "STORAGE_IO",
                cacheErrorDetail: String(describing: error)))
        }

        var data: SQLiteDatabase?
        var cache: SQLiteDatabase?
        var dataError: Error?
        var cacheError: Error?
        do { data = try SQLiteDatabase.openData(dataRoot: root) } catch { dataError = error }
        do { cache = try SQLiteDatabase.openCache(dataRoot: root) } catch { cacheError = error }
        if let data, let cache {
            return .success(ValidatedStorageBundle(dataRoot: root, tempDirectory: temp,
                                                   database: data, cacheDatabase: cache))
        }
        if let data { await ValidatedStorageBundle.close(data) }
        if let cache { await ValidatedStorageBundle.close(cache) }
        func code(_ error: Error) -> String { (error as? SQLiteStorageError)?.code ?? "STORAGE_IO" }
        return .failure(StorageStartupDiagnosis(
            dataRoot: root,
            dataErrorCode: dataError.map(code), dataErrorDetail: dataError.map { String(describing: $0) },
            cacheErrorCode: cacheError.map(code), cacheErrorDetail: cacheError.map { String(describing: $0) }
        ))
    }

    /// Business/UI owners drain before these shared low-level handles close.
    @MainActor
    func close(beforeDatabases: @MainActor @Sendable () async -> Void = {}) async -> String? {
        var firstError: String?
        func perform(_ operation: () async throws -> Void) async {
            do { try await operation() }
            catch {
                if firstError == nil { firstError = error.localizedDescription }
                DebugRuntime.logError(.lifecycle, sub: "resources", event: "close.failed", error: error)
            }
        }
        await perform { try await music.close() }
        await perform { try await accountSessions.close() }
        await novelRules.close()
        await perform { try await novelRuntime.close() }
        await novelLibrary.close()
        await filmRules.close()
        await filmSourceSettings.close()
        await perform { try await musicPlatform.close() }
        await perform { try await scriptSession.close() }
        await perform { try await musicAudioCache?.close() }
        await musicPresentationCache.close()
        await artworkByteCache.close()
        await filmVideoLoopbackProxy.close()
        await beforeDatabases()
        await perform { try await cacheDatabase.close() }
        await perform { try await database.close() }
        return firstError
    }

    /// Unified explicit clear across all music cache domains; propagates real errors.
    func clearMusicCaches() async throws {
        try await music.clearCaches()
        if await scriptSession.connectionIfStarted() != nil {
            do {
                try await musicPlatform.clear(platform: nil)
            } catch {
                let failure = MusicPlatformClient.error(error)
                if failure == .closed || failure == .unavailable || failure == .timeout {
                    DebugRuntime.logError(.storage, sub: "music.cacheClear", event: "musicPlatform.skipped", error: error)
                } else {
                    DebugRuntime.logError(.storage, sub: "music.cacheClear", event: "musicPlatform.error", error: error)
                    throw error
                }
            }
        }
    }
}
