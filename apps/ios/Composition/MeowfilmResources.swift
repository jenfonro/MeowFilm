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

    init(dataRootOverride: URL? = nil, debugHandshake: DebugNodeHandshake? = nil) throws {
        // A sideloading host may rewrite the installed bundle identifier while
        // signing. Product storage identities are stable and never signer-derived.
        try Task.checkCancellation()
        let root: URL
        if let dataRootOverride {
            let normalized = dataRootOverride.standardizedFileURL
            try FileManager.default.createDirectory(at: normalized, withIntermediateDirectories: true)
            root = try SQLiteDatabase.canonicalSystemBaseURL(normalized)
        } else {
            root = try SQLiteDatabase.canonicalSystemBaseURL(FileManager.default.url(
                for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true))
                .appendingPathComponent("meowfilm", isDirectory: true)
        }
        DebugRuntime.current?.session.updateDataRoot(root)
        self.dataRoot = root
        let tempDirectory = try AppTempDirectory(dataRoot: root)
        self.tempDirectory = tempDirectory
        let database = SQLiteDatabase.openDataAllowingFault(dataRoot: root)
        let cacheDatabase = SQLiteDatabase.openCacheAllowingFault(dataRoot: root)
        self.database = database
        self.cacheDatabase = cacheDatabase
        var resources = root.appendingPathComponent("resources-v1", isDirectory: true)
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        #if os(iOS)
        var backupValues = URLResourceValues()
        backupValues.isExcludedFromBackup = true
        try resources.setResourceValues(backupValues)
        #endif
        let initialImageCacheLimitMb = (try? database.readSync { db in
            try db.queryOne(
                "SELECT image_cache_limit_mb FROM app_cache_settings WHERE singleton = 1",
                [],
                map: { Int(try $0.int64(0)) }
            ) ?? 0
        }) ?? 0
        artworkByteCache = SQLiteArtworkByteCache(database: cacheDatabase, limitMegabytes: initialImageCacheLimitMb)
        musicPresentationCache = MusicNativePresentationCache(database: cacheDatabase)
        musicAudioCache = NativeMusicAudioFileCache(database: cacheDatabase,
            rootURL: resources.appendingPathComponent("music-audio", isDirectory: true), validator: AudioFileValidator())
        let scriptSession = RuntimeSession(launcher: MeowfilmScriptRuntime.launcher(
            dataRoot: root,
            debugHandshake: debugHandshake
        ))
        self.scriptSession = scriptSession
        let filmSettings = FilmSettingsRepository(database: database) { [scriptSession] change in
            await scriptSession.notifySettingsChanged(change)
        }
        self.filmSettings = filmSettings
        let connection: @Sendable () async throws -> RuntimeHTTPClient = {
            if let error = database.openError { throw error }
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
        let panAccountService = PanAccountService(settingsRepository: filmSettings, connection: connection)
        self.panAccountService = panAccountService
        filmSourceSettings = FilmSourceService(transport: CatScriptTransport(connectionProvider: connection),
            database: database,
            settingsRepository: filmSettings,
            runtimeSourceRoot: root.appendingPathComponent("cat"),
            observeConnection: { await scriptSession.connectionIfStarted() },
            notifySettingsChanged: { [scriptSession] change in await scriptSession.notifySettingsChanged(change) })
        let accountSessions = MusicAccountSessionService(database: database, cacheDatabase: cacheDatabase, platformClient: musicPlatform)
        self.accountSessions = accountSessions
        let accountTransfers = MusicAccountTransferService(sessions: accountSessions)
        self.accountTransfers = accountTransfers
        music = MusicNativeApplication(dataDatabase: database, cacheDatabase: cacheDatabase, connection: connection,
            accountSessions: accountSessions, accountTransfers: accountTransfers,
            audioFileCache: musicAudioCache, presentationCache: musicPresentationCache)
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
        await scriptSession.close()
        await perform { try await musicAudioCache?.close() }
        await musicPresentationCache.close()
        await artworkByteCache.close()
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
