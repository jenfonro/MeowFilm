#if os(iOS) || os(macOS)
import Foundation
import Combine
import MeowContracts
import MeowDebug

@MainActor
public protocol PlaybackVideoLoopbackExpiryConfigurable: AnyObject {
    var isLoopbackEntityExpired: ((String) -> Bool)? { get set }
}

/// Coordinates video playback across `KSPlayer` and `AetherKernel`, enforcing
/// two-phase audio takeover via `PlaybackOwnershipCoordinator`, explicit
/// `0.5...engine.maximumRate` rate validation, and Decision 4 post-commit
/// seek failure position holding.
@MainActor
public final class VideoPlaybackCoordinator: ObservableObject {
    @Published public private(set) var snapshot = PlaybackSnapshot()
    @Published public private(set) var currentAttempt: PlayAttempt?
    @Published public private(set) var title = ""
    @Published public private(set) var lastError: Error?
    @Published public private(set) var preferredRate: Double = 1
    @Published public private(set) var volume: Double = 1

    public let progressSubject = CurrentValueSubject<PlaybackProgress, Never>(PlaybackProgress())
    public var currentPosition: Double { activeTransport?.kernel.position ?? core.state.position }
    public var effectiveRate: Double { temporaryVideoRate ?? controlsRate }
    public var wantsPlayback: Bool { core.state.wantsPlayback }
    public var isOutputPlaying: Bool { (activeTransport?.output.rate ?? 0) > 0 }
    public var currentOutput: (any PlaybackVideoOutput)? { activeTransport?.output }
    public var actualRate: Float { activeTransport?.output.rate ?? 0 }

    private let core: PlaybackCoordinatorCore
    private let decoderFactory: PlaybackVideoDecoderFactory?
    public var isLoopbackEntityExpired: ((String) -> Bool)? {
        didSet {
            (activeTransport?.kernel as? any PlaybackVideoLoopbackExpiryConfigurable)?.isLoopbackEntityExpired = isLoopbackEntityExpired
            (candidateTransport?.kernel as? any PlaybackVideoLoopbackExpiryConfigurable)?.isLoopbackEntityExpired = isLoopbackEntityExpired
        }
    }
    public private(set) var videoBufferPolicy: PlaybackVideoBufferPolicy
    private var controlsRate: Double = 1
    private var temporaryVideoRate: Double?
    private var controlsVolume: Double = 1
    private var pendingVolumePersist: (owner: String, value: Double)?
    private var volumePersistenceTask: Task<Void, Never>?
    private var nowPlayingVisible = true
    private(set) var isBackgroundAudioOnly = false

    public func setBackgroundAudioOnly(_ enabled: Bool, attempt: PlayAttempt? = nil) {
        if let attempt, !isCurrent(attempt) { return }
        isBackgroundAudioOnly = enabled
        if let activeTransport, !activeTransport.hasActiveOrStartingPictureInPicture {
            activeTransport.kernel.setBackgroundAudioOnly(enabled)
        }
        if let candidateTransport, !candidateTransport.hasActiveOrStartingPictureInPicture {
            candidateTransport.kernel.setBackgroundAudioOnly(enabled)
        }
    }

    public func clearBackgroundAudioOnlyPolicy() { isBackgroundAudioOnly = false }

    func publishExternalPlaybackIntent(attempt: PlayAttempt, playing: Bool) {
        activeLease?.publishExternalPlaybackIntent(attempt: attempt, playing: playing)
    }

    private var activeTransport: PlaybackVideoLease.OutputSession?
    private weak var activeLease: PlaybackVideoLease?
    private weak var candidateTransport: PlaybackVideoLease.OutputSession?
    private var seekTask: Task<Void, Never>?
    private var retiringTransports: [UUID: Task<Void, Error>] = [:]
    private var retainedTransport: PlaybackVideoLease.OutputSession?
    private var isClosed = false

    public init(
        ownership: PlaybackOwnershipCoordinator, initialBufferPolicy: PlaybackVideoBufferPolicy = .defaultDiskCached, decoderFactory: PlaybackVideoDecoderFactory? = nil
    ) {
        self.core = PlaybackCoordinatorCore(ownership: ownership, volumeOwner: .film)
        self.decoderFactory = decoderFactory
        self.videoBufferPolicy = initialBufferPolicy
        core.onPublish = { [weak self] in
            guard let self else { return }
            self.syncAutomaticPictureInPicture()
            if self.snapshot != self.core.state.snapshot { self.snapshot = self.core.state.snapshot }
            if self.currentAttempt != self.core.state.attempt { self.currentAttempt = self.core.state.attempt }
            if self.title != self.core.state.title { self.title = self.core.state.title }
            if (self.lastError as NSError?) != (self.core.state.error as NSError?) { self.lastError = self.core.state.error }
        }
        core.onDrive = { [weak self] in self?.drivePlayback(token: $0) }
        core.onFailure = { [weak self] in self?.handleFailure($0, token: $1) }
        core.onTeardown = { [weak self] in await self?.teardownFromOwnership(expectedAttempt: $0) }
        core.onExternalPlaybackIntent = { [weak self] in self?.activeLease?.publishExternalPlaybackIntent(attempt: $0, playing: $1) }
        core.onPause = { [weak self] in self?.pause() ?? false }
        core.onResume = { [weak self] in self?.resume() ?? false }
        core.onStop = { [weak self] in self?.stop() }
        core.onSeek = { [weak self] in self?.seek(to: $0) ?? false }
        core.rate = { [weak self] in self?.effectiveRate ?? 1 }
        core.visible = { [weak self] in self?.nowPlayingVisible ?? true }
        core.onInterrupt = { [weak self] in
            try? self?.activeTransport?.kernel.setRate(0)
        }
        Task { [weak self] in
            await self?.reloadSavedVolume()
        }
    }

    public var allowsAutomaticPictureInPicture = false {
        didSet { syncAutomaticPictureInPicture() }
    }

    var canStartAutomaticPictureInPicture: Bool {
        allowsAutomaticPictureInPicture && wantsPlayback &&
            core.state.snapshot.phase != .ended && core.state.snapshot.phase != .failed
    }

    private func syncAutomaticPictureInPicture() {
        #if os(iOS)
        activeTransport?.syncAutomaticPictureInPicture(allowed: canStartAutomaticPictureInPicture)
        #endif
    }

    public func pauseForBackground(attempt: PlayAttempt) {
        guard isCurrent(attempt), let transport = activeTransport else { return }
        seekTask?.cancel(); seekTask = nil
        _ = core.state.cancelSeek()
        core.state.pause()
        temporaryVideoRate = nil
        try? transport.kernel.setRate(0)
        transport.kernel.setBackgroundSuspended(true)
        publish(forceTimeSync: true)
        Task { [ownership = core.ownership] in await ownership.deactivateAudioIfOwned(attempt: attempt) }
    }

    public func resumeFromBackgroundSuspend(attempt: PlayAttempt) {
        guard isCurrent(attempt) else { return }
        activeTransport?.kernel.setBackgroundSuspended(false)
    }

    public func isCurrent(_ attempt: PlayAttempt) -> Bool {
        core.state.attempt == attempt
    }

    public func reloadSavedVolume() async {
        let owner = PlaybackVolumeOwner.film.rawValue
        let stored = await core.ownership.resolvedVolume(for: owner)
        let saved = pendingVolumePersist.flatMap { $0.owner == owner ? $0.value : nil } ?? stored
        controlsVolume = saved
        if volume != saved { volume = saved }
        activeTransport?.output.volume = Float(saved)
    }

    public func bindVideo(
        owner: String = PlaybackVolumeOwner.film.rawValue, commands: PlaybackNavigationCommands = .init(),
        willCommit: @escaping @MainActor () -> (@MainActor () -> Void)? = { nil },
        onEvent: @escaping @MainActor (PlaybackVideoEvent) -> Void
    ) throws -> PlaybackVideoLease {
        let lease = PlaybackVideoLease(
            coordinator: self, owner: owner, willCommit: willCommit, onEvent: onEvent
        )
        try lease.bind(commands: commands)
        return lease
    }

    func bindOwner(
        owner: String, commands: PlaybackNavigationCommands,
        onPlayPause: @escaping @MainActor (PlayAttempt, PlaybackPlayPauseCommand) -> Bool,
        onEvent: @escaping @MainActor (PlaybackEvent) -> Void
    ) throws -> PlaybackOwnerLease {
        try core.owners.bind(owner: owner, commands: commands, onPlayPause: onPlayPause, onEvent: onEvent)
    }

    func makeVideoDecoder(engine: PlaybackVideoEngine? = nil, bufferPolicy: PlaybackVideoBufferPolicy? = nil) throws -> any PlaybackVideoDecoding {
        guard let decoderFactory else { throw PlaybackVideoError.unsupportedFormat }
        let decoder = try decoderFactory(engine, bufferPolicy ?? videoBufferPolicy)
        if let configurable = decoder as? any PlaybackVideoLoopbackExpiryConfigurable {
            configurable.isLoopbackEntityExpired = isLoopbackEntityExpired
        }
        return decoder
    }

    public func updateVideoBufferPolicy(_ policy: PlaybackVideoBufferPolicy) {
        videoBufferPolicy = policy
        activeTransport?.kernel.setBufferPolicy(policy)
    }

    func registerCandidate(_ transport: PlaybackVideoLease.OutputSession) {
        candidateTransport = transport
    }

    func clearCandidate(_ transport: PlaybackVideoLease.OutputSession) {
        if candidateTransport === transport {
            candidateTransport = nil
        }
    }

    func acceptsCandidate(_ transport: PlaybackVideoLease.OutputSession) -> Bool {
        candidateTransport === transport
    }

    var replacementPosition: Double {
        activeTransport?.kernel.position ?? core.state.position
    }

    var replacementPaused: Bool {
        !core.state.wantsPlayback
    }

    var hasActiveReplacementDonor: Bool {
        core.state.snapshot.phase != .ended && core.state.snapshot.phase != .failed
    }

    func prepareAudioAdmission(for owner: String, paused: Bool) async throws {
        guard !paused, !core.state.isInterrupted else { return }
        try await core.ownership.prepareAudioAdmission(for: owner)
    }

    func hasAudioAdmission(paused: Bool) async -> Bool {
        if paused || core.state.isInterrupted { return true }
        return await core.ownership.isAudioSessionActive()
    }

    func commitVideo(
        _ transport: PlaybackVideoLease.OutputSession, lease: PlaybackVideoLease, paused: Bool, retainPrevious: Bool = false, promoted: Bool = false
    ) async throws -> PlayAttempt {
        retainedTransport = nil
        guard !isClosed, candidateTransport === transport else {
            throw PlaybackVideoError.staleAttempt
        }
        try transport.validateForCommit()

        temporaryVideoRate = nil
        let maxRate = transport.kernel.engine.maximumRate
        let requestedRate: Double
        if let initialRate = transport.initialRate {
            requestedRate = initialRate
            guard (0.5...maxRate).contains(requestedRate) else {
                throw PlaybackVideoError.invalidInput
            }
        } else {
            guard controlsRate.isFinite, controlsRate >= 0.5 else {
                throw PlaybackVideoError.invalidInput
            }
            requestedRate = min(controlsRate, maxRate)
        }

        let cachedVolume: Double?
        if let pending = pendingVolumePersist, pending.owner == lease.owner {
            cachedVolume = pending.value
        } else if core.state.attempt?.owner == lease.owner {
            cachedVolume = controlsVolume
        } else {
            cachedVolume = nil
        }
        let savedVolume: Double
        if let cachedVolume {
            savedVolume = cachedVolume
        } else {
            await flushVolumePersistence()
            savedVolume = await core.ownership.resolvedVolume(for: lease.owner)
            guard !isClosed, candidateTransport === transport else { throw PlaybackVideoError.staleAttempt }
        }

        let finishHandoff = lease.willCommit()
        guard candidateTransport === transport else {
            throw PlaybackVideoError.staleAttempt
        }
        try transport.validateForCommit()

        #if os(iOS)
        if activeLease === lease, let pip = activeTransport?.takeActivePictureInPicture() {
            transport.adoptPictureInPicture(pip)
        }
        #endif

        candidateTransport = nil
        let resolvedVolume = pendingVolumePersist.flatMap { $0.owner == lease.owner ? $0.value : nil }
            ?? (core.state.attempt?.owner == lease.owner ? controlsVolume : savedVolume)
        controlsVolume = resolvedVolume
        if volume != resolvedVolume { volume = resolvedVolume }
        controlsRate = requestedRate
        if preferredRate != requestedRate { preferredRate = requestedRate }
        nowPlayingVisible = transport.showsNowPlaying

        let previousTransport = activeTransport
        let previousLease = activeLease

        let token = core.state.beginVideo(
            resourceID: transport.media.resourceID, title: transport.title, owner: lease.owner, autoplay: !paused
        )
        let attempt = PlayAttempt(id: token, owner: lease.owner, resourceID: transport.media.resourceID)
        core.activeToken = token
        core.systemMetadata.begin(attempt)
        core.owners.updateContext(core.state.commandContext)

        activeTransport = transport
        activeLease = lease
        lease.activate(transport)

        await core.claimOwnership(owner: lease.owner, attempt: attempt)

        guard activeTransport === transport, core.activeToken == token else {
            await core.ownership.releaseOwnership(attempt: attempt, deactivateAudio: false)
            throw PlaybackVideoError.staleAttempt
        }

        installVideoCallbacks(transport, lease: lease, token: token)
        core.state.ready(generation: token, duration: transport.kernel.duration, seekable: transport.kernel.seekable)
        core.state.progress(generation: token, position: transport.kernel.position)
        progressSubject.send(PlaybackProgress(
            position: core.state.position, bufferedPosition: transport.kernel.bufferedPosition,
            duration: transport.kernel.duration
        ))
        transport.commit(attempt: attempt, rate: 0, volume: Float(controlsVolume))
        transport.installPictureInPicture(lease: lease, coordinator: self, attempt: attempt)
        lease.commitOutput(transport.output, promoted: promoted)
        if let previousTransport, retainPrevious, !previousTransport.hasActiveOrStartingPictureInPicture {
            previousLease?.detach(previousTransport)
            retainedTransport = previousTransport
        } else if let previousTransport {
            previousLease?.detach(previousTransport)
            let id = UUID(); retiringTransports[id] = Task { [weak self] in defer { Task { @MainActor in self?.retiringTransports.removeValue(forKey: id) } }; try await previousTransport.close() }
        }
        drivePlayback(token: token)
        publish(forceTimeSync: true)
        finishHandoff?()
        return attempt
    }

    func commitWarmSlot(_ transport: PlaybackVideoLease.OutputSession, lease: PlaybackVideoLease, paused: Bool, retainCurrent: Bool) async throws -> (attempt: PlayAttempt, retained: PlaybackVideoLease.OutputSession?) {
        candidateTransport = transport
        do {
            let attempt = try await commitVideo(transport, lease: lease, paused: paused, retainPrevious: retainCurrent, promoted: true)
            return (attempt, retainedTransport)
        } catch {
            if candidateTransport === transport { candidateTransport = nil }
            throw error
        }
    }

    @discardableResult
    public func pause(attempt: PlayAttempt? = nil) -> Bool {
        if let attempt, !isCurrent(attempt) { return false }
        guard let token = core.activeToken, core.state.accepts(token) || core.state.snapshot.phase == .failed else { return false }
        core.state.pause()
        temporaryVideoRate = nil
        try? activeTransport?.kernel.setRate(0)
        publish(forceTimeSync: true)
        return true
    }

    @discardableResult
    public func resume(attempt: PlayAttempt? = nil, userInitiated: Bool = true) -> Bool {
        core.resume(attempt: attempt, userInitiated: userInitiated, forceTimeSync: true)
    }

    public func deactivateAudioIfEnded(attempt: PlayAttempt) {
        guard isCurrent(attempt), core.state.snapshot.phase == .ended || core.state.snapshot.phase == .failed else { return }
        Task { [ownership = core.ownership] in await ownership.deactivateAudioIfOwned(attempt: attempt) }
    }

    @discardableResult
    public func seek(
        to position: TimeInterval, attempt: PlayAttempt? = nil, completion: (@MainActor () -> Void)? = nil
    ) -> Bool {
        if let attempt, !isCurrent(attempt) { return false }
        guard let token = core.activeToken, core.requestSeek(to: position, completion: completion) else { return false }
        seekTask?.cancel(); seekTask = nil
        drivePlayback(token: token)
        publish()
        return true
    }

    @discardableResult
    public func setPreferredRate(_ rate: Double, attempt: PlayAttempt? = nil) throws -> Bool {
        if let attempt, !isCurrent(attempt) { return false }
        let maxRate = activeTransport?.kernel.engine.maximumRate ?? PlaybackVideoEngine.defaultEngine.maximumRate
        guard rate.isFinite, (0.5...maxRate).contains(rate) else {
            throw PlaybackVideoError.invalidInput
        }
        controlsRate = rate
        if preferredRate != rate { preferredRate = rate }
        if core.state.shouldPlay, let transport = activeTransport {
            try transport.kernel.setRate(Float(temporaryVideoRate ?? rate))
        }
        syncNowPlaying(forceTimeSync: true)
        return true
    }

    @discardableResult
    public func setTemporaryVideoRate(_ rate: Double?, attempt: PlayAttempt? = nil) throws -> Bool {
        if let attempt, !isCurrent(attempt) { return false }
        if let rate {
            let maxRate = activeTransport?.kernel.engine.maximumRate ?? PlaybackVideoEngine.defaultEngine.maximumRate
            guard rate.isFinite, (0.5...maxRate).contains(rate) else {
                throw PlaybackVideoError.invalidInput
            }
            temporaryVideoRate = rate
        } else {
            temporaryVideoRate = nil
        }
        if core.state.shouldPlay, let transport = activeTransport {
            try transport.kernel.setRate(Float(temporaryVideoRate ?? controlsRate))
        }
        syncNowPlaying(forceTimeSync: true)
        return true
    }

    @discardableResult
    public func setVolume(_ value: Double, persist: Bool = true, attempt: PlayAttempt? = nil) -> Bool {
        if let attempt, !isCurrent(attempt) { return false }
        guard value.isFinite, (0...1).contains(value) else { return false }
        controlsVolume = value
        if volume != value { volume = value }
        activeTransport?.output.volume = Float(value)
        let owner = core.state.attempt?.owner ?? PlaybackVolumeOwner.film.rawValue
        pendingVolumePersist = (owner, value)
        if persist { Task { await flushVolumePersistence() } }
        return true
    }

    public func flushVolumePersistence() async {
        while let volumePersistenceTask { await volumePersistenceTask.value }
        guard let pending = pendingVolumePersist else { return }
        let save = Task {
            await core.ownership.saveVolume(pending.value, for: pending.owner)
            if pendingVolumePersist?.owner == pending.owner, pendingVolumePersist?.value == pending.value {
                pendingVolumePersist = nil
            }
            volumePersistenceTask = nil
        }
        volumePersistenceTask = save
        await save.value
    }

    public func muteOutputTemporarily(attempt: PlayAttempt? = nil) {
        if let attempt, !isCurrent(attempt) { return }
        activeTransport?.output.volume = 0
    }

    @discardableResult
    public func setNowPlayingVisible(_ visible: Bool, attempt: PlayAttempt? = nil) -> Bool {
        if let attempt, !isCurrent(attempt) { return false }
        nowPlayingVisible = visible
        syncNowPlaying(forceTimeSync: false)
        return true
    }

    public func stop(attempt: PlayAttempt? = nil) {
        if let attempt, !isCurrent(attempt) { return }
        clearBackgroundAudioOnlyPolicy()
        Task { await flushVolumePersistence() }
        let stoppedAttempt = core.state.attempt
        core.activeToken = nil; temporaryVideoRate = nil
        seekTask?.cancel(); seekTask = nil
        core.state.stop()
        core.systemMetadata.end()
        core.owners.updateContext(core.state.commandContext)
        if let transport = activeTransport {
            activeTransport = nil
            activeLease?.detach(transport)
            activeLease = nil
            let id = UUID(); retiringTransports[id] = Task { [weak self] in defer { Task { @MainActor in self?.retiringTransports.removeValue(forKey: id) } }; try await transport.close() }
        }
        if let stoppedAttempt {
            Task { [ownership = core.ownership] in
                await ownership.releaseOwnership(attempt: stoppedAttempt, deactivateAudio: true)
            }
        }
        publish()
    }

    func drainVideo() async throws {
        await flushVolumePersistence()
        seekTask?.cancel(); seekTask = nil
        if let transport = activeTransport {
            activeTransport = nil
            activeLease?.detach(transport)
            activeLease = nil
            try await transport.close()
        }
        for task in retiringTransports.values { _ = try? await task.value }; retiringTransports.removeAll()
    }

    public func close() async throws {
        clearBackgroundAudioOnlyPolicy()
        isClosed = true
        await flushVolumePersistence()
        let attempt = core.state.attempt
        core.activeToken = nil; temporaryVideoRate = nil
        try await drainVideo()
        core.state.stop()
        if let attempt {
            await core.ownership.releaseOwnership(attempt: attempt, deactivateAudio: true)
        }
        publish()
    }

    // MARK: - Private

    private func installVideoCallbacks(
        _ transport: PlaybackVideoLease.OutputSession, lease: PlaybackVideoLease, token: UUID
    ) {
        transport.kernel.onFailure = { [weak self, weak transport] error in
            guard let self, let transport, self.activeTransport === transport, self.core.activeToken == token else { return }
            self.handleFailure(PlaybackVideoLease.error(error), token: token)
        }
        transport.kernel.onProgress = { [weak self, weak transport] position in
            guard let self, let transport, self.activeTransport === transport, self.core.activeToken == token else { return }
            self.core.state.updateCapabilities(generation: token, duration: transport.kernel.duration, seekable: transport.kernel.seekable)
            self.core.state.progress(generation: token, position: position)
            self.progressSubject.send(PlaybackProgress(
                position: self.core.state.position, bufferedPosition: transport.kernel.bufferedPosition,
                duration: transport.kernel.duration
            ))
            self.publish()
        }
        transport.kernel.onTransportRate = { [weak self, weak transport] rate in
            guard let self, let transport, self.activeTransport === transport, self.core.activeToken == token,
                  self.core.state.shouldPlay else { return }
            if rate > 0 {
                self.core.state.rateChanged(generation: token, rate: Double(rate), position: transport.kernel.position)
                self.core.state.transport(generation: token, state: .playing, rate: Double(rate))
            } else {
                self.core.state.stalled(generation: token)
            }
            self.publish()
        }
        transport.kernel.onPlaybackIntent = { [weak self, weak transport] playing in
            guard let self, let transport, self.activeTransport === transport, self.core.activeToken == token else { return }
            if self.handleSystemCommand(playing ? .play : .pause, generation: token, route: nil),
               let attempt = self.core.state.attempt {
                lease.publishExternalPlaybackIntent(attempt: attempt, playing: playing)
            }
        }
        transport.kernel.onEnd = { [weak self, weak transport] in
            guard let self, let transport, self.activeTransport === transport, self.core.state.end(generation: token) else { return }
            self.temporaryVideoRate = nil
            try? transport.kernel.setRate(0)
            self.publish()
        }
    }

    private func drivePlayback(token: UUID) {
        guard core.activeToken == token, let transport = activeTransport else { return }
        if let seek = core.state.takeSeekIfPossible() {
            driveSeek(seek, token: token)
            return
        }
        guard core.state.shouldPlay else {
            try? transport.kernel.setRate(0)
            return
        }
        do {
            try transport.kernel.setRate(Float(effectiveRate))
            if effectiveRate > 0 && core.state.snapshot.phase != .playing {
                core.state.transport(generation: token, state: .playing, rate: effectiveRate)
            }
        } catch {
            handleFailure(PlaybackVideoLease.error(error), token: token)
        }
    }

    private func driveSeek(_ seek: PlaybackStateMachine.Seek, token: UUID) {
        guard let transport = activeTransport, let lease = activeLease else { return }
        seekTask?.cancel()
        seekTask = Task { [weak self, weak transport, weak lease] in
            guard let self, let transport else { return }
            do {
                let actual = try await transport.kernel.seek(to: seek.position)
                guard !Task.isCancelled, self.activeTransport === transport, self.core.activeToken == token, self.core.state.acceptsSeek(seek) else { return }
                self.core.state.completeSeek(seek, actualPosition: actual)
                self.progressSubject.send(PlaybackProgress(
                    position: self.core.state.position, bufferedPosition: transport.kernel.bufferedPosition,
                    duration: transport.kernel.duration
                ))
                self.drivePlayback(token: token)
                self.publish(forceTimeSync: true)
            } catch {
                // Decision 4: post-commit seek failure/cancellation holds confirmedPosition and
                // reports seekFailed without tearing down the session or triggering source switch.
                guard self.activeTransport === transport, self.core.activeToken == token, self.core.state.acceptsSeek(seek) else { return }
                let mapped = PlaybackVideoLease.error(error)
                self.core.state.failSeek(seek)
                self.drivePlayback(token: token)
                self.progressSubject.send(PlaybackProgress(
                    position: self.core.state.position, bufferedPosition: transport.kernel.bufferedPosition,
                    duration: transport.kernel.duration
                ))
                self.publish(forceTimeSync: true)
                if mapped != .cancelled {
                    lease?.emitSeekFailed(mapped, transport: transport, attempt: self.core.state.attempt)
                }
            }
        }
    }

    private func handleFailure(_ error: Error, token: UUID) {
        guard core.activeToken == token else { return }
        temporaryVideoRate = nil
        core.state.fail(error, generation: token)
        if let attempt = core.state.attempt {
            Task { [ownership = core.ownership] in
                await ownership.releaseOwnership(attempt: attempt, deactivateAudio: true)
            }
        }
        publish()
    }

    func handleSystemCommand(_ command: PlaybackTransportCommand, generation: UUID, route: PlaybackPlayPauseRoute?) -> Bool {
        core.handleSystemCommand(command, generation: generation, route: route)
    }

    private func teardownFromOwnership(expectedAttempt: PlayAttempt) async {
        guard core.state.attempt == expectedAttempt else { return }
        clearBackgroundAudioOnlyPolicy()
        core.activeToken = nil; temporaryVideoRate = nil
        seekTask?.cancel(); seekTask = nil
        core.state.stop()
        core.systemMetadata.end()
        core.owners.updateContext(core.state.commandContext)
        if let transport = activeTransport {
            activeTransport = nil
            activeLease?.detach(transport)
            activeLease = nil
            try? await transport.close()
        }
        publish()
    }

    private func publish(forceTimeSync: Bool = false) {
        core.publish(forceTimeSync: forceTimeSync)
    }

    private func syncNowPlaying(forceTimeSync: Bool) {
        core.syncNowPlaying(forceTimeSync: forceTimeSync)
    }
}
#endif
