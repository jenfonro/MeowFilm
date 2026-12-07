#if os(iOS) || os(macOS)
import Foundation
import Combine
import MeowContracts
import MeowDebug
import MeowMusicNativeService
import MeowMusicPlatform
import MeowPlayback
import MeowStorage
import MeowUI

/// Only time-dependent presentation observes this clock. Progress does not
/// invalidate navigation, browse catalogues, artwork owners or queue lists.
@MainActor public final class MusicPlaybackClock: ObservableObject {
    @Published public internal(set) var position: Double = 0
    @Published public internal(set) var duration: Double?
}

/// Product lifetime, not page lifetime. Products bind PlaybackEvent and system
/// navigation once and retain this model while another domain is visible.
@MainActor public final class MusicViewModel {
    #if os(iOS)
    public let artworkImages: MusicArtworkImages
    #endif
    public let searchPreferences = MusicSearchPreferencesStore()
    public let searchHistory = SearchHistoryStore()
    public let channelSelection = MusicChannelSelection()
    public func bindPreferences(database: SQLiteDatabase) async throws {
        await searchPreferences.bind(homeCatalog: homeCatalogService)
        await searchHistory.bind(database: database)
        try await channelSelection.bind(database: database)
        guard searchPreferences.persistenceError == nil, searchHistory.persistenceError == nil else {
            throw MusicServiceError.storageFailed
        }
    }
    public private(set) var isClosed = false
    public let libraryState = MusicLibraryState()
    public let playbackState = MusicPlaybackFeatureState()
    public let metadataState = MusicMetadataState()
    public var query = ""
    public let notices = MusicNoticeState()
    private var favoritesStorage: MusicMiniPlayerFavorites?
    private var favoritesObservation: AnyCancellable?
    public var favorites: MusicMiniPlayerFavorites {
        if let favoritesStorage { return favoritesStorage }
        let favorites = MusicMiniPlayerFavorites(model: self)
        favoritesStorage = favorites
        favoritesObservation = libraryState.$collections
            .map { $0.first { $0.kind == "favorites" } }
            .removeDuplicates { $0?.id == $1?.id && $0?.revision == $1?.revision }
            .receive(on: RunLoop.main)
            .sink { [weak favorites] _ in favorites?.reconcile() }
        favorites.reconcile()
        return favorites
    }
    let accountEvents = PassthroughSubject<MusicAccountChange, Never>()
    let cacheClearEvents = PassthroughSubject<Void, Never>()
    var accountObservation: Task<Void, Never>?
    private var activeAccountLoginTransitions: Set<UUID> = []
    var isAccountLoginInProgress: Bool { !activeAccountLoginTransitions.isEmpty }
    func beginAccountLoginTransition() -> UUID {
        let token = UUID()
        activeAccountLoginTransitions.insert(token)
        return token
    }
    func endAccountLoginTransition(_ token: UUID) {
        activeAccountLoginTransitions.remove(token)
    }
    public var accountChanges: AnyPublisher<MusicAccountChange, Never> {
        accountEvents.eraseToAnyPublisher()
    }
    public var onRequestPresentation: (@MainActor (MusicPlaybackDestination) -> Void)?
    public var hasLoadedLibrary: Bool { libraryState.isLoaded }
    public func ensureLibraryLoaded() async {
        if !libraryState.isLoaded, !isLoading { await load() }
    }

    public func accountSessionsChanged(_ platform: MusicAccountPlatform? = nil) {
        guard let accountSessions, !isClosed else { return }
        Task { [weak self] in
            do {
                for platform in platform.map({ [$0] }) ?? MusicAccountPlatform.allCases {
                    let snapshot = try await accountSessions.snapshot(platform: platform)
                    guard let self, !self.isClosed else { return }
                    self.accountSnapshots[platform] = snapshot
                }
            } catch { self?.error = MusicServiceError.sanitized(error).localizedDescription }
        }
    }

    private func publishAccountSessionChange(_ change: MusicAccountChange) {
        accountSnapshots[change.current.platform] = change.current
        let previous = searchResultsCache
        searchResultsCache = MusicSearchResultsCache.make()
        Task { await previous.invalidate() }
        if change.current.platform == .netease {
            cancelRecommendationOperation()
            navigationPlaybackIntent?.revoke()
            cancelQueueRecommendationPreview()
            clearRecommendationSnapshots()
            stopFM()
        }
        accountEvents.send(change)
    }

    func observeAccountSessions() {
        guard accountObservation == nil, let source = accountSessions else { return }
        accountObservation = Task { [weak self] in
            let changes = await source.accountChanges()
            do {
                for platform in MusicAccountPlatform.allCases {
                    let snapshot = try await source.snapshot(platform: platform)
                    guard let self, !self.isClosed, !Task.isCancelled else { return }
                    self.accountSnapshots[platform] = snapshot
                }
            } catch { self?.error = MusicServiceError.sanitized(error).localizedDescription; return }
            for await change in changes {
                guard let self, !Task.isCancelled, !self.isClosed else { return }
                self.publishAccountSessionChange(change)
            }
        }
    }

    public var activePlaybackSelection: MusicPlaybackSelection? {
        candidate != nil && activeNativeAttemptID != nil ? lastSelection : nil
    }
    public var activeAudioDelivery: MusicAudioDelivery? {
        activeNativeAttemptID == nil ? nil : candidate?.delivery
    }
    /// Presentation reads the admitted source kind, never the private URL,
    /// credentials, file lease or candidate itself.
    var activeAudioIsCached: Bool? {
        activeNativeAttemptID == nil ? nil : candidate?.isCachedAudio
    }
    func chorus(actualDuration: Double) async throws -> MusicChorusPoint? {
        guard !isClosed, let candidate, nativeAttempt != nil, sourceResolutionService != nil else { return nil }
        let account = accountSnapshots, selection = selectionIdentity
        let point = try await requireSourceResolution().chorus(attemptID: candidate.attemptId, actualDuration: actualDuration)
        try Task.checkCancellation()
        guard accountSnapshots == account, selectionIdentity == selection, self.candidate?.attemptId == candidate.attemptId,
              !isClosed else { throw MusicServiceError.staleResult }
        return point
    }
    var metadataOccurrenceID: String? {
        get { metadataState.occurrenceID }
        set { metadataState.occurrenceID = newValue }
    }
    public let clock = MusicPlaybackClock()
    public internal(set) var position: Double {
        get { clock.position }
        set { if clock.position != newValue { clock.position = newValue } }
    }
    public internal(set) var duration: Double? {
        get { clock.duration }
        set { if clock.duration != newValue { clock.duration = newValue } }
    }

    public let queueService: MusicQueueService?
    lazy var libraryActions = MusicLibraryActions(owner: self, state: libraryState)
    public let songRepository: MusicSongRepositoryService?
    public let collectionService: MusicCollectionService?
    public let homeCatalogService: MusicHomeCatalogService?
    public let sourceResolutionService: MusicSourceResolutionService?
    public let accountSessions: MusicAccountSessionService?
    public let accountContent: MusicAccountContentPort?
    public let accountTransfers: MusicAccountTransferService?
    public let feedbackDispatcher: MusicPlaybackFeedbackDispatcher?
    /// Installed script sources; built-in sources are part of the playback settings.
    public let scriptSources: NativeMusicScriptService?
    let feedbackConsumer: MusicPlaybackFeedbackConsumer
    let sourcePlayback = MusicSourcePlaybackCoordinator()
    let recommendations = MusicRecommendationCoordinator()
    var isClosing = false
    private var closingTask: Task<Void, Never>?
    let playback: MusicPlaybackCoordinator
    var primaryPlayback: (intent: UUID, presentation: MusicMiniPlayerPresentation,
                                  receipt: MusicMiniPlayerPlaybackIdentity?)?
    var selectionIdentity: MusicPlaybackSelectionIdentity { .init(occurrenceID: state.currentId) }
    var loadTask: Task<Void, Never>?
    var collectionConsumers: [UUID: WeakMusicCollectionConsumer] = [:]
    public private(set) var accountSnapshots: [MusicAccountPlatform: MusicAccountSnapshot] = [:]
    var searchResultsCache = MusicSearchResultsCache.make()
    let playbackMetadata = MusicPlaybackMetadata()
    var metadataPreferencesRefreshTask: Task<Void, Never>?
    var songRepositoryObservation: Task<Void, Never>?
    var metadataPreferencesRefreshRequested = false

    var feedbackAutomatic = false
    var wantsPlayback = false
    var playPauseCommandTask: (attempt: PlayAttempt, task: Task<Void, Never>)?
    var eventTail: Task<Void, Never>?
    var navigationTask: Task<Void, Never>?
    var navigationQueueTask: Task<Void, Never>?
    var navigationPlaybackIntent: MusicQueueAuthorization?
    var pendingNativeResourceID: String?
    var candidate: MusicPlaybackCandidate?
    var nativeAttempt: PlayAttempt?
    var resolvingAttempt: String?
    var terminalAttempt: String?
    var lastProgressWrite: Double?
    var lastSelection: MusicPlaybackSelection?

    struct SourceReplacementIntent {
        let occurrenceID: String
        let position: Double
        let remainsPaused: Bool
    }
    struct QueuePlaybackAdmission {
        let source: MusicRemoteQueueSource?
        let intent: MusicQueueAuthorization?
        func check() throws { try source?.authorization.check(); try intent?.check() }
        func perform<T>(_ action: () throws -> T) throws -> T {
            if let source {
                return try source.authorization.perform {
                    if let intent { return try intent.perform(action) }
                    return try action()
                }
            }
            if let intent { return try intent.perform(action) }
            return try action()
        }
    }

    #if os(iOS)
    public init(songRepository: MusicSongRepositoryService, collectionService: MusicCollectionService,
                queueService: MusicQueueService, homeCatalogService: MusicHomeCatalogService,
                sourceResolutionService: MusicSourceResolutionService, playback: MusicPlaybackCoordinator,
                accountSessions: MusicAccountSessionService? = nil, accountContent: MusicAccountContentPort? = nil,
                accountTransfers: MusicAccountTransferService? = nil, feedbackDispatcher: MusicPlaybackFeedbackDispatcher? = nil,
                scriptSources: NativeMusicScriptService? = nil,
                artworkImages: MusicArtworkImages? = nil) {
        self.artworkImages = artworkImages ?? MusicArtworkImages()
        self.songRepository = songRepository; self.collectionService = collectionService
        self.queueService = queueService; self.homeCatalogService = homeCatalogService
        self.sourceResolutionService = sourceResolutionService; self.playback = playback
        self.accountSessions = accountSessions; self.accountContent = accountContent
        self.accountTransfers = accountTransfers; self.feedbackDispatcher = feedbackDispatcher
        self.scriptSources = scriptSources
        feedbackConsumer = MusicPlaybackFeedbackConsumer(service: queueService)
        configureMetadata(); observeAccountSessions(); observeSongRepository()
    }
    #else
    public init(songRepository: MusicSongRepositoryService, collectionService: MusicCollectionService,
                queueService: MusicQueueService, homeCatalogService: MusicHomeCatalogService,
                sourceResolutionService: MusicSourceResolutionService, playback: MusicPlaybackCoordinator,
                accountSessions: MusicAccountSessionService? = nil, accountContent: MusicAccountContentPort? = nil,
                accountTransfers: MusicAccountTransferService? = nil, feedbackDispatcher: MusicPlaybackFeedbackDispatcher? = nil,
                scriptSources: NativeMusicScriptService? = nil) {
        self.songRepository = songRepository; self.collectionService = collectionService
        self.queueService = queueService; self.homeCatalogService = homeCatalogService
        self.sourceResolutionService = sourceResolutionService; self.playback = playback
        self.accountSessions = accountSessions; self.accountContent = accountContent
        self.accountTransfers = accountTransfers; self.feedbackDispatcher = feedbackDispatcher
        self.scriptSources = scriptSources
        feedbackConsumer = MusicPlaybackFeedbackConsumer(service: queueService)
        configureMetadata(); observeAccountSessions(); observeSongRepository()
    }
    #endif
    public var current: MusicQueueEntry? { queue.first { $0.id == state.currentId } }
    public var displayTrack: MusicRemoteTrack? {
        guard let track = current?.track else { return nil }
        guard metadataOccurrenceID == current?.id else { return track }
        let current = metadataState.track ?? track
        return .init(ref: track.ref, songId: current.songId, title: current.title, artist: current.artist,
            album: current.album, duration: current.duration, sources: current.sources, artwork: metadataArtworkURL,
            artistNames: current.artistNames, sourcePosition: current.sourcePosition)
    }
    public var canNavigate: Bool {
        !isClosed && !isClosing && queueService != nil && current != nil &&
        recommendations.fmSource?.authorization.isActive != false &&
        !isResolving && !isNavigating && !isChangingQueue && !isChangingSimilarMode && !isChangingQueueRecommendations
    }
    public var canNext: Bool {
        guard canNavigate else { return false }
        return state.canNext
    }
    public var canPrevious: Bool {
        guard canNavigate else { return false }
        return state.canPrevious
    }
    func recordPreview(_ direction: MusicDirection) -> MusicQueueEntry? {
        let id: String?
        id = direction == .next ? state.nextPreviewID : state.previousPreviewID
        return id.flatMap { selected in queue.first { $0.id == selected } }
    }
    public var activeResourceID: String? { candidate?.resourceId }
    public var activeOccurrenceID: String? { candidate?.occurrenceId }
    public var activeNativeAttemptID: UUID? { nativeAttempt?.id }
    public var requestedQuality: String? { candidate?.requestedQuality }
    public var currentLyricIndex: Int? { MusicLyricTimeline.activeIndex(lines: lyricLines, at: position) }

    func requireOpen() throws -> [MusicAccountPlatform: MusicAccountSnapshot] {
        guard !isClosed, !isClosing else { throw MusicServiceError.closed }
        return accountSnapshots
    }
    func checkAccess(_ account: [MusicAccountPlatform: MusicAccountSnapshot]) throws {
        try Task.checkCancellation()
        guard !isClosed, !isClosing, accountSnapshots == account else { throw MusicServiceError.cancelled }
    }
    func report(_ error: Error, account: [MusicAccountPlatform: MusicAccountSnapshot]? = nil, operation: String? = nil,
                        kind: MusicRequestTrace.Operation = .playback, trace explicitTrace: MusicRequestTrace? = nil) {
        guard !isClosed, !isClosing, account == nil || accountSnapshots == account else { return }
        let failure = MusicServiceError.sanitized(error)
        let trace = explicitTrace ?? MusicRequestTrace.current ?? MusicRequestTrace(kind,
            platform: kind == .playback || kind == .audio
                ? lastSelection.flatMap { MusicPublicBrowsePlatform(rawValue: $0.siteId) } : nil)
        trace.failed(error)
        if failure != .cancelled {
            self.error = failure.message(operation: operation ?? trace.operation.title, platform: trace.platform?.title,
                                         diagnosticID: trace.logicalID)
        }
    }
    func requireQueue() throws -> MusicQueueService {
        guard let queueService else { throw MusicServiceError.unavailable }; return queueService
    }
    func requireCollections() throws -> MusicCollectionService {
        guard let collectionService else { throw MusicServiceError.unavailable }; return collectionService
    }
    func requireHomeCatalog() throws -> MusicHomeCatalogService {
        guard let homeCatalogService else { throw MusicServiceError.unavailable }; return homeCatalogService
    }
    func requireSourceResolution() throws -> MusicSourceResolutionService {
        guard let sourceResolutionService else { throw MusicServiceError.unavailable }; return sourceResolutionService
    }
    func stopOwned() {
        sourcePlayback.cachedAudioObservation?.cancel(); sourcePlayback.cachedAudioObservation = nil
        if let primaryPlayback, MusicPrimaryPlaybackContext.intent != primaryPlayback.intent {
            primaryPlayback.presentation.cancelHomePlayback(primaryPlayback.intent)
            self.primaryPlayback = nil
        }
        let old = nativeAttempt
        nativeAttempt = nil; pendingNativeResourceID = nil; candidate = nil
        sourcePlayback.sourceCommittedSettingsRevision = nil
        resolvingAttempt = nil; terminalAttempt = nil; lastProgressWrite = nil
        playbackState.phase = .idle
        // Stop can synchronously publish the old exit; it no longer owns the
        // model when that callback re-enters.
        if let old { playback.stop(attempt: old) }
    }
    func invalidateSelection(stopMedia: Bool, reason: MusicPlaybackFeedbackReport.Reason = .interrupt,
                             preservingQueueIntent intent: MusicQueueAuthorization? = nil) {
        let retainsPlayback = !stopMedia && !isClosed && nativeAttempt != nil &&
            candidate?.occurrenceId == current?.id && terminalAttempt == nil
        if recommendations.remoteQueueIntent !== intent { cancelRemoteQueuePreparation() }
        if recommendations.recommendationIntent !== intent && recommendations.recommendationPlaybackIntent !== intent {
            recommendations.recommendationPlaybackIntent?.revoke()
        }
        if navigationPlaybackIntent !== intent { navigationPlaybackIntent?.revoke() }
        if recommendations.fmAdvanceIntent !== intent {
            recommendations.fmAdvanceIntent?.revoke(); recommendations.fmAdvanceIntent = nil
        }
        if !retainsPlayback {
            if reason == .ui || reason == .playend { feedbackConsumer.retire(reason: reason) }
            else { feedbackConsumer.invalidate(reason: reason) }
        }
        if !retainsPlayback { feedbackAutomatic = false }
        sourcePlayback.cancel(retainsPlayback ? [.resetSelection] : [.resetSelection, .clearRecoveryState, .clearIntent])
        if metadataOccurrenceID != current?.id { playbackMetadata.clearSelection() }
        playbackState.isResolving = false; playbackState.options = []; playbackState.scriptSourceError = nil
        if metadataOccurrenceID != current?.id { metadataState.lyricLines = []; metadataState.lyricState = "idle" }
        if stopMedia { stopOwned() }
    }

    public func load() async {
        do { _ = try requireOpen() } catch { return }
        if let loadTask { await loadTask.value; return }
        var work: Task<Void, Never>?
        work = Task { await self.loadSnapshot(work: work) }
        loadTask = work
        defer { if loadTask == work { loadTask = nil; libraryState.isLoading = false } }
        await work?.value
    }

    private func loadSnapshot(work: Task<Void, Never>?) async {
        let account = accountSnapshots
        libraryState.isLoading = true
        let started = DispatchTime.now().uptimeNanoseconds
        DebugRuntime.log(.musicLibrary, sub: "model", event: "load.start", level: .debug)
        do {
            if let queueService {
                let nextState = try await queueService.state()
                let nextQueue = try await queueService.queue()
                let catalogueID = collections
                let nextCollections = try await requireCollections().collections()
                let nextPlatforms = try await requireHomeCatalog().platforms()
                try checkAccess(account)
                guard loadTask == work else { return }
                guard nextState.revision == nextQueue.revision, nextState.currentId == nextQueue.currentId,
                      nextState.revision >= state.revision, nextState.settingsRevision >= state.settingsRevision else { throw MusicServiceError.staleRevision }
                if nextQueue.entries.map(\.id) != queue.map(\.id) { notices.queueNotice = nil }
                playbackState.state = nextState; playbackState.queue = nextQueue.entries
                pruneRetainedFMSources()
                if collections == catalogueID { publishCollections(nextCollections) }
                libraryState.platforms = nextPlatforms
                libraryState.isLoaded = true
                if let songRepository { await refreshRepositoryProjections(songRepository, access: account) }
                try checkAccess(account)
                guard loadTask == work else { return }
                // Persistence never means playback. No prepare, resolve, play,
                // resume, audio-session activation or synthetic played event.
                if candidate == nil { position = nextState.position; playbackState.phase = .paused }
                beginPlaybackMetadata(restoreOnly: candidate == nil)
                observeSimilarMode()
                await loadRecommendationState(refreshQueue: false)
                let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000.0
                DebugRuntime.log(.musicLibrary, sub: "model", event: "load.end", level: .debug, durationMs: elapsedMs, data: .object([
                    "collections": .int(libraryState.collections.count),
                    "queue": .int(playbackState.queue.count),
                    "platforms": .int(libraryState.platforms.count)
                ]))
            }
        } catch {
            DebugRuntime.logError(.musicLibrary, sub: "model", event: "load.error", error: error)
            report(error, account: account, operation: "读取曲库与播放状态", kind: .library)
        }
    }

    public func updateSettings(_ change: MusicSettingsChange) async {
        guard !Task.isCancelled else { return }
        let account: [MusicAccountPlatform: MusicAccountSnapshot]
        do { account = try requireOpen() } catch { return }
        // A settings action supersedes an in-flight selection, not an already
        // playing resource. Do this before the first await, even if the write fails.
        if isResolving { invalidateSelection(stopMedia: candidate == nil) }
        let queueService: MusicQueueService
        do { queueService = try requireQueue() } catch { return }
        do {
            _ = try await queueService.updateSettings(change)
            try await reconcilePlaybackFeedbackSettings()
            try checkAccess(account)
            if change.mode != nil { await loadRecommendationState() }
            if !state.lyricsEnabled {
                beginPlaybackMetadata(); metadataState.lyricLines = []; metadataState.lyricState = "disabled"
            }
            else if let current, candidate?.occurrenceId == current.id {
                beginPlaybackMetadata(refreshSources: true)
            }
        } catch {
            let failure = error as? MusicServiceError ?? MusicServiceError.sanitized(error)
            if [.staleRevision, .storageConflict].contains(failure) {
                do { try await reconcilePlaybackFeedbackSettings() }
                catch {
                    if !Task.isCancelled { report(error, account: account, operation: "读取播放设置", kind: .settings) }
                    return
                }
            }
            if !Task.isCancelled {
                report(error, account: account, operation: "保存播放设置", kind: .settings)
            }
        }
    }
    public func setMode(_ mode: MusicPlaybackMode) async {
        await updateSettings(MusicSettingsChange(ifRevision: state.settingsRevision, mode: mode))
    }
    func reconcilePlaybackFeedbackSettings() async throws {
        let own = accountSnapshots
        guard !isClosed else { throw MusicServiceError.staleAccess }
        let queueService = try requireQueue()
        let next = try await queueService.state()
        guard !isClosed, accountSnapshots == own else { throw MusicServiceError.staleAccess }
        guard next.settingsRevision >= state.settingsRevision else { return }
        let current = state, navigation = next.revision == current.revision ? next : current
        let reconciled = MusicPlaybackState(
            revision: current.revision, settingsRevision: next.settingsRevision, mode: next.mode,
            qualityEnabled: next.qualityEnabled, qualityOrder: next.qualityOrder,
            spatialEnabled: next.spatialEnabled, spatialOrder: next.spatialOrder,
            lyricsEnabled: next.lyricsEnabled, showTranslation: next.showTranslation,
            officialSources: next.officialSources, currentId: current.currentId, total: current.total,
            position: current.position, canNext: navigation.canNext, canPrevious: navigation.canPrevious,
            nextPreviewID: navigation.nextPreviewID, previousPreviewID: navigation.previousPreviewID,
            sourceCollectionID: current.sourceCollectionID, requestQuality: next.requestQuality,
            queueSourceTitle: current.queueSourceTitle
        )
        if reconciled != current { playbackState.state = reconciled }
    }
    /// Stops output synchronously while exit observations still own their
    /// candidate. `close()` drains those local facts, never the network ACK.
    public func prepareForClose() {
        guard !isClosed, !isClosing else { return }
        isClosing = true
        cancelPlayPauseCommands()
        navigationTask?.cancel()
        sourcePlayback.cancel()
        let attempt = resolvingAttempt ?? candidate?.attemptId
        // Stop while the immutable native exit still has its owner/candidate.
        // Freeze that actual final observation before retiring FM/source grants.
        if let nativeAttempt { playback.stop(attempt: nativeAttempt) }
        nativeAttempt = nil; pendingNativeResourceID = nil
        closingTask = Task { await completeClose(attemptID: attempt) }
    }
    public func searchPage(platform: String, query: String, page: Int, limit: Int = 30) async throws -> MusicSearchPage {
        guard MusicSearchPreferences.platforms.contains(where: { $0.rawValue == platform }) else {
            throw MusicServiceError.unsupported
        }
        return try await requireHomeCatalog().search(platform: platform, query: query, page: page, limit: limit)
    }
    public func searchRecording(_ request: MusicSearchBatchRequest) async throws -> MusicRemoteTrack {
        try await requireQueue().searchRecording(request)
    }
    public func observeSearchPages(_ pages: [MusicSearchPage], references: [MusicReference]) async throws {
        try await sourceResolutionService?.observeSearchPages(pages, references: references)
    }
    public func searchPlaylistPage(platform: MusicPublicBrowsePlatform, query: String,
                                   page: Int, limit: Int) async throws -> MusicPlaylistSearchPage {
        try await requireHomeCatalog().searchPublicPlaylists(platform: platform, query: query, page: page, limit: limit)
    }

    public func close() async {
        prepareForClose()
        await closingTask?.value
    }
    public func debugCacheStats() async -> DebugJSONValue {
        let lyricStats = await playbackMetadata.debugLyricCacheStats()
        let searchStats = await searchResultsCache.stats()
        return .object([
            "lyricMemoryCache": lyricStats,
            "searchResultsCache": .object([
                "entryCount": .int(searchStats.entryCount),
                "inFlightCount": .int(searchStats.inFlightCount),
                "totalCost": .int(searchStats.totalCost),
                "capacity": searchStats.capacity.map(DebugJSONValue.int) ?? .null,
                "maximumCost": .int(searchStats.maximumCost)
            ])
        ])
    }

    public func debugClearMemoryCaches() async {
        await playbackMetadata.clearMemoryLyricCache()
        await searchResultsCache.invalidate()
        cacheClearEvents.send()
    }

    private func completeClose(attemptID: String?) async {
        await searchPreferences.close()
        do { try await searchHistory.close() } catch { self.error = "搜索历史关闭失败" }
        await channelSelection.close()
        await feedbackConsumer.flush()
        await eventTail?.value
        await feedbackConsumer.finish(reason: .interrupt)
        await queueService?.prepareForClose()
        favoritesObservation?.cancel(); favoritesObservation = nil
        favoritesStorage?.suspend()
        accountObservation?.cancel(); accountObservation = nil
        songRepositoryObservation?.cancel(); songRepositoryObservation = nil
        cancelRemoteQueuePreparation(); cancelFMNavigation(); await stopFMAndDrain()
        stopSimilarObservation()
        isClosed = true; accountSnapshots.removeAll(); navigationTask?.cancel(); eventTail?.cancel()
        metadataPreferencesRefreshRequested = false
        metadataPreferencesRefreshTask?.cancel()
        await playbackMetadata.close()
        await searchResultsCache.invalidate()
        notifyCollectionPagesClosed()
        navigationTask = nil; playbackState.isNavigating = false; playbackState.isChangingQueue = false
        invalidateSelection(stopMedia: true)
        playbackState.queue = []; notices.queueNotice = nil; metadataState.lyricLines = []
        libraryState.isLoaded = false
        await favoritesStorage?.flush()
        if let queueService {
            if let attemptID { do { try await queueService.cancel(attemptId: attemptID) } catch { self.error = MusicServiceError.sanitized(error).localizedDescription } }
        }
    }
    isolated deinit {
        favoritesObservation?.cancel()
        if let favorites = favoritesStorage {
            Task { @MainActor in favorites.suspend() }
        }
        accountObservation?.cancel()
        songRepositoryObservation?.cancel()
        recommendations.cancelAllInDeinit()
        sourcePlayback.cancelAllInDeinit()
        playPauseCommandTask?.task.cancel()
        eventTail?.cancel()
        navigationTask?.cancel()
        navigationPlaybackIntent?.revoke()
        metadataPreferencesRefreshTask?.cancel()
        closingTask?.cancel()
    }
}
#endif
