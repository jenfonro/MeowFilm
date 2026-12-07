import UIKit
import Combine
import MeowAudio
import MeowContracts
import MeowDebug
import MeowPlayback
import MeowPlaybackVideo
import MeowStorage
import MeowMusicFeature
import MeowMusicPlatform
import MeowMusicNativeService
import MeowFilmFeature
import MeowUI
import MeowRuntime
import MeowNovelFeature

@MainActor
final class MeowfilmAssembly: ObservableObject {
    let dataRootOverride: URL?
    let playerPreferences = FilmPlayerPreferencesStore()
    let volumeStore = PlaybackVolumeStore()
    private var initializedOwnership: PlaybackOwnershipCoordinator?
    var playbackOwnership: PlaybackOwnershipCoordinator {
        if let existing = initializedOwnership { return existing }
        let created = PlaybackOwnershipCoordinator(volumeStore: volumeStore)
        initializedOwnership = created
        return created
    }
    private var initializedMusicPlayback: MusicPlaybackCoordinator?
    var musicPlayback: MusicPlaybackCoordinator {
        if let existing = initializedMusicPlayback { return existing }
        installPlaybackDebugLogHandlersIfNeeded()
        let created = MusicPlaybackCoordinator(ownership: playbackOwnership)
        initializedMusicPlayback = created
        return created
    }
    private var initializedVideoPlayback: VideoPlaybackCoordinator?
    var videoPlayback: VideoPlaybackCoordinator {
        if let existing = initializedVideoPlayback { return existing }
        installPlaybackDebugLogHandlersIfNeeded()
        let created = VideoPlaybackCoordinator(ownership: playbackOwnership, decoderFactory: {
            [playerPreferences] engine in
            let logHandler: (@Sendable (String, String) -> Void)?
            if DebugRuntime.current != nil {
                logHandler = { category, message in
                    DebugRuntime.log(.filmPlayback, sub: "aether.\(category)", event: "log", level: .debug, data: DebugJSONValue.object([
                        "message": .string(message)
                    ]))
                }
            } else {
                logHandler = nil
            }
            return try makePlaybackVideoDecoder(
                engine: engine ?? playerPreferences.preferences.engine,
                aetherLogHandler: logHandler
            )
        })
        initializedVideoPlayback = created
        return created
    }
    private var playbackDebugLogsInstalled = false

    private func installPlaybackDebugLogHandlersIfNeeded() {
        guard !playbackDebugLogsInstalled, DebugRuntime.current != nil else { return }
        playbackDebugLogsInstalled = true
        AudioDecoder.setDebugLogHandler { level, message in
            let debugLevel: DebugLogLevel
            if level <= 16 { debugLevel = .error }
            else if level <= 24 { debugLevel = .warn }
            else { debugLevel = .debug }
            DebugRuntime.log(.musicPlayback, sub: "audio.ffmpeg", event: "log", level: debugLevel, data: .object([
                "avLevel": .int(Int(level)),
                "message": .string(message)
            ]))
        }
    }

    func stopPlaybackForTerminate() {
        initializedMusicPlayback?.stop()
        initializedVideoPlayback?.stop()
    }
    let appearance = MusicAppearancePreferencesStore()
    let pageAppearance = PageAppearanceStore()
    let cachePreferences = AppCachePreferencesStore()
    private var appearanceBridge: AnyCancellable?
    lazy var settingsTransfer = MeowfilmSettingsTransfer(assembly: self)
    let filmLibrary = FilmLibrary()
    lazy var filmSources: [DoubanFilmSource] = [DoubanFilmSource { [weak self] in
        guard let resources = await self?.resources else { throw FilmHomeError.network }
        return try await resources.scriptSession.connection()
    }]
    private let filmHTTP = FilmHTTP()
    private var initializedFilmImages: ArtworkImages?
    var filmImages: ArtworkImages {
        if let existing = initializedFilmImages { return existing }
        let created = ArtworkImages(
            maximumBytes: 4 * 1_024 * 1_024,
            byteCache: resources?.artworkByteCache
        ) { [weak self, filmHTTP] in
            if $0.scheme == nil {
                guard let metadata = await self?.resources?.filmMetadata else { throw FilmSearchError.unavailable }
                return try await metadata.readImage($0)
            }
            return try await filmHTTP.readArtwork($0)
        }
        initializedFilmImages = created
        return created
    }
    var initializedFilmImagesForDiagnostics: ArtworkImages? { initializedFilmImages }
    let musicImages = MusicArtworkImages()
    @Published var music: MusicViewModel?
    private(set) var filmSettings: FilmSettingsModel?
    private(set) var filmHistory: FilmHistoryModel?
    private(set) var filmSearch: FilmSearchService?
    @Published private(set) var novel: NovelFeature?
    private var closeNovel: (@MainActor @Sendable () async -> Void)?
    @Published private(set) var startupFailed = false
    private(set) var shutdownError: String?
    private(set) var runtimeStartupError: String?
    private(set) var resources: MeowfilmResources?
    var resourcesDidOpen: (@MainActor () -> Void)?
    private var startup: Task<Void, Never>?
    var scriptStartup: Task<Void, Never>?
    private var runtimeAvailability: Task<Void, Never>?
    private var stopping: Task<Void, Never>?
    var loading: Task<Void, Never>?
    var closed = false
    private var observers: [NSObjectProtocol] = []
    var lease: PlaybackOwnerLease?
    var commandObservation: AnyCancellable?
    var commandRefresh: Task<Void, Never>?
    var navigationCommands: (Bool, Bool)?
    var systemMetadata: MusicSystemMetadataCoordinator?
    // Capture teardown while isolated; deinit cannot read the Published getter.
    var closeMusic: (@MainActor @Sendable () async -> Void)?
    var automaticSync: MusicAutomaticLibrarySync?
    var foreground = UIApplication.shared.applicationState == .active
    var filmPlayback: FilmPlaybackModel?
    var filmMedia: FilmPlaybackMedia?
    var filmMediaPlayback: FilmPlaybackModel? { filmMedia?.currentModel }
    var filmModels: [FilmPlaybackModel] {
        var identities = Set<ObjectIdentifier>()
        return ([filmPlayback].compactMap { $0 } + (filmMedia?.models ?? [])).filter {
            identities.insert(ObjectIdentifier($0)).inserted
        }
    }
    var activeFilmModels: [FilmPlaybackModel] {
        filmModels.filter { !$0.canLeave || $0.hasSystemOwner }
    }
    var filmBackground: Task<Void, Never>?
    private var filmBackgroundTaskID = UIBackgroundTaskIdentifier.invalid
    var restoreFilmPlaybackUI: (@MainActor (UUID) async -> Bool)? {
        didSet { filmMedia?.restoreUI = restoreFilmPlaybackUI }
    }

    private func endFilmBackgroundTask(matching expected: UIBackgroundTaskIdentifier? = nil) {
        if filmBackgroundTaskID != .invalid && (expected == nil || filmBackgroundTaskID == expected) {
            UIApplication.shared.endBackgroundTask(filmBackgroundTaskID)
            filmBackgroundTaskID = .invalid
        }
    }

    private func cancelFilmBackgroundTask() {
        filmBackground?.cancel()
        filmBackground = nil
        endFilmBackgroundTask()
    }

    init(dataRootOverride: URL? = nil) {
        self.dataRootOverride = dataRootOverride
        pageAppearance.applySnapshot(
            palette: appearance.effectivePalette,
            colorMode: pageAppearance.colorMode,
            animates: appearance.animatesPaletteChanges
        )
        appearanceBridge = appearance.$effectivePalette.sink { [weak self] palette in
            guard let self else { return }
            self.pageAppearance.applySnapshot(
                palette: palette,
                colorMode: self.pageAppearance.colorMode,
                animates: self.appearance.animatesPaletteChanges
            )
        }
        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: UIApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                // iOS may terminate without this notification. Durable state is
                // committed during use; stop all active media output (music and film) here.
                self?.stopPlaybackForTerminate()
            }
        })
        observers.append(center.addObserver(
            forName: UIApplication.willResignActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.novel?.suspend()
                self?.saveNovelInBackground()
                self?.foreground = false
                self?.refreshAutomaticSync()
            }
        })
        observers.append(center.addObserver(
            forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.cancelFilmBackgroundTask()
            }
        })
        observers.append(center.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.cancelFilmBackgroundTask()
                self?.foreground = true
                self?.refreshAutomaticSync()
            }
        })
        observers.append(center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let models = self.filmModels
                guard !models.isEmpty else { return }
                let previous = self.filmBackground
                self.endFilmBackgroundTask()
                let taskID = UIApplication.shared.beginBackgroundTask(withName: "film-background") { [weak self] in
                    Task { @MainActor [weak self] in
                        self?.cancelFilmBackgroundTask()
                    }
                }
                self.filmBackgroundTaskID = taskID
                self.filmBackground = Task { [weak self] in
                    defer { self?.endFilmBackgroundTask(matching: taskID) }
                    await previous?.value
                    for model in models {
                        guard !Task.isCancelled else { break }
                        await model.applicationDidEnterBackground()
                    }
                }
            }
        })
    }

    func start() {
        guard startup == nil, resources == nil, !closed else { return }
        let dataRootOverride = self.dataRootOverride
        let handshake = DebugRuntime.current?.session.nodeHandshake()
        DebugRuntime.log(.lifecycle, sub: "assembly", event: "start", data: .object([
            "dataRootOverride": .optional(dataRootOverride?.path)
        ]))
        startup = Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let resources = try MeowfilmResources(dataRootOverride: dataRootOverride, debugHandshake: handshake)
                guard !Task.isCancelled, let self else {
                    await Self.closeSettings(resources)
                    return
                }
                await self.install(resources)
            } catch {
                DebugRuntime.logError(.lifecycle, sub: "assembly", event: "resources.failed", error: error)
                await self?.failedStartup()
            }
        }
    }

    func failedStartup() {
        guard !closed, !Task.isCancelled else { return }
        DebugRuntime.log(.lifecycle, sub: "assembly", event: "startup.failed", level: .error)
        startupFailed = true
    }

    private func install(_ resources: MeowfilmResources) async {
        guard !closed, !Task.isCancelled, self.resources == nil else {
            await Self.closeSettings(resources)
            return
        }
        self.resources = resources
        resourcesDidOpen?()
        async let runtimeError = Self.settleRuntimeStartup(resources.scriptSession)
        do {
            try await appearance.bind(database: resources.database, cacheDatabase: resources.cacheDatabase)
            try await cachePreferences.bind(database: resources.database, artworkByteCache: resources.artworkByteCache)
            try await volumeStore.bind(database: resources.database)
            await playerPreferences.bind(database: resources.database)
            try await filmLibrary.bind(database: resources.database)
        } catch {
            DebugRuntime.logError(.lifecycle, sub: "assembly", event: "bind.failed", error: error)
            failedStartup(); return
        }
        DebugRuntime.log(.lifecycle, sub: "assembly", event: "install.ready", data: .object([
            "dataRoot": .string(resources.database.dataRoot.path)
        ]))
        guard !closed, !Task.isCancelled else { return }
        runtimeAvailability = Task { [weak self] in
            for await _ in await resources.scriptSession.connections() {
                guard !Task.isCancelled, let self, !self.closed else { return }
                self.filmSearch?.runtimeDidBecomeAvailable()
                self.filmHistory?.reload()
                for model in self.filmModels { model.runtimeDidBecomeAvailable() }
            }
        }
        filmSearch = FilmSearchService(sources: resources.filmSourceSettings,
            connection: { try await resources.scriptSession.connection() })
        let novel = NovelFeature(library: resources.novelLibrary, sources: resources.novelSources, rules: resources.novelRules, runtime: resources.novelRuntime)
        novel.images.setByteCache(resources.artworkByteCache)
        filmImages.setByteCache(resources.artworkByteCache)
        closeNovel = { await novel.close() }
        self.novel = novel
        let tmdb = FilmTMDBSettingsModel(service: resources.filmMetadata) { [weak filmSearch = self.filmSearch] in
            filmSearch?.metadataSettingsChanged()
        }
        let douban = FilmDoubanSettingsModel(service: resources.filmDoubanSettings)
        let playbackSettings = FilmPlaybackSettingsModel(transport: FilmPlaybackTransport {
            try await resources.scriptSession.connection()
        }, settingsRepository: resources.filmSettings)
        playbackSettings.playbackSnapshot = { [weak self] in
            self?.filmMediaPlayback?.snapshot ?? self?.filmPlayback?.snapshot
        }
        let pan = PanAccountsModel(service: resources.panAccountService)
        let filmSettings = FilmSettingsModel(rules: resources.filmRules, sources: resources.filmSourceSettings,
                                             tmdb: tmdb, douban: douban, pan: pan, playback: playbackSettings,
                                             player: playerPreferences)
        self.filmSettings = filmSettings
        self.filmHistory = FilmHistoryModel(transport: FilmPlaybackTransport {
            try await resources.scriptSession.connection()
        })
        let model = await prepareMusic(resources, makeModel: {
            let model = MusicViewModel(songRepository: resources.songRepository,
                collectionService: resources.collectionService, queueService: resources.queueService,
                homeCatalogService: resources.homeCatalogService, sourceResolutionService: resources.sourceResolutionService,
                playback: musicPlayback, accountSessions: resources.accountSessions, accountContent: resources.accountContent,
                accountTransfers: resources.accountTransfers, feedbackDispatcher: resources.feedbackDispatcher,
                scriptSources: resources.musicScripts, artworkImages: self.musicImages)
            self.musicImages.bind(songs: resources.songRepository, sourceResolution: resources.sourceResolutionService)
            model.setPresentationCache(resources.musicPresentationCache, artworkByteCache: resources.artworkByteCache)
            try await model.bindPreferences(database: resources.database)
            return model
        })
        runtimeStartupError = await runtimeError
        guard !closed, !Task.isCancelled, let model else {
            await model?.close()
            return
        }
        filmSettings.start()
        guard !closed, !Task.isCancelled else { return }
        await resources.musicScripts.start()
        guard !closed, !Task.isCancelled else { return }
        scriptStartup = Task {
            // The source owner publishes a failed startup in its observable
            // snapshot. Node rules are initialized independently by their model.
            do { try await resources.filmSourceSettings.start() }
            catch {
                DebugRuntime.logError(.lifecycle, sub: "assembly", event: "filmSources.start.error", error: error)
            }
        }
        novel.start()
        music = model
        refreshCommands()
        refreshAutomaticSync()
        loading = Task { await model.load() }
    }

    private nonisolated static func settleRuntimeStartup(_ session: RuntimeSession) async -> String? {
        do {
            _ = try await session.connection()
            return nil
        } catch {
            DebugRuntime.logError(.lifecycle, sub: "assembly", event: "runtime.start.failed", error: error)
            return error.localizedDescription
        }
    }

    /// Unified explicit clear across all persistent and in-memory artwork caches.
    func clearAllImageCaches() async throws {
        URLCache.shared.removeAllCachedResponses()
        initializedFilmImages?.debugClearMemoryCache()
        musicImages.debugClearMemoryCache()
        novel?.images.debugClearMemoryCache()
        if let resources {
            try await resources.artworkByteCache.clear()
        }
    }

    /// Unified explicit clear across all persistent and in-memory music cache domains.
    func clearAllMusicCaches() async throws {
        guard let resources else { throw MusicServiceError.unavailable }
        URLCache.shared.removeAllCachedResponses()
        await resources.homeCatalogService.clearCachedHome()
        try await resources.clearMusicCaches()
        try await appearance.clearSongPalettes()
        await music?.debugClearMemoryCaches()
    }

    @discardableResult
    func shutdown() async -> String? {
        if closed {
            await stopping?.value
            return shutdownError
        }
        closed = true
        music?.prepareForClose()
        filmSettings?.close()
        filmHistory?.close()
        automaticSync?.stop()
        runtimeAvailability?.cancel(); runtimeAvailability = nil
        startup?.cancel(); scriptStartup?.cancel(); loading?.cancel(); commandRefresh?.cancel()
        systemMetadata?.close(); systemMetadata = nil
        commandObservation?.cancel()
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
        // Deliver terminal media facts before closing the same business owner.
        // Film's async stop delivers the captured native facts before closing
        // its Node session. Stopping only music here must not bypass that drain.
        initializedMusicPlayback?.stop()
        endFilmBackgroundTask()
        let closeMusic = closeMusic
        let resources = resources, pendingScripts = scriptStartup, lease = lease
        let pendingStartup = startup
        let ownership = initializedOwnership
        let musicPlayback = initializedMusicPlayback
        let videoPlayback = initializedVideoPlayback
        let filmSearch = filmSearch, films = filmModels, filmMedia = filmMedia, filmBackground = filmBackground
        filmPlayback = nil
        let novel = novel
        let filmImages = initializedFilmImages
        let musicImages = self.musicImages
        let appearance = self.appearance
        let cachePreferences = self.cachePreferences
        let playerPreferences = self.playerPreferences
        let volumeStore = self.volumeStore
        let filmLibrary = self.filmLibrary
        stopping = Task { [weak self] in
            let firstError = await Self.drainResources(
                resources: resources,
                closeMusic: closeMusic,
                pendingStartup: pendingStartup,
                closeNovel: { await novel?.close() },
                filmSearch: filmSearch,
                filmBackground: filmBackground,
                films: films,
                filmMedia: filmMedia,
                ownership: ownership,
                musicPlayback: musicPlayback,
                videoPlayback: videoPlayback,
                pendingScripts: pendingScripts,
                filmImages: filmImages,
                musicImages: musicImages,
                closeStores: {
                    await appearance.close()
                    await cachePreferences.close()
                    await playerPreferences.close()
                    await volumeStore.close()
                    await filmLibrary.close()
                },
                lease: lease
            )
            if let firstError, self?.shutdownError == nil {
                self?.shutdownError = firstError
            }
        }
        await stopping?.value
        return shutdownError
    }

    private func saveNovelInBackground() {
        guard let novel else { return }
        var identifier = UIBackgroundTaskIdentifier.invalid
        identifier = UIApplication.shared.beginBackgroundTask(withName: "novel-position") {
            if identifier != .invalid { UIApplication.shared.endBackgroundTask(identifier); identifier = .invalid }
        }
        Task {
            await novel.flush()
            if identifier != .invalid { UIApplication.shared.endBackgroundTask(identifier); identifier = .invalid }
        }
    }

    /// Resources produced after cancellation still belong to this start attempt.
    /// No service may survive just because its install was never published.
    private nonisolated static func closeSettings(_ resources: MeowfilmResources) async {
        await closeMusicServices(resources) { message in NSLog("%@", message) }
        await resources.novelRules.close()
        do { try await resources.novelRuntime.close() }
        catch { DebugRuntime.logError(.lifecycle, sub: "assembly", event: "closeSettings.novelRuntime.error", error: error) }
        await resources.novelLibrary.close()
        await resources.filmRules.close()
        await resources.filmSourceSettings.close()
        do { try await resources.musicScripts.close() }
        catch { DebugRuntime.logError(.lifecycle, sub: "assembly", event: "closeSettings.musicScripts.error", error: error) }
        do { try await resources.musicPlatform.close() }
        catch { DebugRuntime.logError(.lifecycle, sub: "assembly", event: "closeSettings.musicPlatform.error", error: error) }
        await resources.scriptSession.close()
        await resources.musicAudioCache?.close()
        await resources.musicPresentationCache.close()
        await resources.artworkByteCache.close()
        do { try await resources.cacheDatabase.close() } catch { NSLog("Cache database shutdown failed") }
        do { try await resources.database.close() } catch { NSLog("Database shutdown failed") }
    }

    private static func closeMusicServices(_ resources: MeowfilmResources,
                                           record: (String) -> Void) async {
        await resources.queueService.prepareForClose()
        do { try await resources.collectionService.close() } catch { record(error.localizedDescription) }
        do { try await resources.sourceResolutionService.close() } catch { record(error.localizedDescription) }
        do { try await resources.queueService.close() } catch { record(error.localizedDescription) }
        do { try await resources.homeCatalogService.close() } catch { record(error.localizedDescription) }
        do { try await resources.songRepository.close() } catch { record(error.localizedDescription) }
        do { try await resources.feedbackDispatcher.flushPendingPlaybackFeedback() } catch { record(error.localizedDescription) }
        do { try await resources.feedbackDispatcher.close() } catch { record(error.localizedDescription) }
        do { try await resources.accountContent.close() } catch { record(error.localizedDescription) }
        do { try await resources.accountSessions.close() } catch { record(error.localizedDescription) }
        do { try await resources.musicLibrary.close() } catch { record(error.localizedDescription) }
    }

    private static func drainResources(
        resources: MeowfilmResources?,
        closeMusic: (@MainActor @Sendable () async -> Void)?,
        pendingStartup: Task<Void, Never>?,
        closeNovel: (@MainActor @Sendable () async -> Void)?,
        filmSearch: FilmSearchService?,
        filmBackground: Task<Void, Never>?,
        films: [FilmPlaybackModel],
        filmMedia: FilmPlaybackMedia?,
        ownership: PlaybackOwnershipCoordinator?,
        musicPlayback: MusicPlaybackCoordinator?,
        videoPlayback: VideoPlaybackCoordinator?,
        pendingScripts: Task<Void, Never>?,
        filmImages: ArtworkImages?,
        musicImages: MusicArtworkImages,
        closeStores: (@MainActor () async -> Void)?,
        lease: PlaybackOwnerLease?
    ) async -> String? {
        var firstError: String?
        func record(_ message: String) {
            if firstError == nil { firstError = message }
        }
        // Strict topological shutdown: drain business sessions & flush progress while
        // Node Runtime is still alive, then drain native playback, then close Node & DBs.
        await closeMusic?()
        await resources?.queueService.prepareForClose()
        await pendingStartup?.value
        await closeNovel?()
        await filmSearch?.close()
        await filmBackground?.value
        for film in films {
            await film.close()
            if !film.canLeave {
                record((film.actionError ?? FilmPlaybackError(code: "MEDIA_RELEASE_FAILED")).localizedDescription)
            }
        }
        do { try await filmMedia?.close() }
        catch { record(error.localizedDescription) }
        do { try await musicPlayback?.close() }
        catch { record(error.localizedDescription) }
        do { try await videoPlayback?.close() }
        catch { record(error.localizedDescription) }
        await ownership?.close()
        if let resources {
            async let rules: Void = resources.filmRules.close()
            async let sources: Void = resources.filmSourceSettings.close()
            _ = await (rules, sources)
        }
        await pendingScripts?.value
        if let resources { await closeMusicServices(resources, record: record) }
        await filmImages?.close()
        await musicImages.close()
        do { try await resources?.musicScripts.close() }
        catch { record(error.localizedDescription) }
        do { try await resources?.musicPlatform.close() }
        catch { record(error.localizedDescription) }
        await resources?.scriptSession.close()
        await resources?.musicAudioCache?.close()
        await resources?.musicPresentationCache.close()
        await resources?.artworkByteCache.close()
        await closeStores?()
        do { try await resources?.cacheDatabase.close() }
        catch { record("缓存数据库关闭失败") }
        do { try await resources?.database.close() }
        catch { record("数据库关闭失败") }
        lease?.cancel()
        return firstError
    }

    deinit {
        runtimeAvailability?.cancel()
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        startup?.cancel(); scriptStartup?.cancel(); loading?.cancel(); commandRefresh?.cancel()
        let closeMusic = closeMusic, resources = resources, lease = lease
        let pendingScripts = scriptStartup, stopping = stopping, filmSearch = filmSearch
        let film = filmPlayback, filmMedia = filmMedia, filmBackground = filmBackground
        let closeNovel = closeNovel
        let musicImages = musicImages, filmImages = initializedFilmImages
        let ownership = initializedOwnership
        let musicPlayback = initializedMusicPlayback
        let videoPlayback = initializedVideoPlayback
        let appearance = appearance, cachePreferences = cachePreferences, playerPreferences = playerPreferences
        let volumeStore = volumeStore, filmLibrary = filmLibrary
        Task { @MainActor in
            if let stopping { await stopping.value; return }
            var identities = Set<ObjectIdentifier>()
            let films = ([film].compactMap { $0 } + (filmMedia?.models ?? [])).filter {
                identities.insert(ObjectIdentifier($0)).inserted
            }
            if let error = await Self.drainResources(
                resources: resources,
                closeMusic: closeMusic,
                pendingStartup: nil,
                closeNovel: closeNovel,
                filmSearch: filmSearch,
                filmBackground: filmBackground,
                films: films,
                filmMedia: filmMedia,
                ownership: ownership,
                musicPlayback: musicPlayback,
                videoPlayback: videoPlayback,
                pendingScripts: pendingScripts,
                filmImages: filmImages,
                musicImages: musicImages,
                closeStores: {
                    await appearance.close()
                    await cachePreferences.close()
                    await playerPreferences.close()
                    await volumeStore.close()
                    await filmLibrary.close()
                },
                lease: lease
            ) {
                NSLog("Assembly deinit shutdown error: %@", error)
            }
        }
    }
}
