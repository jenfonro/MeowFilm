#if os(iOS) || os(macOS)
import Foundation
import Combine
import MeowAudio
import MeowContracts
import MeowDebug

/// Off-main actor orchestrating `AudioPlaybackSession` events, progress, and seeks.
private actor MusicAudioDriver {
    private var stateTask: Task<Void, Never>?
    private var progressTask: Task<Void, Never>?

    func attach(
        session: AudioPlaybackSession,
        onState: @escaping @MainActor (AudioPlaybackSession.StateEvent) -> Void,
        onProgress: @escaping @MainActor (Double) -> Void
    ) {
        detach()
        stateTask = Task {
            for await event in session.stateEvents {
                if Task.isCancelled { break }
                await onState(event)
            }
        }
        progressTask = Task {
            for await position in session.progressEvents {
                if Task.isCancelled { break }
                await onProgress(position)
            }
        }
    }

    func detach() {
        stateTask?.cancel()
        stateTask = nil
        progressTask?.cancel()
        progressTask = nil
    }
}

/// Coordinates music playback, two-phase seamless handoff (`prepareReplacement` /
/// `commitReplacement` / `discardReplacement`), and `AudioPlaybackSession`
/// orchestration off-main, publishing discrete state and high-frequency
/// `PlaybackProgress` separately for UI consumers.
@MainActor
public final class MusicPlaybackCoordinator: ObservableObject {
    @Published public private(set) var snapshot = PlaybackSnapshot()
    @Published public private(set) var currentAttempt: PlayAttempt?
    @Published public private(set) var title = ""
    @Published public private(set) var lastError: Error?
    @Published public private(set) var preferredRate: Double = 1
    @Published public private(set) var volume: Double = 1

    public let progressSubject = CurrentValueSubject<PlaybackProgress, Never>(PlaybackProgress())
    public var currentPosition: Double { progressSubject.value.position }
    public var effectiveRate: Double { controlsRate }
    public var wantsPlayback: Bool { state.wantsPlayback }
    public private(set) var isOutputPlaying = false
    public private(set) var actualRate: Float = 0
    public var hasActiveMusicInput: Bool { activeMedia != nil }
    public var hasMusicOutput: Bool { activeMedia?.session != nil }
    public var isMusicPrepared: Bool { activeMedia?.isReady == true }

    private let ownership: PlaybackOwnershipCoordinator
    private let driver = MusicAudioDriver()
    private let owners = PlaybackOwnerRouter()
    private let seekCompletions = PlaybackSeekCompletions()
    private var state = PlaybackStateMachine()
    private var systemMetadata = PlaybackNowPlayingMetadataState()
    private var controlsRate: Double = 1
    private var controlsVolume: Double = 1
    private var activeMedia: PlaybackAudioMedia?
    private var preparationTask: Task<Void, Never>?
    private var seekTask: Task<Void, Never>?
    private var activeToken: UUID?
    private var replacementAdmission = UUID()
    private var replacementOwner: String?
    private var failedReplacementAutoplay = false
    private var preparedReplacements: [ObjectIdentifier: PlaybackPreparedReplacement] = [:]
    private var audioStats: (bufferedFrames: Int, bufferedSeconds: Double, underruns: UInt64) = (0, 0, 0)
    private var isClosed = false

    public init(ownership: PlaybackOwnershipCoordinator) {
        self.ownership = ownership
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
        let saved = await ownership.resolvedVolume(for: PlaybackVolumeOwner.music.rawValue)
        controlsVolume = saved
        if volume != saved { volume = saved }
        if let session = activeMedia?.session {
            await session.setVolume(Float(saved))
        }
    }

    public func bind(
        owner: String,
        commands: PlaybackNavigationCommands = .init(),
        onPlayPause: (@MainActor (PlayAttempt, PlaybackPlayPauseCommand) -> Bool)? = nil,
        onOutputUnavailable: (@MainActor () -> Void)? = nil,
        onEvent: @escaping @MainActor (PlaybackEvent) -> Void
    ) throws -> PlaybackOwnerLease {
        let lease = try owners.bind(
            owner: owner,
            commands: commands,
            onPlayPause: onPlayPause,
            onOutputUnavailable: onOutputUnavailable,
            onEvent: onEvent
        )
        #if os(iOS)
        let subscribed = owners.hasOutputSubscribers
        Task { [ownership] in
            await MainActor.run {
                ownership.updateOutputSubscriptionOnMain(subscribed)
            }
        }
        #endif
        return lease
    }

    @discardableResult
    public func playAttempt(
        resource: PlaybackResource,
        owner: String = "music",
        autoplay: Bool = true,
        network: PlaybackNetworkOptions = .init()
    ) -> PlayAttempt {
        let token = state.begin(resource: resource, owner: owner, autoplay: autoplay, network: network)
        let attempt = PlayAttempt(id: token, owner: owner, resourceID: resource.id)
        activeToken = token
        replacementAdmission = UUID()
        replacementOwner = nil
        failedReplacementAutoplay = false
        systemMetadata.begin(attempt)
        owners.updateContext(state.commandContext)
        discardAllPreparedReplacements()
        tearDownActiveMedia(deactivateAudio: !state.isPlayable)
        guard state.isPlayable else {
            publish()
            return attempt
        }

        DebugRuntime.log(.musicPlayback, sub: "music.coordinator", event: "play_attempt", level: .info, data: .object([
            "owner": .string(owner),
            "resourceId": .string(resource.id),
            "autoplay": .bool(autoplay),
            "startPosition": .number(resource.startPosition)
        ]))

        let media = PlaybackAudioMedia(resource: resource, options: network)
        activeMedia = media
        media.onFailure = { [weak self, weak media] error in
            guard let self, let media, self.activeMedia === media, self.activeToken == token else { return }
            self.handleFailure(self.audioFailure(error), token: token)
        }

        preparationTask = Task { [weak self, weak media] in
            guard let self, let media else { return }
            do {
                try await self.ownership.prepareAudioAdmission(for: owner)
                guard !Task.isCancelled, self.activeMedia === media, self.activeToken == token else { return }
                try await media.prepare()
                guard !Task.isCancelled, self.activeMedia === media, self.activeToken == token,
                      let session = media.session else { return }
                await self.ownership.claimOwnership(
                    owner: owner,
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
                guard !Task.isCancelled, self.activeMedia === media, self.activeToken == token else {
                    await self.ownership.releaseOwnership(attempt: attempt, deactivateAudio: false)
                    return
                }
                await self.attachSession(session, media: media, token: token)
            } catch {
                guard !Task.isCancelled, self.activeMedia === media, self.activeToken == token else { return }
                self.handleFailure(self.audioFailure(error), token: token)
            }
        }
        publish()
        return attempt
    }

    private func makePreparedReplacement(
        resource: PlaybackResource,
        replacing: PlayAttempt?,
        owner: String,
        autoplay: Bool
    ) -> PlaybackPreparedReplacement {
        let media = PlaybackAudioMedia(resource: resource)
        let replacement = PlaybackPreparedReplacement(
            resource: resource,
            replacing: replacing,
            owner: owner,
            admission: replacementAdmission,
            autoplay: autoplay,
            media: media,
            retire: { retiringMedia in
                retiringMedia.cancel()
                return Task { try await retiringMedia.close() }
            }
        )
        preparedReplacements[ObjectIdentifier(replacement)] = replacement
        return replacement
    }

    /// The old item remains audible and commandable throughout readiness and seek.
    public func prepareReplacement(
        resource: PlaybackResource,
        replacing: PlayAttempt
    ) async throws -> PlaybackPreparedReplacement {
        guard isCurrent(replacing), state.isPlayable || state.snapshot.phase == .failed else {
            throw NativePlaybackError.preparationFailed
        }
        let prepared = makePreparedReplacement(
            resource: resource,
            replacing: replacing,
            owner: replacing.owner,
            autoplay: state.wantsPlayback
        )
        do {
            try await prepared.prepare()
            return prepared
        } catch {
            discardReplacement(prepared)
            throw error
        }
    }

    /// Prepare an explicit same-song recovery after its old output has stopped.
    /// No attempt or playback fact is published until the prepared media commits.
    public func preparePlayback(
        resource: PlaybackResource,
        owner: String = "music",
        autoplay: Bool = true
    ) async throws -> PlaybackPreparedReplacement {
        guard !state.isPlayable,
              !owner.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              state.attempt == nil || state.attempt?.owner == owner else {
            throw NativePlaybackError.preparationFailed
        }
        if replacementOwner != owner {
            replacementAdmission = UUID()
            replacementOwner = owner
        }
        let prepared = makePreparedReplacement(
            resource: resource,
            replacing: nil,
            owner: owner,
            autoplay: autoplay
        )
        do {
            try await prepared.prepare()
            return prepared
        } catch {
            discardReplacement(prepared)
            throw error
        }
    }

    private func acceptsReplacement(_ prepared: PlaybackPreparedReplacement) -> Bool {
        guard prepared.admission == replacementAdmission else { return false }
        if let replacing = prepared.replacing {
            return isCurrent(replacing) && (state.isPlayable || state.snapshot.phase == .failed)
        }
        return !state.isPlayable && (state.attempt == nil || state.attempt?.owner == prepared.owner)
    }

    private func replacementPosition(_ prepared: PlaybackPreparedReplacement) -> Double {
        guard prepared.replacing != nil else { return prepared.resource.startPosition }
        if state.snapshot.phase == .failed { return state.position }
        let position = currentPosition
        return position.isFinite ? max(0, position) : state.position
    }

    /// Call after asynchronous business admission, immediately before commit.
    public func synchronizeReplacement(_ prepared: PlaybackPreparedReplacement) async throws {
        let deadline = prepared.synchronizationDeadline ?? ContinuousClock.now.advanced(by: .seconds(15))
        prepared.synchronizationDeadline = deadline
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            guard !prepared.committed, acceptsReplacement(prepared) else {
                throw NativePlaybackError.preparationFailed
            }
            try await prepared.seek(to: replacementPosition(prepared), deadline: deadline)
            guard acceptsReplacement(prepared) else { throw NativePlaybackError.preparationFailed }
            let delta = abs(prepared.position - replacementPosition(prepared))
            if delta.isFinite, delta <= 0.25 { return }
        }
        throw NativePlaybackError.seekTimedOut
    }

    public func discardReplacement(_ replacement: PlaybackPreparedReplacement) {
        preparedReplacements.removeValue(forKey: ObjectIdentifier(replacement))
        replacement.cancel()
    }

    public func commitReplacement(_ prepared: PlaybackPreparedReplacement) throws -> PlayAttempt {
        preparedReplacements.removeValue(forKey: ObjectIdentifier(prepared))
        try prepared.check()
        guard !prepared.committed, acceptsReplacement(prepared),
              prepared.media.isReady, let session = prepared.media.session else {
            throw NativePlaybackError.preparationFailed
        }
        let position = prepared.position
        let live = replacementPosition(prepared)
        guard position.isFinite, position >= 0, live.isFinite, abs(position - live) <= 0.25 else {
            throw NativePlaybackError.seekFailed
        }
        let resource = try PlaybackResource(
            id: prepared.resource.id,
            url: prepared.resource.url,
            title: prepared.resource.title,
            headers: prepared.resource.headers,
            byteSource: prepared.resource.byteSource
        )
        let autoplay = prepared.replacing == nil
            ? prepared.autoplay
            : (state.snapshot.phase == .failed ? failedReplacementAutoplay : state.wantsPlayback)
        replacementAdmission = UUID()
        replacementOwner = nil
        failedReplacementAutoplay = false

        let token = state.begin(
            resource: resource,
            owner: prepared.owner,
            autoplay: autoplay
        )
        let attempt = PlayAttempt(id: token, owner: prepared.owner, resourceID: resource.id)
        activeToken = token
        systemMetadata.begin(attempt)
        owners.updateContext(state.commandContext)
        tearDownActiveMedia(deactivateAudio: false)
        guard state.accepts(token) else { throw NativePlaybackError.preparationFailed }
        prepared.committed = true
        activeMedia = prepared.media
        let needsAudioAdmission = prepared.replacing == nil
        prepared.media.onFailure = { [weak self, weak media = prepared.media] error in
            guard let self, let media, self.activeMedia === media, self.activeToken == token else { return }
            self.handleFailure(self.audioFailure(error), token: token)
        }
        Task { [weak self, weak media = prepared.media] in
            guard let self, let media, self.activeMedia === media, self.activeToken == token else { return }
            do {
                if needsAudioAdmission {
                    try await self.ownership.prepareAudioAdmission(for: prepared.owner)
                    guard !Task.isCancelled, self.activeMedia === media, self.activeToken == token else { return }
                }
                await self.ownership.claimOwnership(
                    owner: prepared.owner,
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
                guard !Task.isCancelled, self.activeMedia === media, self.activeToken == token else {
                    await self.ownership.releaseOwnership(attempt: attempt, deactivateAudio: false)
                    return
                }
                await self.attachSession(session, media: media, token: token, initialPosition: position)
            } catch {
                guard !Task.isCancelled, self.activeMedia === media, self.activeToken == token else { return }
                self.handleFailure(self.audioFailure(error), token: token)
            }
        }
        publish()
        return attempt
    }

    @discardableResult
    public func pause(attempt: PlayAttempt? = nil) -> Bool {
        if let attempt, !isCurrent(attempt) { return false }
        guard let token = activeToken, state.accepts(token) || state.snapshot.phase == .failed else { return false }
        if state.snapshot.phase == .failed {
            failedReplacementAutoplay = false
            return true
        }
        state.pause()
        if let session = activeMedia?.session {
            Task { await session.pause() }
        }
        isOutputPlaying = false
        actualRate = 0
        publish()
        return true
    }

    @discardableResult
    public func resume(attempt: PlayAttempt? = nil, userInitiated: Bool = true) -> Bool {
        if let attempt, !isCurrent(attempt) { return false }
        guard let token = activeToken, state.resume(userInitiated: userInitiated) else { return false }
        if state.requestsAudioAdmission {
            let owner = state.attempt?.owner ?? PlaybackVolumeOwner.music.rawValue
            Task { [weak self] in
                guard let self else { return }
                do {
                    try await self.ownership.prepareAudioAdmission(for: owner)
                    await MainActor.run {
                        guard self.activeToken == token else { return }
                        self.state.audioSessionActivated(generation: token)
                        self.drivePlayback(token: token)
                        self.publish()
                    }
                } catch {
                    await MainActor.run {
                        guard self.activeToken == token else { return }
                        self.state.audioSessionUnavailable(generation: token)
                        self.publish()
                    }
                }
            }
        } else {
            drivePlayback(token: token)
        }
        publish()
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

    public func stop(attempt: PlayAttempt? = nil) {
        if let attempt, !isCurrent(attempt) { return }
        let stoppedAttempt = state.attempt
        activeToken = nil
        state.stop()
        systemMetadata.end()
        owners.updateContext(state.commandContext)
        discardAllPreparedReplacements()
        tearDownActiveMedia(deactivateAudio: true)
        if let stoppedAttempt {
            Task { [ownership] in
                await ownership.releaseOwnership(attempt: stoppedAttempt, deactivateAudio: true)
            }
        }
        publish()
    }

    @discardableResult
    public func setPreferredRate(_ rate: Double, attempt: PlayAttempt? = nil) -> Bool {
        if let attempt, !isCurrent(attempt) { return false }
        guard rate.isFinite, (0.5...3.0).contains(rate) else { return false }
        controlsRate = rate
        if preferredRate != rate { preferredRate = rate }
        if let session = activeMedia?.session {
            Task { [weak self] in
                do {
                    try await session.setRate(Float(rate))
                } catch {
                    await MainActor.run {
                        guard let self, let token = self.activeToken else { return }
                        self.handleFailure(self.audioFailure(error), token: token)
                    }
                }
            }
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
        if let session = activeMedia?.session {
            Task { await session.setVolume(Float(value)) }
        }
        Task { [ownership] in
            await ownership.saveVolume(value, for: PlaybackVolumeOwner.music.rawValue)
        }
        return true
    }

    @discardableResult
    public func setNowPlayingMetadata(_ metadata: PlaybackNowPlayingMetadata, attempt: PlayAttempt) -> Bool {
        guard isCurrent(attempt), state.isPlayable else { return false }
        guard systemMetadata.set(metadata, attempt: attempt) else { return false }
        syncNowPlaying(forceTimeSync: false)
        return true
    }

    @discardableResult
    public func clearNowPlayingMetadata(attempt: PlayAttempt) -> Bool {
        guard isCurrent(attempt), state.isPlayable else { return false }
        guard systemMetadata.set(nil, attempt: attempt) else { return false }
        syncNowPlaying(forceTimeSync: false)
        return true
    }

    public func debugSnapshot() -> DebugJSONValue {
        .object([
            "activeOwner": .optional(snapshot.owner),
            "attemptId": .optional(state.attempt?.id.uuidString),
            "resourceId": .optional(snapshot.resourceID),
            "phase": .string(String(describing: snapshot.phase)),
            "wantsPlayback": .bool(wantsPlayback),
            "isOutputPlaying": .bool(isOutputPlaying),
            "canSeek": .bool(state.canSeek),
            "position": .number(currentPosition),
            "duration": .optional(snapshot.duration),
            "preferredRate": .number(preferredRate),
            "effectiveRate": .number(effectiveRate),
            "actualRate": .number(Double(actualRate)),
            "volume": .number(volume),
            "title": .string(title),
            "error": .optional(snapshot.error ?? lastError?.localizedDescription),
            "audio": .object([
                "hasActiveInput": .bool(hasActiveMusicInput),
                "hasOutput": .bool(hasMusicOutput),
                "isPrepared": .bool(isMusicPrepared),
                "inputRoute": .optional(activeMedia?.inputRoute),
                "bufferedFrames": .int(audioStats.bufferedFrames),
                "bufferedSeconds": .number(audioStats.bufferedSeconds),
                "underrunCount": .uint64(audioStats.underruns),
                "preparedCount": .int(preparedReplacements.count)
            ])
        ])
    }

    public func close() async throws {
        isClosed = true
        let attempt = state.attempt
        activeToken = nil
        preparationTask?.cancel()
        preparationTask = nil
        seekTask?.cancel()
        seekTask = nil
        await driver.detach()
        for replacement in preparedReplacements.values {
            try? await replacement.close()
        }
        preparedReplacements.removeAll()
        if let media = activeMedia {
            activeMedia = nil
            try? await media.close()
        }
        state.stop()
        if let attempt {
            await ownership.releaseOwnership(attempt: attempt, deactivateAudio: true)
        }
        publish()
    }

    // MARK: - Private

    private func attachSession(
        _ session: AudioPlaybackSession,
        media: PlaybackAudioMedia,
        token: UUID,
        initialPosition: Double? = nil
    ) async {
        guard activeMedia === media, activeToken == token else { return }
        await session.setVolume(Float(controlsVolume))
        let info = media.information
        let pos: Double
        if let initialPosition {
            pos = initialPosition
        } else {
            pos = await session.confirmedPosition
        }
        let frames = await session.bufferedFrames
        let seconds = await session.bufferedSeconds
        let underruns = await session.underrunCount
        audioStats = (frames, seconds, underruns)
        media.updateObservedPosition(pos)

        await driver.attach(
            session: session,
            onState: { [weak self, weak media] event in
                guard let self, let media, self.activeMedia === media, self.activeToken == token else { return }
                self.handleAudioEvent(event, media: media, token: token)
            },
            onProgress: { [weak self, weak media] position in
                guard let self, let media, self.activeMedia === media, self.activeToken == token else { return }
                media.updateObservedPosition(position)
                self.state.progress(generation: token, position: position)
                self.progressSubject.send(PlaybackProgress(
                    position: self.state.position,
                    bufferedPosition: nil,
                    duration: self.state.snapshot.duration
                ))
                self.publish()
            }
        )

        state.ready(generation: token, duration: info?.duration, seekable: info?.seekable == true)
        state.progress(generation: token, position: pos)
        progressSubject.send(PlaybackProgress(position: state.position, duration: state.snapshot.duration))
        DebugRuntime.log(.musicPlayback, sub: "music.coordinator", event: "ready", level: .info, data: .object([
            "resourceId": .string(media.resource.id),
            "inputRoute": .string(media.inputRoute),
            "duration": .optional(info?.duration),
            "seekable": .bool(info?.seekable == true)
        ]))
        drivePlayback(token: token)
        publish()
    }

    private func handleAudioEvent(_ event: AudioPlaybackSession.StateEvent, media: PlaybackAudioMedia, token: UUID) {
        switch event {
        case .prepared:
            break
        case .playing(let rate):
            isOutputPlaying = true
            actualRate = rate
            if state.shouldPlay {
                state.rateChanged(generation: token, rate: Double(rate), position: media.position)
                state.transport(generation: token, state: .playing, rate: Double(rate))
            }
            publish()
        case .paused:
            isOutputPlaying = false
            actualRate = 0
            if state.shouldPlay {
                state.transport(generation: token, state: .waiting)
            }
            publish()
        case .ended(let position):
            isOutputPlaying = false
            actualRate = 0
            media.updateObservedPosition(position)
            guard state.outstandingSeek == nil, state.end(generation: token) else { return }
            progressSubject.send(PlaybackProgress(position: state.position, duration: state.snapshot.duration))
            DebugRuntime.log(.musicPlayback, sub: "music.coordinator", event: "ended", level: .info, data: .object([
                "resourceId": .string(media.resource.id),
                "position": .number(state.position)
            ]))
            if let attempt = state.attempt {
                Task { [ownership] in
                    await ownership.deactivateAudioIfOwned(attempt: attempt)
                }
            }
            publish()
        case .failed(let error):
            handleFailure(audioFailure(error), token: token)
        case .configurationChanged:
            if state.shouldPlay {
                drivePlayback(token: token)
            }
        }
    }

    private func drivePlayback(token: UUID) {
        guard activeToken == token, let session = activeMedia?.session else { return }
        if let seek = state.takeSeekIfPossible() {
            driveSeek(seek, token: token)
            return
        }
        guard state.shouldPlay else { return }
        let requestedRate = Float(controlsRate)
        Task { [weak self] in
            do {
                try await session.play(rate: requestedRate)
            } catch {
                await MainActor.run {
                    guard let self, self.activeToken == token else { return }
                    self.handleFailure(self.audioFailure(error), token: token)
                }
            }
        }
    }

    private func driveSeek(_ seek: PlaybackStateMachine.Seek, token: UUID) {
        guard let session = activeMedia?.session else { return }
        seekTask?.cancel()
        seekTask = Task { [weak self] in
            do {
                let actual = try await session.seek(to: seek.position)
                await MainActor.run {
                    guard let self, self.activeToken == token else { return }
                    self.activeMedia?.updateObservedPosition(actual)
                    self.state.completeSeek(seek, actualPosition: actual)
                    self.progressSubject.send(PlaybackProgress(position: self.state.position, duration: self.state.snapshot.duration))
                    self.drivePlayback(token: token)
                    self.publish(forceTimeSync: true)
                }
            } catch {
                await MainActor.run {
                    guard let self, self.activeToken == token else { return }
                    let outcome: PlaybackSeekResult.Outcome = error is CancellationError ? .cancelled : .failed
                    self.state.failSeek(seek, outcome: outcome)
                    self.progressSubject.send(PlaybackProgress(position: self.state.position, duration: self.state.snapshot.duration))
                    self.publish(forceTimeSync: true)
                }
            }
        }
    }

    private func handleFailure(_ error: Error, token: UUID) {
        guard activeToken == token else { return }
        isOutputPlaying = false
        actualRate = 0
        failedReplacementAutoplay = state.wantsPlayback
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
            if let session = activeMedia?.session {
                Task { await session.pause() }
            }
            isOutputPlaying = false
            actualRate = 0
            publish()
        case .interruptionEnded(let shouldResume):
            state.interruptionEnded(shouldResume: shouldResume)
            if state.shouldPlay {
                let owner = state.attempt?.owner ?? PlaybackVolumeOwner.music.rawValue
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

    private func handleSystemCommand(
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
        state.stop()
        systemMetadata.end()
        owners.updateContext(state.commandContext)
        discardAllPreparedReplacements()
        preparationTask?.cancel()
        preparationTask = nil
        seekTask?.cancel()
        seekTask = nil
        isOutputPlaying = false
        actualRate = 0
        await driver.detach()
        if let media = activeMedia {
            activeMedia = nil
            try? await media.close()
        }
        publish()
    }

    private func tearDownActiveMedia(deactivateAudio: Bool) {
        preparationTask?.cancel()
        preparationTask = nil
        seekTask?.cancel()
        seekTask = nil
        isOutputPlaying = false
        actualRate = 0
        let media = activeMedia
        activeMedia = nil
        Task { [driver] in
            await driver.detach()
            try? await media?.close()
        }
        if deactivateAudio, let attempt = state.attempt {
            Task { [ownership] in
                await ownership.deactivateAudioIfOwned(attempt: attempt)
            }
        }
    }

    private func discardAllPreparedReplacements() {
        let replacements = Array(preparedReplacements.values)
        preparedReplacements.removeAll()
        replacements.forEach { $0.cancel() }
    }

    private func audioFailure(_ error: Error) -> Error {
        if let error = error as? PlaybackNetworkError { return error }
        if error as? AudioCoreError == .seekFailed { return NativePlaybackError.seekFailed }
        if error as? AudioCoreError == .outputFailed { return NativePlaybackError.outputFailed }
        return state.isReady ? NativePlaybackError.playbackFailed : NativePlaybackError.preparationFailed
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
        let rate = Float(controlsRate)
        let canSeek = state.canSeek
        let snap = state.snapshot
        let pos = state.position
        ownership.updateNowPlayingOnMain(
            snapshot: snap,
            position: pos,
            attempt: attempt,
            metadata: metadata,
            rate: rate,
            canSeek: canSeek,
            navigation: nav,
            playPause: pp,
            showsNowPlaying: true,
            forceTimeSync: forceTimeSync
        )
        #endif
    }
}
#endif
