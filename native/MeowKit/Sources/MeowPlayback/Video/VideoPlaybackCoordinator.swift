#if os(iOS) || os(macOS)
import Foundation
import Combine
import MeowContracts
import MeowDebug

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
    public var currentPosition: Double { activeTransport?.position ?? state.position }
    public var effectiveRate: Double { temporaryVideoRate ?? controlsRate }
    public var wantsPlayback: Bool { state.wantsPlayback }
    public var isOutputPlaying: Bool { (activeTransport?.output.rate ?? 0) > 0 }
    public var actualRate: Float { activeTransport?.output.rate ?? 0 }

    private let ownership: PlaybackOwnershipCoordinator
    private let decoderFactory: PlaybackVideoDecoderFactory?
    private let owners = PlaybackOwnerRouter()
    private let seekCompletions = PlaybackSeekCompletions()
    private var state = PlaybackStateMachine()
    private var systemMetadata = PlaybackNowPlayingMetadataState()
    private var controlsRate: Double = 1
    private var temporaryVideoRate: Double?
    private var controlsVolume: Double = 1
    private var nowPlayingVisible = true

    private var activeTransport: PlaybackVideoTransport?
    private weak var activeLease: PlaybackVideoLease?
    private weak var candidateTransport: PlaybackVideoTransport?
    private var seekTask: Task<Void, Never>?
    private var activeToken: UUID?
    private var isClosed = false

    public init(
        ownership: PlaybackOwnershipCoordinator,
        decoderFactory: PlaybackVideoDecoderFactory? = nil
    ) {
        self.ownership = ownership
        self.decoderFactory = decoderFactory
        owners.onBindingsChanged = { [weak self] in
            self?.syncNowPlaying(forceTimeSync: false)
        }
        Task { [weak self] in
            await self?.reloadSavedVolume()
        }
    }

    public func isCurrent(_ attempt: PlayAttempt) -> Bool {
        state.attempt == attempt
    }

    public func reloadSavedVolume() async {
        let saved = await ownership.resolvedVolume(for: PlaybackVolumeOwner.film.rawValue)
        controlsVolume = saved
        if volume != saved { volume = saved }
        activeTransport?.setVolume(Float(saved))
    }

    public func bindVideo(
        owner: String = PlaybackVolumeOwner.film.rawValue,
        commands: PlaybackNavigationCommands = .init(),
        willCommit: @escaping @MainActor () -> (@MainActor () -> Void)? = { nil },
        onEvent: @escaping @MainActor (PlaybackVideoEvent) -> Void
    ) throws -> PlaybackVideoLease {
        let lease = PlaybackVideoLease(
            coordinator: self,
            owner: owner,
            willCommit: willCommit,
            onEvent: onEvent
        )
        try lease.bind(commands: commands)
        return lease
    }

    func bindOwner(
        owner: String,
        commands: PlaybackNavigationCommands,
        onPlayPause: @escaping @MainActor (PlayAttempt, PlaybackPlayPauseCommand) -> Bool,
        onEvent: @escaping @MainActor (PlaybackEvent) -> Void
    ) throws -> PlaybackOwnerLease {
        try owners.bind(owner: owner, commands: commands, onPlayPause: onPlayPause, onEvent: onEvent)
    }

    func makeVideoDecoder(engine: PlaybackVideoEngine? = nil) throws -> any PlaybackVideoDecoding {
        guard let decoderFactory else { throw PlaybackVideoError.unsupportedFormat }
        return try decoderFactory(engine)
    }

    func registerCandidate(_ transport: PlaybackVideoTransport) {
        candidateTransport = transport
    }

    func clearCandidate(_ transport: PlaybackVideoTransport) {
        if candidateTransport === transport {
            candidateTransport = nil
        }
    }

    func acceptsCandidate(_ transport: PlaybackVideoTransport) -> Bool {
        candidateTransport === transport
    }

    var replacementPosition: Double {
        activeTransport?.position ?? state.position
    }

    var replacementPaused: Bool {
        !state.wantsPlayback
    }

    func prepareAudioAdmission(for owner: String, paused: Bool) async throws {
        guard !paused, !state.isInterrupted else { return }
        try await ownership.prepareAudioAdmission(for: owner)
    }

    func hasAudioAdmission(paused: Bool) async -> Bool {
        if paused || state.isInterrupted { return true }
        return await ownership.isAudioSessionActive()
    }

    func commitVideo(
        _ transport: PlaybackVideoTransport,
        lease: PlaybackVideoLease,
        paused: Bool
    ) async throws -> PlayAttempt {
        guard !isClosed, candidateTransport === transport else {
            throw PlaybackVideoError.staleAttempt
        }
        try transport.validateForCommit()

        let requestedRate = transport.initialRate ?? controlsRate
        let maxRate = transport.kernel.engine.maximumRate
        guard requestedRate.isFinite, (0.5...maxRate).contains(requestedRate) else {
            throw PlaybackVideoError.invalidInput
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
        let resolvedVolume = await ownership.resolvedVolume(for: lease.owner)
        controlsVolume = resolvedVolume
        if volume != resolvedVolume { volume = resolvedVolume }
        controlsRate = requestedRate
        if preferredRate != requestedRate { preferredRate = requestedRate }
        nowPlayingVisible = transport.showsNowPlaying

        let previousTransport = activeTransport
        let previousLease = activeLease

        let token = state.beginVideo(
            resourceID: transport.media.resourceID,
            title: transport.title,
            owner: lease.owner,
            autoplay: !paused
        )
        let attempt = PlayAttempt(id: token, owner: lease.owner, resourceID: transport.media.resourceID)
        activeToken = token
        systemMetadata.begin(attempt)
        owners.updateContext(state.commandContext)

        activeTransport = transport
        activeLease = lease
        lease.activate(transport)

        await ownership.claimOwnership(
            owner: lease.owner,
            attempt: attempt,
            onTeardown: { [weak self] in
                await self?.teardownFromOwnership(expectedAttempt: attempt)
            },
            onSystemEvent: { [weak self] event, gen in
                self?.handleSystemEvent(event, generation: gen)
            },
            onCommand: { [weak self] command, gen, route in
                self?.handleSystemCommand(command, generation: gen, route: route) ?? false
            },
            onNavigation: { [weak self] route in
                self?.owners.perform(route) ?? false
            },
            onOutputUnavailable: { [weak self] in
                _ = self?.pause()
                self?.owners.outputUnavailable()
            }
        )

        guard activeTransport === transport, activeToken == token else {
            await ownership.releaseOwnership(attempt: attempt, deactivateAudio: false)
            throw PlaybackVideoError.staleAttempt
        }

        if let previousTransport {
            previousLease?.detach(previousTransport)
            try? await previousTransport.close()
        }

        installVideoCallbacks(transport, lease: lease, token: token)
        state.ready(generation: token, duration: transport.duration, seekable: transport.seekable)
        state.progress(generation: token, position: transport.position)
        progressSubject.send(PlaybackProgress(
            position: state.position,
            bufferedPosition: transport.bufferedPosition,
            duration: transport.duration
        ))
        transport.commit(attempt: attempt, rate: 0, volume: Float(controlsVolume))
        lease.commitOutput(transport.output)
        transport.installPictureInPicture(lease: lease, coordinator: self, attempt: attempt)
        drivePlayback(token: token)
        publish(forceTimeSync: true)
        finishHandoff?()
        return attempt
    }

    @discardableResult
    public func pause(attempt: PlayAttempt? = nil) -> Bool {
        if let attempt, !isCurrent(attempt) { return false }
        guard let token = activeToken, state.accepts(token) || state.snapshot.phase == .failed else { return false }
        state.pause()
        temporaryVideoRate = nil
        try? activeTransport?.setRate(0)
        publish(forceTimeSync: true)
        return true
    }

    @discardableResult
    public func resume(attempt: PlayAttempt? = nil, userInitiated: Bool = true) -> Bool {
        if let attempt, !isCurrent(attempt) { return false }
        guard let token = activeToken, state.resume(userInitiated: userInitiated) else { return false }
        if state.requestsAudioAdmission {
            let owner = state.attempt?.owner ?? PlaybackVolumeOwner.film.rawValue
            Task { [weak self] in
                guard let self else { return }
                do {
                    try await self.ownership.prepareAudioAdmission(for: owner)
                    await MainActor.run {
                        guard self.activeToken == token else { return }
                        self.state.audioSessionActivated(generation: token)
                        self.drivePlayback(token: token)
                        self.publish(forceTimeSync: true)
                    }
                } catch {
                    await MainActor.run {
                        guard self.activeToken == token else { return }
                        self.state.audioSessionUnavailable(generation: token)
                        self.publish(forceTimeSync: true)
                    }
                }
            }
        } else {
            drivePlayback(token: token)
        }
        publish(forceTimeSync: true)
        return true
    }

    @discardableResult
    public func seek(
        to position: TimeInterval,
        attempt: PlayAttempt? = nil,
        completion: (@MainActor (PlaybackSeekResult) -> Void)? = nil
    ) -> Bool {
        if let attempt, !isCurrent(attempt) { return false }
        guard let token = activeToken, let current = state.attempt,
              state.requestSeek(to: position),
              let pending = state.pendingSeek else { return false }
        if let completion {
            guard seekCompletions.register(operationID: pending.id, attempt: current, completion: completion) else {
                state.cancelSeek()
                return false
            }
        }
        seekTask?.cancel()
        seekTask = nil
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
        if state.shouldPlay, let transport = activeTransport {
            try transport.setRate(Float(temporaryVideoRate ?? rate))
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
        if state.shouldPlay, let transport = activeTransport {
            try transport.setRate(Float(temporaryVideoRate ?? controlsRate))
        }
        syncNowPlaying(forceTimeSync: true)
        return true
    }

    @discardableResult
    public func setVolume(_ value: Double, attempt: PlayAttempt? = nil) -> Bool {
        if let attempt, !isCurrent(attempt) { return false }
        guard value.isFinite, (0...1).contains(value) else { return false }
        controlsVolume = value
        if volume != value { volume = value }
        activeTransport?.setVolume(Float(value))
        let owner = state.attempt?.owner ?? PlaybackVolumeOwner.film.rawValue
        Task { [ownership] in
            await ownership.saveVolume(value, for: owner)
        }
        return true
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
        let stoppedAttempt = state.attempt
        activeToken = nil
        temporaryVideoRate = nil
        seekTask?.cancel()
        seekTask = nil
        state.stop()
        systemMetadata.end()
        owners.updateContext(state.commandContext)
        if let transport = activeTransport {
            activeTransport = nil
            activeLease?.detach(transport)
            activeLease = nil
            Task {
                try? await transport.close()
            }
        }
        if let stoppedAttempt {
            Task { [ownership] in
                await ownership.releaseOwnership(attempt: stoppedAttempt, deactivateAudio: true)
            }
        }
        publish()
    }

    func drainVideo() async throws {
        seekTask?.cancel()
        seekTask = nil
        if let transport = activeTransport {
            activeTransport = nil
            activeLease?.detach(transport)
            activeLease = nil
            try await transport.close()
        }
    }

    public func close() async throws {
        isClosed = true
        let attempt = state.attempt
        activeToken = nil
        temporaryVideoRate = nil
        try await drainVideo()
        state.stop()
        if let attempt {
            await ownership.releaseOwnership(attempt: attempt, deactivateAudio: true)
        }
        publish()
    }

    // MARK: - Private

    private func installVideoCallbacks(
        _ transport: PlaybackVideoTransport,
        lease: PlaybackVideoLease,
        token: UUID
    ) {
        transport.kernel.onFailure = { [weak self, weak transport] error in
            guard let self, let transport, self.activeTransport === transport, self.activeToken == token else { return }
            self.handleFailure(PlaybackVideoLease.error(error), token: token)
        }
        transport.kernel.onProgress = { [weak self, weak transport] position in
            guard let self, let transport, self.activeTransport === transport, self.activeToken == token else { return }
            self.state.updateCapabilities(generation: token, duration: transport.duration, seekable: transport.seekable)
            self.state.progress(generation: token, position: position)
            self.progressSubject.send(PlaybackProgress(
                position: self.state.position,
                bufferedPosition: transport.bufferedPosition,
                duration: transport.duration
            ))
            self.publish()
        }
        transport.kernel.onTransportRate = { [weak self, weak transport] rate in
            guard let self, let transport, self.activeTransport === transport, self.activeToken == token,
                  self.state.shouldPlay else { return }
            if rate > 0 {
                self.state.rateChanged(generation: token, rate: Double(rate), position: transport.position)
                self.state.transport(generation: token, state: .playing, rate: Double(rate))
            } else {
                self.state.stalled(generation: token)
            }
            self.publish()
        }
        transport.kernel.onPlaybackIntent = { [weak self, weak transport] playing in
            guard let self, let transport, self.activeTransport === transport, self.activeToken == token else { return }
            _ = self.handleSystemCommand(playing ? .play : .pause, generation: token, route: nil)
        }
        transport.kernel.onEnd = { [weak self, weak transport] in
            guard let self, let transport, self.activeTransport === transport, self.state.end(generation: token) else { return }
            self.temporaryVideoRate = nil
            try? transport.setRate(0)
            if let attempt = self.state.attempt {
                Task { [ownership = self.ownership] in
                    await ownership.deactivateAudioIfOwned(attempt: attempt)
                }
            }
            self.publish()
        }
    }

    private func drivePlayback(token: UUID) {
        guard activeToken == token, let transport = activeTransport else { return }
        if let seek = state.takeSeekIfPossible() {
            driveSeek(seek, token: token)
            return
        }
        guard state.shouldPlay else {
            try? transport.setRate(0)
            return
        }
        do {
            try transport.setRate(Float(effectiveRate))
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
                let actual = try await transport.seek(to: seek.position)
                guard !Task.isCancelled, self.activeTransport === transport, self.activeToken == token else { return }
                self.state.completeSeek(seek, actualPosition: actual)
                self.progressSubject.send(PlaybackProgress(
                    position: self.state.position,
                    bufferedPosition: transport.bufferedPosition,
                    duration: transport.duration
                ))
                self.drivePlayback(token: token)
                self.publish(forceTimeSync: true)
            } catch {
                // Decision 4: post-commit seek failure/cancellation holds confirmedPosition and
                // reports seekFailed without tearing down the session or triggering source switch.
                guard self.activeTransport === transport, self.activeToken == token else { return }
                let mapped = PlaybackVideoLease.error(error)
                let outcome: PlaybackSeekResult.Outcome = mapped == .cancelled ? .cancelled : .failed
                self.state.failSeek(seek, outcome: outcome)
                self.progressSubject.send(PlaybackProgress(
                    position: self.state.position,
                    bufferedPosition: transport.bufferedPosition,
                    duration: transport.duration
                ))
                self.publish(forceTimeSync: true)
                if mapped != .cancelled {
                    lease?.emitSeekFailed(mapped, transport: transport, attempt: self.state.attempt)
                }
            }
        }
    }

    private func handleFailure(_ error: Error, token: UUID) {
        guard activeToken == token else { return }
        temporaryVideoRate = nil
        state.fail(error, generation: token)
        if let attempt = state.attempt {
            Task { [ownership] in
                await ownership.releaseOwnership(attempt: attempt, deactivateAudio: true)
            }
        }
        publish()
    }

    private func handleSystemEvent(_ event: PlaybackSystemEvent, generation: UUID) {
        guard activeToken == generation else { return }
        switch event {
        case .interruptionBegan:
            state.interruptionBegan()
            try? activeTransport?.setRate(0)
            publish()
        case .interruptionEnded(let shouldResume):
            state.interruptionEnded(shouldResume: shouldResume)
            if state.shouldPlay {
                let owner = state.attempt?.owner ?? PlaybackVolumeOwner.film.rawValue
                Task { [weak self] in
                    guard let self else { return }
                    do {
                        try await self.ownership.prepareAudioAdmission(for: owner)
                        await MainActor.run {
                            guard self.activeToken == generation else { return }
                            self.drivePlayback(token: generation)
                            self.publish()
                        }
                    } catch {
                        await MainActor.run {
                            guard self.activeToken == generation else { return }
                            self.state.audioSessionUnavailable(generation: generation)
                            self.publish()
                        }
                    }
                }
            } else {
                publish()
            }
        case .mediaServicesReset:
            handleFailure(NativePlaybackError.mediaServicesReset, token: generation)
        }
    }

    func handleSystemCommand(
        _ command: PlaybackTransportCommand,
        generation: UUID,
        route: PlaybackPlayPauseRoute?
    ) -> Bool {
        guard activeToken == generation, state.commandContext.accepts(command, generation: generation) else { return false }
        switch command {
        case .play:
            if let route { return owners.perform(.play, route: route) }
            return resume()
        case .pause:
            if let route { return owners.perform(.pause, route: route) }
            return pause()
        case .toggle:
            if let route { return owners.perform(.toggle(wantsPlayback: state.wantsPlayback), route: route) }
            return state.wantsPlayback ? pause() : resume()
        case .stop:
            stop()
            return true
        case .seek(let target):
            return seek(to: target)
        }
    }

    private func teardownFromOwnership(expectedAttempt: PlayAttempt) async {
        guard state.attempt == expectedAttempt else { return }
        activeToken = nil
        temporaryVideoRate = nil
        seekTask?.cancel()
        seekTask = nil
        state.stop()
        systemMetadata.end()
        owners.updateContext(state.commandContext)
        if let transport = activeTransport {
            activeTransport = nil
            activeLease?.detach(transport)
            activeLease = nil
            try? await transport.close()
        }
        publish()
    }

    private func publish(forceTimeSync: Bool = false) {
        if snapshot != state.snapshot { snapshot = state.snapshot }
        if currentAttempt != state.attempt { currentAttempt = state.attempt }
        if title != state.title { title = state.title }
        if (lastError as NSError?) != (state.error as NSError?) { lastError = state.error }
        owners.updateContext(state.commandContext)
        seekCompletions.enqueue(state.takeSeekResults())
        owners.enqueue(state.takeEvents())
        syncNowPlaying(forceTimeSync: forceTimeSync)
        seekCompletions.deliverPending()
        owners.deliverPending()
    }

    private func syncNowPlaying(forceTimeSync: Bool) {
        #if os(iOS)
        let attempt = state.attempt
        let metadata = state.isPlayable ? systemMetadata.value(for: attempt, fallbackTitle: state.title) : nil
        let nav = owners.navigationRoutes
        let pp = owners.playPauseRoute
        let rate = Float(effectiveRate)
        let canSeek = state.canSeek
        let snap = state.snapshot
        let pos = state.position
        let visible = nowPlayingVisible
        ownership.updateNowPlayingOnMain(
            snapshot: snap,
            position: pos,
            attempt: attempt,
            metadata: metadata,
            rate: rate,
            canSeek: canSeek,
            navigation: nav,
            playPause: pp,
            showsNowPlaying: visible,
            forceTimeSync: forceTimeSync
        )
        #endif
    }
}
#endif
