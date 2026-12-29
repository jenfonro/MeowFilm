import Combine
import Foundation
import MeowContracts
import MeowDebug
import MeowPlayback
import MeowRuntime

/// High-frequency playback telemetry store (position, buffering, rate, chapters, preferences).
/// Observed exclusively by active video player UI (`FilmPlayerViewController`) so playback
/// ticks never wake browsing or detail pages.
@MainActor
public final class FilmMediaStateStore: ObservableObject {
    public let didChange = PassthroughSubject<Void, Never>()
    @Published public internal(set) var mediaState = FilmMediaState() {
        didSet { didChange.send() }
    }
    @Published public internal(set) var nativeStatus: FilmPlaybackStatus? {
        didSet { didChange.send() }
    }

    public init() {}

    func notifyChange() {
        objectWillChange.send()
        didChange.send()
    }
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
    /// High-frequency playback telemetry store (only observed by `FilmPlayerViewController`).
    public let mediaStore = FilmMediaStateStore()
    @Published public private(set) var snapshot: FilmPlaybackSnapshot?
    @Published public internal(set) var presentation: FilmPlaybackSnapshot?
    @Published public private(set) var opening = false
    @Published public private(set) var desiredPlaying = false
    @Published public internal(set) var errorState = FilmPlaybackErrorState()
    @Published public private(set) var presentationStatus: FilmPlaybackStatus?
    @Published public private(set) var switchingStatusTitle: String?
    @Published public var requestedShortVideoMode: Bool = false
    var userInitiatedPlayback = false
    var reportsUserProgress: Bool {
        userInitiatedPlayback && liveResolution != nil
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

    public var canControlPlayback: Bool {
        guard !runtimeClosed, let resolution = liveResolution else { return false }
        return media.isCurrent(sessionID: resolution.sessionID, occurrenceID: resolution.occurrenceID)
    }

    public var hasInFlightOrActivePlayback: Bool {
        !runtimeClosed && (canControlPlayback || committingResolution != nil || playbackTask != nil || playbackStatus.busy)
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
    public var hasPlayableResolution: Bool { liveResolution != nil && nativeStatus != .failed && !mediaStopped }
    var restoringRead: Bool { restorePresentation != nil }
    public var executionStage: String? {
        guard !closed, !runtimeClosed, observationError == nil else { return nil }
        if restorePresentation != nil { return snapshot?.directory.loading == true ? "loading" : nil }
        return snapshot?.stage
    }
    public var isReleased: Bool { released && mediaStopped }
    public var canLeave: Bool {
        isReleased || runtimeClosed && closeDrained &&
            (allocatedSessionID.map { media.isLocallyDrained(sessionID: $0) } ?? true)
    }

    let transport: FilmPlaybackTransport
    let makeRequest: @Sendable () async throws -> FilmPlaybackRequest
    let searchContext: FilmSearchContext?
    var restorePresentation: FilmPlaybackSnapshot?
    let media: FilmPlaybackMedia
    let preferencesStore: FilmPlayerPreferencesStore
    let playbackPreferences: FilmPlaybackSettingsModel?
    let chapterModel: FilmPlaybackChapterModel
    private var preferencesObservation: AnyCancellable?
    private var chaptersObservation: AnyCancellable?
    private var chapterErrorObservation: AnyCancellable?
    private var playbackPreferencesObservation: AnyCancellable?
    private var playbackPreferencesLoad: Task<Void, Never>?
    var heldRate: (token: UUID, identity: FilmPlayerControlIdentity)?
    var allocatedSessionID: UUID?
    var openingTask: Task<Void, Never>?
    var observationTask: Task<Void, Never>?
    var runtimeClosureTask: Task<Void, Never>?
    var runtimeAvailabilityTask: Task<Void, Never>?
    var runtimeClosed = false
    var recoveryTask: Task<Void, Never>?
    var retainedMediaReleaseTask: Task<Void, Never>?
    var presentationOwners = Set<UUID>()
    var closingTask: Task<Void, Never>?
    var reopeningTask: Task<Void, Never>?
    var closed = false
    var retained = false
    var released = false
    var hasSessionBeenOpened = false
    private var prewarmedResolution: (target: PrewarmTarget, resolution: FilmPlayResolution, resolvedAt: ContinuousClock.Instant)?
    private var prewarmTask: (target: PrewarmTarget, task: Task<FilmPlayResolution, Error>)?
    private var prewarmAttemptedTarget: PrewarmTarget?
    var playbackTask: Task<FilmPlaybackSnapshot, Error>?
    var pendingOpenActionTask: Task<Void, Never>?
    var stoppingMedia: Task<Void, Never>?
    private var playerExitTask: Task<Void, Never>?
    var shortVideoEpisodeCache: ShortVideoEpisodeCache?
    private let shortVideoTemporaryDirectory: URL
    var shortVideoPreloadCoordinator: ShortVideoPreloadCoordinator?
    var shortVideoPrewarmTask: Task<Void, Never>?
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
                playerPreferences: FilmPlayerPreferencesStore? = nil,
                playbackPreferences: FilmPlaybackSettingsModel? = nil,
                temporaryDirectory: URL = FileManager.default.temporaryDirectory,
                request: @escaping @Sendable () async throws -> FilmPlaybackRequest) {
        self.transport = transport; self.media = media; makeRequest = request
        self.searchContext = searchContext
        preferencesStore = playerPreferences ?? FilmPlayerPreferencesStore()
        self.playbackPreferences = playbackPreferences
        shortVideoTemporaryDirectory = temporaryDirectory
        chapterModel = FilmPlaybackChapterModel(transport: transport)
        var previousPreferences = preferencesStore.preferences
        preferencesObservation = preferencesStore.$preferences.removeDuplicates().dropFirst().sink { [weak self] value in
            guard let self else { return }
            if !previousPreferences.hasSameGestureSettings(as: value) {
                self.cancelTemporaryRate()
            }
            if previousPreferences.recognizesChapters != value.recognizesChapters {
                self.updateChapters(enabled: value.recognizesChapters)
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
        playbackPreferencesObservation = playbackPreferences?.$preferences.compactMap { $0 }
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
        guard playbackPreferences?.preferences?.iosAutoPrepare == true,
              hasSessionBeenOpened, !suspended, !hasSystemOwner, !userInitiatedPlayback,
              liveResolution == nil, playbackTask == nil, restorePresentation == nil,
              snapshot?.noSources != true, !closed, !runtimeClosed,
              let snapshot, snapshot.stage == "idle", snapshot.current == nil else { return }
        let target = PrewarmTarget.from(snapshot)
        if let cached = prewarmedResolution, cached.target == target,
           cached.resolvedAt.duration(to: .now) <= .seconds(180),
           cached.resolution.occurrenceID == snapshot.current?.occurrenceID { return }
        if prewarmTask?.target == target || prewarmAttemptedTarget == target { return }
        prewarmAttemptedTarget = target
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

    private func clearPurePrewarm() {
        prewarmTask?.task.cancel()
        prewarmTask = nil
        prewarmedResolution = nil
        prewarmAttemptedTarget = nil
    }

    @discardableResult
    public func open(restoreOnly: Bool = false) -> Task<Void, Never>? {
        acknowledgedErrorTokens.removeAll()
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
        opening = true; actionError = nil
        acknowledgedErrorTokens.removeAll(); userInitiatedPlayback = false
        openingTask = Task { [weak self] in
            guard let self else { return }
            defer { self.opening = false; self.openingTask = nil }
            do {
                try await self.playbackPreferences?.reloadPreferences()
                let previous = self.presentation
                var request = try await self.makeRequest()
                request.restoreOnly = restoreOnly || previous != nil
                self.restorePresentation = request.restoreOnly ? previous : nil
                guard !self.closed, !Task.isCancelled else {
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
                guard !self.closed, !Task.isCancelled else {
                    self.restorePresentation = nil
                    return
                }
                self.accept(snapshot)
                self.observe()
            } catch {
                self.restorePresentation = nil
                if !self.closed, !FilmPlaybackError.isCancelled(error) {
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
        closed = false; retained = false; released = false
        closeDrained = false
        allocatedSessionID = nil; hasSessionBeenOpened = false; snapshot = nil
        cancelShortVideoPrewarm()
        if let coordinator = shortVideoPreloadCoordinator {
            shortVideoPreloadCoordinator = nil
            Task { try? await coordinator.close() }
        }
        shortVideoEpisodeCache = nil
        restorePresentation = nil
        observationError = nil; actionError = nil
        mediaStopError = nil; sessionReleaseError = nil
        liveResolution = nil; clearPurePrewarm(); mediaStopped = true
        mediaState = FilmMediaState(); nativeStatus = nil
        userInitiatedPlayback = false; acknowledgedErrorTokens.removeAll()
        switchingStatusTitle = nil; requestedShortVideoMode = false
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
        } else if observationTask == nil, snapshot != nil, !closed || retained {
            observe()
        }
    }

    public func runtimeDidBecomeAvailable() {
        guard !presentationOwners.isEmpty else { return }
        guard runtimeAvailabilityTask == nil else { return }
        runtimeAvailabilityTask = Task { [weak self] in
            guard let self else { return }
            defer { if !Task.isCancelled { self.runtimeAvailabilityTask = nil } }
            let borrowed = await self.transport.borrowedProducer()
            guard !Task.isCancelled, !self.presentationOwners.isEmpty else { return }
            if borrowed?.isClosed == true || self.runtimeClosed {
                if !self.runtimeClosed {
                    self.observeRuntimeClosure()
                    await self.runtimeClosureTask?.value
                }
                guard !Task.isCancelled, !self.presentationOwners.isEmpty else { return }
                if self.runtimeClosed {
                    _ = self.recoverRuntime()
                } else if self.allocatedSessionID == nil, self.openingTask == nil {
                    await self.transport.renew()
                    guard !Task.isCancelled, !self.presentationOwners.isEmpty else { return }
                    self.closed = false
                    _ = self.open(restoreOnly: self.presentation != nil)
                }
                return
            }
            if self.allocatedSessionID == nil, self.openingTask == nil,
               self.actionError != nil || self.observationError != nil {
                DebugRuntime.log(.filmPlayback, sub: "session", event: "runtime.recover.initial", level: .info)
                await self.transport.renew()
                guard !Task.isCancelled, !self.presentationOwners.isEmpty else { return }
                self.closed = false
                self.observationError = nil
                _ = self.open(restoreOnly: self.presentation != nil)
            }
        }
    }

    private func recoverRuntime() -> Task<Void, Never>? {
        if let recoveryTask { return recoveryTask }
        recoveryTask = Task { [weak self] in
            guard let self else { return }
            defer { self.recoveryTask = nil }
            await self.closingTask?.value
            guard !Task.isCancelled, self.canLeave else { return }
            do {
                DebugRuntime.log(.filmPlayback, sub: "session", event: "runtime.recover.start", level: .info)
                await self.transport.renew()
                guard let client = try await self.transport.producer(), !client.isClosed else {
                    throw FilmPlaybackError.closed
                }
                guard !Task.isCancelled else { return }
                self.closingTask = nil
                self.runtimeClosed = false
                self.resetSession()
                await self.open(restoreOnly: true)?.value
            } catch {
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
                    if !FilmPlaybackError.isCancelled(error) { self.observationError = FilmPlaybackError.from(error) }
                }
                return
            }
            guard let self, !Task.isCancelled else { return }
            DebugRuntime.log(.filmPlayback, sub: "session", event: "runtime.closed", level: .warn)
            self.runtimeClosureTask = nil
            self.runtimeClosed = true
            self.closed = true; self.retained = false
            self.observationError = .closed
            await self.close(allowSystemOwner: false)
        }
    }

    private func observe() {
        guard !suspended, observationTask == nil, !presentationOwners.isEmpty, let current = snapshot, !closed || retained else { return }
        observationError = nil
        observationTask = Task { [weak self, transport] in
            do {
                try await transport.snapshots(sessionID: current.sessionID, after: current.sequence) { [weak self] value in
                    try await self?.receive(value)
                }
            } catch {
                if let self, !self.closed || self.retained, !Task.isCancelled, !FilmPlaybackError.isCancelled(error) {
                    if FilmPlaybackError.from(error).code == "STALE_SESSION" {
                        self.released = true
                        _ = self.reopenAfterDrain()
                    } else {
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
        snapshot = value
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
        if reconcileMedia { reconcileMediaState(with: value) }
        if wasShortVideo && !value.player.shortVideo {
            cancelShortVideoPrewarm()
            clearPurePrewarm()
            Task { @MainActor [weak self] in
                guard let self, self.snapshot?.player.shortVideo != true else { return }
                await self.clearShortVideoSessionCache()
                self.mediaStore.notifyChange()
            }
        } else if !wasShortVideo && value.player.shortVideo,
                  let active = liveResolution, active.sessionID == value.sessionID {
            scheduleShortVideoPrewarm(from: active, payload: shortVideoEpisodeCache?.payload(for: active.occurrenceID))
        }
        updateChapters()
        schedulePurePrewarmIfNeeded()
    }

    private func reconcileMediaState(with value: FilmPlaybackSnapshot) {
        guard let liveResolution, liveResolution.sessionID == value.sessionID,
              value.current?.occurrenceID != liveResolution.occurrenceID,
              playbackTask == nil, value.current == nil, stoppingMedia == nil else { return }
        let previousOccurrenceID = liveResolution.occurrenceID
        stoppingMedia = Task { [weak self, media] in
            do {
                try await media.stop(sessionID: value.sessionID, occurrenceID: previousOccurrenceID)
                guard let self, self.liveResolution?.occurrenceID == previousOccurrenceID else { return }
                self.liveResolution = nil
                self.mediaState = FilmMediaState()
                self.nativeStatus = nil
                self.mediaStopped = true
            } catch {
                self?.actionError = FilmPlaybackError.from(error)
            }
            self?.stoppingMedia = nil
        }
    }

    func cancelShortVideoPrewarm() {
        shortVideoPrewarmTask?.cancel()
        shortVideoPrewarmTask = nil
    }

    private func clearShortVideoSessionCache() async {
        cancelShortVideoPrewarm()
        clearPurePrewarm()
        guard let coordinator = shortVideoPreloadCoordinator else { shortVideoEpisodeCache = nil; return }
        shortVideoPreloadCoordinator = nil
        shortVideoEpisodeCache = nil
        try? await coordinator.close()
    }

    public func close(allowSystemOwner: Bool = false) async {
        cancelTemporaryRate()
        closed = true
        observationTask?.cancel()
        await chapterModel.invalidate()
        runtimeAvailabilityTask?.cancel()
        runtimeAvailabilityTask = nil
        recoveryTask?.cancel()
        reopeningTask?.cancel()
        reopeningTask = nil
        await closeSession(allowSystemOwner: allowSystemOwner)
    }

    /// Leaves the player back to the detail page: stops native output, reports the last
    /// progress and releases the active stream route, while the detail SSE, snapshot and
    /// allocated session stay intact for a warm re-entry.
    @discardableResult
    func beginPlayerExit() -> Task<Void, Never>? {
        if let playerExitTask { return playerExitTask }
        cancelTemporaryRate()
        let keepForSystemOwner = !runtimeClosed && hasSystemOwner
        let priorPlayback: Task<FilmPlaybackSnapshot, Error>?
        if keepForSystemOwner {
            priorPlayback = nil
        } else {
            cancelShortVideoPrewarm()
            priorPlayback = playbackTask
            priorPlayback?.cancel()
            if playbackTask != nil {
                playbackTask = nil
                switchingStatusTitle = nil
            }
            if let sessionID {
                _ = media.pause(sessionID: sessionID)
                media.muteOutputTemporarily(sessionID: sessionID)
            }
        }
        let task = Task { [self] in
            await runPlayerExit(allowSystemOwner: true, capturedPlayback: priorPlayback, useCaptured: true)
            playerExitTask = nil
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
        cancelTemporaryRate()
        if allowSystemOwner && !runtimeClosed && hasSystemOwner { return }
        cancelShortVideoPrewarm()
        clearPurePrewarm()
        let targetPlayback = useCaptured ? capturedPlayback : playbackTask
        if let targetPlayback {
            targetPlayback.cancel()
            if playbackTask == targetPlayback {
                playbackTask = nil
                switchingStatusTitle = nil
            }
            _ = await targetPlayback.result
        }
        queuedCommands.removeAll { $0.mediaIntent }
        if let sessionID {
            if reportsUserProgress { try? await flushProgress() }
            try? await media.stop(sessionID: sessionID)
        }
        liveResolution = nil
        await clearShortVideoSessionCache()
        mediaState = FilmMediaState()
        nativeStatus = nil
        mediaStopped = true
        if playbackTask == nil {
            actionError = nil
            userInitiatedPlayback = false
        }
        if let sessionID, !released, !closed, closingTask == nil, playbackTask == nil {
            requestedShortVideoMode = false
            if snapshot?.player.shortVideo == true {
                await command("shortvideo", parameters: ["enabled": .bool(false)])?.value
            }
            if let stopped = try? await callCommand("stop", fields: [:], sessionID: sessionID) {
                accept(stopped, reconcileMedia: false)
            }
        }
    }

    private func closeSession(allowSystemOwner: Bool = false) async {
        while let closingTask {
            await closingTask.value
            guard !Task.isCancelled else { return }
            let keep = allowSystemOwner && !runtimeClosed && hasSystemOwner
            if retained && keep || isReleased { return }
            self.closingTask = nil
        }
        let needsNativeStop = !closeDrained || !mediaStopped ||
            (sessionID.map { !media.isLocallyDrained(sessionID: $0) } ?? false)
        closed = true
        clearPurePrewarm()
        closeDrained = false
        retained = allowSystemOwner && !runtimeClosed && hasSystemOwner
        let activePlayback = playbackTask
        if retained, activePlayback?.isCancelled == true {
            retained = false
        }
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
            queuedCommands.removeAll { $0.ui || !keepNative && $0.mediaIntent }
            _ = await commandWorker?.value; commandWorker = nil
            guard let sessionID else { released = true; closeDrained = true; return }
            var failure: FilmPlaybackError?
            if !keepNative, needsNativeStop {
                do {
                    try await media.stop(sessionID: sessionID)
                    mediaStopped = true; mediaStopError = nil
                } catch {
                    mediaStopped = false; mediaStopError = FilmPlaybackError.from(error)
                    failure = mediaStopError
                    DebugRuntime.logError(.filmPlayback, sub: "session", event: "close.mediaStop.error", error: error)
                }
            }
            _ = await commandWorker?.value
            do { if reportsUserProgress { try await flushProgress() } }
            catch { if !FilmPlaybackError.isCancelled(error), (error as? FilmPlaybackError)?.code != "STALE_SESSION" { failure = failure ?? FilmPlaybackError.from(error) } }
            if !keepNative, media.isLocallyDrained(sessionID: sessionID) {
                liveResolution = nil; mediaState = FilmMediaState(); nativeStatus = nil
            }
            if !released {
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
                    if !FilmPlaybackError.isCancelled(error), (error as? FilmPlaybackError)?.code != "STALE_SESSION" {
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
        if action == "resume" { userInitiatedPlayback = true; desiredPlaying = true }
        if action == "pause" { desiredPlaying = false }
        DebugRuntime.log(.filmPlayback, sub: "session", event: "action.\(action)", level: .debug, data: .object([
            "action": .string(action),
            "sessionId": .optional(sessionID?.uuidString.lowercased()),
        ]))
        if Self.resolveActions.contains(action) || action == "block" { cancelTemporaryRate() }
        if action == "stop", closed || closingTask != nil || openingTask != nil || reopeningTask != nil {
            return Task { [weak self] in
                guard let self else { return }
                await self.close()
            }
        }
        if openingTask == nil, restorePresentation != nil {
            restorePresentation = nil
        }
        if action == "pause" || action == "resume" {
            guard let resolution = liveResolution else { return nil }
            if action == "pause" {
                if !mediaState.paused { _ = media.pause(sessionID: resolution.sessionID) }
            } else if mediaState.paused {
                media.resume(sessionID: resolution.sessionID, userInitiated: true)
            }
            return nil
        }
        let explicitPlayback = Self.resolveActions.contains(action)
        if (explicitPlayback || runtimeClosed || openingTask != nil),
           closed || openingTask != nil || reopeningTask != nil {
            pendingOpenActionTask?.cancel()
            let opening = open()
            let pending = Task { [weak self] in
                await opening?.value
                guard let self else { return }
                guard !Task.isCancelled, !self.closed else { return }
                guard self.allocatedSessionID != nil else { return }
                await self.enqueueAction(action, parameters: parameters, ui: true)?.value
            }
            pendingOpenActionTask = pending
            return pending
        }
        guard allocatedSessionID != nil, !closed else { return nil }
        return enqueueAction(action, parameters: parameters, ui: true)
    }

    public func navigateFromSystem(forward: Bool) -> Bool {
        guard (!closed || retained), !released, let sessionID = allocatedSessionID,
              let resolution = liveResolution,
              media.isCurrent(sessionID: sessionID, occurrenceID: resolution.occurrenceID) else { return false }
        enqueueAction(forward ? "next" : "previous", parameters: [:], ui: false)
        return true
    }

    @discardableResult
    func enqueueAction(_ action: String, parameters: RuntimeObject, ui: Bool) -> Task<Void, Never>? {
        if Self.resolveActions.contains(action) || action == "block" {
            return launchMediaIntent(action, parameters: parameters, ui: ui)
        }
        let mediaIntent = action == "stop"
        if mediaIntent { cancelPlaybackAdmission() }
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
    func launchMediaIntent(_ action: String, parameters: RuntimeObject, ui: Bool) -> Task<Void, Never>? {
        guard let sessionID = allocatedSessionID, !released, !closed || retained else { return nil }
        switchingStatusTitle = switch action {
        case "pan": "正在切换网盘…"
        case "quality": "正在切换画质…"
        case "switch", "block": "正在切换片源…"
        default: nil
        }
        actionError = nil
        if ["play", "select.item", "next", "previous"].contains(action) { userInitiatedPlayback = true }
        let request = action == "block"
            ? ("switch", RuntimeObject())
            : makeResolveRequest(action, parameters: parameters)
        let resolveAction = request.0
        let resolveParameters = request.1
        let retainsShortVideoDonor = snapshot?.player.shortVideo == true && (action == "next" || action == "previous")
        let stopsCurrentMedia = action != "block" &&
            Self.switchesPlaybackTarget(action, parameters: parameters) && !retainsShortVideoDonor
        queuedCommands.removeAll { $0.mediaIntent }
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
            if action == "block" {
                let snapshot = try await self.blockAndSwitch(parameters: parameters, sessionID: sessionID, owner: owner)
                guard self.playbackTask == owner, !Task.isCancelled else { throw CancellationError() }
                self.accept(snapshot, reconcileMedia: false)
                return snapshot
            }
            if stopsCurrentMedia {
                try? await self.stopMedia(sessionID: sessionID, reportProgress: true)
                guard self.playbackTask == owner, !Task.isCancelled else { throw CancellationError() }
                self.actionError = nil
            }
            let snapshot = try await self.resolveAndPlayCore(action: resolveAction, parameters: resolveParameters,
                                                             sessionID: sessionID, owner: owner)
            guard self.playbackTask == owner, !Task.isCancelled else { throw CancellationError() }
            self.accept(snapshot, reconcileMedia: false)
            return snapshot
        }
        playbackTask = task
        guard let owned = task else { return nil }
        return Task<Void, Never> { @MainActor [weak self] in
            do { _ = try await owned.value }
            catch {
                guard let self, self.playbackTask == owned else { return }
                if !FilmPlaybackError.isCancelled(error), self.allocatedSessionID == sessionID,
                   ui || (error as? FilmPlaybackError)?.code != "STALE_SESSION" {
                    self.actionError = self.contextualError(error, action: action)
                }
            }
            guard let self else { return }
            if self.playbackTask == owned {
                self.playbackTask = nil
                self.switchingStatusTitle = nil
                if self.snapshot?.current == nil, let snapshot = self.snapshot {
                    self.reconcileMediaState(with: snapshot)
                }
            }
        }
    }

    private func contextualError(_ error: Error, action: String) -> FilmPlaybackError {
        let failure = FilmPlaybackError.from(error)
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
            if closed && (command.ui || !retained && command.mediaIntent) { continue }
            do {
                if command.action == "play.progress" {
                    guard reportsUserProgress else { continue }
                    try await transport.call("play.progress", parameters: .object(command.parameters))
                    continue
                }
                if command.action == "stop" {
                    try await stopMedia(sessionID: sessionID, reportProgress: true)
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
                if !FilmPlaybackError.isCancelled(error), allocatedSessionID == sessionID,
                   !queuedCommands.contains(where: { $0.key == command.key }),
                   command.ui || (error as? FilmPlaybackError)?.code != "STALE_SESSION" {
                    actionError = FilmPlaybackError.from(error)
                }
            }
        }
        commandWorker = nil
    }

    /// Actions that move playback to a different episode/target stop the currently playing
    /// native media immediately so no old picture or audio bleeds into the new episode.
    /// Same-episode source/quality switches keep the donor-alive replacement semantics.
    private static func switchesPlaybackTarget(_ action: String, parameters: RuntimeObject) -> Bool {
        switch action {
        case "select.item", "next", "previous": return true
        case "play": return parameters["season"] != nil || parameters["episode"] != nil ||
            parameters["itemId"] != nil || parameters["direct"] != nil
        default: return false
        }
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
        case "switch":
            return ("switch", request)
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
        guard let resolution = liveResolution else { throw FilmPlaybackError(code: "MEDIA_UNAVAILABLE") }
        let occurrenceID = parameters["occurrenceId"]?.filmText ?? resolution.occurrenceID
        let wholeItem = parameters["wholeItem"] == .bool(true)
        let paused = mediaState.paused
        do {
            let blocked = try await transport.call("play.block", parameters: .object([
                "sessionId": .string(sessionID.uuidString.lowercased()),
                "occurrenceId": .string(occurrenceID),
                "wholeItem": .bool(wholeItem),
            ]))
            guard playbackTask == owner, !Task.isCancelled else { throw CancellationError() }
            try await stopMedia(sessionID: sessionID, reportProgress: false)
            guard playbackTask == owner, !Task.isCancelled else { throw CancellationError() }
            guard let rawSnapshot = blocked.filmObject?["snapshot"] else { throw FilmPlaybackError.invalidResponse }
            let blockedSnapshot = try FilmPlaybackSnapshot(value: rawSnapshot)
            guard blockedSnapshot.sessionID == sessionID else { throw FilmPlaybackError.invalidResponse }
            accept(blockedSnapshot, reconcileMedia: false)
            playbackPreferences?.notifyLibraryMutated()
            let snapshot = try await resolveAndPlayCore(action: "switch", parameters: [
                "failedCandidateId": .string(resolution.candidateID),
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

    @discardableResult
    public func selectItem(_ itemID: String) -> Task<Void, Never>? {
        userInitiatedPlayback = true; acknowledgedErrorTokens.removeAll()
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
        "play", "select.item", "pan", "quality", "switch", "next", "previous", "media.retry",
    ]
}

@MainActor
extension FilmPlaybackModel {
    func resumePlaybackTask(_ task: Task<FilmPlaybackSnapshot, Error>) async throws -> FilmPlaybackSnapshot {
        try await task.value
    }

    private func resolveAndPlayCore(action: String, parameters: RuntimeObject, sessionID: UUID,
                                    owner: Task<FilmPlaybackSnapshot, Error>) async throws -> FilmPlaybackSnapshot {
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

        while true {
            var prefetchedResolution: FilmPlayResolution?
            var inflightPrewarm: (target: PrewarmTarget, task: Task<FilmPlayResolution, Error>)?
            if resolveAction == "play", !didRetryExpired,
               let target = prewarmedResolution?.target,
               matchesPrewarmTarget(target, resolveAction: resolveAction, resolveParameters: resolveParameters,
                                    didRetryExpired: didRetryExpired),
               let cached = prewarmedResolution, cached.resolvedAt.duration(to: .now) <= .seconds(180),
               snapshot?.current?.occurrenceID == cached.resolution.occurrenceID {
                prewarmedResolution = nil
                prewarmAttemptedTarget = nil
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
            let shouldPause = !desiredPlaying
            request["paused"] = .bool(shouldPause)
            do {
                if prefetchedResolution == nil, let inflightPrewarm {
                    do {
                        let resolution = try await inflightPrewarm.task.value
                        if matchesPrewarmTarget(inflightPrewarm.target, resolveAction: resolveAction,
                                                resolveParameters: resolveParameters, didRetryExpired: didRetryExpired) {
                            prefetchedResolution = resolution
                            if prewarmTask?.target == inflightPrewarm.target { prewarmTask = nil }
                            if prewarmedResolution?.target == inflightPrewarm.target { prewarmedResolution = nil }
                            if prewarmAttemptedTarget == inflightPrewarm.target { prewarmAttemptedTarget = nil }
                        }
                    } catch {
                        if prewarmTask?.target == inflightPrewarm.target { prewarmTask = nil }
                        if prewarmedResolution?.target == inflightPrewarm.target { prewarmedResolution = nil }
                        if prewarmAttemptedTarget == inflightPrewarm.target { prewarmAttemptedTarget = nil }
                        if Task.isCancelled || self.playbackTask != owner { throw error }
                    }
                }
                let resolution: FilmPlayResolution
                if let prefetchedResolution {
                    resolution = prefetchedResolution
                } else {
                    let value = try await transport.call("play.resolve", parameters: .object(request))
                    resolution = try FilmPlayResolution(value: value)
                }
                try Task.checkCancellation()
                guard self.allocatedSessionID == sessionID, self.playbackTask == owner,
                      !Task.isCancelled else { throw CancellationError() }
                allocatedSessionID = resolution.sessionID
                accept(resolution.snapshot, reconcileMedia: false)
                actionError = nil

                guard let current = resolution.snapshot.current,
                      current.occurrenceID == resolution.occurrenceID,
                      current.candidateID == resolution.candidateID else {
                    throw FilmPlaybackError.invalidResponse
                }
                let paused = !desiredPlaying
                // Node promotes an existing prewarm in place. Keep its prepared native lease.
                if !paused, liveResolution?.occurrenceID == resolution.occurrenceID,
                   media.isCurrent(sessionID: sessionID, occurrenceID: resolution.occurrenceID),
                   media.resume(sessionID: sessionID, userInitiated: true) {
                    liveResolution = resolution
                    return self.snapshot ?? resolution.snapshot
                }
                let cache: ShortVideoEpisodeCache
                if let existing = shortVideoEpisodeCache { cache = existing }
                else {
                    cache = try ShortVideoEpisodeCache(sessionID: sessionID, temporaryDirectory: shortVideoTemporaryDirectory)
                    shortVideoEpisodeCache = cache
                }
                let payload: FilmPlayPayload
                if let cached = cache.payload(for: resolution.occurrenceID) { payload = cached }
                else {
                    payload = try FilmPlayPayload(value: resolution.play,
                        occurrenceID: resolution.occurrenceID,
                        title: resolution.sourceInfo["title"]?.filmText ?? resolution.snapshot.work.title,
                        position: resolution.resumePosition, paused: paused)
                    cache.insert(payload, for: resolution.occurrenceID)
                }
                let inputs = try payload.inputs.map { try cache.cachedInput(for: $0) }
                let preservePosition = !paused && preservesPosition(from: previousResolution, to: resolution)
                let receive: @MainActor (FilmMediaEvent) -> Void = { [weak self] event in
                    self?.receiveMedia(event, resolution: resolution)
                }
                committingResolution = resolution
                defer { if committingResolution?.occurrenceID == resolution.occurrenceID { committingResolution = nil } }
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
                        cache.invalidate(occurrenceID: resolution.occurrenceID)
                    }
                }
                if !didPromoteWarmSlot {
                    if self.snapshot?.player.shortVideo == true, (action == "next" || action == "previous"),
                       let coordinator = try? ensureShortVideoPreloadCoordinator(sessionID: sessionID),
                       let previous = previousResolution {
                        coordinator.retainCurrent(for: previous.occurrenceID, offset: action == "next" ? -1 : 1)
                    }
                    nativeStatus = .preparing
                    do {
                        try await media.play(resolution, inputs: inputs, paused: paused, model: self,
                                             preservePosition: preservePosition, receive: receive)
                    } catch {
                        guard !FilmPlaybackError.isCancelled(error), self.allocatedSessionID == sessionID,
                              self.playbackTask == owner, !Task.isCancelled else { throw error }
                        if isExpiredMediaError(error) {
                            cache.invalidate(occurrenceID: resolution.occurrenceID)
                            if !didRetryExpired {
                                didRetryExpired = true
                                previousResolution = resolution
                                continue
                            }
                        }
                        guard resolution.mode == "smart" else { throw error }
                        lastMediaError = error
                        previousResolution = resolution
                        nativeStatus = nil
                        resolveAction = "switch"
                        resolveParameters = ["failedCandidateId": .string(resolution.candidateID),
                                             "failureCode": .string(FilmPlaybackError.from(error).code),
                                             "paused": .bool(requestedPaused)]
                        continue
                    }
                }
                guard self.allocatedSessionID == sessionID, self.playbackTask == owner, !Task.isCancelled,
                      media.isCurrent(sessionID: sessionID, occurrenceID: resolution.occurrenceID) else {
                    throw CancellationError()
                }
                if desiredPlaying, paused { _ = media.resume(sessionID: sessionID, userInitiated: true) }
                if !desiredPlaying, !paused { _ = media.pause(sessionID: sessionID) }
                liveResolution = resolution
                mediaStopped = false
                if let state = media.state(sessionID: sessionID, occurrenceID: resolution.occurrenceID) { mediaState = state }
                nativeStatus = mediaState.paused ? .paused : .playing
                mediaStore.notifyChange()
                if self.snapshot?.player.shortVideo == true {
                    scheduleShortVideoPrewarm(from: resolution, payload: payload)
                }
                if reportsUserProgress && !mediaState.paused { await reportProgressWithFeedback() }
                return self.snapshot ?? resolution.snapshot
            } catch {
                if FilmPlaybackError.isCancelled(error) || (error as? FilmPlaybackError)?.code == "STALE_SESSION" {
                    if self.playbackTask == owner, liveResolution == nil {
                        mediaState = FilmMediaState()
                        nativeStatus = nil
                    }
                    throw error
                }
                let resolvedError = contextualError(error, action: action)
                let finalError = (resolvedError.code == "NO_MATCH" || resolvedError.code == "MEDIA_UNAVAILABLE") && lastMediaError != nil
                    ? FilmPlaybackError.from(lastMediaError!) : resolvedError
                let donorStillPlaying = liveResolution.map { media.isCurrent(sessionID: sessionID, occurrenceID: $0.occurrenceID) } ?? false
                if donorStillPlaying {
                    if self.playbackTask == owner { actionError = finalError }
                } else if self.allocatedSessionID == sessionID, self.playbackTask == owner, !Task.isCancelled {
                    actionError = finalError
                    nativeStatus = finalError.code == "NO_MATCH" || finalError.code == "NO_VIDEO_SOURCES" ? nil : .failed
                }
                throw finalError
            }
        }
    }

    private func isExpiredMediaError(_ error: Error) -> Bool {
        let code = FilmPlaybackError.from(error).code
        return ["MEDIA_HTTP_UNAUTHORIZED", "MEDIA_HTTP_EXPIRED", "MEDIA_RESOURCE_REVOKED", "MEDIA_READ_REVOKED", "HTTP_403", "HTTP_410"].contains(code)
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

    private func reportProgressWithFeedback(ended: Bool = false) async {
        do { try await reportProgress(force: true, ended: ended) }
        catch { if !FilmPlaybackError.isCancelled(error), (error as? FilmPlaybackError)?.code != "STALE_SESSION" { actionError = FilmPlaybackError.from(error) } }
    }

    private func receiveMedia(_ event: FilmMediaEvent, resolution: FilmPlayResolution) {
        guard (liveResolution?.occurrenceID == resolution.occurrenceID || committingResolution?.occurrenceID == resolution.occurrenceID),
              allocatedSessionID == resolution.sessionID else { return }
        switch event {
        case .state(let state):
            guard state.sessionID == resolution.sessionID, state.occurrenceID == resolution.occurrenceID else { return }
            mediaState = state
            nativeStatus = state.buffering ? .buffering : state.paused ? .paused : .playing
            if reportsUserProgress { queueProgress(state) }
        case .started(let occurrenceID):
            guard occurrenceID == resolution.occurrenceID else { return }
            guard desiredPlaying, !mediaState.paused else { return }
            nativeStatus = mediaState.paused ? .paused : .playing
            Task { [weak self] in
                guard let self, self.reportsUserProgress else { return }
                await self.reportProgressWithFeedback()
            }
        case .failed(let occurrenceID, let error):
            guard occurrenceID == resolution.occurrenceID else { return }
            guard !FilmPlaybackError.isCancelled(error) else { return }
            guard reportsUserProgress else { return }
            actionError = error; nativeStatus = .failed
            Task { [weak self] in
                guard let self, self.reportsUserProgress else { return }
                await self.reportProgressWithFeedback()
                if resolution.mode == "smart" {
                    _ = self.send("switch", parameters: [
                        "failedCandidateId": .string(resolution.candidateID),
                        "paused": .bool(self.mediaState.paused),
                    ])
                }
            }
        case .seekFailed(let occurrenceID, let error):
            // Decision 4: post-commit seek failure preserves occurrenceID & confirmedPosition,
            // reports single error, and never triggers smart source switch.
            guard occurrenceID == resolution.occurrenceID else { return }
            guard !FilmPlaybackError.isCancelled(error) else { return }
            actionError = error
        case .ended(let occurrenceID):
            guard occurrenceID == resolution.occurrenceID else { return }
            nativeStatus = .ended
            Task { [weak self] in
                guard let self, self.reportsUserProgress else { return }
                await self.reportProgressWithFeedback(ended: true)
                if self.snapshot?.player.canNext == true { _ = self.send("next") }
            }
        case .systemOwnerEnded:
            guard retained, retainedMediaReleaseTask == nil else { return }
            retainedMediaReleaseTask = Task { [weak self] in
                guard let self else { return }
                do { try await self.media.stop(sessionID: resolution.sessionID) }
                catch { self.actionError = FilmPlaybackError.from(error) }
                guard self.liveResolution?.occurrenceID == resolution.occurrenceID else { return }
                self.liveResolution = nil; self.mediaState = FilmMediaState(); self.nativeStatus = nil
                self.mediaStopped = true; self.retained = false
                do {
                    let released = try await self.transport.call("session.release", parameters: .object([
                        "sessionId": .string(resolution.sessionID.uuidString.lowercased()),
                    ]))
                    guard released.filmObject?["released"] == .bool(true) else { throw FilmPlaybackError.invalidResponse }
                    self.released = true; self.closeDrained = true
                } catch { self.actionError = FilmPlaybackError.from(error) }
                self.retainedMediaReleaseTask = nil
            }
        }
    }

    func stopMedia(sessionID: UUID, reportProgress: Bool) async throws {
        if reportProgress && reportsUserProgress { try await flushProgress() }
        try await media.stop(sessionID: sessionID)
        if liveResolution?.sessionID == sessionID {
            liveResolution = nil
            mediaState = FilmMediaState()
            nativeStatus = nil
        }
        mediaStopped = true
        await chapterModel.drain()
    }

    public func previewSelectItem(_ itemID: String) {
        guard canSelectFromPresentation, let directory = presentation?.directory,
              let item = directory.items.first(where: { $0.id == itemID })
                ?? directory.rawItems.first(where: { $0.id == itemID }) else { return }
        if !hasSystemOwner {
            if prewarmTask?.target.selectedItemID != itemID { clearPurePrewarm() }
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
        requestedShortVideoMode = shortVideo
        cancelShortVideoPrewarm()
        playbackTask?.cancel()
        playbackTask = nil
        userInitiatedPlayback = true
        let pending = shortVideo || snapshot?.player.shortVideo == true
            ? command("shortvideo", parameters: ["enabled": .bool(shortVideo)]) : commandWorker
        Task { [weak self] in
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
        guard !runtimeClosed else { return }
        desiredPlaying = false
        if let resolution = liveResolution ?? committingResolution,
           media.isCurrent(sessionID: resolution.sessionID, occurrenceID: resolution.occurrenceID) {
            _ = media.pause(sessionID: resolution.sessionID)
        }
    }

    public func activatePlayback() {
        guard !runtimeClosed else { return }
        desiredPlaying = true
        userInitiatedPlayback = true
        if playbackTask != nil && liveResolution == nil {
            desiredPlaying = true
            return
        }
        if let resolution = liveResolution {
            if mediaState.paused && !media.resume(sessionID: resolution.sessionID, userInitiated: true) { _ = send("play", parameters: ["paused": .bool(false)]) }
            return
        }
        if let sessionID = mediaState.sessionID, let occurrenceID = mediaState.occurrenceID, media.isCurrent(sessionID: sessionID, occurrenceID: occurrenceID) {
            media.resume(sessionID: sessionID, userInitiated: true)
        } else if let preparing = committingResolution, media.isCurrent(sessionID: preparing.sessionID, occurrenceID: preparing.occurrenceID) {
            media.resume(sessionID: preparing.sessionID, userInitiated: true)
        } else if canStartPlayback { _ = send("play", parameters: ["paused": .bool(false)]) }
    }

    public func pauseOrResume() {
        guard !runtimeClosed else { return }
        if desiredPlaying || (liveResolution != nil && !mediaState.paused) {
            pausePlayback()
        } else {
            activatePlayback()
        }
    }

    private func scheduleShortVideoPrewarm(from resolution: FilmPlayResolution, payload: FilmPlayPayload?) {
        cancelShortVideoPrewarm()
        guard let coordinator = try? ensureShortVideoPreloadCoordinator(sessionID: resolution.sessionID) else { return }
        if let payload {
            for input in payload.inputs {
                Task { try? await coordinator.cache.cacheDirectMediaBytes(for: input) }
            }
        }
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
        let cache: ShortVideoEpisodeCache
        if let existing = shortVideoEpisodeCache { cache = existing }
        else { cache = try ShortVideoEpisodeCache(sessionID: sessionID, temporaryDirectory: shortVideoTemporaryDirectory) }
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
        guard (!closed || retained), !runtimeClosed, let resolution = liveResolution,
              mediaState.sessionID == resolution.sessionID,
              mediaState.occurrenceID == resolution.occurrenceID,
              media.isCurrent(sessionID: resolution.sessionID, occurrenceID: resolution.occurrenceID) else { return nil }
        return .init(sessionID: resolution.sessionID, occurrenceID: resolution.occurrenceID)
    }

    public func seek(to value: Double) {
        guard value.isFinite, let identity = controlIdentity, mediaState.duration > 0 else { return }
        media.seek(sessionID: identity.sessionID, to: min(mediaState.duration, max(0, value)))
    }
    public func seekByStep(forward: Bool) { seek(to: mediaState.position + (forward ? 1 : -1) * playerPreferences.seekStep) }
    public func setRate(_ value: Double) {
        guard value.isFinite, (0.5...actualEngine.maximumRate).contains(value), let identity = controlIdentity else { return }
        cancelTemporaryRate(); guard identity == controlIdentity else { return }
        media.setRate(sessionID: identity.sessionID, rate: value)
    }
    public func setVolume(_ value: Double) {
        guard value.isFinite, let identity = controlIdentity else { return }
        media.setVolume(sessionID: identity.sessionID, volume: min(1, max(0, value)))
    }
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

    public func beginTemporaryRate() -> UUID? {
        cancelTemporaryRate(); guard let identity = controlIdentity else { return nil }
        let token = UUID(); heldRate = (token, identity)
        media.setTemporaryRate(sessionID: identity.sessionID, rate: min(playerPreferences.holdRate, actualEngine.maximumRate))
        return token
    }
    public func endTemporaryRate(_ token: UUID) { guard heldRate?.token == token else { return }; cancelTemporaryRate() }
    public func cancelTemporaryRate() {
        guard let heldRate else { return }
        self.heldRate = nil
        guard media.isCurrent(sessionID: heldRate.identity.sessionID, occurrenceID: heldRate.identity.occurrenceID) else { return }
        media.setTemporaryRate(sessionID: heldRate.identity.sessionID, rate: nil)
    }

    public func skipChapter() { if let skipSegment { seek(to: skipSegment.end) } }
    func updateChapters(enabled: Bool? = nil) {
        let current = closed ? nil : controlIdentity
        chapterModel.update(sessionID: current?.sessionID, occurrenceID: current?.occurrenceID,
                            chapters: current == nil ? [] : mediaState.chapters,
                            enabled: enabled ?? playerPreferences.recognizesChapters)
    }
    public func startPictureInPicture() { if !runtimeClosed, let sessionID { media.startPictureInPicture(sessionID: sessionID) } }
    public func stopPictureInPicture() { if let sessionID { media.stopPictureInPicture(sessionID: sessionID) } }
    public var hasSystemOwner: Bool { guard let resolution = liveResolution, !released else { return false }; return media.hasSystemOwner(sessionID: resolution.sessionID) }
    public func applicationDidEnterBackground() async {
        if !hasSystemOwner { await suspendForBackground() }
    }

    private func suspendForBackground() async {
        suspended = true
        clearPurePrewarm()
        cancelTemporaryRate()
        pendingOpenActionTask?.cancel()
        observationTask?.cancel()
        cancelPlaybackAdmission()
        queuedCommands.removeAll { $0.mediaIntent }
        guard let sessionID else { return }
        if reportsUserProgress {
            do { try await flushProgress() }
            catch { actionError = FilmPlaybackError.from(error) }
        }
        do { try await stopMedia(sessionID: sessionID, reportProgress: false) }
        catch { mediaStopError = FilmPlaybackError.from(error) }
    }
    #if os(iOS)
    public func setVideoScale(_ scale: FilmVideoScale) {
        if let sessionID { media.setVideoScale(sessionID: sessionID, scale: scale) }
        Task { await preferencesStore.set(\.videoScale, scale) }
    }
    #endif
}

/// Projects normalized Node snapshots for UIKit without client-side JSON scraping or episode inference.
enum FilmPlaybackPresentation {
    static func detail(_ snapshot: FilmPlaybackSnapshot, original: FilmDetail) -> FilmDetail {
        let work = snapshot.work
        let entry = original.item
        let posterURL = artwork(.string(work.poster)) ?? entry.posterURL
        let backdropURL = artwork(.string(work.backdrop)) ?? original.backdropURL
        let logoURL = artwork(.string(work.logo))
        let itemKind = work.kind.map { FilmItemKind(rawValue: $0.rawValue) ?? entry.kind } ?? entry.kind

        let updatedEntry: FilmEntry? = if let base = entry.entry {
            FilmEntry(
                targetId: work.targetID.isEmpty ? base.targetId : work.targetID,
                keyword: work.keyword.isEmpty ? base.keyword : work.keyword,
                title: work.title.isEmpty ? base.title : work.title,
                subtitle: work.subtitle.isEmpty ? base.subtitle : work.subtitle,
                poster: work.poster.isEmpty ? base.poster : work.poster,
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
                poster: work.poster,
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
