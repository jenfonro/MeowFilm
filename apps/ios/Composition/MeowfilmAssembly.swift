#if os(iOS)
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
    private nonisolated(unsafe) let filmSessionOwner: FilmPlaybackSessionOwner
    private nonisolated(unsafe) let musicSystemBinding: MusicSystemBindingCoordinator
    private var initializedVideoPlayback: VideoPlaybackCoordinator?
    var videoPlayback: VideoPlaybackCoordinator {
        if let existing = initializedVideoPlayback { return existing }
        installPlaybackDebugLogHandlersIfNeeded()
        let created = VideoPlaybackCoordinator(ownership: playbackOwnership, initialBufferPolicy: cachePreferences.filmVideoBufferPolicy, decoderFactory: {
            [playerPreferences] engine, bufferPolicy in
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
                aetherLogHandler: logHandler, bufferPolicy: bufferPolicy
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
    let networkAccess = MeowfilmNetworkAccessMonitor()
    private var appearanceBridge: AnyCancellable?
    lazy var settingsTransfer: MeowfilmSettingsTransfer = {
        let value = MeowfilmSettingsTransfer(assembly: self)
        initializedSettingsTransfer = value
        return value
    }()
    private var initializedSettingsTransfer: MeowfilmSettingsTransfer?
    let filmLibrary = FilmLibrary()
    lazy var filmSources: [DoubanFilmSource] = [DoubanFilmSource { [weak self] in
        guard let resources = await self?.resources else { throw FilmHomeError.runtimeUnavailable }
        return try await resources.scriptSession.connection()
    }]
    private var initializedFilmHome: FilmHomeModel?
    var filmHome: FilmHomeModel {
        if let initializedFilmHome { return initializedFilmHome }
        let value = FilmHomeModel(sources: filmSources)
        initializedFilmHome = value
        if let resources { value.attach(sourceService: resources.filmSourceSettings, connection: { try await resources.scriptSession.connection() }) }
        return value
    }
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
    @Published var music: MusicFeature?
    @Published private(set) var sync: SyncCoordinator?
    private(set) var filmSettings: FilmSettingsModel?
    private(set) var filmHistory: FilmHistoryModel?
    private(set) var filmSearch: FilmSearchService?
    @Published private(set) var novel: NovelFeature?
    private var closeNovel: (@MainActor @Sendable () async -> Void)?
    private(set) var shutdownError: String?
    private(set) var startupStorageDiagnosis: StorageStartupDiagnosis?
    @Published private(set) var runtimeStartupError: String?
    private(set) var resources: MeowfilmResources?
    var coordinatorErrorHandler: (@MainActor (String) -> Void)?
    private var startup: Task<Void, Never>?
    var scriptStartup: Task<Void, Never>?
    private var runtimeAvailability: Task<Void, Never>?
    private var stopping: Task<Void, Never>?
    var loading: Task<Void, Never>?
    var closed = false
    private var observers: [NSObjectProtocol] = []
    private var cachePreferencesErrorObservation: AnyCancellable?
    var foreground = UIApplication.shared.applicationState == .active
    private var wasActuallyBackgrounded = false
    private nonisolated(unsafe) var backgroundContinuation: AppBackgroundContinuationController?
    private var backgroundController: AppBackgroundContinuationController { backgroundContinuation! }

    private func makeBackgroundContinuation() -> AppBackgroundContinuationController {
        AppBackgroundContinuationController(
            filmModels: { [weak self] in self?.filmModels ?? [] },
            hasNovelPendingFlush: { [weak self] in self?.novel?.hasPendingFlush == true },
            flushNovel: { [weak self] in await self?.novel?.flush() },
            hasActiveContinuationWork: { [weak self] in
                guard let self else { return false }
                return self.filmSearch?.hasActiveBackgroundWork == true || self.music?.hasActiveBackgroundWork == true || self.novel?.hasActiveBackgroundWork == true
            },
            waitForContinuationSettlement: { [weak self] in
                guard let self else { return }
                await withTaskGroup(of: Void.self) { group in
                    if let service = self.filmSearch, service.hasActiveBackgroundWork { group.addTask { await service.waitForBackgroundWorkSettlement() } }
                    if let music = self.music, music.hasActiveBackgroundWork { group.addTask { await music.waitForBackgroundWorkSettlement() } }
                    if let novel = self.novel, novel.hasActiveBackgroundWork { group.addTask { await novel.waitForBackgroundWorkSettlement() } }
                }
            },
            onBackgroundExpiration: { [weak self] in
                self?.filmSearch?.pauseForBackgroundExpiration()
                self?.music?.pauseForBackgroundExpiration()
                self?.novel?.pauseForBackgroundExpiration()
            },
            onForegroundResume: { [weak self] in
                self?.music?.resumeFromBackgroundExpiration()
                self?.novel?.resumeFromBackgroundExpiration()
            })
    }
    var filmMediaPlayback: FilmPlaybackModel? { filmSessionOwner.currentModel }
    func filmPlaybackModel(forSessionID sessionID: UUID) -> FilmPlaybackModel? {
        filmSessionOwner.model(forSessionID: sessionID)
    }
    var filmMediaForDiagnostics: FilmPlaybackMedia? { filmSessionOwner.media }
    var filmModels: [FilmPlaybackModel] { filmSessionOwner.models }
    var activeFilmModels: [FilmPlaybackModel] { filmSessionOwner.activeModels }
    var restoreFilmPlaybackUI: (@MainActor (UUID) async -> Bool)? {
        didSet { filmSessionOwner.restoreUI = restoreFilmPlaybackUI }
    }


    init(resources: MeowfilmResources) {
        self.filmSessionOwner = FilmPlaybackSessionOwner()
        self.musicSystemBinding = MusicSystemBindingCoordinator()
        self.resources = resources
        backgroundContinuation = makeBackgroundContinuation()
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
                self?.novel?.pauseAutomaticReading()
                if self?.novel?.hasPendingFlush == true { Task { await self?.novel?.flush() } }
                self?.foreground = false
                self?.refreshAutomaticSync()
            }
        })
        observers.append(center.addObserver(
            forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.backgroundController.enterForeground()
                let models = self.filmModels
                let wasBackgrounded = self.wasActuallyBackgrounded
                self.wasActuallyBackgrounded = false
                let preservesSystemPlayback = models.contains { $0.preservesSystemPlaybackAcrossForeground }
                let resources = self.resources
                guard let resources else {
                    for model in models { model.applicationWillEnterForeground() }
                    self.filmSearch?.applicationWillEnterForeground()
                    return
                }
                let proxyCheck = Task { await resources.filmVideoLoopbackProxy.ensureHealthyOnForeground() }
                let check = Task { await resources.scriptSession.ensureHealthyOnForeground() }
                for model in models { model.applicationWillEnterForeground(healthCheck: check, proxyHealthCheck: proxyCheck) }
                Task { [weak self] in
                    let result = await check.value
                    switch result {
                    case .healthy:
                        if wasBackgrounded && preservesSystemPlayback {
                            let cats = await resources.filmSourceSettings.snapshot.cats
                            for cat in cats where cat.enabled && cat.state == "failed" {
                                do { _ = try await resources.filmSourceSettings.restartCat(cat.installationId) }
                                catch { DebugRuntime.logError(.lifecycle, sub: "assembly", event: "filmSources.cat.restart.error", error: error) }
                            }
                        }
                    case .rebound:
                        let cats = await resources.filmSourceSettings.snapshot.cats
                        for cat in cats where cat.enabled && cat.state == "failed" {
                            do { _ = try await resources.filmSourceSettings.restartCat(cat.installationId) }
                            catch { DebugRuntime.logError(.lifecycle, sub: "assembly", event: "filmSources.cat.restart.error", error: error) }
                        }
                    case .restarted:
                        do { try await resources.filmSourceSettings.start() }
                        catch { DebugRuntime.logError(.lifecycle, sub: "assembly", event: "filmSources.foreground.error", error: error) }
                    case .unavailable:
                        break
                    }
                    self?.backgroundController.resumeAfterForegroundHealthCheck()
                    self?.filmSearch?.applicationWillEnterForeground()
                }
            }
        })
        observers.append(center.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.foreground = true
                self?.refreshAutomaticSync()
            }
        })
        observers.append(center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.wasActuallyBackgrounded = true
                self.backgroundController.enterBackground()
            }
        })
    }

    func start() {
        guard startup == nil, !closed else { return }
        startup = Task { [weak self] in
            guard let self, let resources = self.resources else { return }
            await self.install(resources)
        }
    }

    private static func storageCorruptionCode(for error: Error) -> String? {
        if let storageError = error as? SQLiteStorageError {
            switch storageError {
            case .corrupt, .invalidSchema, .invalidValue:
                return storageError.code
            default:
                return nil
            }
        }
        if let filmError = error as? FilmLibraryError, filmError == .corruptedData {
            return SQLiteStorageError.corrupt.code
        }
        return nil
    }

    private func handleStartupBindError(_ error: Error, event: String, dataRoot: URL) {
        DebugRuntime.logError(.lifecycle, sub: "assembly", event: event, error: error)
        if let code = Self.storageCorruptionCode(for: error) {
            startupStorageDiagnosis = StorageStartupDiagnosis(
                dataRoot: dataRoot,
                dataErrorCode: code,
                dataErrorDetail: String(describing: error)
            )
        }
    }

    private func install(_ resources: MeowfilmResources) async {
        guard !closed, !Task.isCancelled else { return }
        initializedFilmHome?.attach(sourceService: resources.filmSourceSettings, connection: { try await resources.scriptSession.connection() })
        cachePreferences.onFilmVideoBufferPolicyChanged = { [weak self] policy in self?.initializedVideoPlayback?.updateVideoBufferPolicy(policy) }
        cachePreferencesErrorObservation = cachePreferences.$persistenceError.compactMap { $0 }.sink { [weak self] message in
            self?.coordinatorErrorHandler?("图片缓存设置失败：\(message)")
        }
        do { try await appearance.bind(database: resources.database, cacheDatabase: resources.cacheDatabase) }
        catch { handleStartupBindError(error, event: "appearance.bind.failed", dataRoot: resources.dataRoot); return }
        do {
            try await cachePreferences.bind(
                database: resources.database,
                artworkByteCache: resources.artworkByteCache,
                filmVideoDiskCache: resources.filmVideoDiskCache,
                initialSettings: resources.initialCacheSettings
            )
        } catch {
            handleStartupBindError(error, event: "cachePreferences.bind.failed", dataRoot: resources.dataRoot)
            return
        }
        initializedVideoPlayback?.updateVideoBufferPolicy(cachePreferences.filmVideoBufferPolicy)
        do { try await volumeStore.bind(database: resources.database) }
        catch { handleStartupBindError(error, event: "volumeStore.bind.failed", dataRoot: resources.dataRoot); return }
        await playerPreferences.bind(database: resources.database)
        do { try await filmLibrary.bind(database: resources.database) }
        catch { handleStartupBindError(error, event: "filmLibrary.bind.failed", dataRoot: resources.dataRoot); return }
        volumeStore.onPersistenceError = { [weak self] message in
            self?.coordinatorErrorHandler?("本地音量设置保存失败：\(message)")
        }
        guard !closed, !Task.isCancelled else { return }
        async let runtimeError = Self.settleRuntimeStartup(resources.scriptSession)
        runtimeAvailability = Task { [weak self] in
            for await _ in await resources.scriptSession.connections() {
                guard !Task.isCancelled, let self, !self.closed else { return }
                self.filmSearch?.runtimeDidBecomeAvailable()
                self.filmHistory?.runtimeDidBecomeAvailable()
                for model in self.filmModels { model.runtimeDidBecomeAvailable() }
            }
        }
        filmSearch = FilmSearchService(sources: resources.filmSourceSettings,
            connection: { try await resources.scriptSession.connection() })
        let novel = NovelFeature(library: resources.novelLibrary, sources: resources.novelSources, rules: resources.novelRules, runtime: resources.novelRuntime, cacheDatabase: resources.cacheDatabase)
        novel.images.setByteCache(resources.artworkByteCache)
        filmImages.setByteCache(resources.artworkByteCache)
        closeNovel = { await novel.close() }
        self.novel = novel
        async let novelPreload: Void = novel.preloadLocal()
        let playbackSettings = FilmPlaybackSettingsModel(transport: FilmPlaybackTransport(connectionProvider: {
            try await resources.scriptSession.connection()
        }, pinConnection: false), settingsRepository: resources.filmSettings)
        playbackSettings.playbackSnapshot = { [weak self] in
            self?.filmSessionOwner.currentModel?.snapshot
        }
        let pan = PanAccountsModel(service: resources.panAccountService)
        let filmSettings = FilmSettingsModel(rules: resources.filmRules, sources: resources.filmSourceSettings,
                                             tmdb: resources.filmMetadata, douban: resources.filmDoubanSettings,
                                             onTMDBChanged: { [weak filmSearch = self.filmSearch] in filmSearch?.metadataSettingsChanged() },
                                             pan: pan, playback: playbackSettings,
                                             player: playerPreferences)
        self.filmSettings = filmSettings
        async let filmPreload: Void = filmSettings.preloadLocal()
        self.filmHistory = FilmHistoryModel(transport: FilmPlaybackTransport(connectionProvider: {
            try await resources.scriptSession.connection()
        }, pinConnection: false))
        let model = await prepareMusic(resources, makeModel: {
            let model = MusicFeature(services: resources.music, transport: musicPlayback,
                appearance: appearance, artworkImages: musicImages)
            self.musicImages.configure(byteCache: resources.artworkByteCache, sourceResolution: resources.music.songs)
            await model.preloadLocalSettings()
            return model
        })
        _ = await (novelPreload, filmPreload)
        guard !closed, !Task.isCancelled, let model else {
            do { try await model?.close() }
            catch { DebugRuntime.logError(.lifecycle, sub: "assembly.music", event: "close.failed", error: error) }
            return
        }
        filmSettings.start()
        guard !closed, !Task.isCancelled else { return }
        await resources.music.scripts.start()
        guard !closed, !Task.isCancelled else { return }
        scriptStartup = Task {
            do { try await resources.filmSourceSettings.start() }
            catch { DebugRuntime.logError(.lifecycle, sub: "assembly", event: "filmSources.start.error", error: error) }
        }
        novel.start()
        Task { @MainActor [weak self] in await self?.networkAccess.ensureInitialPermissionSettled() }
        guard !closed, !Task.isCancelled else { return }
        music = model
        let syncCoordinator = SyncCoordinator(assembly: self, resources: resources)
        sync = syncCoordinator
        syncCoordinator.start()
        refreshCommands()
        refreshAutomaticSync()
        loading = Task {
            do { try await model.load() }
            catch { DebugRuntime.logError(.lifecycle, sub: "assembly.music", event: "load.failed", error: error) }
        }
        runtimeStartupError = await runtimeError
        DebugRuntime.log(.lifecycle, sub: "assembly", event: "install.ready", data: .object([
            "dataRoot": .string(resources.database.dataRoot.path)
        ]))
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
        try await resources.clearMusicCaches()
        try await appearance.clearSongPalettes()
        await music?.debugClearMemoryCaches()
    }

    func waitUntilInstalled() async -> Bool {
        guard let startup else { return false }
        await startup.value
        return !closed && !startup.isCancelled && music != nil
    }

    @discardableResult
    func shutdown() async -> String? {
        if closed {
            await stopping?.value
            return shutdownError
        }
        closed = true
        let initializedSettingsTransfer = initializedSettingsTransfer
        stopping = Task { [weak self] in
            await initializedSettingsTransfer?.waitForIdle()
            guard let self else { return }
            self.networkAccess.stop()
            await self.sync?.close()
            self.music?.prepareForClose()
            await self.initializedFilmHome?.close()
            await self.filmSettings?.close()
            await self.filmHistory?.close()
            await self.musicSystemBinding.automaticSync?.close()
            self.runtimeAvailability?.cancel(); self.runtimeAvailability = nil
            self.startup?.cancel(); self.scriptStartup?.cancel(); self.loading?.cancel(); self.musicSystemBinding.commandRefresh?.cancel()
            self.musicSystemBinding.systemMetadata?.close(); self.musicSystemBinding.systemMetadata = nil
            self.musicSystemBinding.commandObservation?.cancel()
            for observer in self.observers { NotificationCenter.default.removeObserver(observer) }
            self.observers.removeAll()
            // Deliver terminal media facts before closing the same business owner.
            // Film's async stop delivers the captured native facts before closing
            // its Node session. Stopping only music here must not bypass that drain.
            self.initializedMusicPlayback?.stop()
            await self.backgroundController.close()
            let closeMusic = self.musicSystemBinding.closeMusic
            let resources = self.resources, pendingScripts = self.scriptStartup, lease = self.musicSystemBinding.lease
            let pendingStartup = self.startup
            let ownership = self.initializedOwnership
            let musicPlayback = self.initializedMusicPlayback
            let videoPlayback = self.initializedVideoPlayback
            let filmSearch = self.filmSearch, films = self.filmModels, filmMedia = self.filmSessionOwner.media
            self.filmSessionOwner.clearCurrentModel()
            let novel = self.novel
            let filmImages = self.initializedFilmImages
            let musicImages = self.musicImages
            let appearance = self.appearance
            let cachePreferences = self.cachePreferences
            let playerPreferences = self.playerPreferences
            let volumeStore = self.volumeStore
            let filmLibrary = self.filmLibrary
            let firstError = await ShutdownResources(
                resources: resources,
                closeMusic: closeMusic,
                pendingStartup: pendingStartup,
                closeNovel: { await novel?.close() },
                filmSearch: filmSearch,
                films: films,
                filmMedia: filmMedia,
                ownership: ownership,
                musicPlayback: musicPlayback,
                videoPlayback: videoPlayback,
                pendingScripts: pendingScripts,
                filmImages: filmImages,
                musicImages: musicImages,
                closeStores: { await Self.closeStores(appearance, cachePreferences, playerPreferences, volumeStore, filmLibrary) },
                lease: lease
            ).close()
            if let firstError, self.shutdownError == nil {
                self.shutdownError = firstError
            }
        }
        await stopping?.value
        return shutdownError
    }


    private static func closeStores(_ appearance: MusicAppearancePreferencesStore, _ cache: AppCachePreferencesStore,
                                    _ player: FilmPlayerPreferencesStore, _ volume: PlaybackVolumeStore,
                                    _ library: FilmLibrary) async {
        do { try await appearance.close() }
        catch { DebugRuntime.logError(.lifecycle, sub: "assembly", event: "appearance.close.error", error: error) }
        await cache.close(); await player.close(); await volume.close(); await library.close()
    }

    private struct ShutdownResources {
        let resources: MeowfilmResources?
        let closeMusic: (@MainActor @Sendable () async throws -> Void)?
        let pendingStartup: Task<Void, Never>?
        let closeNovel: (@MainActor @Sendable () async -> Void)?
        let filmSearch: FilmSearchService?
        let films: [FilmPlaybackModel]
        let filmMedia: FilmPlaybackMedia?
        let ownership: PlaybackOwnershipCoordinator?
        let musicPlayback: MusicPlaybackCoordinator?
        let videoPlayback: VideoPlaybackCoordinator?
        let pendingScripts: Task<Void, Never>?
        let filmImages: ArtworkImages?
        let musicImages: MusicArtworkImages
        let closeStores: (@MainActor @Sendable () async -> Void)?
        let lease: PlaybackOwnerLease?

        @MainActor func close() async -> String? {
            var firstError: String?
            func record(_ message: String) {
                if firstError == nil { firstError = message }
            }
            // Strict topological shutdown: drain business sessions & flush progress while
            // Node Runtime is still alive, then drain native playback, then close Node & DBs.
            do { try await closeMusic?() }
            catch { record(error.localizedDescription) }
            await pendingStartup?.value
            await closeNovel?()
            await filmSearch?.close()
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
            await pendingScripts?.value
            await filmImages?.close()
            await musicImages.close()
            if let resources {
                if let error = await resources.close(beforeDatabases: { [closeStores] in await closeStores?() }) { record(error) }
            } else { await closeStores?() }
            lease?.cancel()
            return firstError
        }
    }

    deinit {
        runtimeAvailability?.cancel()
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        startup?.cancel(); scriptStartup?.cancel(); loading?.cancel(); musicSystemBinding.commandRefresh?.cancel()
        let closeMusic = musicSystemBinding.closeMusic, resources = resources, lease = musicSystemBinding.lease
        let pendingScripts = scriptStartup, stopping = stopping, filmSearch = filmSearch
        let film = filmSessionOwner.currentModel, filmMedia = filmSessionOwner.media, backgroundContinuation = backgroundContinuation
        let closeNovel = closeNovel
        let musicImages = musicImages, filmImages = initializedFilmImages
        let ownership = initializedOwnership
        let musicPlayback = initializedMusicPlayback
        let videoPlayback = initializedVideoPlayback
        let appearance = appearance, cachePreferences = cachePreferences, playerPreferences = playerPreferences
        let volumeStore = volumeStore, filmLibrary = filmLibrary
        Task { @MainActor in
            await backgroundContinuation?.close()
            if let stopping { await stopping.value; return }
            var identities = Set<ObjectIdentifier>()
            let films = ([film].compactMap { $0 } + (filmMedia?.models ?? [])).filter {
                identities.insert(ObjectIdentifier($0)).inserted
            }
            if let error = await ShutdownResources(
                resources: resources,
                closeMusic: closeMusic,
                pendingStartup: nil,
                closeNovel: closeNovel,
                filmSearch: filmSearch,
                films: films,
                filmMedia: filmMedia,
                ownership: ownership,
                musicPlayback: musicPlayback,
                videoPlayback: videoPlayback,
                pendingScripts: pendingScripts,
                filmImages: filmImages,
                musicImages: musicImages,
                closeStores: { await Self.closeStores(appearance, cachePreferences, playerPreferences, volumeStore, filmLibrary) },
                lease: lease
            ).close() {
                NSLog("Assembly deinit shutdown error: %@", error)
            }
        }
    }
}

@MainActor
extension MeowfilmAssembly {
    /// Account preparation is local only; the service retains the pre-read home for the first page.
    func prepareMusic(_ resources: MeowfilmResources,
                      makeModel: () async throws -> MusicFeature) async -> MusicFeature? {
        guard !closed, !Task.isCancelled else { return nil }
        do {
            try await resources.music.prepareStartup()
            guard !closed, !Task.isCancelled else { return nil }
            let model = try await makeModel()
            guard !closed, !Task.isCancelled else { try await model.close(); return nil }
            musicSystemBinding.systemMetadata = MusicSystemMetadataCoordinator(playback: model.playback, metadata: model.metadata,
                queue: model.queue, library: model.library, appearance: appearance)
            musicSystemBinding.automaticSync = MusicAutomaticLibrarySync(service: resources.music.sync, onLibraryChanged: { [weak model] in
                do { try await model?.library.load() }
                catch { DebugRuntime.logError(.musicLibrary, sub: "autoSync", event: "reload.failed", error: error) }
            })
            bindPlayback(model)
            musicSystemBinding.closeMusic = { try await model.close() }
            return model
        } catch {
            if !Task.isCancelled {
                DebugRuntime.logError(.lifecycle, sub: "assembly.music", event: "prepare.failed", error: error)
            }
            return nil
        }
    }

    func bindPlayback(_ model: MusicFeature) {
        do {
            musicSystemBinding.lease = try musicPlayback.bind(owner: "music", onPlayPause: { [weak model] attempt, command in
                model?.playback.acceptPlayPause(command, attempt: attempt) ?? false
            }, onOutputUnavailable: { [weak model] in
                model?.playback.onOutputUnavailable()
            }) { [weak self, weak model] event in
                model?.playback.onPlayback(event)
                self?.refreshCommands()
            }
        } catch {
            DebugRuntime.logError(.lifecycle, sub: "assembly.music", event: "bindPlayback.failed", error: error)
            model.playback.lastError = MusicServiceError.unavailable.localizedDescription
            return
        }
        musicSystemBinding.commandObservation = Publishers.MergeMany([
            model.playback.$phase.map { _ in () }.eraseToAnyPublisher(),
            model.queue.$queueState.map { _ in () }.eraseToAnyPublisher(),
            model.sourceSession.$isResolving.map { _ in () }.eraseToAnyPublisher(),
            model.playback.$isNavigating.map { _ in () }.eraseToAnyPublisher(),
            model.queue.$isChangingQueue.map { _ in () }.eraseToAnyPublisher()
        ]).sink { [weak self] _ in
            self?.musicSystemBinding.commandRefresh?.cancel()
            self?.musicSystemBinding.commandRefresh = Task { @MainActor [weak self] in
                guard !Task.isCancelled else { return }
                self?.refreshCommands()
                self?.refreshAutomaticSync()
            }
        }
        refreshCommands()
    }

    func refreshCommands() {
        guard let music, let lease = musicSystemBinding.lease else { return }
        let canPrevious = music.playback.canPrevious
        let canNext = music.playback.canNext
        if let current = musicSystemBinding.navigationCommands, current.0 == canPrevious, current.1 == canNext { return }
        musicSystemBinding.navigationCommands = (canPrevious, canNext)
        let previous: (@MainActor (PlayAttempt) -> Bool)?
        if canPrevious {
            previous = { [weak music] attempt in music?.playback.acceptPrevious(attempt) ?? false }
        } else { previous = nil }
        let next: (@MainActor (PlayAttempt) -> Bool)?
        if canNext {
            next = { [weak music] attempt in music?.playback.acceptNext(attempt) ?? false }
        } else { next = nil }
        lease.updateCommands(.init(previous: previous, next: next))
    }

    func refreshAutomaticSync() {
        guard let music else { musicSystemBinding.automaticSync?.setActive(false); return }
        musicSystemBinding.automaticSync?.setActive(!music.playback.isClosed && !closed && foreground)
    }
}

@MainActor
extension MeowfilmAssembly {
    func makeFilmPlayback(item: FilmItem) throws -> FilmPlaybackModel {
        guard !closed, resources != nil else { throw FilmPlaybackError(code: "CLOSED") }
        guard let entry = item.entry, !entry.targetId.isEmpty else {
            throw FilmPlaybackError(code: "INVALID_REQUEST")
        }
        return try makeFilmPlayback { [weak self] in
            guard let self, await !self.closed else { throw FilmPlaybackError(code: "CLOSED") }
            await self.scriptStartup?.value
            try Task.checkCancellation()
            guard await !self.closed else { throw FilmPlaybackError(code: "CLOSED") }
            return FilmPlaybackRequest(entry: entry)
        }
    }

    func makeFilmPlayback(context: FilmSearchContext) throws -> FilmPlaybackModel {
        guard !closed, resources != nil else { throw FilmPlaybackError(code: "CLOSED") }
        return try makeFilmPlayback(searchContext: context) { [weak self, context] in
            guard let self, await !self.closed else { throw FilmPlaybackError(code: "CLOSED") }
            await self.scriptStartup?.value
            try Task.checkCancellation()
            guard await !self.closed else { throw FilmPlaybackError(code: "CLOSED") }
            return await context.playbackRequest()
        }
    }

    /// Node resolves live video sources via `film.video-sources` and owns session state.
    func makeFilmPlayback(searchContext: FilmSearchContext? = nil,
                          request: @escaping @Sendable () async throws -> FilmPlaybackRequest) throws -> FilmPlaybackModel {
        guard !closed, let resources else { throw FilmPlaybackError(code: "CLOSED") }
        if filmSessionOwner.media == nil {
            let media = try FilmPlaybackMedia(playback: videoPlayback, preferences: playerPreferences, videoCache: resources.filmVideoDiskCache, videoProxy: resources.filmVideoLoopbackProxy, willCommit: { [weak self] in
                self?.music?.playback.mediaHandoffCompletion()
            })
            media.restoreUI = restoreFilmPlaybackUI
            filmSessionOwner.setMedia(media)
        }
        let model = FilmPlaybackModel(transport: FilmPlaybackTransport {
            try await resources.scriptSession.connection()
        }, media: filmSessionOwner.media!, searchContext: searchContext, playerPreferences: playerPreferences, panAccounts: filmSettings?.pan,
           playbackPreferences: filmSettings?.playback,
           videoCache: resources.filmVideoDiskCache, videoProxy: resources.filmVideoLoopbackProxy, request: request)
        return model
    }

    func activateFilm(_ model: FilmPlaybackModel) async throws {
        await backgroundController.waitForFilmBackgroundDrain()
        guard !closed else { throw FilmPlaybackError(code: "CLOSED") }
        try await filmSessionOwner.activate(model, isClosed: { self.closed }) { [weak self] message in
            self?.coordinatorErrorHandler?("影视播放切换失败：\(message)")
        }
    }

    func leaveFilm(expected: FilmPlaybackModel? = nil, allowSystemOwner: Bool = true) async throws {
        let models = allowSystemOwner ? [filmSessionOwner.currentModel].compactMap { $0 }.filter { expected == nil || $0 === expected } : filmModels
        let hadModels = !models.isEmpty
        for model in models {
            await model.close(allowSystemOwner: allowSystemOwner)
            guard model.canLeave || allowSystemOwner && model.hasSystemOwner else {
                throw model.actionError ?? FilmPlaybackError(code: "MEDIA_RELEASE_FAILED")
            }
            filmSessionOwner.clearModel(model)
        }
        if hadModels, !closed {
            filmHistory?.reload()
        }
    }
}
#endif
