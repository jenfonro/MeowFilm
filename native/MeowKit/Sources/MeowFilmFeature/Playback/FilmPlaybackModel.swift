import Combine
import Foundation
import MeowContracts
import MeowDebug
import MeowPlayback
import MeowRuntime
#if os(iOS)
import UIKit
#endif

/// High-frequency playback telemetry store (position, buffering, rate, chapters, preferences).
/// Observed exclusively by active video player UI (`FilmPlayerViewController`) so playback
/// ticks never wake browsing or detail pages.
@MainActor
public final class FilmMediaStateStore: ObservableObject {
    enum Change { case presentation, playbackProgress }
    let didChange = PassthroughSubject<Change, Never>()
    @Published public internal(set) var mediaState = FilmMediaState() {
        didSet {
            guard oldValue != mediaState else { return }
            var presentation = oldValue
            presentation.position = mediaState.position
            presentation.bufferedPosition = mediaState.bufferedPosition
            // Live diagnostic counters are consumed by the info panel, not the controls.
            presentation.diagnostics = mediaState.diagnostics
            let progressOnly = presentation == mediaState && oldValue.decodedQuality == mediaState.decodedQuality &&
                oldValue.diagnostics?.lastErrorCode == mediaState.diagnostics?.lastErrorCode
            didChange.send(progressOnly ? .playbackProgress : .presentation)
        }
    }
    @Published public internal(set) var nativeStatus: FilmPlaybackStatus? {
        didSet { didChange.send(.presentation) }
    }

    public init() {}

    func notifyChange() {
        objectWillChange.send()
        didChange.send(.presentation)
    }
}

public struct FilmSwitchUndoContext: Equatable, Sendable {
    let previousCandidateID: String
    let switchedOccurrenceID: String
    let fallbackPosition: Double
}

public enum FilmSwitchFeedbackState: Equatable, Sendable {
    case none
    case searching
    case failed(message: String)
    case succeeded(undo: FilmSwitchUndoContext)
}

public enum FilmPlaybackStatus: Equatable {
    case idle, loading, searching, preparing, buffering, playing, paused, ended, unavailable, failed
    public var title: String? {
        switch self {
        case .idle: nil
        case .loading: "加载中"
        case .searching: "匹配片源"
        case .preparing: "准备中"
        case .buffering: "缓冲中"
        case .playing: "播放中"
        case .paused: "已暂停"
        case .ended: "播放结束"
        case .unavailable: "暂无可用视频源"
        case .failed: "播放失败"
        }
    }
    public var busy: Bool { self == .loading || self == .searching || self == .preparing || self == .buffering }
}

/// Node owns keyword sessions, smart list, matching, freshness, and persistent playback facts.
/// This owner holds one observation and one admitted native preparation at a time.
@MainActor
public final class FilmPlaybackModel: ObservableObject {
    private struct PrewarmTarget: Equatable {
        let sessionID: UUID
        let targetID: String
        let mode: String
        let selectedItemID: String?
        let season: Int?
        let episode: Int?
        let globalEpisode: Int?
        let sourceID: String?
        let lineID: String?

        static func from(_ snapshot: FilmPlaybackSnapshot) -> Self {
            let selectedItem = snapshot.directory.items.first(where: \.active)
            return Self(sessionID: snapshot.sessionID, targetID: snapshot.targetID, mode: snapshot.player.mode,
                        selectedItemID: selectedItem?.id,
                        season: selectedItem?.season ?? snapshot.directory.selectedSeason,
                        episode: selectedItem?.episode, globalEpisode: selectedItem?.globalEpisode,
                        sourceID: snapshot.sourceMenu.selectedID, lineID: snapshot.lineMenu.selectedID)
        }
    }
    private struct CommittedRecoveryContext {
        let original: FilmPlayResolution
        let position: Double
        let paused: Bool
        let runtimeRebind: Bool
        let triggerCode: String?
    }

    /// High-frequency playback telemetry store (only observed by `FilmPlayerViewController`).
    public let mediaStore = FilmMediaStateStore()
    @Published public private(set) var snapshot: FilmPlaybackSnapshot?
    @Published public internal(set) var presentation: FilmPlaybackSnapshot?
    @Published public private(set) var opening = false
    @Published public private(set) var desiredPlaying = false
    @Published public internal(set) var errorState = FilmPlaybackErrorState()
    @Published public private(set) var presentationStatus: FilmPlaybackStatus?
    @Published public private(set) var switchFeedback: FilmSwitchFeedbackState = .none
    @Published public private(set) var switchingEngine: PlaybackVideoEngine?
    @Published public var requestedShortVideoMode: Bool = false
    var userInitiatedPlayback = false
    var reportsUserProgress: Bool {
        userInitiatedPlayback && !runtimeClosed && liveResolution != nil && liveResolution?.sessionID == allocatedSessionID
    }
    public var activeDisplayItem: FilmDirectoryItem? {
        guard let items = presentation?.directory.items else { return nil }
        return items.first(where: \.active) ?? items.first
    }
    var suspended = false
    var acknowledgedErrorTokens: Set<String> = []
    public internal(set) var mediaState: FilmMediaState {
        get { mediaStore.mediaState }
        set {
            let oldValue = mediaStore.mediaState
            mediaStore.mediaState = newValue
            if let heldRate, heldRate.identity != controlIdentity || oldValue.engine != newValue.engine {
                cancelTemporaryRate()
            }
            updateChapters()
        }
    }
    var nativeStatus: FilmPlaybackStatus? {
        get { mediaStore.nativeStatus }
        set {
            let coarse = newValue == .buffering ? presentationStatus : newValue
            setNativeStatus(newValue, coarsePresentation: coarse)
        }
    }
    func setNativeStatus(_ status: FilmPlaybackStatus?, coarsePresentation: FilmPlaybackStatus?) {
        if mediaStore.nativeStatus != status {
            mediaStore.nativeStatus = status
        }
        if presentationStatus != coarsePresentation {
            presentationStatus = coarsePresentation
        }
    }

    private func isSilentRuntimeRecoveryError(_ error: Error) -> Bool {
        ["SESSION_NOT_FOUND", "OBSERVATION_CLOSED"].contains(FilmPlaybackError.from(error).code)
    }

    public var playbackStatus: FilmPlaybackStatus {
        if let nativeStatus { return nativeStatus }
        if snapshot?.noSources == true { return .unavailable }
        switch executionStage {
        case "loading", "cached", "history", "manual": return .loading
        case "searching": return .searching
        case "resolving", "pending": return .preparing
        case "ended": return .ended
        case "unavailable": return .unavailable
        case "error": return .failed
        default: return .idle
        }
    }

    public var canControlPlayback: Bool { controlIdentity != nil }

    func playbackInputs(for payload: FilmPlayPayload, routeKey: Optional<String>, probeMeta: RuntimeObject?, activateWindow: Bool = false, allowReuseActiveEntity: Bool = false) async throws -> [FilmPreparedVideoInput] {
        guard let routeKey, let probeMeta, probeMeta["acceptRanges"] == .bool(true) else { return payload.preparedInputs }
        guard let sessionID = allocatedSessionID else { throw FilmPlaybackError(code: "STALE_SESSION") }
        let statistics = try await videoCache.statistics()
        let cacheEnabled = statistics.limitBytes > 0
        guard cacheEnabled else { return payload.preparedInputs }
        var result: [FilmPreparedVideoInput] = []
        var windowActivated = false
        for prepared in payload.preparedInputs {
            let input = prepared.input
            guard input.format != .hls, input.format != .dash else { result.append(prepared); continue }
            guard input.url.scheme == "http" || input.url.scheme == "https" else { result.append(prepared); continue }
            let entity = try await videoCache.identify(input.url, headers: input.requestContext.headers)
            _ = try await transport.call("play.resolve", parameters: .object([
                "sessionId": .string(sessionID.uuidString.lowercased()),
                "action": .string("route.identity"), "routeKey": .string(routeKey),
                "entityId": .string(entity.id), "probeMeta": .object(probeMeta),
            ]))
            try Task.checkCancellation()
            let localURL: URL
            let isCurrentActiveEntity = allowReuseActiveEntity && activeVideoCacheEntityID == entity.id
                && media.activeVideoCacheEntityID(for: self) == entity.id
            if !activateWindow || windowActivated || isCurrentActiveEntity {
                localURL = try await videoProxy.open(entity, upstream: input.url, headers: input.requestContext.headers)
                try await videoCache.bind(routeKey: routeKey, to: entity)
            } else {
                localURL = try await videoProxy.bind(routeKey: routeKey, entity: entity, upstream: input.url,
                                                     headers: input.requestContext.headers)
                if Task.isCancelled {
                    Task { [videoCache] in try? await videoCache.endPlayback(entityID: entity.id) }
                    throw CancellationError()
                }
                activeVideoCacheEntityID = entity.id
                windowActivated = true
            }
            result.append(FilmPreparedVideoInput(input: try PlaybackVideoInput(resourceID: input.resourceID, url: localURL, title: input.title,
                format: input.format == .automatic ? .progressive : input.format,
                startPosition: input.startPosition, decryption: input.decryption,
                requestContext: input.requestContext), displayURL: prepared.displayURL))
        }
        return result
    }

    private func clearActiveVideoCacheEntity() {
        guard let previous = activeVideoCacheEntityID else { return }
        activeVideoCacheEntityID = nil
        Task { [videoCache] in try? await videoCache.endPlayback(entityID: previous) }
    }

    public var hasInFlightOrActivePlayback: Bool {
        canControlPlayback || (!runtimeClosed && (committingResolution != nil || playbackTask != nil || playbackStatus.busy))
    }

    public var canStartPlayback: Bool {
        guard executionStage != nil, !restoringRead, snapshot?.noSources != true else { return false }
        return true
    }

    public var canSelectFromPresentation: Bool {
        guard executionStage != nil, !restoringRead, let presentation, !presentation.noSources else { return false }
        return !presentation.directory.loading && presentation.directory.error == nil
    }

    public var canRetryMedia: Bool {
        executionStage != nil && snapshot?.player.canRetry == true
    }

    public var directoryHasNoVideoSource: Bool {
        presentation?.noSources == true
    }

    public var playerPreferences: FilmPlayerPreferences { preferencesStore.preferences }
    public var actualEngine: PlaybackVideoEngine { mediaState.engine }
    public var availableRates: [Double] {
        [0.5, 0.75] + FilmPlayerPreferences.defaultRates(for: actualEngine)
    }
    public var skipSegment: FilmPlaybackSegment? {
        guard controlIdentity != nil else { return nil }
        return chapterModel.segments.first { mediaState.position >= $0.start && mediaState.position < $0.end }
    }
    public var sessionID: UUID? { allocatedSessionID }
    public internal(set) var liveResolution: FilmPlayResolution?
    var committingResolution: FilmPlayResolution?
    public var hasPlayableResolution: Bool { executionStage != nil && snapshot?.noSources != true && (liveResolution != nil || snapshot?.current != nil) }
    var restoringRead: Bool { restorePresentation != nil }
    public var executionStage: String? {
        guard !closed, !runtimeClosed, observationError == nil else { return nil }
        if restorePresentation != nil { return snapshot?.directory.loading == true ? "loading" : nil }
        return snapshot?.stage
    }
    public var isReleased: Bool { released && mediaStopped }
    public var canLeave: Bool {
        (isReleased || runtimeClosed && closeDrained) && media.isLocallyDrained(for: self)
    }

    let transport: FilmPlaybackTransport
    let makeRequest: @Sendable () async throws -> FilmPlaybackRequest
    let videoCache: FilmVideoDiskCache
    let videoProxy: FilmVideoLoopbackProxy
    private var activeVideoCacheEntityID: String?
    let searchContext: FilmSearchContext?
    var restorePresentation: FilmPlaybackSnapshot?
    let media: FilmPlaybackMedia
    private weak var panAccounts: PanAccountsModel?
    let preferencesStore: FilmPlayerPreferencesStore
    let playbackPreferences: FilmPlaybackSettingsModel?
    let chapterModel: FilmPlaybackChapterModel
    private var preferencesObservation: AnyCancellable?
    private var chaptersObservation: AnyCancellable?
    private var chapterErrorObservation: AnyCancellable?
    private var playbackPreferencesObservation: AnyCancellable?
    private var playbackPreferencesLoad: Task<Void, Never>?
    var hasCommittedMedia = false
    var heldRate: (token: UUID, identity: FilmPlayerControlIdentity)?
    var allocatedSessionID: UUID?
    var openingTask: Task<Void, Never>?
    var observationTask: Task<Void, Never>?
    private var singleStreamReconnectPending = false
    var runtimeClosureTask: Task<Void, Never>?
    var runtimeAvailabilityTask: Task<Void, Never>?
    var runtimeClosed = false
    var isRestoringPictureInPictureUI = false
    private var foregroundCheck: Task<Void, Never>?
    @Published public private(set) var isBackgroundAudioOnlyActive = false
    var backgroundPaused = false
    var needsRecoveryOnResume = false
    var pendingPausedSeekPosition: Double?
    var recoveryTask: Task<Void, Never>?
    var retainedMediaReleaseTask: Task<Void, Never>?
    var presentationOwners = Set<UUID>()
    var closingTask: Task<Void, Never>?
    var reopeningTask: Task<Void, Never>?
    var closed = false
    var retained = false
    #if os(iOS)
    private var backgroundTransitionTask: UIBackgroundTaskIdentifier = .invalid
    #endif
    var released = false
    var hasSessionBeenOpened = false
    private var prewarmedResolution: (target: PrewarmTarget, resolution: FilmPlayResolution, resolvedAt: ContinuousClock.Instant)?
    private var prewarmTask: (target: PrewarmTarget, task: Task<FilmPlayResolution, Error>)?
    private var initialPrewarmConsumedSessionID: UUID?
    private var switchFeedbackDismissTask: Task<Void, Never>?
    private var pendingSwitchCancel: (previousCandidateID: String, previousOccurrenceID: String, fallbackPosition: Double)?
    private var lastCommittedInputs: (occurrenceID: String, inputs: [FilmPreparedVideoInput])?
    var playbackTask: Task<FilmPlaybackSnapshot, Error>?
    private var activeEngineSwitchTask: Task<FilmPlaybackSnapshot, Error>?
    var isChangingPlaybackTarget = false
    var pendingOpenActionTask: Task<Void, Never>?
    var stoppingMedia: Task<Void, Never>?
    private var playerExitTask: Task<Void, Never>?
    var shortVideoEpisodeCache: FilmPlayPayloadCache?
    var shortVideoPreloadCoordinator: ShortVideoPreloadCoordinator?
    var shortVideoPrewarmTask: Task<Void, Never>?
    private var shortVideoPrewarmTriggeredOccurrenceID: String?
    var onShortVideoAutoAdvanceRequested: (() -> Bool)?
    var onShortVideoTransitionReset: (() -> Void)?
    #if os(iOS)
    var onStageShortVideoWarmView: ((UIView, Int) -> Void)?
    #endif
    var commandWorker: Task<Void, Never>?
    var queuedCommands: [Command] = []
    var mediaStopped = true
    var closeDrained = false
    let progressReporter = FilmPlaybackProgressReporter()

    struct Command {
        let action: String
        let parameters: RuntimeObject
        let key: String
        let mediaIntent: Bool
        let ui: Bool
    }

    public init(transport: FilmPlaybackTransport, media: FilmPlaybackMedia,
                searchContext: FilmSearchContext? = nil,
                playerPreferences: FilmPlayerPreferencesStore? = nil, panAccounts: PanAccountsModel? = nil,
                playbackPreferences: FilmPlaybackSettingsModel? = nil,
                videoCache: FilmVideoDiskCache, videoProxy: FilmVideoLoopbackProxy,
                request: @escaping @Sendable () async throws -> FilmPlaybackRequest) {
        self.transport = transport; self.media = media; makeRequest = request
        self.videoCache = videoCache; self.videoProxy = videoProxy
        self.searchContext = searchContext
        self.panAccounts = panAccounts
        preferencesStore = playerPreferences ?? FilmPlayerPreferencesStore()
        self.playbackPreferences = playbackPreferences
        chapterModel = FilmPlaybackChapterModel(transport: transport)
        var previousPreferences = preferencesStore.preferences
        preferencesObservation = preferencesStore.$preferences.receive(on: RunLoop.main).removeDuplicates().dropFirst().sink { [weak self] value in
            guard let self else { return }
            if !previousPreferences.hasSameGestureSettings(as: value) {
                self.cancelTemporaryRate()
            }
            if previousPreferences.recognizesChapters != value.recognizesChapters {
                self.updateChapters(enabled: value.recognizesChapters)
            }
            if previousPreferences.backgroundPlayback, !value.backgroundPlayback,
               self.isBackgroundAudioOnlyActive, self.isApplicationInBackground, !self.hasSystemOwner {
                Task { [weak self] in
                    guard let self, self.isBackgroundAudioOnlyActive, self.isApplicationInBackground, !self.hasSystemOwner else { return }
                    await self.pauseForBackgroundTransition()
                }
            }
            previousPreferences = value
            self.mediaStore.notifyChange()
        }
        chaptersObservation = chapterModel.$segments.dropFirst().sink { [weak self] _ in
            self?.mediaStore.notifyChange()
        }
        chapterErrorObservation = chapterModel.$error.compactMap { $0 }.sink { [weak self] error in
            self?.actionError = error
        }
        playbackPreferencesObservation = playbackPreferences?.$preferences.receive(on: RunLoop.main).compactMap { $0 }
            .sink { [weak self] _ in self?.schedulePurePrewarmIfNeeded() }
        if let playbackPreferences {
            playbackPreferencesLoad = Task { [weak self] in
                guard let self else { return }
                do { try await playbackPreferences.reloadPreferences() }
                catch {
                    guard !Task.isCancelled, !FilmPlaybackError.isCancelled(error) else { return }
                    self.actionError = FilmPlaybackError.from(error)
                }
            }
        }
    }

    private func schedulePurePrewarmIfNeeded() {
        guard !isBackgroundAudioOnlyActive else { return }
        guard playbackPreferences?.preferences?.iosAutoPrepare == true,
              hasSessionBeenOpened, !suspended, !hasSystemOwner, !userInitiatedPlayback,
              liveResolution == nil, playbackTask == nil, restorePresentation == nil,
              snapshot?.noSources != true, !closed, !runtimeClosed,
              let snapshot, snapshot.stage == "idle", snapshot.current == nil else { return }
        let target = PrewarmTarget.from(snapshot)
        guard initialPrewarmConsumedSessionID != snapshot.sessionID else { return }
        if let cached = prewarmedResolution, cached.target == target,
           cached.resolvedAt.duration(to: .now) <= .seconds(180),
           cached.resolution.occurrenceID == snapshot.current?.occurrenceID { return }
        if prewarmTask?.target == target { return }
        initialPrewarmConsumedSessionID = snapshot.sessionID
        prewarmTask?.task.cancel()
        prewarmedResolution = nil
        let task = Task<FilmPlayResolution, Error> { [weak self] in
            guard let self else { throw CancellationError() }
            let fields: RuntimeObject = [
                "sessionId": .string(target.sessionID.uuidString.lowercased()),
                "action": .string("play"),
                "paused": .bool(true), "prewarm": .bool(true),
            ]
            let value = try await self.transport.call("play.resolve", parameters: .object(fields))
            try Task.checkCancellation()
            return try FilmPlayResolution(value: value)
        }
        prewarmTask = (target, task)
        Task { [weak self] in
            do {
                let resolution = try await task.value
                guard let self, self.prewarmTask?.target == target,
                      PrewarmTarget.from(self.snapshot ?? resolution.snapshot) == target,
                      !self.closed, !self.runtimeClosed else { return }
                self.prewarmedResolution = (target, resolution, .now)
                self.accept(resolution.snapshot, reconcileMedia: false)
            } catch {
                guard let self else { return }
                DebugRuntime.log(.filmPlayback, sub: "session", event: "prewarm.error", level: .debug,
                                 data: .object(["sessionId": .string(target.sessionID.uuidString.lowercased())]))
            }
            if self?.prewarmTask?.target == target { self?.prewarmTask = nil }
        }
    }

    private func matchesPrewarmTarget(_ target: PrewarmTarget, resolveAction: String,
                                      resolveParameters: RuntimeObject, didRetryExpired: Bool) -> Bool {
        guard resolveAction == "play", !didRetryExpired,
              ["direct", "sourceKey", "detailId", "lineId", "playFlag", "playId", "pan", "quality", "failedCandidateId"]
                .allSatisfy({ resolveParameters[$0] == nil }),
              (resolveParameters["mode"] == nil || resolveParameters["mode"] == .string(target.mode)),
              resolveParameters["itemId"] == nil || resolveParameters["itemId"] == target.selectedItemID.map(RuntimeValue.string),
              resolveParameters["season"] == nil || resolveParameters["season"] == target.season.map { RuntimeValue.number(Double($0)) },
              resolveParameters["episode"] == nil || resolveParameters["episode"] == target.episode.map { RuntimeValue.number(Double($0)) },
              resolveParameters["globalEpisode"] == nil || resolveParameters["globalEpisode"] == target.globalEpisode.map { RuntimeValue.number(Double($0)) },
              let current = snapshot, PrewarmTarget.from(current) == target else { return false }
        return true
    }

    private func clearPurePrewarm(resetSessionLatch: Bool = false) {
        prewarmTask?.task.cancel()
        prewarmTask = nil
        prewarmedResolution = nil
        if resetSessionLatch { initialPrewarmConsumedSessionID = nil }
    }

    @discardableResult
    public func open(restoreOnly: Bool = false) -> Task<Void, Never>? {
        acknowledgedErrorTokens.removeAll()
        if retained, closingTask == nil { closed = false; retained = false }
        if let recoveryTask { return recoveryTask }
        if runtimeClosed { return recoverRuntime() }
        if closingTask != nil { return reopenAfterDrain() }
        if closed && closingTask == nil { closed = false }
        if snapshot != nil && (liveResolution != nil || prewarmTask != nil || prewarmedResolution != nil || opening), observationTask != nil { return openingTask }
        if let openingTask { return openingTask }
        guard !closed else { return nil }
        if snapshot != nil {
            openingTask = Task { [weak self] in
                guard let self else { return }
                defer { self.openingTask = nil }
                do { try await self.playbackPreferences?.reloadPreferences() }
                catch {
                    if !self.closed, !Task.isCancelled, !FilmPlaybackError.isCancelled(error) {
                        self.actionError = FilmPlaybackError.from(error)
                        DebugRuntime.logError(.filmPlayback, sub: "session", event: "preferences.reload.error", error: error)
                    }
                }
                guard !self.closed, !Task.isCancelled else { return }
                self.observeRuntimeClosure(); self.observe(); self.schedulePurePrewarmIfNeeded()
            }
            return openingTask
        }
        if allocatedSessionID != nil { return reopenAfterDrain() }
        return openSession(restoreOnly: restoreOnly)
    }

    // Opening the runtime session must not reclaim a retained PiP for the detail UI.
    private func openSession(restoreOnly: Bool) -> Task<Void, Never>? {
        opening = true; actionError = nil
        acknowledgedErrorTokens.removeAll()
        if liveResolution == nil { userInitiatedPlayback = false }
        openingTask = Task { [weak self] in
            guard let self else { return }
            defer { self.opening = false; self.openingTask = nil }
            do {
                try await self.playbackPreferences?.reloadPreferences()
                let previous = self.presentation
                var request = try await self.makeRequest()
                if !restoreOnly {
                }
                request.restoreOnly = restoreOnly || previous != nil
                var hydrate = (previous?.hydrate ?? self.presentation?.hydrate)?.filmObject ?? [:]
                let position = self.pendingPausedSeekPosition ?? self.mediaState.position
                hydrate["position"] = .number(position.isFinite ? max(0, position) : 0)
                hydrate["paused"] = .bool(!self.desiredPlaying)
                if restoreOnly, let resolution = self.liveResolution,
                   let sourceKey = resolution.sourceInfo["sourceKey"],
                   let detailID = resolution.sourceInfo["detailId"] {
                    let lineID = resolution.sourceInfo["lineId"]
                    var sourceFilter: RuntimeObject = ["sourceKey": sourceKey, "detailId": detailID]
                    var affinity = sourceFilter
                    if let lineID { sourceFilter["lineId"] = lineID; affinity["lineId"] = lineID }
                    var playIntent = hydrate["playIntent"]?.filmObject ?? [:]
                    playIntent["sourceFilter"] = .object(sourceFilter)
                    hydrate["playIntent"] = .object(playIntent)
                    hydrate["affinity"] = .object(affinity)
                }
                request.hydrate = .object(hydrate)
                self.restorePresentation = request.restoreOnly ? previous : nil
                guard !self.closed || self.retained, !Task.isCancelled else {
                    self.restorePresentation = nil
                    return
                }
                let value = try await self.transport.call("session.open", parameters: request.value)
                if let id = value.filmObject?["sessionId"]?.filmText.flatMap(UUID.init(uuidString:)) {
                    self.allocatedSessionID = id
                }
                let snapshot = try FilmPlaybackSnapshot(value: value)
                self.allocatedSessionID = snapshot.sessionID
                self.hasSessionBeenOpened = true
                DebugRuntime.log(.filmPlayback, sub: "session", event: "open.ok", level: .debug, data: .object([
                    "sessionId": .string(snapshot.sessionID.uuidString.lowercased()),
                    "targetId": .string(snapshot.targetID),
                    "restoreOnly": .bool(request.restoreOnly),
                ]))
                self.observeRuntimeClosure()
                guard !self.closed || self.retained, !Task.isCancelled else {
                    self.restorePresentation = nil
                    return
                }
                self.accept(snapshot)
                self.observe()
            } catch {
                self.restorePresentation = nil
                if !self.closed || self.retained, !FilmPlaybackError.isCancelled(error), !self.isSilentRuntimeRecoveryError(error) {
                    self.actionError = FilmPlaybackError.from(error)
                    DebugRuntime.logError(.filmPlayback, sub: "session", event: "open.error", error: error)
                    self.observeRuntimeClosure()
                }
            }
        }
        return openingTask
    }

    private func reopenAfterDrain() -> Task<Void, Never>? {
        if let reopeningTask { return reopeningTask }
        reopeningTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if !Task.isCancelled { self.reopeningTask = nil }
            }
            while let closingTask = self.closingTask {
                await closingTask.value
                guard !Task.isCancelled else { return }
                self.closingTask = nil
                break
            }
            guard !Task.isCancelled else { return }
            if self.retained {
                self.closed = false; self.retained = false
                self.restorePresentation = nil
                self.observe()
                return
            }
            if !self.isReleased { await self.closeSession() }
            guard !Task.isCancelled, self.isReleased else { return }
            self.closingTask = nil
            await self.transport.renew()
            self.resetSession()
            await self.open(restoreOnly: true)?.value
        }
        return reopeningTask
    }

    private func resetSession() {
        pendingPausedSeekPosition = nil
        backgroundPaused = false; needsRecoveryOnResume = false
        closed = false; retained = false; released = false
        closeDrained = false
        allocatedSessionID = nil; hasSessionBeenOpened = false; snapshot = nil
        lastCommittedInputs = nil
        activeEngineSwitchTask = nil; switchingEngine = nil
        cancelShortVideoPrewarm()
        restorePresentation = nil
        observationError = nil; actionError = nil
        mediaStopError = nil; sessionReleaseError = nil
        liveResolution = nil; clearActiveVideoCacheEntity(); clearPurePrewarm(resetSessionLatch: true); mediaStopped = true
        mediaState = FilmMediaState(); nativeStatus = nil
        userInitiatedPlayback = false; acknowledgedErrorTokens.removeAll()
        clearSwitchFeedback(); requestedShortVideoMode = false
    }

    public func switchEngine(to target: PlaybackVideoEngine) async {
        if preferencesStore.preferences.engine != target {
            guard await preferencesStore.set(\.engine, target) else { return }
        }
        guard canControlPlayback, let prior = liveResolution else { return }
        if actualEngine == target && switchingEngine == nil { return }
        cancelTemporaryRate()
        clearSwitchFeedback()
        shortVideoPrewarmTask?.cancel()
        let previousAudioTrackID = mediaState.tracks.first(where: { $0.kind == .audio && $0.isEnabled })?.id
        let previousSubtitleTrackID = mediaState.tracks.first(where: { $0.kind == .subtitle && $0.isEnabled })?.id
        let hadSubtitleTracks = mediaState.tracks.contains(where: { $0.kind == .subtitle })
        playbackTask?.cancel()
        var task: Task<FilmPlaybackSnapshot, Error>?
        task = Task<FilmPlaybackSnapshot, Error> { @MainActor [weak self] in
            guard let self, let owner = task else { throw CancellationError() }
            defer {
                if self.activeEngineSwitchTask == owner {
                    self.activeEngineSwitchTask = nil
                    self.switchingEngine = nil
                    if self.committingResolution?.sessionID == prior.sessionID,
                       self.committingResolution?.occurrenceID == prior.occurrenceID { self.committingResolution = nil }
                }
                if self.playbackTask == owner { self.playbackTask = nil }
            }
            do {
                let startPosition = self.pendingPausedSeekPosition ?? self.mediaState.position
                let inputs: [FilmPreparedVideoInput]
                if let committed = self.lastCommittedInputs, committed.occurrenceID == prior.occurrenceID {
                    let entityID = self.activeVideoCacheEntityID ?? self.media.activeVideoCacheEntityID(for: self)
                    inputs = try committed.inputs.map { prepared in
                        let input = prepared.input
                        let url = entityID.map { id in Self.isLoopbackURL(input.url) ? (self.videoProxy.currentURL(forEntityID: id) ?? input.url) : input.url } ?? input.url
                        return FilmPreparedVideoInput(input: try PlaybackVideoInput(resourceID: input.resourceID, url: url,
                            title: input.title, format: input.format, startPosition: startPosition,
                            decryption: input.decryption, requestContext: input.requestContext), displayURL: prepared.displayURL)
                    }
                } else {
                    let payload = try FilmPlayPayload(value: prior.play, occurrenceID: prior.occurrenceID,
                        title: prior.snapshot.work.title, position: startPosition, paused: !self.desiredPlaying)
                    inputs = try await self.playbackInputs(for: payload, routeKey: prior.routeKey, probeMeta: prior.probeMeta,
                        activateWindow: false, allowReuseActiveEntity: true)
                }
                try Task.checkCancellation()
                let receive: @MainActor (FilmMediaEvent) -> Void = { [weak self] event in self?.receiveMedia(event, resolution: prior) }
                self.committingResolution = prior
                try await self.media.play(prior, inputs: inputs, paused: !self.desiredPlaying, model: self,
                    preservePosition: true, engine: target, allowEngineFallback: false, receive: receive)
                guard self.playbackTask == owner, self.activeEngineSwitchTask == owner, !Task.isCancelled,
                      self.media.isCurrent(sessionID: prior.sessionID, occurrenceID: prior.occurrenceID) else { throw CancellationError() }
                self.lastCommittedInputs = (prior.occurrenceID, inputs)
                try? await self.shortVideoPreloadCoordinator?.releaseOutsideWindow(keeping: [])
                if let state = self.media.state(sessionID: prior.sessionID, occurrenceID: prior.occurrenceID) { self.mediaState = state }
                self.nativeStatus = self.mediaState.paused ? .paused : .playing
                if let previousAudioTrackID,
                   self.mediaState.tracks.contains(where: { $0.kind == .audio && $0.id == previousAudioTrackID && !$0.isEnabled }) {
                    try? await self.selectTrack(id: previousAudioTrackID, kind: .audio)
                }
                if hadSubtitleTracks {
                    if let previousSubtitleTrackID,
                       self.mediaState.tracks.contains(where: { $0.kind == .subtitle && $0.id == previousSubtitleTrackID && !$0.isEnabled }) {
                        try? await self.selectTrack(id: previousSubtitleTrackID, kind: .subtitle)
                    } else if previousSubtitleTrackID == nil,
                              self.mediaState.tracks.contains(where: { $0.kind == .subtitle && $0.isEnabled }) {
                        try? self.disableSubtitle()
                    }
                }
                self.mediaStore.notifyChange()
                return self.snapshot ?? prior.snapshot
            } catch {
                if !FilmPlaybackError.isCancelled(error), !Task.isCancelled,
                   self.playbackTask == owner, self.activeEngineSwitchTask == owner {
                    self.actionError = FilmPlaybackError.from(error)
                }
                throw error
            }
        }
        guard let owner = task else { return }
        playbackTask = owner
        activeEngineSwitchTask = owner
        switchingEngine = target
        _ = await owner.result
    }

    public func acknowledgeError(token: String) {
        acknowledgedErrorTokens.insert(token)
        let code = String(token.split(separator: ":").last ?? "")
        if actionError?.code == code { actionError = nil }
        if observationError?.code == code { observationError = nil }
        if mediaStopError?.code == code { mediaStopError = nil }
        if sessionReleaseError?.code == code { sessionReleaseError = nil }
        objectWillChange.send()
    }
    public func acknowledgeError() {
        if let notice = currentErrorNotice { acknowledgeError(token: notice.token) }
        actionError = nil; mediaStopError = nil; sessionReleaseError = nil
    }
    public func reportMediaControlError(_ error: FilmPlaybackError) { actionError = error }

    public func reconnect() {
        if runtimeClosed { _ = recoverRuntime(); return }
        guard !closed, snapshot != nil else { return }
        if let observationTask { observationTask.cancel() }
        else { observe() }
    }

    public func setPresentationVisible(_ visible: Bool, owner: UUID) {
        if visible {
            suspended = false
            presentationOwners.insert(owner)
        } else { presentationOwners.remove(owner) }
        if presentationOwners.isEmpty {
            cancelTemporaryRate()
            observationTask?.cancel()
        } else if runtimeClosed, !closed || retained {
            _ = recoverRuntime()
        } else if observationTask == nil, snapshot != nil, !closed || retained {
            observe()
        }
    }

    private var keepsNativePlayback: Bool { liveResolution != nil || preservesSystemPlaybackAcrossForeground }

    private var needsRuntimeConnection: Bool {
        keepsNativePlayback || !presentationOwners.isEmpty
    }

    private var isUsingDiskCacheLoopback: Bool { activeVideoCacheEntityID != nil || media.activeVideoCacheEntityID(for: self) != nil }
    private var usesNodeLoopbackStream: Bool { usesLoopbackStream && !isUsingDiskCacheLoopback }
    private static func isLoopbackURL(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        return ["127.0.0.1", "localhost", "::1", "[::1]"].contains(host)
    }
    private var usesLoopbackStream: Bool {
        guard let host = mediaState.activeURL?.host?.lowercased() else { return false }
        return ["127.0.0.1", "localhost", "::1", "[::1]"].contains(host)
    }

    public func runtimeDidBecomeAvailable() {
        guard needsRuntimeConnection, !suspended, runtimeAvailabilityTask == nil else { return }
        runtimeAvailabilityTask = Task { [weak self] in
            guard let self else { return }
            defer { if !Task.isCancelled { self.runtimeAvailabilityTask = nil } }
            await self.synchronizeRuntimeConnection()
            guard !Task.isCancelled, !self.suspended, !self.presentationOwners.isEmpty,
                  !self.runtimeClosed, self.allocatedSessionID == nil, self.openingTask == nil,
                  self.actionError != nil || self.observationError != nil else { return }
            await self.transport.renew()
            guard !Task.isCancelled, !self.presentationOwners.isEmpty else { return }
            self.observationError = nil
            _ = self.open(restoreOnly: self.presentation != nil)
        }
    }

    private func synchronizeRuntimeConnection() async {
        let observing = runtimeClosureTask
        if let borrowed = await transport.borrowedProducer(), borrowed.isClosed, !runtimeClosed {
            await observing?.value
        }
        guard !Task.isCancelled, !suspended, needsRuntimeConnection else { return }
        if runtimeClosed { await recoverRuntime()?.value }
        else { await recoveryTask?.value }
    }

    private func recoverRuntime() -> Task<Void, Never>? {
        if let recoveryTask { return recoveryTask }
        recoveryTask = Task { [weak self] in
            guard let self else { return }
            defer { self.recoveryTask = nil }
            await self.closingTask?.value
            guard !Task.isCancelled, !self.suspended, self.canLeave || self.keepsNativePlayback else { return }
            let keepingNative = self.keepsNativePlayback
            let shortVideo = self.requestedShortVideoMode || self.snapshot?.player.shortVideo == true
            if keepingNative {
                self.observationTask?.cancel()
                let playback = self.playbackTask
                playback?.cancel()
                self.queuedCommands.removeAll()
                await self.observationTask?.value
                _ = await playback?.result
                if self.playbackTask == playback {
                    self.playbackTask = nil
                    self.clearSwitchFeedback()
                }
                await self.commandWorker?.value
                await self.openingTask?.value
            }
            do {
                try Task.checkCancellation()
                await self.transport.renew()
                guard let client = try await self.transport.producer(), !client.isClosed else {
                    throw FilmPlaybackError.closed
                }
                guard !Task.isCancelled, !self.suspended, !keepingNative || self.keepsNativePlayback else { return }
                self.closingTask = nil
                if keepingNative {
                    // Retire only the Node identity. Native state and controls remain live throughout.
                    self.allocatedSessionID = nil
                    self.hasSessionBeenOpened = false
                    self.requestedShortVideoMode = shortVideo
                    self.observationError = nil
                } else {
                    self.resetSession()
                }
                self.runtimeClosed = false
                await self.openSession(restoreOnly: true)?.value
                guard !Task.isCancelled else { return }
                guard self.hasSessionBeenOpened else {
                    self.runtimeClosed = true
                    self.pendingPausedSeekPosition = nil
                    return
                }
                guard keepingNative, self.hasActivePlaybackSession else { return }
                if self.snapshot?.player.shortVideo != shortVideo {
                    await self.enqueueAction("shortvideo", parameters: ["enabled": .bool(shortVideo)], ui: false)?.value
                }
                guard !Task.isCancelled, self.hasActivePlaybackSession, !self.suspended,
                      self.preservesSystemPlaybackAcrossForeground, self.desiredPlaying, !self.backgroundPaused,
                      self.usesNodeLoopbackStream || self.needsRecoveryOnResume, self.playbackTask == nil else { return }
                self.retryCommittedPlayback(position: self.pendingPausedSeekPosition ?? self.mediaState.position, paused: false)
            } catch {
                self.pendingPausedSeekPosition = nil
                if !FilmPlaybackError.isCancelled(error) {
                    self.observationError = FilmPlaybackError.from(error)
                    DebugRuntime.logError(.filmPlayback, sub: "session", event: "runtime.recover.error", error: error)
                }
            }
        }
        return recoveryTask
    }

    private func observeRuntimeClosure() {
        guard runtimeClosureTask == nil, !runtimeClosed,
              let wait = transport.runtimeClosure else { return }
        runtimeClosureTask = Task { [weak self] in
            do {
                try await wait()
                try Task.checkCancellation()
            } catch {
                if let self, !Task.isCancelled {
                    self.runtimeClosureTask = nil
                    if !FilmPlaybackError.from(error).isCancellationError { self.observationError = FilmPlaybackError.from(error) }
                }
                return
            }
            guard let self, !Task.isCancelled else { return }
            DebugRuntime.log(.filmPlayback, sub: "session", event: "runtime.closed", level: .warn)
            self.runtimeClosureTask = nil
            self.invalidateExecution()
        }
    }

    private func invalidateExecution() {
        runtimeClosed = true
        allocatedSessionID = nil
        hasSessionBeenOpened = false
        observationTask?.cancel()
        observationTask = nil
        closeDrained = media.isLocallyDrained(for: self)
        updateChapters()
        if keepsNativePlayback {
            if usesNodeLoopbackStream { needsRecoveryOnResume = true }
        } else { mediaStopped = true }
    }

    private func restoreMissingSession(_ error: Error, id: UUID) -> Bool {
        guard FilmPlaybackError.from(error).code == "SESSION_NOT_FOUND", allocatedSessionID == id,
              !closed || retained else { return false }
        runtimeClosureTask?.cancel()
        runtimeClosureTask = nil
        invalidateExecution()
        if needsRuntimeConnection { _ = recoverRuntime() }
        return true
    }

    private func observe() {
        guard !runtimeClosed, !suspended, observationTask == nil, !presentationOwners.isEmpty, let current = snapshot, !closed || retained else { return }
        observationError = nil
        observationTask = Task { [weak self, transport] in
            do {
                try await transport.snapshots(sessionID: current.sessionID, after: current.sequence) { [weak self] value in
                    try await self?.receive(value)
                }
            } catch {
                if let self, (!self.closed || self.retained), !Task.isCancelled, !FilmPlaybackError.isCancelled(error) {
                    if self.restoreMissingSession(error, id: current.sessionID) { return }
                    if FilmPlaybackError.from(error).code == "RUNTIME_CONNECTION_FAILED" {
                        if self.suspended || self.isApplicationInBackground { self.observationTask = nil; return }
                        let failedClient = await transport.borrowedProducer()
                        let health = await failedClient?.verifyHealthAfterConnectionLost() ?? .unavailable
                        guard !Task.isCancelled, !self.runtimeClosed else { self.observationTask = nil; return }
                        switch health {
                        case .healthy:
                            guard !self.singleStreamReconnectPending else {
                                self.observationTask = nil
                                self.observationError = FilmPlaybackError.from(error)
                                return
                            }
                            self.singleStreamReconnectPending = true
                            do {
                                let value = try FilmPlaybackSnapshot(value: await transport.call("session.snapshot", parameters: .object([
                                    "sessionId": .string(current.sessionID.uuidString.lowercased())
                                ])))
                                try Task.checkCancellation()
                                self.accept(value)
                                self.observationTask = nil
                                self.observe()
                                return
                            } catch {
                                guard !Task.isCancelled, !FilmPlaybackError.isCancelled(error) else {
                                    self.observationTask = nil
                                    return
                                }
                                if !self.restoreMissingSession(error, id: current.sessionID) {
                                    self.observationTask = nil
                                    self.observationError = FilmPlaybackError.from(error)
                                }
                            }
                        case .rebound, .restarted:
                            self.observationTask = nil
                            return
                        case .unavailable:
                            self.observationError = FilmPlaybackError.from(error)
                        }
                    } else if !self.runtimeClosed && !self.isSilentRuntimeRecoveryError(error) {
                        self.observationError = FilmPlaybackError.from(error)
                    }
                    DebugRuntime.logError(.filmPlayback, sub: "session", event: "observe.error", error: error)
                }
            }
            guard let self else { return }
            self.observationTask = nil
            if Task.isCancelled, !self.closed, !self.presentationOwners.isEmpty { self.observe() }
        }
    }

    private func receive(_ value: FilmPlaybackSnapshot) throws {
        guard !closed || retained, !Task.isCancelled else { throw CancellationError() }
        guard value.sessionID == allocatedSessionID else { throw FilmPlaybackError.invalidResponse }
        accept(value)
    }

    func accept(_ value: FilmPlaybackSnapshot, reconcileMedia: Bool = true) {
        guard value.sessionID == allocatedSessionID else { return }
        if let current = snapshot, current.sessionID == value.sessionID, value.sequence <= current.sequence { return }
        let wasShortVideo = snapshot?.player.shortVideo == true
        let sourcesRecovered = (snapshot?.noSources == true && !value.noSources)
            || (snapshot?.sourcesPending == true && !value.sourcesPending)
        if value.lineMenu.options != snapshot?.lineMenu.options {
            for provider in Set(value.lineMenu.options.compactMap(\.provider)) { panAccounts?.verifyIfNeeded(provider) }
        }
        snapshot = value
        isChangingPlaybackTarget = false
        singleStreamReconnectPending = false
        if let target = prewarmedResolution?.target ?? prewarmTask?.target,
           PrewarmTarget.from(value) != target {
            clearPurePrewarm(resetSessionLatch: false)
        }
        if sourcesRecovered {
            if let code = actionError?.code, code == "NO_VIDEO_SOURCES" || code == "NO_MATCH" {
                actionError = nil
            }
        }
        if let previous = restorePresentation {
            if !value.directory.loading {
                restorePresentation = nil
                if let error = value.directory.error ?? (value.noSources ? nil : value.error) {
                    actionError = FilmPlaybackError(code: error)
                }
                let next = value.retainingLoadedPresentation(previous)
                presentation = next
            }
        } else {
            let next = value.retainingLoadedPresentation(presentation)
            presentation = next
        }
        reconcilePendingSwitchCancel(with: value, mayConfirmOriginal: true)
        if reconcileMedia { reconcileMediaState(with: value) }
        if wasShortVideo && !value.player.shortVideo {
            shortVideoPrewarmTask?.cancel()
            clearPurePrewarm()
            Task { @MainActor [weak self] in
                guard let self, self.snapshot?.player.shortVideo != true else { return }
                await self.clearShortVideoSessionCache()
                self.mediaStore.notifyChange()
            }
        } else if !wasShortVideo && value.player.shortVideo, let active = liveResolution {
            considerShortVideoPrewarm(mediaState, resolution: active)
        }
        updateChapters()
        schedulePurePrewarmIfNeeded()
    }

    private func reconcileMediaState(with value: FilmPlaybackSnapshot) {
        guard !runtimeClosed, !backgroundPaused, !needsRecoveryOnResume, recoveryTask == nil,
              let liveResolution, liveResolution.sessionID == value.sessionID,
              value.current?.occurrenceID != liveResolution.occurrenceID,
              playbackTask == nil, value.current == nil, stoppingMedia == nil else { return }
        let previousOccurrenceID = liveResolution.occurrenceID
        stoppingMedia = Task { [weak self, media] in
            guard let self else { return }
            defer { self.stoppingMedia = nil }
            do {
                try await media.stop(for: self, occurrenceID: previousOccurrenceID)
                guard self.liveResolution?.sessionID == value.sessionID,
                      self.liveResolution?.occurrenceID == previousOccurrenceID else { return }
                self.liveResolution = nil
                self.clearActiveVideoCacheEntity()
                self.mediaState = FilmMediaState()
                self.nativeStatus = nil
                self.mediaStopped = true
            } catch {
                self.actionError = FilmPlaybackError.from(error)
            }
        }
    }

    func cancelShortVideoPrewarm() {
        shortVideoPrewarmTask?.cancel()
        shortVideoPrewarmTriggeredOccurrenceID = nil
    }

    private func clearShortVideoSessionCache() async {
        let prewarm = shortVideoPrewarmTask
        cancelShortVideoPrewarm()
        clearPurePrewarm()
        let coordinator = shortVideoPreloadCoordinator
        let cache = shortVideoEpisodeCache
        shortVideoPreloadCoordinator = nil
        shortVideoEpisodeCache = nil
        await prewarm?.value
        if shortVideoPrewarmTask == prewarm { shortVideoPrewarmTask = nil }
        do {
            if let coordinator { try await coordinator.close() }
            else { try cache?.close() }
        } catch { actionError = FilmPlaybackError.from(error) }
    }

    public func close(allowSystemOwner: Bool = false) async {
        clearSwitchFeedback()
        cancelTemporaryRate()
        pendingPausedSeekPosition = nil
        closed = true
        retained = allowSystemOwner && hasSystemOwner
        observationTask?.cancel()
        if !retained {
            desiredPlaying = false
            userInitiatedPlayback = false
            pendingOpenActionTask?.cancel()
            recoveryTask?.cancel()
            foregroundCheck?.cancel()
            foregroundCheck = nil
        }
        await chapterModel.invalidate()
        runtimeAvailabilityTask?.cancel()
        runtimeAvailabilityTask = nil
        reopeningTask?.cancel()
        reopeningTask = nil
        await closeSession(allowSystemOwner: allowSystemOwner)
    }

    /// Leaves the player back to the detail page: stops native output, reports the last
    /// progress and releases the active stream route, while the detail SSE, snapshot and
    /// allocated session stay intact for a warm re-entry.
    @discardableResult
    func beginPlayerExit() -> Task<Void, Never>? {
        clearSwitchFeedback()
        pendingPausedSeekPosition = nil
        if let playerExitTask { return playerExitTask }
        releaseBackgroundPause()
        cancelTemporaryRate()
        endBackgroundTransitionTask()
        let keepForSystemOwner = hasSystemOwner
        if !keepForSystemOwner { clearBackgroundAudioOnly() }
        let priorPlayback: Task<FilmPlaybackSnapshot, Error>?
        if keepForSystemOwner {
            priorPlayback = nil
        } else {
            desiredPlaying = false
            userInitiatedPlayback = false
            pendingOpenActionTask?.cancel()
            cancelShortVideoPrewarm()
            priorPlayback = playbackTask
            priorPlayback?.cancel()
            if playbackTask != nil {
                playbackTask = nil
            }
            if let sessionID = nativeMediaSessionID {
                _ = media.pause(sessionID: sessionID)
                media.muteOutputTemporarily(sessionID: sessionID)
            }
        }
        let task = Task { [self] in
            await runPlayerExit(allowSystemOwner: true, capturedPlayback: priorPlayback, useCaptured: true)
            playerExitTask = nil
            if runtimeClosed, !closed, !presentationOwners.isEmpty { _ = recoverRuntime() }
        }
        playerExitTask = task
        return task
    }

    public func exitPlayer(allowSystemOwner: Bool = true) async {
        if allowSystemOwner, let playerExitTask {
            await playerExitTask.value
            return
        }
        await runPlayerExit(allowSystemOwner: allowSystemOwner, capturedPlayback: nil, useCaptured: false)
    }

    private func runPlayerExit(
        allowSystemOwner: Bool,
        capturedPlayback: Task<FilmPlaybackSnapshot, Error>?,
        useCaptured: Bool
    ) async {
        pendingPausedSeekPosition = nil
        cancelTemporaryRate()
        if allowSystemOwner && hasSystemOwner { return }
        pendingOpenActionTask?.cancel()
        cancelShortVideoPrewarm()
        clearPurePrewarm()
        let targetPlayback = useCaptured ? capturedPlayback : playbackTask
        if let targetPlayback {
            targetPlayback.cancel()
            if playbackTask == targetPlayback {
                playbackTask = nil
            }
            _ = await targetPlayback.result
        }
        let shouldStop = !useCaptured || (!userInitiatedPlayback && playbackTask == nil)
        if shouldStop {
            desiredPlaying = false
            actionError = nil
        }
        queuedCommands.removeAll { $0.mediaIntent || $0.action == "play.progress" }
        guard shouldStop else { return }
        var nativeStopError: Error?
        if reportsUserProgress { try? await flushProgress() }
        do { try await media.stop(for: self) }
        catch { nativeStopError = error }
        await clearShortVideoSessionCache()
        if runtimeClosed, media.isLocallyDrained(for: self) { closeDrained = true }
        if let nativeStopError {
            mediaStopError = FilmPlaybackError.from(nativeStopError)
            mediaStopped = false
        } else {
            backgroundPaused = false
            needsRecoveryOnResume = false
            suspended = false
            liveResolution = nil
            clearActiveVideoCacheEntity()
            mediaState = FilmMediaState()
            nativeStatus = nil
            mediaStopped = true
            hasCommittedMedia = false
        }
        if playbackTask == nil {
            actionError = nil
            userInitiatedPlayback = false
        }
        if let sessionID, !runtimeClosed, !released, !closed, closingTask == nil, playbackTask == nil, recoveryTask == nil {
            requestedShortVideoMode = false
            if snapshot?.player.shortVideo == true {
                await enqueueAction("shortvideo", parameters: ["enabled": .bool(false)], ui: false)?.value
            }
            if let stopped = try? await callCommand("stop", fields: [:], sessionID: sessionID) {
                accept(stopped, reconcileMedia: false)
            }
        }
    }

    private func closeSession(allowSystemOwner: Bool = false) async {
        if !allowSystemOwner || !hasSystemOwner { clearBackgroundAudioOnly() }
        pendingPausedSeekPosition = nil
        releaseBackgroundPause()
        endBackgroundTransitionTask()
        while let closingTask {
            await closingTask.value
            guard !Task.isCancelled else { return }
            let keep = allowSystemOwner && hasSystemOwner
            if retained && keep || isReleased && media.isLocallyDrained(for: self) { return }
            self.closingTask = nil
        }
        let needsNativeStop = !closeDrained || !mediaStopped ||
            !media.isLocallyDrained(for: self)
        closed = true
        clearSwitchFeedback()
        clearPurePrewarm(resetSessionLatch: true)
        closeDrained = false
        retained = allowSystemOwner && hasSystemOwner
        let activePlayback = playbackTask
        if !retained {
            cancelShortVideoPrewarm()
            activePlayback?.cancel()
        }
        observationTask?.cancel()
        let keepNative = retained
        closingTask = Task { [self] in
            await playerExitTask?.value; playerExitTask = nil
            await observationTask?.value; observationTask = nil
            _ = await stoppingMedia?.value; stoppingMedia = nil
            _ = await openingTask?.value
            if !keepNative, let activePlayback {
                do { _ = try await resumePlaybackTask(activePlayback) }
                catch { if !FilmPlaybackError.isCancelled(error) { actionError = FilmPlaybackError.from(error) } }
                if playbackTask == activePlayback { playbackTask = nil }
            }
            queuedCommands.removeAll { $0.ui || $0.action == "play.progress" || !keepNative && $0.mediaIntent }
            _ = await commandWorker?.value; commandWorker = nil
            let releaseID = allocatedSessionID ?? liveResolution?.sessionID
            var failure: FilmPlaybackError?
            if !keepNative, needsNativeStop {
                do {
                    try await media.stop(for: self)
                    mediaStopped = true; mediaStopError = nil
                } catch {
                    mediaStopped = false; mediaStopError = FilmPlaybackError.from(error)
                    failure = mediaStopError
                    DebugRuntime.logError(.filmPlayback, sub: "session", event: "close.mediaStop.error", error: error)
                }
            }
            _ = await commandWorker?.value
            do { if reportsUserProgress { try await flushProgress() } }
            catch { if !FilmPlaybackError.isCancelled(error), !FilmPlaybackError.isStaleSession(error) { failure = failure ?? FilmPlaybackError.from(error) } }
            if !keepNative { await clearShortVideoSessionCache() }
            if !keepNative, media.isLocallyDrained(for: self) {
                liveResolution = nil; clearActiveVideoCacheEntity(); mediaState = FilmMediaState(); nativeStatus = nil
            }
            if releaseID == nil && !keepNative { released = true }
            if !released, let sessionID = releaseID, !keepNative || (playbackTask == nil && !runtimeClosed) {
                do {
                    let receipt = try await transport.call("session.release", parameters: .object([
                        "sessionId": .string(sessionID.uuidString.lowercased()), "keepMedia": .bool(keepNative),
                    ]))
                    guard receipt.filmObject?[keepNative ? "retained" : "released"] == .bool(true) else {
                        throw FilmPlaybackError.invalidResponse
                    }
                    released = !keepNative
                    sessionReleaseError = nil
                } catch {
                    if FilmPlaybackError.isStaleSession(error) {
                        released = !keepNative
                    } else if !FilmPlaybackError.isCancelled(error) {
                        sessionReleaseError = FilmPlaybackError.from(error)
                        failure = failure ?? sessionReleaseError
                        DebugRuntime.logError(.filmPlayback, sub: "session", event: "close.release.error", error: error)
                    }
                }
            }
            if let failure { actionError = failure }
            if keepNative { observe() }
            if !keepNative, isReleased {
                let wait = runtimeClosureTask
                runtimeClosureTask = nil
                wait?.cancel()
                await wait?.value
            }
            if !keepNative { closeDrained = true }
        }
        await closingTask?.value
    }

    static let mediaActions: Set<String> = ["play", "select.item", "pan", "quality", "switch", "block", "next", "previous", "media.retry", "stop"]
    nonisolated deinit {
        MainActor.assumeIsolated {
            self.foregroundCheck?.cancel()
            self.runtimeAvailabilityTask?.cancel()
            self.recoveryTask?.cancel()
            self.runtimeClosureTask?.cancel()
            self.shortVideoPrewarmTask?.cancel()
            self.observationTask?.cancel(); self.commandWorker?.cancel()
        }
    }
}

@MainActor
extension FilmPlaybackModel {
    /// One serial RPC worker. UI intents coalesce by operation group while each
    /// resolve is allowed to publish one complete occurrence.
    @discardableResult
    public func send(_ action: String, parameters: RuntimeObject = [:]) -> Task<Void, Never>? {
        acknowledgedErrorTokens.removeAll()
        if Self.mediaActions.contains(action) {
            pendingPausedSeekPosition = nil
            pendingOpenActionTask?.cancel()
        }
        DebugRuntime.log(.filmPlayback, sub: "session", event: "action.\(action)", level: .debug, data: .object([
            "action": .string(action),
            "sessionId": .optional(sessionID?.uuidString.lowercased()),
        ]))
        if Self.resolveActions.contains(action) || action == "block" { cancelTemporaryRate() }
        if action == "stop" { desiredPlaying = false }
        if action == "stop", closed || closingTask != nil || openingTask != nil || reopeningTask != nil {
            return Task { [weak self] in
                guard let self else { return }
                await self.close()
            }
        }
        if openingTask == nil, restorePresentation != nil {
            restorePresentation = nil
        }
        if action == "pause" { pausePlayback(); return nil }
        if action == "resume" { activatePlayback(); return nil }
        let ui = !Self.mediaActions.contains(action)
        if runtimeClosed || recoveryTask != nil || openingTask != nil || reopeningTask != nil ||
            (!ui && foregroundCheck != nil) {
            pendingOpenActionTask?.cancel()
            let pending = Task { [weak self] in
                guard let self else { return }
                await self.ensureSessionReadyForRestore()
                await self.reopeningTask?.value
                await self.openingTask?.value
                guard !Task.isCancelled, self.hasActivePlaybackSession, !ui || !self.closed else { return }
                await self.enqueueAction(action, parameters: parameters, ui: ui)?.value
            }
            pendingOpenActionTask = pending
            return pending
        }
        guard hasActivePlaybackSession, !ui || !closed else { return nil }
        return enqueueAction(action, parameters: parameters, ui: ui)
    }

    public func navigateFromSystem(forward: Bool) -> Bool {
        guard hasActivePlaybackSession, let resolution = liveResolution,
              media.isCurrent(sessionID: resolution.sessionID, occurrenceID: resolution.occurrenceID) else { return false }
        if isApplicationInBackground && (hasSystemOwner || isBackgroundAudioOnlyActive) { beginBackgroundTransitionTask() }
        enqueueAction(forward ? "next" : "previous", parameters: [:], ui: false)
        return true
    }

    @discardableResult
    func enqueueAction(_ action: String, parameters: RuntimeObject, ui: Bool) -> Task<Void, Never>? {
        if Self.resolveActions.contains(action) || action == "block" {
            return launchMediaIntent(action, parameters: parameters, ui: ui)
        }
        if ["browse.season", "browse.source", "browse.line", "select.item"].contains(action) {
            clearPurePrewarm(resetSessionLatch: false)
            initialPrewarmConsumedSessionID = allocatedSessionID
        }
        let mediaIntent = action == "stop"
        if mediaIntent { pendingPausedSeekPosition = nil; cancelPlaybackAdmission() }
        let browsing = action.hasPrefix("browse.")
        let key = browsing ? "browse.selection" : !mediaIntent ? action : "media.intent"
        enqueue(.init(action: action, parameters: parameters, key: key, mediaIntent: mediaIntent, ui: ui))
        return commandWorker
    }

    func cancelPlaybackAdmission() {
        cancelShortVideoPrewarm()
        playbackTask?.cancel()
    }

    /// Media intents supersede the previous one immediately: the old task is cancelled,
    /// the new `play.resolve` is sent to Node right away, and late results from the old
    /// task are discarded because it no longer owns `playbackTask`.
    @discardableResult
    private func launchMediaIntent(_ action: String, parameters: RuntimeObject, ui: Bool, overrideStartPosition: Double? = nil,
                                   recovery: CommittedRecoveryContext? = nil) -> Task<Void, Never>? {
        guard let sessionID = allocatedSessionID, hasActivePlaybackSession else { return nil }
        pendingPausedSeekPosition = nil
        clearSwitchFeedback()
        let switchDonor = action == "switch" && hasVideoOutput ? liveResolution : nil
        let switchStartPosition = mediaState.position
        if switchDonor != nil { switchFeedback = .searching }
        actionError = nil
        if action != "media.retry" { lastCommittedInputs = nil }
        if ["play", "select.item", "next", "previous"].contains(action) { userInitiatedPlayback = true }
        if ["switch", "pan", "quality", "block", "next", "previous"].contains(action),
           nativeStatus == .failed || mediaStopped || liveResolution == nil {
            desiredPlaying = true
            userInitiatedPlayback = true
        }
        let request = action == "block"
            ? ("switch", RuntimeObject())
            : makeResolveRequest(action, parameters: parameters)
        let resolveAction = request.0
        let resolveParameters = request.1
        let replacesPlaybackTarget = ["next", "previous", "select.item"].contains(action)
        let previousResolution = replacesPlaybackTarget ? liveResolution : nil
        let previousState = mediaState
        let previousProgressWasConfirmed = previousResolution.map { progressReporter.isConfirmed(for: $0.occurrenceID) } ?? false
        if let previousResolution {
            isChangingPlaybackTarget = true
            liveResolution = nil
            if committingResolution?.occurrenceID == previousResolution.occurrenceID { committingResolution = nil }
            progressReporter.reset()
            mediaState = FilmMediaState()
            nativeStatus = nil
            hasCommittedMedia = false
            mediaStopped = true
            clearActiveVideoCacheEntity()
            mediaStore.notifyChange()
        }
        queuedCommands.removeAll { $0.mediaIntent || $0.action == "play.progress" }
        shortVideoPrewarmTask?.cancel()
        playbackTask?.cancel()
        var task: Task<FilmPlaybackSnapshot, Error>?
        task = Task<FilmPlaybackSnapshot, Error> { @MainActor [weak self] in
            guard let self, let owner = task, !Task.isCancelled,
                  self.playbackTask == owner, self.allocatedSessionID == sessionID,
                  !self.closed || self.retained else {
                throw CancellationError()
            }
            await self.playerExitTask?.value
            try Task.checkCancellation()
            guard self.hasActivePlaybackSession, self.allocatedSessionID == sessionID else { throw CancellationError() }
            if let previousResolution {
                if previousProgressWasConfirmed, self.reportsUserProgress, previousResolution.sessionID == sessionID {
                    do {
                        _ = try await self.transport.call("play.progress", parameters: .object(
                            self.progressFields(previousResolution, state: previousState)))
                    } catch {
                        if !FilmPlaybackError.isCancelled(error), !FilmPlaybackError.isStaleSession(error) {
                            self.actionError = FilmPlaybackError.from(error)
                        }
                    }
                }
                guard self.playbackTask == owner, !Task.isCancelled else { throw CancellationError() }
                try await self.media.stop(for: self, occurrenceID: previousResolution.occurrenceID)
                guard self.playbackTask == owner, !Task.isCancelled else { throw CancellationError() }
            }
            do {
                let snapshot: FilmPlaybackSnapshot
                if action == "block" {
                    snapshot = try await self.blockAndSwitch(parameters: parameters, sessionID: sessionID, owner: owner)
                } else {
                    snapshot = try await self.resolveAndPlayCore(action: resolveAction, parameters: resolveParameters,
                        sessionID: sessionID, owner: owner, overrideStartPosition: overrideStartPosition, recovery: recovery)
                }
                guard self.playbackTask == owner, !Task.isCancelled else { throw CancellationError() }
                self.accept(snapshot, reconcileMedia: false)
                if self.switchFeedback == .searching, let switchDonor, let active = self.liveResolution,
                   active.occurrenceID != switchDonor.occurrenceID {
                    self.showSwitchFeedback(.succeeded(undo: FilmSwitchUndoContext(previousCandidateID: switchDonor.candidateID,
                        switchedOccurrenceID: active.occurrenceID, fallbackPosition: switchStartPosition)), seconds: 5)
                }
                return snapshot
            } catch {
                if self.playbackTask == owner, self.hasActivePlaybackSession, self.allocatedSessionID == sessionID,
                   !Task.isCancelled, !FilmPlaybackError.isCancelled(error) {
                    self.isChangingPlaybackTarget = false
                    self.pendingPausedSeekPosition = nil
                    let donorStillPlaying = !self.backgroundPaused && !self.needsRecoveryOnResume
                        && self.nativeStatus != .ended && self.nativeStatus != .failed
                        && self.liveResolution != nil && self.media.canReuseLivePlayback(for: self)
                    if !donorStillPlaying { self.desiredPlaying = false }
                    if let donor = self.liveResolution,
                       action == "media.retry" || donor.sessionID != sessionID || self.backgroundPaused || self.needsRecoveryOnResume {
                        do { try await self.stopMedia(reportProgress: false) }
                        catch { self.mediaStopError = FilmPlaybackError.from(error) }
                        if self.playbackTask == owner, !Task.isCancelled, !FilmPlaybackError.isStaleSession(error) {
                            self.nativeStatus = .failed
                        }
                    }
                }
                throw error
            }
        }
        playbackTask = task
        guard let owned = task else { return nil }
        return Task<Void, Never> { @MainActor [weak self] in
            do { _ = try await owned.value }
            catch {
                guard let self, self.playbackTask == owned else { return }
                if !self.restoreMissingSession(error, id: sessionID), !FilmPlaybackError.isCancelled(error), self.allocatedSessionID == sessionID,
                   !FilmPlaybackError.isStaleSession(error) {
                    let failure = self.contextualError(error, action: action, isRecovery: recovery != nil)
                    if action != "switch" || switchDonor == nil || !self.handleSwitchNoMatch(failure) {
                        self.actionError = failure
                    }
                }
            }
            guard let self else { return }
            if self.playbackTask == owned {
                self.playbackTask = nil
                if self.switchFeedback == .searching { self.switchFeedback = .none }
                if self.snapshot?.current == nil, let snapshot = self.snapshot {
                    self.reconcileMediaState(with: snapshot)
                }
            }
        }
    }

    private func clearSwitchFeedback() {
        switchFeedbackDismissTask?.cancel()
        switchFeedbackDismissTask = nil
        pendingSwitchCancel = nil
        if switchFeedback != .none { switchFeedback = .none }
    }

    private func showSwitchFeedback(_ state: FilmSwitchFeedbackState, seconds: Int) {
        if switchFeedback == state { return }
        clearSwitchFeedback()
        switchFeedback = state
        switchFeedbackDismissTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) }
            catch { return }
            self?.clearSwitchFeedback()
        }
    }

    private func handleSwitchNoMatch(_ error: FilmPlaybackError) -> Bool {
        guard error.code == "NO_MATCH" || error.code == "NO_MATCH_SWITCH",
              !backgroundPaused, !needsRecoveryOnResume, hasVideoOutput,
              switchFeedback == .searching || switchFeedback == .failed(message: "暂无匹配片源") else { return false }
        showSwitchFeedback(.failed(message: "暂无匹配片源"), seconds: 3)
        return true
    }

    public func cancelActiveSourceSwitch() {
        guard switchFeedback == .searching, let donor = liveResolution else { return }
        clearSwitchFeedback()
        pendingSwitchCancel = (donor.candidateID, donor.occurrenceID, mediaState.position)
        playbackTask?.cancel()
        if let snapshot { reconcilePendingSwitchCancel(with: snapshot, mayConfirmOriginal: false) }
    }

    private func reconcilePendingSwitchCancel(with value: FilmPlaybackSnapshot, mayConfirmOriginal: Bool) {
        guard let cancel = pendingSwitchCancel, let current = value.current else { return }
        if current.occurrenceID != cancel.previousOccurrenceID {
            pendingSwitchCancel = nil
            undoLastSourceSwitch(to: cancel.previousCandidateID,
                                 position: mediaState.position > 0 ? mediaState.position : cancel.fallbackPosition)
        } else if mayConfirmOriginal, value.stage == "playing" {
            pendingSwitchCancel = nil
        }
    }

    public func undoLastSourceSwitch() {
        guard case .succeeded(let undo) = switchFeedback,
              liveResolution?.occurrenceID == undo.switchedOccurrenceID else { return }
        undoLastSourceSwitch(to: undo.previousCandidateID,
                             position: mediaState.position > 0 ? mediaState.position : undo.fallbackPosition)
    }

    private func undoLastSourceSwitch(to candidateID: String, position: Double) {
        launchMediaIntent("undo_switch", parameters: ["candidateId": .string(candidateID), "position": .number(position)],
                          ui: true, overrideStartPosition: position)
    }

    private func contextualError(_ error: Error, action: String, isRecovery: Bool = false) -> FilmPlaybackError {
        let failure = FilmPlaybackError.from(error)
        if isRecovery || action == "media.retry" { return .init(code: "MEDIA_URL_EXPIRED") }
        guard failure.code == "NO_MATCH" else { return failure }
        switch action {
        case "pan": return .init(code: "NO_MATCH_PAN")
        case "quality": return .init(code: "NO_MATCH_QUALITY")
        case "switch", "block": return .init(code: "NO_MATCH_SWITCH")
        default: return failure
        }
    }

    func enqueue(_ command: Command) {
        if let index = queuedCommands.firstIndex(where: { $0.key == command.key }) {
            queuedCommands[index] = command
        } else if !command.ui, let index = queuedCommands.firstIndex(where: { $0.ui }) {
            queuedCommands.insert(command, at: index)
        } else { queuedCommands.append(command) }
        if commandWorker == nil {
            commandWorker = Task { [weak self] in
                guard let self else { return }
                await self.runCommands()
            }
        }
    }

    private func runCommands() async {
        while !queuedCommands.isEmpty, let sessionID = allocatedSessionID, !released {
            let command = queuedCommands.removeFirst()
            if !hasActivePlaybackSession || (command.ui && closed) { continue }
            do {
                if command.action == "play.progress" {
                    guard reportsUserProgress else { continue }
                    try await transport.call("play.progress", parameters: .object(command.parameters))
                    continue
                }
                if command.action == "stop" {
                    try await stopMedia(reportProgress: true)
                    userInitiatedPlayback = false
                    liveResolution = nil
                    mediaState = FilmMediaState()
                    nativeStatus = nil
                    mediaStopped = true
                }
                let value = try await callCommand(command.action, fields: command.parameters, sessionID: sessionID)
                guard allocatedSessionID == sessionID else { continue }
                if command.ui, closed { continue }
                accept(value, reconcileMedia: true)
                if command.action == "shortvideo", command.parameters["enabled"] == .bool(false) {
                    await clearShortVideoSessionCache()
                }
            } catch {
                if command.ui, closed { continue }
                if restoreMissingSession(error, id: sessionID) { continue }
                if !FilmPlaybackError.isCancelled(error), allocatedSessionID == sessionID,
                   !queuedCommands.contains(where: { $0.key == command.key }),
                   !FilmPlaybackError.isStaleSession(error) {
                    actionError = FilmPlaybackError.from(error)
                }
            }
        }
        commandWorker = nil
    }

    private func makeResolveRequest(_ action: String, parameters: RuntimeObject) -> (String, RuntimeObject) {
        var request = parameters
        switch action {
        case "play":
            return ("play", request)
        case "select.item":
            return directOrEpisodeRequest(parameters)
        case "pan":
            if let provider = request["provider"] { request["pan"] = provider; request["provider"] = nil }
            return ("pan", request)
        case "quality":
            return ("quality", request)
        case "switch", "undo_switch":
            return (action, request)
        case "media.retry":
            return ("retry", request)
        case "next", "previous":
            return (action, request)
        default:
            preconditionFailure("Unexpected resolve action: \(action)")
        }
    }

    private func directOrEpisodeRequest(_ parameters: RuntimeObject) -> (String, RuntimeObject) {
        if let direct = parameters["direct"]?.filmObject {
            return ("direct", ["direct": .object(direct)])
        }
        guard let itemID = parameters["itemId"]?.filmText else { return ("direct", parameters) }
        if itemID.hasPrefix("ep:") {
            let values = itemID.dropFirst(3).split(separator: ":").compactMap { Int($0) }
            guard values.count >= 2 else { return ("direct", ["itemId": .string(itemID)]) }
            var request: RuntimeObject = [
                "season": .number(Double(values[0])), "episode": .number(Double(values[1])),
            ]
            if values.count > 2 { request["globalEpisode"] = .number(Double(values[2])) }
            return ("play", request)
        }
        if itemID.hasPrefix("smart:") {
            let values = itemID.dropFirst(6).split(separator: ":").compactMap { Int($0) }
            guard values.count == 2 else { return ("direct", ["itemId": .string(itemID)]) }
            return ("play", [
                "season": .number(Double(values[0])), "episode": .number(Double(values[1])),
            ])
        }
        return ("direct", ["itemId": .string(itemID)])
    }

    private func blockAndSwitch(parameters: RuntimeObject, sessionID: UUID,
                                owner: Task<FilmPlaybackSnapshot, Error>) async throws -> FilmPlaybackSnapshot {
        guard playbackTask == owner, !Task.isCancelled else { throw CancellationError() }
        let current = snapshot?.current
        guard let candidateID = liveResolution?.candidateID ?? current?.candidateID,
              let occurrenceIDValue = liveResolution?.occurrenceID ?? current?.occurrenceID else {
            throw FilmPlaybackError(code: "MEDIA_UNAVAILABLE")
        }
        let occurrenceID = parameters["occurrenceId"]?.filmText ?? occurrenceIDValue
        let wholeItem = parameters["wholeItem"] == .bool(true)
        let paused = mediaState.paused
        do {
            let blocked = try await transport.call("play.block", parameters: .object([
                "sessionId": .string(sessionID.uuidString.lowercased()),
                "occurrenceId": .string(occurrenceID),
                "wholeItem": .bool(wholeItem),
            ]))
            guard playbackTask == owner, !Task.isCancelled else { throw CancellationError() }
            try await stopMedia(reportProgress: false)
            guard playbackTask == owner, !Task.isCancelled else { throw CancellationError() }
            guard let rawSnapshot = blocked.filmObject?["snapshot"] else { throw FilmPlaybackError.invalidResponse }
            let blockedSnapshot = try FilmPlaybackSnapshot(value: rawSnapshot)
            guard blockedSnapshot.sessionID == sessionID else { throw FilmPlaybackError.invalidResponse }
            accept(blockedSnapshot, reconcileMedia: false)
            playbackPreferences?.notifyLibraryMutated()
            let snapshot = try await resolveAndPlayCore(action: "switch", parameters: [
                "failedCandidateId": .string(candidateID),
                "paused": .bool(paused),
            ], sessionID: sessionID, owner: owner)
            guard playbackTask == owner, !Task.isCancelled else { throw CancellationError() }
            return snapshot
        } catch {
            if playbackTask == owner, mediaStopped, !FilmPlaybackError.isCancelled(error) {
                actionError = FilmPlaybackError.from(error); nativeStatus = .failed
            }
            throw error
        }
    }

    private func callCommand(_ action: String, fields: RuntimeObject, sessionID: UUID) async throws -> FilmPlaybackSnapshot {
        var fields = fields
        fields["sessionId"] = .string(sessionID.uuidString.lowercased()); fields["action"] = .string(action)
        let value = try FilmPlaybackSnapshot(value: await transport.call("session.command", parameters: .object(fields)))
        guard value.sessionID == sessionID else { throw FilmPlaybackError.invalidResponse }
        return value
    }

    public func inspectSource(sourceID: String, refresh: Bool = false) async throws -> FilmSourceInspectResult {
        guard let sessionID = allocatedSessionID, hasActivePlaybackSession else {
            throw FilmPlaybackError(code: "SESSION_NOT_FOUND")
        }
        try Task.checkCancellation()
        let fields: RuntimeObject = [
            "sessionId": .string(sessionID.uuidString.lowercased()),
            "sourceId": .string(sourceID),
            "refresh": .bool(refresh),
        ]
        let value = try await transport.call("browse.inspect", parameters: .object(fields))
        try Task.checkCancellation()
        let result = try FilmSourceInspectResult(value: value)
        guard result.sessionID == sessionID else { throw FilmPlaybackError.invalidResponse }
        return result
    }

    public func commitBrowseSource(sourceID: String, lineID: String? = nil, season: Int? = nil) async throws {
        guard let sessionID = allocatedSessionID, hasActivePlaybackSession else {
            throw FilmPlaybackError(code: "SESSION_NOT_FOUND")
        }
        try Task.checkCancellation()
        var fields: RuntimeObject = [
            "sourceId": .string(sourceID),
        ]
        if let lineID, !lineID.isEmpty {
            fields["lineId"] = .string(lineID)
        }
        if let season {
            fields["season"] = .number(Double(season))
        }
        clearPurePrewarm(resetSessionLatch: false)
        initialPrewarmConsumedSessionID = sessionID
        let next = try await callCommand("browse.source", fields: fields, sessionID: sessionID)
        try Task.checkCancellation()
        guard allocatedSessionID == sessionID, !closed || retained else {
            throw FilmPlaybackError(code: "CANCELLED")
        }
        accept(next, reconcileMedia: false)
    }

    @discardableResult
    public func selectItem(_ itemID: String) -> Task<Void, Never>? {
        desiredPlaying = true
        userInitiatedPlayback = true
        acknowledgedErrorTokens.removeAll()
        let direct = (snapshot?.directory.items ?? []).first(where: { $0.id == itemID })?.direct
            ?? (snapshot?.directory.rawItems ?? []).first(where: { $0.id == itemID })?.direct
        if !runtimeClosed,
           let resolution = liveResolution,
           media.isCurrent(sessionID: resolution.sessionID, occurrenceID: resolution.occurrenceID),
           direct == nil,
           resolution.mode == "smart",
           let resolvedCurrent = resolution.snapshot.current,
           snapshot?.sourceMenu.selectedID == resolution.snapshot.sourceMenu.selectedID,
           snapshot?.lineMenu.selectedID == resolution.snapshot.lineMenu.selectedID,
           snapshot?.current?.occurrenceID == resolution.occurrenceID,
           snapshot?.current?.candidateID == resolution.candidateID,
           matchesCurrentEpisode(itemID: itemID, resolvedCurrent: resolvedCurrent) {
            activatePlayback()
            return nil
        }
        var fields: RuntimeObject = ["itemId": .string(itemID)]
        if let direct {
            fields["direct"] = .object(direct)
        }
        return send("select.item", parameters: fields)
    }

    private func matchesCurrentEpisode(itemID: String, resolvedCurrent: FilmPlayerCurrent) -> Bool {
        if snapshot?.directory.items.contains(where: { $0.id == itemID && $0.active }) == true {
            return true
        }
        if itemID.hasPrefix("ep:") {
            let values = itemID.dropFirst(3).split(separator: ":").compactMap { Int($0) }
            guard values.count >= 2 else { return false }
            guard resolvedCurrent.season == values[0], resolvedCurrent.episode == values[1] else { return false }
            if values.count > 2, let global = resolvedCurrent.globalEpisode {
                return global == values[2]
            }
            return true
        }
        if itemID.hasPrefix("smart:") {
            let values = itemID.dropFirst(6).split(separator: ":").compactMap { Int($0) }
            guard values.count == 2 else { return false }
            return resolvedCurrent.season == values[0] && resolvedCurrent.episode == values[1]
        }
        return false
    }

    @discardableResult
    public func command(_ action: String, parameters: RuntimeObject = [:]) -> Task<Void, Never>? {
        acknowledgedErrorTokens.removeAll()
        if action == "media.retry", snapshot?.player.canRetry != true { return nil }
        actionError = nil
        return send(action, parameters: parameters)
    }

    private static let resolveActions: Set<String> = [
        "play", "select.item", "pan", "quality", "switch", "undo_switch", "next", "previous", "media.retry",
    ]
}

@MainActor
extension FilmPlaybackModel {
    func resumePlaybackTask(_ task: Task<FilmPlaybackSnapshot, Error>) async throws -> FilmPlaybackSnapshot {
        try await task.value
    }

    private func resolveAndPlayCore(action: String, parameters: RuntimeObject, sessionID: UUID,
                                    owner: Task<FilmPlaybackSnapshot, Error>, overrideStartPosition: Double? = nil,
                                    recovery: CommittedRecoveryContext? = nil) async throws -> FilmPlaybackSnapshot {
        var fields = parameters
        let requestedPaused: Bool
        if case .bool(let paused)? = fields["paused"] { requestedPaused = paused }
        else { requestedPaused = false }
        fields["paused"] = .bool(requestedPaused)
        if let playbackPreferences, playbackPreferences.preferences == nil {
            try await playbackPreferences.reloadPreferences()
            try Task.checkCancellation()
            guard self.allocatedSessionID == sessionID, self.playbackTask == owner,
                  !Task.isCancelled else { throw CancellationError() }
        }
        var resolveAction = action
        var resolveParameters = fields
        var previousResolution = liveResolution
        var lastMediaError: Error?
        var didRetryExpired = false
        let cacheEntityID = activeVideoCacheEntityID ?? media.activeVideoCacheEntityID(for: self)
        let liveCacheURL = cacheEntityID.flatMap { videoProxy.currentURL(forEntityID: $0) }
        let cacheRouteIsHealthy = cacheEntityID.map {
            !videoCache.isUpstreamExpired(entityID: $0) && liveCacheURL != nil
        } ?? true
        if action == "retry", let recovery, !recovery.runtimeRebind,
           recovery.original.sessionID == sessionID,
           !(usesNodeLoopbackStream && needsRecoveryOnResume), cacheRouteIsHealthy,
           !["HTTP_401", "HTTP_403", "HTTP_410", "MEDIA_HTTP_UNAUTHORIZED", "MEDIA_HTTP_EXPIRED",
             "MEDIA_URL_EXPIRED", "MEDIA_RESOURCE_REVOKED", "MEDIA_READ_REVOKED", "URL_EXPIRED", "UPSTREAM_EXPIRED", "MEDIA_UPSTREAM_EXPIRED"].contains(recovery.triggerCode ?? ""),
           let prior = liveResolution, prior.occurrenceID == recovery.original.occurrenceID,
           let committed = lastCommittedInputs, committed.occurrenceID == prior.occurrenceID {
            let position = recovery.position
            let positionedInputs = try committed.inputs.map { prepared in
                let input = prepared.input
                let url = cacheEntityID.map { _ in Self.isLoopbackURL(input.url) ? (liveCacheURL ?? input.url) : input.url } ?? input.url
                return FilmPreparedVideoInput(input: try PlaybackVideoInput(resourceID: input.resourceID, url: url, title: input.title,
                    format: input.format, startPosition: position, decryption: input.decryption,
                    requestContext: input.requestContext), displayURL: prepared.displayURL)
            }
            do {
                let receive: @MainActor (FilmMediaEvent) -> Void = { [weak self] event in
                    self?.receiveMedia(event, resolution: prior)
                }
                committingResolution = prior
                defer {
                    if committingResolution?.sessionID == prior.sessionID,
                       committingResolution?.occurrenceID == prior.occurrenceID { committingResolution = nil }
                }
                nativeStatus = .preparing
                try await media.play(prior, inputs: positionedInputs, paused: recovery.paused, model: self,
                                     preservePosition: false, receive: receive)
                try Task.checkCancellation()
                guard self.playbackTask == owner, self.hasActivePlaybackSession,
                      media.isCurrent(sessionID: sessionID, occurrenceID: prior.occurrenceID) else { throw CancellationError() }
                liveResolution = prior
                lastCommittedInputs = (prior.occurrenceID, positionedInputs)
                activeVideoCacheEntityID = media.activeVideoCacheEntityID(for: self)
                backgroundPaused = false
                needsRecoveryOnResume = false
                mediaStopped = false
                if let state = media.state(sessionID: sessionID, occurrenceID: prior.occurrenceID) { mediaState = state }
                nativeStatus = mediaState.paused ? .paused : .playing
                if let entityID = activeVideoCacheEntityID { await videoCache.resumePrefetchIfNeeded(entityID: entityID) }
                return self.snapshot ?? prior.snapshot
            } catch {
                guard !FilmPlaybackError.isCancelled(error), self.playbackTask == owner,
                      self.hasActivePlaybackSession, !Task.isCancelled else { throw error }
            }
        }

        while true {
            let allowsAutoSwitch = recovery == nil && resolveAction != "retry" && resolveAction != "undo_switch"
            var prefetchedResolution: FilmPlayResolution?
            var inflightPrewarm: (target: PrewarmTarget, task: Task<FilmPlayResolution, Error>)?
            if resolveAction == "play", !didRetryExpired,
               let target = prewarmedResolution?.target,
               matchesPrewarmTarget(target, resolveAction: resolveAction, resolveParameters: resolveParameters,
                                    didRetryExpired: didRetryExpired),
               let cached = prewarmedResolution, cached.resolvedAt.duration(to: .now) <= .seconds(180),
               snapshot?.current?.occurrenceID == cached.resolution.occurrenceID {
                prewarmedResolution = nil
                    prefetchedResolution = cached.resolution
            } else if resolveAction == "play", !didRetryExpired,
                      let inflight = prewarmTask,
                      matchesPrewarmTarget(inflight.target, resolveAction: resolveAction,
                                           resolveParameters: resolveParameters, didRetryExpired: didRetryExpired) {
                inflightPrewarm = inflight
            } else {
                clearPurePrewarm()
            }
            var request = resolveParameters
            request["sessionId"] = .string(sessionID.uuidString.lowercased())
            request["action"] = .string(resolveAction)
            if resolveAction == "direct" { request["mode"] = .string("direct") }
            else if request["mode"] == nil,
                    resolveAction != "play" || request["season"] != nil || request["episode"] != nil {
                request["mode"] = .string("smart")
            }
            // A hot Node session can keep its UUID across rebind. Do not promote
            // a suspended occurrence after route revocation or native failure.
            let rebuildingRoute = resolveAction == "play" && needsRecoveryOnResume &&
                liveResolution?.sessionID == sessionID && snapshot?.current?.occurrenceID == liveResolution?.occurrenceID
            request["paused"] = .bool(!desiredPlaying || rebuildingRoute)
            do {
                if prefetchedResolution == nil, let inflightPrewarm {
                    do {
                        let resolution = try await inflightPrewarm.task.value
                        if matchesPrewarmTarget(inflightPrewarm.target, resolveAction: resolveAction,
                                                resolveParameters: resolveParameters, didRetryExpired: didRetryExpired) {
                            prefetchedResolution = resolution
                            if prewarmTask?.target == inflightPrewarm.target { prewarmTask = nil }
                            if prewarmedResolution?.target == inflightPrewarm.target { prewarmedResolution = nil }
                        }
                    } catch {
                        if prewarmTask?.target == inflightPrewarm.target { prewarmTask = nil }
                        if prewarmedResolution?.target == inflightPrewarm.target { prewarmedResolution = nil }
                        if Task.isCancelled || self.playbackTask != owner { throw error }
                    }
                }
                let resolution: FilmPlayResolution
                if let prefetchedResolution {
                    resolution = prefetchedResolution
                } else {
                    panAccounts?.verifyIfNeeded(request["pan"]?.filmText ?? snapshot?.current?.provider ?? snapshot?.player.activePan)
                    let value = try await transport.call("play.resolve", parameters: .object(request))
                    resolution = try FilmPlayResolution(value: value)
                }
                try Task.checkCancellation()
                guard self.hasActivePlaybackSession, self.allocatedSessionID == sessionID,
                      self.playbackTask == owner, resolution.sessionID == sessionID else { throw CancellationError() }
                if let recovery, !isSameCommittedFile(recovery.original, resolution, runtimeRebind: recovery.runtimeRebind) {
                    throw FilmPlaybackError(code: "MEDIA_URL_EXPIRED")
                }
                let canAutoSwitch = allowsAutoSwitch && resolution.canAutoSwitch
                accept(resolution.snapshot, reconcileMedia: false)
                actionError = nil

                guard let current = resolution.snapshot.current,
                      current.occurrenceID == resolution.occurrenceID,
                      current.candidateID == resolution.candidateID else {
                    throw FilmPlaybackError.invalidResponse
                }
                let paused = !desiredPlaying
                // Node promotes an existing prewarm in place. Keep its prepared native lease.
                if overrideStartPosition == nil, !paused, !needsRecoveryOnResume, liveResolution?.occurrenceID == resolution.occurrenceID,
                   media.isCurrent(sessionID: sessionID, occurrenceID: resolution.occurrenceID),
                   media.resume(sessionID: sessionID, userInitiated: true) {
                    liveResolution = resolution
                    return self.snapshot ?? resolution.snapshot
                }
                let cache: FilmPlayPayloadCache
                if let existing = shortVideoEpisodeCache { cache = existing }
                else {
                    cache = FilmPlayPayloadCache(sessionID: sessionID)
                    shortVideoEpisodeCache = cache
                }
                let payload: FilmPlayPayload
                if let overrideStartPosition {
                    payload = try FilmPlayPayload(value: resolution.play,
                        occurrenceID: resolution.occurrenceID,
                        title: resolution.sourceInfo["title"]?.filmText ?? resolution.snapshot.work.title,
                        position: overrideStartPosition, paused: paused)
                } else if let cached = cache.payload(for: resolution.occurrenceID) { payload = cached }
                else {
                    payload = try FilmPlayPayload(value: resolution.play,
                        occurrenceID: resolution.occurrenceID,
                        title: resolution.sourceInfo["title"]?.filmText ?? resolution.snapshot.work.title,
                        position: resolution.resumePosition, paused: paused)
                    cache.insert(payload, for: resolution.occurrenceID)
                }
                let inputs: [FilmPreparedVideoInput]
                do {
                    inputs = try await playbackInputs(for: payload, routeKey: resolution.routeKey,
                        probeMeta: resolution.probeMeta, activateWindow: false,
                        allowReuseActiveEntity: recovery == nil && resolveAction != "retry"
                            && !needsRecoveryOnResume && media.canReuseLivePlayback(for: self))
                } catch {
                    guard !FilmPlaybackError.isCancelled(error), self.allocatedSessionID == sessionID,
                          self.playbackTask == owner, !Task.isCancelled else { throw error }
                    if canAutoSwitch, resolution.mode == "smart", let status = actualFailureStatus(error) {
                        lastMediaError = error
                        previousResolution = resolution
                        resolveAction = "switch"
                        resolveParameters = ["failedCandidateId": .string(resolution.candidateID),
                            "failureCode": .string("HTTP_\(status)"), "failureStatus": .number(Double(status)),
                            "paused": .bool(requestedPaused)]
                        if let routeKey = resolution.routeKey { resolveParameters["routeKey"] = .string(routeKey) }
                        continue
                    }
                    throw error
                }
                let preservePosition = overrideStartPosition == nil && !paused && !needsRecoveryOnResume &&
                    preservesPosition(from: previousResolution, to: resolution) && preservesPosition(from: liveResolution, to: resolution)
                let receive: @MainActor (FilmMediaEvent) -> Void = { [weak self] event in
                    self?.receiveMedia(event, resolution: resolution)
                }
                committingResolution = resolution
                defer { if committingResolution?.sessionID == resolution.sessionID, committingResolution?.occurrenceID == resolution.occurrenceID { committingResolution = nil } }
                var didPromoteWarmSlot = false
                if self.snapshot?.player.shortVideo == true, (action == "next" || action == "previous"),
                   let coordinator = try? ensureShortVideoPreloadCoordinator(sessionID: sessionID),
                   coordinator.hasWarmSlot(resolution.occurrenceID) {
                    do {
                        didPromoteWarmSlot = try await coordinator.promote(
                            resolution.occurrenceID,
                            paused: paused,
                            previousOffset: action == "next" ? -1 : 1,
                            receive: receive
                        )
                    } catch {
                        onShortVideoTransitionReset?()
                        if FilmPlaybackError.isCancelled(error) || Task.isCancelled { throw error }
                        cache.invalidate(occurrenceID: resolution.occurrenceID)
                    }
                }
                if !didPromoteWarmSlot {
                    onShortVideoTransitionReset?()
                    let reusedEntity = inputs.count == 1 && recovery == nil && resolveAction != "retry" && !needsRecoveryOnResume
                        && media.canReuseLivePlayback(for: self)
                        && media.adoptSameEntityPlayback(
                            sessionID: resolution.sessionID, occurrenceID: resolution.occurrenceID,
                            input: inputs[0], model: self, receive: receive)
                    if !reusedEntity {
                        nativeStatus = .preparing
                        do {
                            try await media.play(resolution, inputs: inputs, paused: paused, model: self,
                                                 preservePosition: preservePosition, receive: receive)
                        } catch {
                        guard !FilmPlaybackError.isCancelled(error), self.allocatedSessionID == sessionID,
                              self.playbackTask == owner, !Task.isCancelled else { throw error }
                        if canAutoSwitch, resolution.mode == "smart", let status = actualFailureStatus(error) {
                            lastMediaError = error
                            previousResolution = resolution
                            nativeStatus = nil
                            resolveAction = "switch"
                            resolveParameters = ["failedCandidateId": .string(resolution.candidateID),
                                "failureCode": .string("HTTP_\(status)"), "failureStatus": .number(Double(status)),
                                "paused": .bool(requestedPaused)]
                            if let routeKey = resolution.routeKey { resolveParameters["routeKey"] = .string(routeKey) }
                            continue
                        }
                        if recovery == nil, resolveAction != "retry", resolveAction != "undo_switch", isExpiredMediaError(error) {
                            cache.invalidate(occurrenceID: resolution.occurrenceID)
                            if !didRetryExpired {
                                didRetryExpired = true
                                previousResolution = resolution
                                continue
                            }
                        }
                        guard canAutoSwitch, resolution.mode == "smart" else { throw error }
                        lastMediaError = error
                        previousResolution = resolution
                        nativeStatus = nil
                        resolveAction = "switch"
                        resolveParameters = ["failedCandidateId": .string(resolution.candidateID),
                                             "failureCode": .string(FilmPlaybackError.from(error).code),
                                             "paused": .bool(requestedPaused)]
                        if let routeKey = resolution.routeKey { resolveParameters["routeKey"] = .string(routeKey) }
                        if let status = actualFailureStatus(error) { resolveParameters["failureStatus"] = .number(Double(status)) }
                        continue
                        }
                    }
                }
                guard self.hasActivePlaybackSession, self.allocatedSessionID == sessionID, self.playbackTask == owner, !Task.isCancelled,
                      media.isCurrent(sessionID: sessionID, occurrenceID: resolution.occurrenceID) else {
                    throw CancellationError()
                }
                if desiredPlaying, paused { _ = media.resume(sessionID: sessionID, userInitiated: true) }
                if !desiredPlaying, !paused { _ = media.pause(sessionID: sessionID) }
                liveResolution = resolution
                lastCommittedInputs = (resolution.occurrenceID, inputs)
                if let committedEntityID = media.activeVideoCacheEntityID(for: self) {
                    activeVideoCacheEntityID = committedEntityID
                } else {
                    clearActiveVideoCacheEntity()
                }
                backgroundPaused = false
                needsRecoveryOnResume = false
                endBackgroundTransitionTask()
                if snapshot?.player.shortVideo == true, !didPromoteWarmSlot {
                    try? await shortVideoPreloadCoordinator?.releaseOutsideWindow(keeping: [])
                }
                mediaStopped = false
                if let state = media.state(sessionID: sessionID, occurrenceID: resolution.occurrenceID) {
                    _ = confirmProgressIfReady(state)
                    mediaState = state
                }
                nativeStatus = mediaState.paused ? .paused : .playing
                mediaStore.notifyChange()
                considerShortVideoPrewarm(mediaState, resolution: resolution)
                if reportsUserProgress && !mediaState.paused { await reportProgressWithFeedback() }
                return self.snapshot ?? resolution.snapshot
            } catch {
                if restoreMissingSession(error, id: sessionID) { throw CancellationError() }
                if runtimeClosed && isSilentRuntimeRecoveryError(error) { throw CancellationError() }
                if FilmPlaybackError.isCancelled(error) || FilmPlaybackError.isStaleSession(error) {
                    if self.playbackTask == owner {
                        if activeVideoCacheEntityID != media.activeVideoCacheEntityID(for: self) {
                            clearActiveVideoCacheEntity()
                        }
                        if liveResolution == nil {
                            mediaState = FilmMediaState()
                            nativeStatus = nil
                        }
                    }
                    throw error
                }
                let resolvedError = contextualError(error, action: action, isRecovery: recovery != nil)
                let finalError = (resolvedError.code == "NO_MATCH" || resolvedError.code == "MEDIA_UNAVAILABLE") && lastMediaError != nil
                    ? FilmPlaybackError.from(lastMediaError!) : resolvedError
                guard self.hasActivePlaybackSession, self.allocatedSessionID == sessionID,
                      self.playbackTask == owner, !Task.isCancelled else { throw CancellationError() }
                let donorStillPlaying = !backgroundPaused && !needsRecoveryOnResume &&
                    nativeStatus != .ended && nativeStatus != .failed &&
                    (liveResolution.map {
                        $0.sessionID == sessionID && media.isCurrent(sessionID: $0.sessionID, occurrenceID: $0.occurrenceID)
                    } ?? false)
                if action == "switch", donorStillPlaying, handleSwitchNoMatch(resolvedError) { throw resolvedError }
                actionError = finalError
                if activeVideoCacheEntityID != media.activeVideoCacheEntityID(for: self) || !donorStillPlaying {
                    clearActiveVideoCacheEntity()
                }
                endBackgroundTransitionTask()
                if !donorStillPlaying {
                    if let nativeMediaSessionID { finishBackgroundPlayback(sessionID: nativeMediaSessionID) }
                    nativeStatus = finalError.code == "NO_MATCH" || finalError.code == "NO_VIDEO_SOURCES" ? nil : .failed
                }
                throw finalError
            }
        }
    }

    private func isExpiredMediaError(_ error: Error) -> Bool {
        let code = FilmPlaybackError.from(error).code
        return ["MEDIA_HTTP_UNAUTHORIZED", "MEDIA_HTTP_EXPIRED", "MEDIA_RESOURCE_REVOKED", "MEDIA_READ_REVOKED", "HTTP_401", "HTTP_403", "HTTP_410"].contains(code)
    }

    private func preservesPosition(from current: FilmPlayResolution?, to resolution: FilmPlayResolution) -> Bool {
        guard let current, current.sessionID == resolution.sessionID else { return false }
        if current.snapshot.targetID != resolution.snapshot.targetID { return false }
        if current.snapshot.work.kind == .movie && resolution.snapshot.work.kind == .movie { return true }
        if let before = current.snapshot.current?.globalEpisode,
           let after = resolution.snapshot.current?.globalEpisode { return before == after }
        if let beforeSeason = current.snapshot.current?.season,
           let beforeEpisode = current.snapshot.current?.episode,
           let afterSeason = resolution.snapshot.current?.season,
           let afterEpisode = resolution.snapshot.current?.episode {
            return beforeSeason == afterSeason && beforeEpisode == afterEpisode
        }
        return current.candidateID == resolution.candidateID
    }

    private func actualFailureStatus(_ error: Error) -> Int? {
        if let status = error as? FilmVideoDiskCache.UpstreamStatusError,
           [401, 403, 410].contains(status.statusCode) { return status.statusCode }
        switch FilmPlaybackError.from(error).code {
        case "HTTP_401": return 401
        case "HTTP_403": return 403
        case "HTTP_410": return 410
        default: return nil
        }
    }

    private func reportProgressWithFeedback(ended: Bool = false) async {
        do { try await reportProgress(force: true, ended: ended) }
        catch { if !FilmPlaybackError.isCancelled(error), !FilmPlaybackError.isStaleSession(error) { actionError = FilmPlaybackError.from(error) } }
    }

    private func clearBackgroundAudioOnly() {
        if isBackgroundAudioOnlyActive {
            isBackgroundAudioOnlyActive = false
            media.clearBackgroundAudioOnlyPolicy()
        }
    }

    private func finishBackgroundPlayback(sessionID: UUID) {
        clearBackgroundAudioOnly()
        endBackgroundTransitionTask()
        media.deactivateAudioIfEnded(sessionID: sessionID)
    }

    func finishShortVideoAutoAdvance() {
        if let sessionID = nativeMediaSessionID { finishBackgroundPlayback(sessionID: sessionID) }
        else { endBackgroundTransitionTask() }
    }

    private func receiveMedia(_ event: FilmMediaEvent, resolution: FilmPlayResolution) {
        func matches(_ value: FilmPlayResolution?) -> Bool {
            value?.sessionID == resolution.sessionID && value?.occurrenceID == resolution.occurrenceID
        }
        guard matches(liveResolution) || matches(committingResolution) else { return }
        switch event {
        case .state(let state):
            guard state.sessionID == resolution.sessionID, state.occurrenceID == resolution.occurrenceID else { return }
            let justConfirmed = confirmProgressIfReady(state)
            mediaState = state
            if activeVideoCacheEntityID == nil, matches(liveResolution),
               media.isCurrent(sessionID: resolution.sessionID, occurrenceID: resolution.occurrenceID) {
                activeVideoCacheEntityID = media.activeVideoCacheEntityID(for: self)
            }
            if state.failed { nativeStatus = .failed } else if nativeStatus != .failed { nativeStatus = state.buffering ? .buffering : state.paused ? .paused : .playing }
            if matches(liveResolution), reportsUserProgress { queueProgress(state, force: justConfirmed) }
            considerShortVideoPrewarm(state, resolution: resolution)
        case .started(let occurrenceID):
            guard occurrenceID == resolution.occurrenceID else { return }
            let justConfirmed = confirmProgressIfReady(mediaState)
            guard desiredPlaying, !mediaState.paused else { return }
            nativeStatus = mediaState.paused ? .paused : .playing
            if justConfirmed { mediaStore.notifyChange() }
            Task { [weak self] in
                guard let self, self.reportsUserProgress else { return }
                await self.reportProgressWithFeedback()
            }
        case .externalIntentChanged(let occurrenceID, let playing):
            guard occurrenceID == resolution.occurrenceID, matches(liveResolution) else { return }
            desiredPlaying = playing
            if !playing { endBackgroundTransitionTask() }
        case .stopped(let occurrenceID):
            guard occurrenceID == resolution.occurrenceID, matches(liveResolution),
                  committingResolution == nil, stoppingMedia == nil else { return }
            clearBackgroundAudioOnly()
            endBackgroundTransitionTask()
            desiredPlaying = false
            backgroundPaused = false
            liveResolution = nil
            clearActiveVideoCacheEntity()
            mediaState = FilmMediaState()
            nativeStatus = nil
            mediaStopped = true
            hasCommittedMedia = false
        case .pictureInPictureClosedInBackground(let occurrenceID):
            guard occurrenceID == resolution.occurrenceID, !closed, !isRestoringPictureInPictureUI, isApplicationInBackground else { return }
            Task { [weak self] in
                guard let self, !self.closed, self.isApplicationInBackground,
                      self.liveResolution?.occurrenceID == occurrenceID else { return }
                await self.pauseForBackgroundTransition()
            }
        case .failed(let occurrenceID, let error):
            guard occurrenceID == resolution.occurrenceID else { return }
            guard !FilmPlaybackError.isCancelled(error) else { return }
            guard matches(liveResolution), !closed || retained, playerExitTask == nil || hasSystemOwner else { return }
            if backgroundPaused && !desiredPlaying { needsRecoveryOnResume = true; return }
            if runtimeClosed || recoveryTask != nil {
                // A direct stream can fail before the new Node session is ready.
                // The recovering owner consumes this intent only while still playing.
                needsRecoveryOnResume = true
                return
            }
            let failureCode = FilmPlaybackError.from(error).code
            if failureCode == "MEDIA_URL_EXPIRED" {
                desiredPlaying = false
                actionError = error
                nativeStatus = .failed
                mediaStopped = media.isLocallyDrained(for: self)
                clearActiveVideoCacheEntity()
                finishBackgroundPlayback(sessionID: resolution.sessionID)
                if reportsUserProgress {
                    Task { [weak self] in await self?.reportProgressWithFeedback() }
                }
                return
            }
            if failureCode == "MEDIA_OUTPUT_FAILED" || failureCode == "MEDIA_RELEASE_FAILED" ||
                failureCode.hasPrefix("PICTURE_IN_PICTURE_") {
                actionError = error
                nativeStatus = .failed
                finishBackgroundPlayback(sessionID: resolution.sessionID)
                return
            }
            nativeStatus = .failed
            Task { [weak self] in
                guard let self, self.reportsUserProgress else { return }
                await self.reportProgressWithFeedback()
            }
            guard hasActivePlaybackSession, userInitiatedPlayback else {
                finishBackgroundPlayback(sessionID: resolution.sessionID)
                return
            }
            if isApplicationInBackground && (hasSystemOwner || isBackgroundAudioOnlyActive) { beginBackgroundTransitionTask() }
            if !retryCommittedPlayback(position: mediaState.position, paused: !desiredPlaying, error: error), playbackTask == nil {
                finishBackgroundPlayback(sessionID: resolution.sessionID)
            }

        case .seekFailed(let occurrenceID, let error):
            progressReporter.clearPendingUserSeek()
            guard occurrenceID == resolution.occurrenceID, matches(liveResolution),
                  !FilmPlaybackError.isCancelled(error) else { return }
            if !desiredPlaying, pendingPausedSeekPosition != nil {
                replacePausedStream()
            } else {
                actionError = error
            }
        case .ended(let occurrenceID):
            guard occurrenceID == resolution.occurrenceID else { return }
            nativeStatus = .ended
            guard desiredPlaying else {
                clearActiveVideoCacheEntity()
                finishBackgroundPlayback(sessionID: resolution.sessionID)
                return
            }
            Task { [weak self] in
                guard let self, self.reportsUserProgress else { return }
                await self.reportProgressWithFeedback(ended: true)
            }
            if snapshot?.player.canNext == true {
                if snapshot?.player.shortVideo != true || onShortVideoAutoAdvanceRequested?() != true {
                    if isApplicationInBackground && (hasSystemOwner || isBackgroundAudioOnlyActive) { beginBackgroundTransitionTask() }
                    if enqueueAction("next", parameters: [:], ui: false) == nil {
                        clearActiveVideoCacheEntity()
                        finishBackgroundPlayback(sessionID: resolution.sessionID)
                    }
                }
            } else {
                clearActiveVideoCacheEntity()
                finishBackgroundPlayback(sessionID: resolution.sessionID)
            }
        case .systemOwnerEnded:
            guard closed, retained, retainedMediaReleaseTask == nil else { return }
            retained = false
            desiredPlaying = false
            pendingPausedSeekPosition = nil
            pendingOpenActionTask?.cancel()
            recoveryTask?.cancel()
            cancelPlaybackAdmission()
            queuedCommands.removeAll { $0.mediaIntent }
            endBackgroundTransitionTask()
            retainedMediaReleaseTask = Task { [self] in
                defer { retainedMediaReleaseTask = nil }
                _ = await playbackTask?.result
                await commandWorker?.value
                await recoveryTask?.value
                guard closed, !retained else { return }
                await closeSession()
            }
        }
    }

    func stopMedia(reportProgress: Bool) async throws {
        progressReporter.clearPendingUserSeek()
        clearSwitchFeedback()
        clearBackgroundAudioOnly()
        pendingPausedSeekPosition = nil
        releaseBackgroundPause()
        endBackgroundTransitionTask()
        var failure: Error?
        if reportProgress && reportsUserProgress {
            do { try await flushProgress() } catch { failure = error }
        }
        do { try await media.stop(for: self) }
        catch { if failure == nil { failure = error } }
        await clearShortVideoSessionCache()
        if media.isLocallyDrained(for: self) {
            progressReporter.reset()
            liveResolution = nil
            clearActiveVideoCacheEntity()
            mediaState = FilmMediaState()
            nativeStatus = nil
        }
        needsRecoveryOnResume = false
        mediaStopped = media.isLocallyDrained(for: self)
        await chapterModel.drain()
        if let failure { throw failure }
    }

    public func previewSelectItem(_ itemID: String) {
        pendingPausedSeekPosition = nil
        guard canSelectFromPresentation, let directory = presentation?.directory,
              let item = directory.items.first(where: { $0.id == itemID })
                ?? directory.rawItems.first(where: { $0.id == itemID }) else { return }
        if !hasSystemOwner {
            if prewarmTask?.target.selectedItemID != itemID || prewarmedResolution?.target.selectedItemID != itemID {
                clearPurePrewarm(resetSessionLatch: false)
                initialPrewarmConsumedSessionID = allocatedSessionID
            }
            userInitiatedPlayback = false
        }
        actionError = nil
        var fields: RuntimeObject = ["itemId": .string(itemID)]
        if let direct = item.direct { fields["direct"] = .object(direct) }
        // Bypass select.item's player resolve path. accept() prepares the new idle intent.
        enqueue(.init(action: "select.item", parameters: fields, key: "browse.selection", mediaIntent: false, ui: true))
    }

    public func enterShortVideoAndPlay() {
        startSelection(shortVideo: true)
    }

    public func playSelection() {
        startSelection(shortVideo: false)
    }

    private func startSelection(shortVideo: Bool) {
        clearSwitchFeedback()
        desiredPlaying = true
        userInitiatedPlayback = true
        pendingPausedSeekPosition = nil
        requestedShortVideoMode = shortVideo
        cancelShortVideoPrewarm()
        playbackTask?.cancel()
        playbackTask = nil
        let pending = shortVideo || snapshot?.player.shortVideo == true
            ? command("shortvideo", parameters: ["enabled": .bool(shortVideo)]) : commandWorker
        Task { [weak self] in
            await self?.playerExitTask?.value
            await pending?.value
            guard let self, !self.closed, !self.suspended, self.userInitiatedPlayback else { return }
            if let item = self.activeDisplayItem, !item.active, self.presentation?.directory.selectedSeason != nil {
                self.selectItem(item.id)
            } else {
                self.activatePlayback()
            }
        }
    }

    public func pausePlayback() {
        endBackgroundTransitionTask()
        desiredPlaying = false
        if let resolution = liveResolution ?? committingResolution,
           media.isCurrent(sessionID: resolution.sessionID, occurrenceID: resolution.occurrenceID) {
            _ = media.pause(sessionID: resolution.sessionID)
        }
    }

    public func activatePlayback() {
        pendingPausedSeekPosition = nil
        pendingOpenActionTask?.cancel()
        desiredPlaying = true
        userInitiatedPlayback = true
        if playerExitTask != nil || runtimeClosed || recoveryTask != nil || foregroundCheck != nil {
            pendingOpenActionTask = Task { [weak self] in
                guard let self else { return }
                await self.playerExitTask?.value
                await self.ensureSessionReadyForRestore()
                guard !Task.isCancelled, self.hasActivePlaybackSession, self.desiredPlaying, !self.suspended else { return }
                self.resumeOrReplace()
            }
        } else {
            resumeOrReplace()
        }
    }

    @discardableResult
    private func retryCommittedPlayback(position: Double, paused: Bool, error: Error? = nil) -> Bool {
        guard let resolution = liveResolution, playbackTask == nil else { return false }
        let target = position.isFinite ? max(0, position) : 0
        let runtimeRebind = resolution.sessionID != allocatedSessionID
        let recovery = CommittedRecoveryContext(original: resolution, position: target, paused: paused,
            runtimeRebind: runtimeRebind, triggerCode: error.map { FilmPlaybackError.from($0).code })
        let action = runtimeRebind ? "play" : "media.retry"
        var parameters: RuntimeObject = ["paused": .bool(paused)]
        if action == "media.retry" { parameters["position"] = .number(target) }
        return launchMediaIntent(action, parameters: parameters, ui: false,
                                 overrideStartPosition: target, recovery: recovery) != nil
    }

    private func isSameCommittedFile(_ prior: FilmPlayResolution, _ refreshed: FilmPlayResolution,
                                     runtimeRebind: Bool) -> Bool {
        if prior.candidateID == refreshed.candidateID { return true }
        guard runtimeRebind,
              prior.snapshot.targetID == refreshed.snapshot.targetID,
              let oldCurrent = prior.snapshot.current, let newCurrent = refreshed.snapshot.current,
              prior.sourceInfo["sourceKey"] == refreshed.sourceInfo["sourceKey"],
              prior.sourceInfo["detailId"] == refreshed.sourceInfo["detailId"],
              prior.sourceInfo["lineId"] == refreshed.sourceInfo["lineId"],
              oldCurrent.season == newCurrent.season, oldCurrent.episode == newCurrent.episode,
              oldCurrent.globalEpisode == newCurrent.globalEpisode,
              let oldFile = oldCurrent.fileName ?? oldCurrent.path,
              let newFile = newCurrent.fileName ?? newCurrent.path else { return false }
        return oldFile == newFile
    }

    private func resumeOrReplace() {
        if let playbackTask, !playbackTask.isCancelled, liveResolution == nil || committingResolution != nil || needsRecoveryOnResume { return }
        if let resolution = liveResolution {
            releaseBackgroundPause()
            if needsRecoveryOnResume { retryCommittedPlayback(position: mediaState.position, paused: false) }
            else if !media.resume(sessionID: resolution.sessionID, userInitiated: true) {
                retryCommittedPlayback(position: mediaState.position, paused: false)
            }
            return
        }
        if let sessionID = mediaState.sessionID, let occurrenceID = mediaState.occurrenceID, media.isCurrent(sessionID: sessionID, occurrenceID: occurrenceID) {
            media.resume(sessionID: sessionID, userInitiated: true)
        } else if let preparing = committingResolution, media.isCurrent(sessionID: preparing.sessionID, occurrenceID: preparing.occurrenceID) {
            media.resume(sessionID: preparing.sessionID, userInitiated: true)
        } else if canStartPlayback { _ = send("play", parameters: ["paused": .bool(false)]) }
    }

    public func pauseOrResume() {
        guard !suspended else { return }
        if desiredPlaying || (liveResolution != nil && !mediaState.paused) {
            pausePlayback()
        } else {
            activatePlayback()
        }
    }

    private func considerShortVideoPrewarm(_ state: FilmMediaState, resolution: FilmPlayResolution) {
        guard !isBackgroundAudioOnlyActive else { return }
        guard snapshot?.player.shortVideo == true, !suspended, !runtimeClosed, resolution.sessionID == allocatedSessionID,
              snapshot?.current?.occurrenceID == resolution.occurrenceID,
              liveResolution?.occurrenceID == resolution.occurrenceID,
              state.occurrenceID == resolution.occurrenceID,
              shortVideoPrewarmTriggeredOccurrenceID != resolution.occurrenceID,
              !state.buffering, state.videoWidth > 0, state.duration > 0,
              state.bufferedPosition >= state.duration - 0.5 || state.bufferedPosition - state.position >= 15 else { return }
        scheduleShortVideoPrewarm(from: resolution, payload: shortVideoEpisodeCache?.payload(for: resolution.occurrenceID))
    }

    private func scheduleShortVideoPrewarm(from resolution: FilmPlayResolution, payload: FilmPlayPayload?) {
        guard !isBackgroundAudioOnlyActive else { return }
        cancelShortVideoPrewarm()
        shortVideoPrewarmTriggeredOccurrenceID = resolution.occurrenceID
        guard let coordinator = try? ensureShortVideoPreloadCoordinator(sessionID: resolution.sessionID) else { return }
        let sessionID = resolution.sessionID
        let anchorOccurrenceID = resolution.occurrenceID
        let fallbackTitle = resolution.sourceInfo["title"]?.filmText ?? resolution.snapshot.work.title
        shortVideoPrewarmTask = Task { @MainActor [weak self, weak coordinator] in
            guard let self, let coordinator,
                  self.allocatedSessionID == sessionID,
                  self.liveResolution?.occurrenceID == anchorOccurrenceID,
                  self.snapshot?.player.shortVideo == true else { return }
            await coordinator.prewarmNeighbors(
                from: resolution,
                fallbackTitle: fallbackTitle,
                model: self,
                isCurrentAnchor: { [weak self] in
                    self?.allocatedSessionID == sessionID &&
                    self?.liveResolution?.occurrenceID == anchorOccurrenceID &&
                    self?.snapshot?.player.shortVideo == true
                },
                onSlotReady: { [weak self] in
                    self?.mediaStore.notifyChange()
                }
            )
            if !Task.isCancelled && self.liveResolution?.occurrenceID == anchorOccurrenceID {
                self.shortVideoPrewarmTask = nil
            }
        }
    }

    private func ensureShortVideoPreloadCoordinator(sessionID: UUID) throws -> ShortVideoPreloadCoordinator {
        if let coordinator = shortVideoPreloadCoordinator {
            if coordinator.neighborProvider == nil {
                coordinator.neighborProvider = FilmShortVideoNeighborProvider(transport: transport)
            }
            return coordinator
        }
        let cache: FilmPlayPayloadCache
        if let existing = shortVideoEpisodeCache { cache = existing }
        else { cache = FilmPlayPayloadCache(sessionID: sessionID) }
        shortVideoEpisodeCache = cache
        let coordinator = ShortVideoPreloadCoordinator(
            cache: cache,
            media: media,
            neighborProvider: FilmShortVideoNeighborProvider(transport: transport)
        )
        shortVideoPreloadCoordinator = coordinator
        return coordinator
    }

    func shortVideoWarmSlot(offset: Int) -> PlaybackVideoLease.WarmSlot? {
        shortVideoPreloadCoordinator?.warmSlot(offset: offset)
    }

    var shortVideoControlIdentity: FilmPlayerControlIdentity? {
        guard let snapshot, let occurrence = snapshot.current?.occurrenceID else { return nil }
        return .init(sessionID: snapshot.sessionID, occurrenceID: occurrence)
    }

    var controlIdentity: FilmPlayerControlIdentity? {
        guard (!closed || retained), !suspended, let resolution = liveResolution,
              media.isCurrent(sessionID: resolution.sessionID, occurrenceID: resolution.occurrenceID) else { return nil }
        return .init(sessionID: resolution.sessionID, occurrenceID: resolution.occurrenceID)
    }

    public func seek(to value: Double) {
        guard value.isFinite, let identity = controlIdentity, mediaState.duration > 0 else { return }
        let target = min(mediaState.duration, max(0, value))
        guard !desiredPlaying else {
            let seekID = progressReporter.beginUserSeek()
            media.seek(sessionID: identity.sessionID, to: target) { [weak self] in
                Task { @MainActor in
                    guard let self, self.controlIdentity == identity,
                          self.progressReporter.confirmUserSeek(seekID, occurrenceID: identity.occurrenceID) else { return }
                    self.mediaStore.notifyChange()
                    self.queueProgress(self.mediaState, force: true)
                }
            }
            return
        }
        pendingPausedSeekPosition = target
        if needsRecoveryOnResume {
            replacePausedStream()
        } else if let foregroundCheck, usesNodeLoopbackStream || isUsingDiskCacheLoopback {
            pendingOpenActionTask?.cancel()
            pendingOpenActionTask = Task { [weak self] in
                await foregroundCheck.value
                guard let self, !Task.isCancelled, self.controlIdentity == identity,
                      let target = self.pendingPausedSeekPosition else { return }
                if self.needsRecoveryOnResume { self.replacePausedStream() }
                else { self.seekPausedNative(to: target, identity: identity) }
            }
        } else {
            seekPausedNative(to: target, identity: identity)
        }
    }

    private func seekPausedNative(to target: Double, identity: FilmPlayerControlIdentity) {
        let seekID = progressReporter.beginUserSeek()
        let accepted = media.seek(sessionID: identity.sessionID, to: target) { [weak self] in
            // The coordinator delivers completion before emitting seekFailed in the same turn.
            Task { @MainActor in
                guard let self, self.controlIdentity == identity, !self.needsRecoveryOnResume,
                      self.pendingPausedSeekPosition == target,
                      self.progressReporter.confirmUserSeek(seekID, occurrenceID: identity.occurrenceID) else { return }
                self.pendingPausedSeekPosition = nil
                self.mediaStore.notifyChange()
                self.queueProgress(self.mediaState, force: true)
            }
        }
        if !accepted { progressReporter.clearPendingUserSeek(); replacePausedStream() }
    }

    private func replacePausedStream() {
        guard pendingPausedSeekPosition != nil, !desiredPlaying else { return }
        needsRecoveryOnResume = true
        pendingOpenActionTask?.cancel()
        pendingOpenActionTask = Task { [weak self] in
            guard let self else { return }
            await self.ensureSessionReadyForRestore()
            guard !Task.isCancelled, let target = self.pendingPausedSeekPosition else { return }
            self.pendingPausedSeekPosition = nil
            guard !self.desiredPlaying, !self.suspended, self.hasActivePlaybackSession else { return }
            self.retryCommittedPlayback(position: target, paused: true)
        }
    }

    public func seekByStep(forward: Bool) {
        seek(to: (pendingPausedSeekPosition ?? mediaState.position) + (forward ? 1 : -1) * playerPreferences.seekStep)
    }
    public func setRate(_ value: Double) {
        guard value.isFinite, (0.5...actualEngine.maximumRate).contains(value), let identity = controlIdentity else { return }
        cancelTemporaryRate(); guard identity == controlIdentity else { return }
        media.setRate(sessionID: identity.sessionID, rate: value)
    }
    public func setVolume(_ value: Double, persist: Bool = true) {
        guard value.isFinite, let identity = controlIdentity else { return }
        media.setVolume(sessionID: identity.sessionID, volume: min(1, max(0, value)), persist: persist)
    }
    public func persistVolume() { media.persistVolume() }

    public func selectTrack(id: Int, kind: PlaybackVideoTrack.Kind) async throws {
        guard let identity = controlIdentity else { throw FilmPlaybackError(code: "MEDIA_UNAVAILABLE") }
        try await media.selectTrack(sessionID: identity.sessionID, id: id, kind: kind)
    }
    public func disableSubtitle() throws {
        guard let identity = controlIdentity else { throw FilmPlaybackError(code: "MEDIA_UNAVAILABLE") }
        try media.disableSubtitle(sessionID: identity.sessionID)
    }
    public var currentDiagnostics: PlaybackVideoDiagnostics? {
        guard let identity = controlIdentity else { return mediaState.diagnostics }
        return media.currentDiagnostics(sessionID: identity.sessionID) ?? mediaState.diagnostics
    }

    func playbackTime(_ value: Double) -> String {
        let seconds = value.isFinite && value >= 0 ? Int(min(value, Double(Int32.max))) : 0
        return seconds >= 3600 ? String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60) :
            String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

    // The media address is UI-only and deliberately absent from this debug projection.
    var statsRows: [(name: String, value: String)] {
        let state = mediaState
        var resolution: [String] = []
        if state.videoWidth > 0 && state.videoHeight > 0 {
            resolution.append("\(state.videoWidth)×\(state.videoHeight)")
        }
        if state.videoFPS > 0 {
            resolution.append(String(format: "%.4gfps", state.videoFPS))
        }
        if let diagnostics = state.diagnostics {
            resolution.append(diagnostics.dolbyVision ? "Dolby Vision" : diagnostics.isHDR ? "HDR" : "SDR")
        }
        let current = snapshot?.current
        let provider = current?.provider ?? snapshot?.player.activePan
        let source = current?.siteLabel.flatMap { $0.isEmpty ? nil : $0 } ?? snapshot?.player.activeSourceLabel
        let pan = provider.flatMap(FilmPanProvider.init(rawValue:))?.shortTitle ?? current?.lineLabel
        return [
            ("Player version", state.engineVersion.isEmpty ? state.engine.title : state.engineVersion),
            ("Video volume", String(format: "%.0f%%", state.volume * 100)),
            ("Video time", playbackTime(state.position)),
            ("Video duration", playbackTime(state.duration)),
            ("Video resolution", resolution.isEmpty ? "-" : resolution.joined(separator: " · ")),
            ("名称", snapshot?.work.title ?? current?.title ?? "-"),
            ("站源", source ?? "-"), ("网盘", pan ?? "-"),
            ("路径", current?.path ?? "-"), ("文件", current?.fileName ?? "-"),
        ]
    }

    public var playbackRate: Double { mediaState.rate }
    var hasTemporaryRate: Bool { heldRate != nil }

    public func beginTemporaryRate() -> UUID? {
        cancelTemporaryRate(); guard let identity = controlIdentity else { return nil }
        let token = UUID(); heldRate = (token, identity)
        media.setTemporaryRate(sessionID: identity.sessionID, rate: 2)
        return token
    }
    func updateTemporaryRate(_ token: UUID, rate: Double) {
        guard let heldRate, heldRate.token == token, controlIdentity == heldRate.identity else { return }
        media.setTemporaryRate(sessionID: heldRate.identity.sessionID, rate: rate)
    }
    public func endTemporaryRate(_ token: UUID) { guard heldRate?.token == token else { return }; cancelTemporaryRate() }
    public func cancelTemporaryRate() {
        guard let heldRate else { return }
        self.heldRate = nil
        defer { mediaStore.notifyChange() }
        guard media.isCurrent(sessionID: heldRate.identity.sessionID, occurrenceID: heldRate.identity.occurrenceID) else { return }
        media.setTemporaryRate(sessionID: heldRate.identity.sessionID, rate: nil)
    }

    public func skipChapter() { if let skipSegment { seek(to: skipSegment.end) } }
    func updateChapters(enabled: Bool? = nil) {
        let identity = controlIdentity
        let current = !closed && !runtimeClosed && identity?.sessionID == allocatedSessionID ? identity : nil
        chapterModel.update(sessionID: current?.sessionID, occurrenceID: current?.occurrenceID,
                            chapters: current == nil ? [] : mediaState.chapters,
                            enabled: enabled ?? playerPreferences.recognizesChapters)
    }
    public func startPictureInPicture() { if let sessionID = controlIdentity?.sessionID { media.startPictureInPicture(sessionID: sessionID) } }
    public func stopPictureInPicture() { if let sessionID = nativeMediaSessionID { media.stopPictureInPicture(sessionID: sessionID) } }
    public var hasSystemOwner: Bool { guard let resolution = liveResolution, !released else { return false }; return media.hasSystemOwner(sessionID: resolution.sessionID) }
    var hasActivePlaybackSession: Bool {
        allocatedSessionID != nil && !released && !runtimeClosed && (!closed || retained)
    }
    var nativeMediaSessionID: UUID? {
        liveResolution?.sessionID ?? committingResolution?.sessionID ?? mediaState.sessionID ?? allocatedSessionID
    }
    private var hasPlayableAudioTrack: Bool {
        mediaState.tracks.isEmpty || mediaState.tracks.contains { $0.kind == .audio }
    }

    private var canContinueAudioInBackground: Bool {
        playerPreferences.backgroundPlayback && desiredPlaying && !closed && playerExitTask == nil &&
            hasActivePlaybackSession &&
            ((nativeStatus != .ended && nativeStatus != .failed && hasPlayableAudioTrack &&
              liveResolution.map { media.isCurrent(sessionID: $0.sessionID, occurrenceID: $0.occurrenceID) } == true) ||
             playbackTask != nil || committingResolution != nil)
    }

    private var retainsPlaybackForSystem: Bool {
        isRestoringPictureInPictureUI || hasSystemOwner || (retained && !released && (liveResolution != nil || playbackTask != nil || committingResolution != nil))
    }

    public var preservesSystemPlaybackAcrossForeground: Bool {
        retainsPlaybackForSystem || isBackgroundAudioOnlyActive
    }

    func pictureInPictureDidStart() { isBackgroundAudioOnlyActive = false }

    public func applicationDidEnterBackground() async {
        pendingPausedSeekPosition = nil
        guard !retainsPlaybackForSystem, !isBackgroundAudioOnlyActive else { return }
        guard canContinueAudioInBackground else {
            await pauseForBackgroundTransition()
            return
        }
        isBackgroundAudioOnlyActive = true
        cancelTemporaryRate()
        clearPurePrewarm()
        onShortVideoTransitionReset?()
        media.setBackgroundAudioOnly(true, sessionID: nativeMediaSessionID)
        if playbackTask != nil || committingResolution != nil { beginBackgroundTransitionTask() }
        let prewarm = shortVideoPrewarmTask
        cancelShortVideoPrewarm()
        if reportsUserProgress { await reportProgressWithFeedback() }
        await drainWarmSlots(after: prewarm)
        if !isBackgroundAudioOnlyActive || !isApplicationInBackground { endBackgroundTransitionTask() }
    }

    private func pauseForBackgroundTransition() async {
        clearBackgroundAudioOnly()
        endBackgroundTransitionTask()
        pendingPausedSeekPosition = nil
        pendingOpenActionTask?.cancel()
        desiredPlaying = false
        onShortVideoTransitionReset?()
        suspended = true
        clearPurePrewarm()
        cancelTemporaryRate()
        let prewarm = shortVideoPrewarmTask
        cancelPlaybackAdmission()
        queuedCommands.removeAll { $0.mediaIntent }
        if let resolution = liveResolution,
           media.isCurrent(sessionID: resolution.sessionID, occurrenceID: resolution.occurrenceID) {
            backgroundPaused = true
            media.pauseForBackground(sessionID: resolution.sessionID)
            if let entityID = activeVideoCacheEntityID { await videoCache.pausePrefetch(entityID: entityID) }
        }
        if reportsUserProgress {
            do { try await flushProgress() }
            catch { if !FilmPlaybackError.isCancelled(error), !FilmPlaybackError.isStaleSession(error) { actionError = FilmPlaybackError.from(error) } }
        }
        await drainWarmSlots(after: prewarm)
    }

    public func applicationWillEnterForeground(healthCheck: Task<RuntimeSession.ForegroundHealthResult, Never>? = nil,
                                              proxyHealthCheck: Task<FilmVideoLoopbackProxy.ForegroundHealthResult, Never>? = nil) {
        endBackgroundTransitionTask()
        let diskCacheLoopback = isUsingDiskCacheLoopback
        if isBackgroundAudioOnlyActive && !diskCacheLoopback {
            isBackgroundAudioOnlyActive = false
            media.setBackgroundAudioOnly(false, sessionID: nativeMediaSessionID)
            mediaStore.notifyChange()
        }
        suspended = false
        if backgroundPaused, let resolution = liveResolution {
            media.resumeFromBackgroundSuspend(sessionID: resolution.sessionID)
            if runtimeClosed && usesNodeLoopbackStream { needsRecoveryOnResume = true }
            mediaStore.notifyChange()
        }
        foregroundCheck?.cancel()
        foregroundCheck = Task { [weak self] in
            _ = await healthCheck?.value
            let proxyResult = await proxyHealthCheck?.value
            guard let self, !Task.isCancelled else { return }
            if diskCacheLoopback {
                let proxyHealthy = proxyResult == nil || proxyResult == .healthy || proxyResult == .notStarted
                if proxyHealthy {
                    if self.isBackgroundAudioOnlyActive {
                        self.isBackgroundAudioOnlyActive = false
                        self.media.setBackgroundAudioOnly(false, sessionID: self.nativeMediaSessionID)
                        self.mediaStore.notifyChange()
                    }
                    if let entityID = self.activeVideoCacheEntityID {
                        await self.videoCache.resumePrefetchIfNeeded(entityID: entityID)
                    }
                } else {
                    if self.isBackgroundAudioOnlyActive {
                        self.isBackgroundAudioOnlyActive = false
                        self.media.clearBackgroundAudioOnlyPolicy()
                        self.mediaStore.notifyChange()
                    }
                    self.needsRecoveryOnResume = true
                }
            }
            await self.synchronizeRuntimeConnection()
            guard !Task.isCancelled else { return }
            if diskCacheLoopback, proxyResult != nil, proxyResult != .healthy, proxyResult != .notStarted,
               self.desiredPlaying, self.playbackTask == nil {
                self.retryCommittedPlayback(position: self.mediaState.position, paused: false)
            }
            if !self.runtimeClosed, !self.suspended, !self.presentationOwners.isEmpty,
               self.observationTask == nil, self.snapshot != nil, !self.closed || self.retained,
               let id = self.allocatedSessionID {
                do {
                    self.accept(try FilmPlaybackSnapshot(value: await self.transport.call("session.snapshot", parameters: .object([
                        "sessionId": .string(id.uuidString.lowercased())
                    ]))))
                    self.observe()
                } catch {
                    if !FilmPlaybackError.isCancelled(error), !self.restoreMissingSession(error, id: id) {
                        self.observationError = FilmPlaybackError.from(error)
                    }
                }
            }
            if !Task.isCancelled { self.foregroundCheck = nil }
        }
    }

    func ensureSessionReadyForRestore() async {
        if let foregroundCheck { await foregroundCheck.value }
        else { await synchronizeRuntimeConnection() }
    }

    private func releaseBackgroundPause() {
        if backgroundPaused, suspended, let resolution = liveResolution {
            media.resumeFromBackgroundSuspend(sessionID: resolution.sessionID)
        }
        backgroundPaused = false
        suspended = false
    }

    private func drainWarmSlots(after prewarm: Task<Void, Never>?) async {
        await prewarm?.value
        guard shortVideoPrewarmTask == prewarm else { return }
        shortVideoPrewarmTask = nil
        try? await shortVideoPreloadCoordinator?.releaseOutsideWindow(keeping: [])
    }

    #if os(iOS)
    private var isApplicationInBackground: Bool { UIApplication.shared.applicationState == .background }

    private func beginBackgroundTransitionTask() {
        let previous = backgroundTransitionTask
        backgroundTransitionTask = UIApplication.shared.beginBackgroundTask(withName: "meowfilm.film.background-transition") { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.playbackTask?.cancel()
                if self.nativeStatus == .playing, self.desiredPlaying, self.isBackgroundAudioOnlyActive {
                    self.endBackgroundTransitionTask()
                } else if let sessionID = self.nativeMediaSessionID {
                    self.finishBackgroundPlayback(sessionID: sessionID)
                } else {
                    self.clearBackgroundAudioOnly()
                    self.endBackgroundTransitionTask()
                }
            }
        }
        if previous != .invalid { UIApplication.shared.endBackgroundTask(previous) }
    }

    private func endBackgroundTransitionTask() {
        guard backgroundTransitionTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTransitionTask)
        backgroundTransitionTask = .invalid
    }
    #else
    private var isApplicationInBackground: Bool { false }
    private func beginBackgroundTransitionTask() {}
    private func endBackgroundTransitionTask() {}
    #endif

    #if os(iOS)
    public func setVideoScale(_ scale: FilmVideoScale) {
        if let sessionID = nativeMediaSessionID { media.setVideoScale(sessionID: sessionID, scale: scale) }
        Task { await preferencesStore.set(\.videoScale, scale) }
    }
    #endif
}

/// Projects normalized Node snapshots for UIKit without client-side JSON scraping or episode inference.
enum FilmPlaybackPresentation {
    static func detail(_ snapshot: FilmPlaybackSnapshot, original: FilmDetail) -> FilmDetail {
        let work = snapshot.work
        let entry = original.item
        var posterCandidates: [(url: URL, value: String)] = []
        func appendPoster(_ value: String, url: URL?) {
            guard let url, !posterCandidates.contains(where: { $0.url == url }) else { return }
            posterCandidates.append((url, value))
        }
        appendPoster(work.poster, url: artwork(.string(work.poster)))
        if let posterURL = entry.posterURL {
            appendPoster(entry.entry?.poster ?? posterURL.absoluteString, url: posterURL)
        }
        if let base = entry.entry {
            appendPoster(base.poster, url: artwork(.string(base.poster)))
        }
        for poster in entry.entry?.posters ?? [] {
            appendPoster(poster, url: artwork(.string(poster)))
        }
        for posterURL in entry.posterFallbackURLs {
            appendPoster(posterURL.absoluteString, url: posterURL)
        }
        let posterURL = posterCandidates.first?.url
        let posterValues = posterCandidates.map { $0.value }
        let poster = posterValues.first ?? ""
        let backdropURL = artwork(.string(work.backdrop)) ?? original.backdropURL
        let logoURL = artwork(.string(work.logo))
        let itemKind = work.kind.map { FilmItemKind(rawValue: $0.rawValue) ?? entry.kind } ?? entry.kind

        let updatedEntry: FilmEntry? = if let base = entry.entry {
            FilmEntry(
                targetId: work.targetID.isEmpty ? base.targetId : work.targetID,
                keyword: work.keyword.isEmpty ? base.keyword : work.keyword,
                title: work.title.isEmpty ? base.title : work.title,
                subtitle: work.subtitle.isEmpty ? base.subtitle : work.subtitle,
                poster: poster,
                posters: posterValues,
                backdrop: work.backdrop.isEmpty ? base.backdrop : work.backdrop,
                score: work.score.isEmpty ? base.score : work.score,
                textBadge: base.textBadge,
                siteLabel: base.siteLabel,
                kind: itemKind,
                year: Int(work.year) ?? base.year,
                season: base.season,
                episode: base.episode,
                seasonHint: base.seasonHint,
                tmdb: work.tmdb ?? base.tmdb,
                douban: work.douban ?? base.douban,
                siteEntry: base.siteEntry
            )
        } else if !work.targetID.isEmpty && !work.title.isEmpty {
            FilmEntry(
                targetId: work.targetID,
                keyword: work.keyword.isEmpty ? work.title : work.keyword,
                title: work.title,
                subtitle: work.subtitle,
                poster: poster,
                posters: posterValues,
                backdrop: work.backdrop,
                score: work.score,
                kind: itemKind,
                year: Int(work.year),
                tmdb: work.tmdb,
                douban: work.douban
            )
        } else {
            nil
        }

        // Movies carry the factual line (`year · countries · duration`) as `subtitle`
        // (rendered by the `metadata` label); the date line keeps only genres that are
        // not already part of that line so the same facts are never rendered twice.
        let movieLine = movieFacts(work)
        let item = FilmItem(
            sourceID: entry.sourceID,
            id: entry.id,
            title: work.title.isEmpty ? entry.title : work.title,
            kind: itemKind,
            posterURL: posterURL,
            posterFallbackURLs: posterCandidates.dropFirst().map { $0.url },
            largePosterURL: entry.largePosterURL ?? posterURL,
            score: work.score.isEmpty ? entry.score : work.score,
            subtitle: work.kind == .movie
                ? (movieLine.isEmpty ? entry.subtitle : movieLine)
                : (work.subtitle.isEmpty ? entry.subtitle : work.subtitle),
            entry: updatedEntry
        )

        let releaseDate: String?
        if work.kind == .movie {
            let factParts = Set(movieLine.split(separator: "·").map { $0.trimmingCharacters(in: .whitespaces) })
            let genres = work.genres.filter { !factParts.contains($0) }.joined(separator: " / ")
            releaseDate = genres.isEmpty ? nil : genres
        } else {
            let metaLine = [work.year, work.countries, work.duration, work.genres.joined(separator: " / ")]
                .filter { !$0.isEmpty }
                .joined(separator: " · ")
            releaseDate = metaLine.isEmpty ? original.releaseDate : metaLine
        }

        return FilmDetail(
            item: item,
            backdropURL: backdropURL,
            title: item.title,
            logoURL: logoURL,
            summary: work.summary,
            releaseDate: releaseDate,
            seasonCount: work.seasonCount,
            episodeCount: work.episodeCount,
            cast: work.cast,
            similarItems: work.relatedItems
        )
    }

    private static func movieFacts(_ work: FilmWorkSnapshot) -> String {
        if !work.subtitle.isEmpty { return work.subtitle }
        return [work.year, work.countries, work.duration].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    static func episode(from item: FilmDirectoryItem, mode: String, fallbackArtworkURL: URL?) -> FilmEpisode {
        let artworkURL = artwork(.string(item.still)) ?? fallbackArtworkURL
        return FilmEpisode(
            id: item.id,
            title: mode == "episodes" ? item.title : (item.fileName.isEmpty ? item.title : item.fileName),
            number: mode == "episodes" ? nil : item.episode,
            summary: item.summary,
            artworkURL: artworkURL,
            releaseDate: item.airDate.isEmpty ? nil : item.airDate,
            duration: item.duration.isEmpty ? nil : item.duration
        )
    }

    static func episodes(from items: [FilmDirectoryItem], mode: String, fallbackArtworkURL: URL?) -> [FilmEpisode] {
        guard mode == "movies" else {
            return items.map { episode(from: $0, mode: mode, fallbackArtworkURL: fallbackArtworkURL) }
        }
        var counts: [String: Int] = [:]
        return items.map { item in
            let base = movieCandidateTitle(item)
            let count = (counts[base] ?? 0) + 1
            counts[base] = count
            let title = count > 1 ? "\(base) \(count)" : base
            let artworkURL = artwork(.string(item.still)) ?? fallbackArtworkURL
            var seen: Set<String> = [title, base]
            let details = [item.fileName, item.summary]
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty && seen.insert($0).inserted }
            return FilmEpisode(
                id: item.id,
                title: title,
                number: nil,
                summary: details.joined(separator: " · "),
                artworkURL: artworkURL,
                releaseDate: item.airDate.isEmpty ? nil : item.airDate,
                duration: item.duration.isEmpty ? nil : item.duration
            )
        }
    }

    /// Movie candidates read as `${quality} - ${sourceLabel}`, matching the server's
    /// `buildTmdbMovieCandidateItems`; the work title is never used as a placeholder.
    private static func movieCandidateTitle(_ item: FilmDirectoryItem) -> String {
        let quality = item.quality.trimmingCharacters(in: .whitespacesAndNewlines)
        let sourceLabel = item.sourceLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        if !quality.isEmpty, !sourceLabel.isEmpty { return "\(quality) - \(sourceLabel)" }
        if !sourceLabel.isEmpty { return sourceLabel }
        if !quality.isEmpty { return quality }
        let title = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !title.isEmpty { return title }
        let fileName = item.fileName.trimmingCharacters(in: .whitespacesAndNewlines)
        return fileName.isEmpty ? item.numberLabel : fileName
    }

    static func artwork(_ value: RuntimeValue?) -> URL? {
        guard let text = value?.filmText, !text.isEmpty else { return nil }
        if let reference = RuntimeHTTPClient.metadataImageURL(text) { return reference }
        guard let url = URL(string: text), ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return nil }
        return url
    }
}

/// Navigates raw file paths inside a concrete site/pan directory.
struct FilmPlaybackDirectory {
    enum Entry: Equatable {
        case folder(String)
        case file(FilmDirectoryItem)
    }

    let files: [FilmDirectoryItem]

    func children(at path: [String]) -> [Entry] {
        var folders = Set<Data>(), entries: [Entry] = []
        for file in files {
            let components = file.path.split(whereSeparator: { $0 == "/" || $0 == "\\" }).map(String.init)
            let parents = components.isEmpty ? [] : Array(components.dropLast())
            guard parents.count >= path.count,
                  zip(parents, path).allSatisfy({ $0.utf8.elementsEqual($1.utf8) }) else { continue }
            if parents.count == path.count {
                entries.append(.file(file))
            } else {
                let name = parents[path.count]
                if folders.insert(Data(name.utf8)).inserted {
                    entries.append(.folder(name))
                }
            }
        }
        return entries
    }
}
