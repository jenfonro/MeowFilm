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
    let musicLibrary: MusicNativeLibraryDatabase
    let accountSessions: MusicAccountSessionService
    let accountContent: MusicAccountContentPort
    let accountTransfers: MusicAccountTransferService
    let feedbackDispatcher: MusicPlaybackFeedbackDispatcher
    let songRepository: MusicSongRepositoryService
    let homeCatalogService: MusicHomeCatalogService
    let queueService: MusicQueueService
    let collectionService: MusicCollectionService
    let sourceResolutionService: MusicSourceResolutionService
    let musicAudioCache: NativeMusicAudioFileCache?
    let musicPresentationCache: MusicNativePresentationCache
    let artworkByteCache: SQLiteArtworkByteCache
    let musicSourceDiscoveryCache: MusicNativePersistentSourceDiscoveryCache
    let musicHomeSnapshot: MusicNativeHomeSnapshotStorage
    let musicPlatform: MusicPlatformClient
    let musicScripts: NativeMusicScriptService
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
        let database = try SQLiteDatabase.openData(dataRoot: root)
        let cacheDatabase = try SQLiteDatabase.openCache(dataRoot: root)
        self.database = database
        self.cacheDatabase = cacheDatabase
        var resources = root.appendingPathComponent("resources-v1", isDirectory: true)
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        #if os(iOS)
        var backupValues = URLResourceValues()
        backupValues.isExcludedFromBackup = true
        try? resources.setResourceValues(backupValues)
        #endif
        musicLibrary = MusicNativeLibraryDatabase(database: database)
        let initialImageCacheLimitMb = try database.readSync { db in
            try db.queryOne(
                "SELECT image_cache_limit_mb FROM app_cache_settings WHERE singleton = 1",
                [],
                map: { Int(try $0.int64(0)) }
            ) ?? 0
        }
        artworkByteCache = SQLiteArtworkByteCache(database: cacheDatabase, limitMegabytes: initialImageCacheLimitMb)
        musicPresentationCache = MusicNativePresentationCache(database: cacheDatabase)
        musicAudioCache = NativeMusicAudioFileCache(database: cacheDatabase,
            rootURL: resources.appendingPathComponent("music-audio", isDirectory: true), validator: AudioFileValidator())
        musicSourceDiscoveryCache = MusicNativePersistentSourceDiscoveryCache(database: cacheDatabase)
        musicHomeSnapshot = MusicNativeHomeSnapshotStorage(database: cacheDatabase)
        let scriptSession = RuntimeSession(launcher: MeowfilmScriptRuntime.launcher(
            dataRoot: root,
            debugHandshake: debugHandshake
        ))
        self.scriptSession = scriptSession
        let filmSettings = FilmSettingsRepository(database: database) { [scriptSession] change in
            scriptSession.settingsChanged(change)
        }
        self.filmSettings = filmSettings
        let connection: @Sendable () async throws -> RuntimeHTTPClient = {
            try await scriptSession.connection()
        }
        novelSources = NovelSourceConfiguration(database: database, notifySettingsChanged: { [scriptSession] change in
            await scriptSession.notifySettingsChanged(change)
        })
        novelLibrary = NovelLibrary(database: database)
        let novelRuntime = NovelRuntime(connection: connection)
        self.novelRuntime = novelRuntime
        novelRules = NovelRuleProcessor(runtime: novelRuntime)
        musicScripts = NativeMusicScriptService(connection: connection)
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
        let accountSessions = MusicAccountSessionService(
            database: database,
            platformClient: musicPlatform,
            cacheLifecycle: { [musicAudioCache, musicHomeSnapshot] event in
                switch event {
                case .accountChanged:
                    if let musicAudioCache {
                        do { try await musicAudioCache.clearOfficial() }
                        catch { DebugRuntime.logError(.storage, sub: "music.cacheLifecycle", event: "clearOfficial.error", error: error) }
                    }
                    do { try musicHomeSnapshot.clear() }
                    catch { DebugRuntime.logError(.storage, sub: "music.cacheLifecycle", event: "clearHomeSnapshot.error", error: error) }
                case .closed:
                    await musicAudioCache?.cancelPending()
                }
            }
        )
        self.accountSessions = accountSessions
        let accountContent = MusicAccountContentPort(sessions: accountSessions, platformClient: musicPlatform, cacheDatabase: cacheDatabase)
        self.accountContent = accountContent
        accountTransfers = MusicAccountTransferService(sessions: accountSessions)
        let feedbackDispatcher = MusicPlaybackFeedbackDispatcher(sessions: accountSessions, platformClient: musicPlatform, database: database)
        self.feedbackDispatcher = feedbackDispatcher
        let songRepository = MusicSongRepositoryService(database: musicLibrary)
        self.songRepository = songRepository
        let homeCatalogService = MusicHomeCatalogService(database: musicLibrary, songs: songRepository,
            accounts: accountContent, platformClient: musicPlatform, sessions: accountSessions,
            sourceDiscovery: musicSourceDiscoveryCache, homeSnapshot: musicHomeSnapshot)
        self.homeCatalogService = homeCatalogService
        let queueService = MusicQueueService(database: musicLibrary, songs: songRepository,
            accounts: accountContent, platformClient: musicPlatform, scripts: musicScripts,
            audioFileCache: musicAudioCache, presentationCache: musicPresentationCache,
            catalog: homeCatalogService, feedbackDispatcher: feedbackDispatcher)
        self.queueService = queueService
        collectionService = MusicCollectionService(database: musicLibrary, songs: songRepository,
            accounts: accountContent, platformClient: musicPlatform, sessions: accountSessions,
            queue: queueService, sourceDiscovery: musicSourceDiscoveryCache)
        sourceResolutionService = MusicSourceResolutionService(database: musicLibrary, songs: songRepository,
            accounts: accountContent, platformClient: musicPlatform, scripts: musicScripts,
            audioFileCache: musicAudioCache, presentationCache: musicPresentationCache,
            queue: queueService, sourceDiscovery: musicSourceDiscoveryCache)
    }

    /// Unified explicit clear across all music cache domains; propagates real errors.
    func clearMusicCaches() async throws {
        try await musicPresentationCache.clear()
        try await musicAudioCache?.clear()
        try await accountContent.clearAccountCaches()
        try await musicSourceDiscoveryCache.clear()
        try musicHomeSnapshot.clear()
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
