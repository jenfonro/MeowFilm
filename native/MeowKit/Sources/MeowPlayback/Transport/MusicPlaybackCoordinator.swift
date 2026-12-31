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
    private var activeToken: UUID?

    func attach(
        token: UUID, session: AudioPlaybackSession, onState: @escaping @MainActor (AudioPlaybackSession.StateEvent) -> Void,
        onProgress: @escaping @MainActor (Double) -> Void
    ) {
        detach()
        activeToken = token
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

    func detach(expectedToken: UUID? = nil) {
        if let expectedToken, activeToken != expectedToken { return }
        activeToken = nil
        stateTask?.cancel(); stateTask = nil
        progressTask?.cancel(); progressTask = nil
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
    @Published public private(set) var activeAudioStreamInfo: AudioMeasuredStreamInfo?

    public let progressSubject = CurrentValueSubject<PlaybackProgress, Never>(PlaybackProgress())
    public var currentPosition: Double { progressSubject.value.position }
    public var effectiveRate: Double { controlsRate }
    public var wantsPlayback: Bool { core.state.wantsPlayback }
    public private(set) var isOutputPlaying = false
    public private(set) var actualRate: Float = 0
    public var hasActiveMusicInput: Bool { activeMedia != nil }
    public var hasMusicOutput: Bool { activeMedia?.session != nil }
    public var isMusicPrepared: Bool { activeMedia?.isReady == true }
    public var isSeeking: Bool { core.state.outstandingSeek != nil }

    private let core: PlaybackCoordinatorCore
    private let driver = MusicAudioDriver()
    private var controlsRate: Double = 1
    private var controlsVolume: Double = 1
    private var activeDriverToken: UUID?
    private var activeMedia: PlaybackAudioMedia?
    private var preparationTask: Task<Void, Never>?
    private var seekTask: Task<Void, Never>?
    private var replacementAdmission = UUID()
    private var replacementOwner: String?
    private var failedReplacementAutoplay = false
    private var preparedReplacements: [ObjectIdentifier: PlaybackPreparedReplacement] = [:]
    private var audioStats: (bufferedFrames: Int, bufferedSeconds: Double, underruns: UInt64) = (0, 0, 0)
    private var transitionOwnership: PlayAttempt?
    private var isClosed = false
    private var teardownTail: Task<Void, Never>?

    public init(ownership: PlaybackOwnershipCoordinator) {
        self.core = PlaybackCoordinatorCore(ownership: ownership, volumeOwner: .music)
        core.onPublish = { [weak self] in
            guard let self else { return }
            if self.snapshot != self.core.state.snapshot { self.snapshot = self.core.state.snapshot }
            if self.currentAttempt != self.core.state.attempt { self.currentAttempt = self.core.state.attempt }
            if self.title != self.core.state.title { self.title = self.core.state.title }
            if (self.lastError as NSError?) != (self.core.state.error as NSError?) { self.lastError = self.core.state.error }
        }
        core.onDrive = { [weak self] in self?.drivePlayback(token: $0) }
        core.onFailure = { [weak self] in self?.handleFailure($0, token: $1) }
        core.onTeardown = { [weak self] in await self?.teardownFromOwnership(expectedAttempt: $0) }
        core.onPause = { [weak self] in self?.pause() ?? false }
        core.onResume = { [weak self] in self?.resume() ?? false }
        core.onStop = { [weak self] in self?.stop() }
        core.onSeek = { [weak self] in self?.seek(to: $0) ?? false }
        core.rate = { [weak self] in self?.effectiveRate ?? 1 }
        core.onInterrupt = { [weak self] in
            if let session = self?.activeMedia?.session { Task { await session.pause() } }
            self?.isOutputPlaying = false; self?.actualRate = 0
        }
        Task { [weak self] in
            await self?.reloadSavedVolume()
        }
    }

    public func isCurrent(_ attempt: PlayAttempt) -> Bool {
        core.state.attempt == attempt
    }

    public func reloadSavedVolume() async {
        let saved = await core.ownership.resolvedVolume(for: PlaybackVolumeOwner.music.rawValue)
        controlsVolume = saved
        if volume != saved { volume = saved }
        if let session = activeMedia?.session {
            await session.setVolume(Float(saved))
        }
    }

    public func bind(
        owner: String, commands: PlaybackNavigationCommands = .init(),
        onPlayPause: (@MainActor (PlayAttempt, PlaybackPlayPauseCommand) -> Bool)? = nil,
        onOutputUnavailable: (@MainActor () -> Void)? = nil, onEvent: @escaping @MainActor (PlaybackEvent) -> Void
    ) throws -> PlaybackOwnerLease {
        let lease = try core.owners.bind(
            owner: owner, commands: commands, onPlayPause: onPlayPause, onOutputUnavailable: onOutputUnavailable,
            onEvent: onEvent
        )
        #if os(iOS)
        let subscribed = core.owners.hasOutputSubscribers
        Task { [ownership = core.ownership] in
            await MainActor.run {
                ownership.updateOutputSubscriptionOnMain(subscribed)
            }
        }
        #endif
        return lease
    }

    @discardableResult
    public func playAttempt(
        resource: PlaybackResource, owner: String = "music", autoplay: Bool = true, network: PlaybackNetworkOptions = .init()
    ) -> PlayAttempt {
        let token = core.state.begin(resource: resource, owner: owner, autoplay: autoplay, network: network)
        let attempt = PlayAttempt(id: token, owner: owner, resourceID: resource.id)
        core.activeToken = token
        replacementAdmission = UUID()
        replacementOwner = nil; failedReplacementAutoplay = false
        core.systemMetadata.begin(attempt)
        core.owners.updateContext(core.state.commandContext)
        discardAllPreparedReplacements()
        tearDownActiveMedia(deactivateAudio: !core.state.isPlayable)
        guard core.state.isPlayable else {
            publish()
            return attempt
        }

        DebugRuntime.log(.musicPlayback, sub: "music.coordinator", event: "play_attempt", level: .info, data: .object([
            "owner": .string(owner), "resourceId": .string(resource.id), "autoplay": .bool(autoplay),
            "startPosition": .number(resource.startPosition)
        ]))

        let media = PlaybackAudioMedia(resource: resource, options: network)
        activeMedia = media
        media.onFailure = { [weak self, weak media] error in
            guard let self, let media, self.activeMedia === media, self.core.activeToken == token else { return }
            self.handleFailure(self.audioFailure(error), token: token)
        }

        preparationTask = Task { [weak self, weak media] in
            guard let self, let media else { return }
            do {
                await self.teardownTail?.value
                guard self.core.activeToken == token else { return }
                try await self.core.ownership.prepareAudioAdmission(for: owner)
                guard !Task.isCancelled, self.activeMedia === media, self.core.activeToken == token else { return }
                try await media.prepare()
                guard !Task.isCancelled, self.activeMedia === media, self.core.activeToken == token,
                      let session = media.session else { return }
                await self.core.claimOwnership(owner: owner, attempt: attempt)
                guard !Task.isCancelled, self.activeMedia === media, self.core.activeToken == token else {
                    await self.core.ownership.releaseOwnership(attempt: attempt, deactivateAudio: false)
                    return
                }
                self.transitionOwnership = nil
                await self.attachSession(session, media: media, token: token)
            } catch {
                guard !Task.isCancelled, self.activeMedia === media, self.core.activeToken == token else { return }
                self.handleFailure(self.audioFailure(error), token: token)
            }
        }
        publish()
        return attempt
    }

    private func makePreparedReplacement(
        resource: PlaybackResource, replacing: PlayAttempt?, owner: String, autoplay: Bool
    ) -> PlaybackPreparedReplacement {
        let media = PlaybackAudioMedia(resource: resource)
        let replacement = PlaybackPreparedReplacement(
            resource: resource, replacing: replacing, owner: owner, admission: replacementAdmission, autoplay: autoplay,
            media: media,
            retire: { retiringMedia in
                return Task { try await retiringMedia.close() }
            }
        )
        preparedReplacements[ObjectIdentifier(replacement)] = replacement
        return replacement
    }

    /// The old item remains audible and commandable throughout readiness and seek.
    public func prepareReplacement(
        resource: PlaybackResource, replacing: PlayAttempt
    ) async throws -> PlaybackPreparedReplacement {
        guard isCurrent(replacing), core.state.isPlayable || core.state.snapshot.phase == .failed,
              core.state.snapshot.phase != .ended else {
            throw NativePlaybackError.preparationFailed
        }
        let prepared = makePreparedReplacement(
            resource: resource, replacing: replacing, owner: replacing.owner, autoplay: core.state.wantsPlayback
        )
        do {
            try await prepared.prepare()
            return prepared
        } catch {
            discardReplacement(prepared)
            throw audioFailure(error)
        }
    }

    /// Prepare an explicit same-song recovery after its old output has stopped.
    /// No attempt or playback fact is published until the prepared media commits.
    public func preparePlayback(
        resource: PlaybackResource, owner: String = "music", autoplay: Bool = true
    ) async throws -> PlaybackPreparedReplacement {
        guard !core.state.isPlayable,
              !owner.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              core.state.attempt == nil || core.state.attempt?.owner == owner else {
            throw NativePlaybackError.preparationFailed
        }
        if replacementOwner != owner {
            replacementAdmission = UUID()
            replacementOwner = owner
        }
        let prepared = makePreparedReplacement(
            resource: resource, replacing: nil, owner: owner, autoplay: autoplay
        )
        do {
            try await prepared.prepare()
            return prepared
        } catch {
            discardReplacement(prepared)
            throw audioFailure(error)
        }
    }

    private func acceptsReplacement(_ prepared: PlaybackPreparedReplacement) -> Bool {
        guard prepared.admission == replacementAdmission else { return false }
        if let replacing = prepared.replacing {
            return isCurrent(replacing) && (core.state.isPlayable || core.state.snapshot.phase == .failed)
        }
        return !core.state.isPlayable && (core.state.attempt == nil || core.state.attempt?.owner == prepared.owner)
    }

    private func replacementPosition(_ prepared: PlaybackPreparedReplacement) -> Double {
        if prepared.replacing == nil, let synchronizationPosition = prepared.synchronizationPosition { return synchronizationPosition }
        guard prepared.replacing != nil else { return prepared.resource.startPosition }
        if core.state.snapshot.phase == .failed { return core.state.position }
        let position = currentPosition
        return position.isFinite ? max(0, position) : core.state.position
    }

    /// Call after asynchronous business admission, immediately before commit.
    public func synchronizeReplacement(_ prepared: PlaybackPreparedReplacement, position: Double? = nil) async throws {
        if let position, (prepared.replacing != nil || !position.isFinite || position < 0) {
            throw NativePlaybackError.seekFailed
        }
        prepared.synchronizationPosition = position
        let deadline = prepared.synchronizationDeadline ?? ContinuousClock.now.advanced(by: .seconds(15))
        prepared.synchronizationDeadline = deadline
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            guard !prepared.committed, acceptsReplacement(prepared) else {
                throw NativePlaybackError.preparationFailed
            }
            let target = replacementPosition(prepared)
            if prepared.replacing == nil, !prepared.hasAttemptedSeek,
               prepared.position.isFinite, target.isFinite, abs(prepared.position - target) <= 0.25 {
                return
            }
            do { try await prepared.seek(to: target, deadline: deadline) }
            catch { throw audioFailure(error) }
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

    public func commitReplacement(_ prepared: PlaybackPreparedReplacement, autoplay: Bool) throws -> PlayAttempt {
        preparedReplacements.removeValue(forKey: ObjectIdentifier(prepared))
        try prepared.check()
        if let deadline = prepared.synchronizationDeadline, ContinuousClock.now >= deadline {
            throw NativePlaybackError.seekTimedOut
        }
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
            id: prepared.resource.id, url: prepared.resource.url, title: prepared.resource.title,
            headers: prepared.resource.headers, byteSource: prepared.resource.byteSource
        )
        replacementAdmission = UUID()
        replacementOwner = nil; failedReplacementAutoplay = false

        let token = core.state.begin(
            resource: resource, owner: prepared.owner, autoplay: autoplay
        )
        let attempt = PlayAttempt(id: token, owner: prepared.owner, resourceID: resource.id)
        core.activeToken = token
        core.systemMetadata.begin(attempt)
        core.owners.updateContext(core.state.commandContext)
        tearDownActiveMedia(deactivateAudio: false)
        guard core.state.accepts(token) else { throw NativePlaybackError.preparationFailed }
        prepared.committed = true
        activeMedia = prepared.media
        activeAudioStreamInfo = prepared.measuredStreamInfo
        let needsAudioAdmission = prepared.replacing == nil
        prepared.media.onFailure = { [weak self, weak media = prepared.media] error in
            guard let self, let media, self.activeMedia === media, self.core.activeToken == token else { return }
            self.handleFailure(self.audioFailure(error), token: token)
        }
        Task { [weak self, weak media = prepared.media] in
            guard let self, let media, self.activeMedia === media, self.core.activeToken == token else { return }
            do {
                await self.teardownTail?.value
                guard self.core.activeToken == token else { return }
                if needsAudioAdmission {
                    try await self.core.ownership.prepareAudioAdmission(for: prepared.owner)
                    guard !Task.isCancelled, self.activeMedia === media, self.core.activeToken == token else { return }
                }
                await self.core.claimOwnership(owner: prepared.owner, attempt: attempt)
                guard !Task.isCancelled, self.activeMedia === media, self.core.activeToken == token else {
                    await self.core.ownership.releaseOwnership(attempt: attempt, deactivateAudio: false)
                    return
                }
                self.transitionOwnership = nil
                self.syncNowPlaying(forceTimeSync: true)
                await self.attachSession(session, media: media, token: token, initialPosition: position)
            } catch {
                guard !Task.isCancelled, self.activeMedia === media, self.core.activeToken == token else { return }
                self.handleFailure(self.audioFailure(error), token: token)
            }
        }
        publish()
        return attempt
    }

    @discardableResult
    public func pause(attempt: PlayAttempt? = nil) -> Bool {
        if let attempt, !isCurrent(attempt) { return false }
        guard let token = core.activeToken, core.state.accepts(token) || core.state.snapshot.phase == .failed else { return false }
        if core.state.snapshot.phase == .failed {
            failedReplacementAutoplay = false
            return true
        }
        core.state.pause()
        if let session = activeMedia?.session {
            Task { await session.pause() }
        }
        isOutputPlaying = false; actualRate = 0
        syncNowPlaying(forceTimeSync: true)
        publish()
        return true
    }

    @discardableResult
    public func resume(attempt: PlayAttempt? = nil, userInitiated: Bool = true) -> Bool {
        core.resume(attempt: attempt, userInitiated: userInitiated, forceTimeSync: true)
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

    public func stop(attempt: PlayAttempt? = nil, releaseSystemSession: Bool = true) {
        if let attempt, !isCurrent(attempt) { return }
        let stoppedAttempt = core.state.attempt
        let releasingAttempt: PlayAttempt?
        if releaseSystemSession {
            releasingAttempt = stoppedAttempt ?? transitionOwnership
            transitionOwnership = nil
        } else {
            transitionOwnership = stoppedAttempt ?? transitionOwnership
            releasingAttempt = nil
        }
        core.activeToken = nil
        core.state.stop()
        if releaseSystemSession { core.systemMetadata.end() }
        core.owners.updateContext(core.state.commandContext)
        discardAllPreparedReplacements()
        tearDownActiveMedia(deactivateAudio: releaseSystemSession)
        activeAudioStreamInfo = nil
        if let releasingAttempt {
            Task { [ownership = core.ownership] in
                await self.teardownTail?.value
                await ownership.releaseOwnership(attempt: releasingAttempt, deactivateAudio: true)
            }
        }
        publish()
    }

    public func releasePreservedSession() {
        if let transitionOwnership {
            self.transitionOwnership = nil
            core.systemMetadata.end()
            Task { [ownership = core.ownership] in
                await self.teardownTail?.value
                await ownership.releaseOwnership(attempt: transitionOwnership, deactivateAudio: true)
            }
            return
        }
        guard core.state.snapshot.phase == .ended || core.state.snapshot.phase == .failed,
              let current = core.state.attempt else { return }
        Task { [ownership = core.ownership] in
            await ownership.deactivateAudioIfOwned(attempt: current)
        }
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
                        guard let self, let token = self.core.activeToken else { return }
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
        core.saveVolume(value)
        return true
    }

    @discardableResult
    public func setNowPlayingMetadata(_ metadata: PlaybackNowPlayingMetadata, attempt: PlayAttempt) -> Bool {
        guard isCurrent(attempt), core.state.isPlayable else { return false }
        guard core.systemMetadata.set(metadata, attempt: attempt) else { return false }
        syncNowPlaying(forceTimeSync: false)
        return true
    }

    @discardableResult
    public func clearNowPlayingMetadata(attempt: PlayAttempt) -> Bool {
        guard isCurrent(attempt), core.state.isPlayable else { return false }
        guard core.systemMetadata.set(nil, attempt: attempt) else { return false }
        syncNowPlaying(forceTimeSync: false)
        return true
    }

    public func debugSnapshot() -> DebugJSONValue {
        .object([
            "activeOwner": .optional(snapshot.owner), "attemptId": .optional(core.state.attempt?.id.uuidString),
            "resourceId": .optional(snapshot.resourceID), "phase": .string(String(describing: snapshot.phase)),
            "wantsPlayback": .bool(wantsPlayback), "isOutputPlaying": .bool(isOutputPlaying),
            "canSeek": .bool(core.state.canSeek), "position": .number(currentPosition),
            "duration": .optional(snapshot.duration), "preferredRate": .number(preferredRate),
            "effectiveRate": .number(effectiveRate), "actualRate": .number(Double(actualRate)), "volume": .number(volume),
            "title": .string(title), "error": .optional(snapshot.error ?? lastError?.localizedDescription),
            "audio": .object([
                "hasActiveInput": .bool(hasActiveMusicInput), "hasOutput": .bool(hasMusicOutput),
                "isPrepared": .bool(isMusicPrepared), "inputRoute": .optional(activeMedia?.inputRoute),
                "bufferedFrames": .int(audioStats.bufferedFrames), "bufferedSeconds": .number(audioStats.bufferedSeconds),
                "underrunCount": .uint64(audioStats.underruns), "preparedCount": .int(preparedReplacements.count)
            ])
        ])
    }

    public func close() async throws {
        isClosed = true
        activeAudioStreamInfo = nil
        let attempt = core.state.attempt ?? transitionOwnership
        transitionOwnership = nil
        core.activeToken = nil
        preparationTask?.cancel(); preparationTask = nil
        seekTask?.cancel(); seekTask = nil
        activeDriverToken = nil
        await driver.detach()
        for replacement in preparedReplacements.values {
            try? await replacement.close()
        }
        preparedReplacements.removeAll()
        if let media = activeMedia {
            media.silenceForTeardown()
            activeMedia = nil
            try? await media.close()
        }
        await teardownTail?.value
        core.state.stop()
        if let attempt {
            await core.ownership.releaseOwnership(attempt: attempt, deactivateAudio: true)
        }
        publish()
    }

    // MARK: - Private

    private func attachSession(
        _ session: AudioPlaybackSession, media: PlaybackAudioMedia, token: UUID, initialPosition: Double? = nil
    ) async {
        guard activeMedia === media, core.activeToken == token else { return }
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
        guard activeMedia === media, core.activeToken == token else { return }
        await driver.attach(
            token: token, session: session,
            onState: { [weak self, weak media] event in
                guard let self, let media, self.activeMedia === media, self.core.activeToken == token else { return }
                self.handleAudioEvent(event, media: media, token: token)
            },
            onProgress: { [weak self, weak media] position in
                guard let self, let media, self.activeMedia === media, self.core.activeToken == token else { return }
                media.updateObservedPosition(position)
                self.core.state.progress(generation: token, position: position)
                self.progressSubject.send(PlaybackProgress(
                    position: self.core.state.position, bufferedPosition: nil, duration: self.core.state.snapshot.duration
                ))
                self.publish()
            }
        )

        guard activeMedia === media, core.activeToken == token else {
            await driver.detach(expectedToken: token)
            return
        }
        activeDriverToken = token
        activeAudioStreamInfo = info?.measured
        audioStats = (frames, seconds, underruns)
        media.updateObservedPosition(pos)
        core.state.ready(generation: token, duration: info?.duration, seekable: info?.seekable == true)
        core.state.progress(generation: token, position: pos)
        progressSubject.send(PlaybackProgress(position: core.state.position, duration: core.state.snapshot.duration))
        DebugRuntime.log(.musicPlayback, sub: "music.coordinator", event: "ready", level: .info, data: .object([
            "resourceId": .string(media.resource.id), "inputRoute": .string(media.inputRoute),
            "duration": .optional(info?.duration), "seekable": .bool(info?.seekable == true)
        ]))
        drivePlayback(token: token)
        publish()
    }

    private func handleAudioEvent(_ event: AudioPlaybackSession.StateEvent, media: PlaybackAudioMedia, token: UUID) {
        switch event {
        case .prepared(let info):
            if activeMedia === media, core.activeToken == token { activeAudioStreamInfo = info.measured }
        case .playing(let rate):
            isOutputPlaying = true
            actualRate = rate
            if core.state.shouldPlay {
                core.state.rateChanged(generation: token, rate: Double(rate), position: media.position)
                core.state.transport(generation: token, state: .playing, rate: Double(rate))
            }
            syncNowPlaying(forceTimeSync: true)
            publish()
        case .paused:
            isOutputPlaying = false; actualRate = 0
            if core.state.shouldPlay {
                core.state.transport(generation: token, state: .waiting)
            }
            publish()
        case .ended(let position):
            isOutputPlaying = false; actualRate = 0
            media.updateObservedPosition(position)
            guard core.state.outstandingSeek == nil, core.state.end(generation: token) else { return }
            progressSubject.send(PlaybackProgress(position: core.state.position, duration: core.state.snapshot.duration))
            DebugRuntime.log(.musicPlayback, sub: "music.coordinator", event: "ended", level: .info, data: .object([
                "resourceId": .string(media.resource.id), "position": .number(core.state.position)
            ]))
            publish()
        case .failed(let error):
            handleFailure(audioFailure(error), token: token)
        case .configurationChanged:
            if core.state.shouldPlay {
                drivePlayback(token: token)
            }
        }
    }

    private func drivePlayback(token: UUID) {
        guard core.activeToken == token, let session = activeMedia?.session else { return }
        if let seek = core.state.takeSeekIfPossible() {
            driveSeek(seek, token: token)
            return
        }
        guard core.state.shouldPlay else { return }
        let requestedRate = Float(controlsRate)
        let owner = core.state.attempt?.owner ?? "music"
        Task { [weak self] in
            do {
                if let self, !self.core.ownership.isAudioSessionActiveOnMain {
                    try await self.core.ownership.prepareAudioAdmission(for: owner)
                    guard self.core.activeToken == token, self.core.state.shouldPlay else { return }
                }
                try await session.play(rate: requestedRate)
            } catch {
                await MainActor.run {
                    guard let self, self.core.activeToken == token else { return }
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
                    guard let self, self.core.activeToken == token, self.core.state.acceptsSeek(seek) else { return }
                    self.activeMedia?.updateObservedPosition(actual)
                    self.core.state.completeSeek(seek, actualPosition: actual)
                    self.progressSubject.send(PlaybackProgress(position: self.core.state.position, duration: self.core.state.snapshot.duration))
                    self.drivePlayback(token: token)
                    self.publish(forceTimeSync: true)
                }
            } catch {
                let atEnd = await session.isAtEnd
                await MainActor.run {
                    guard let self, self.core.activeToken == token, self.core.state.acceptsSeek(seek) else { return }
                    if atEnd {
                        let overridePosition: TimeInterval? = seek.position == 0 ? 0 : nil
                        self.handleFailure(self.audioFailure(error), token: token, position: overridePosition)
                        return
                    }
                    self.core.state.failSeek(seek)
                    self.progressSubject.send(PlaybackProgress(position: self.core.state.position, duration: self.core.state.snapshot.duration))
                    self.drivePlayback(token: token)
                    self.publish(forceTimeSync: true)
                }
            }
        }
    }

    private func handleFailure(_ error: Error, token: UUID, position overridePosition: TimeInterval? = nil) {
        guard core.activeToken == token else { return }
        isOutputPlaying = false; actualRate = 0
        activeAudioStreamInfo = nil
        failedReplacementAutoplay = core.state.wantsPlayback
        core.state.fail(error, generation: token, position: overridePosition)
        if let attempt = core.state.attempt {
            Task { [ownership = core.ownership] in
                await ownership.releaseOwnership(attempt: attempt, deactivateAudio: true)
            }
        }
        publish()
    }

    private func teardownFromOwnership(expectedAttempt: PlayAttempt) async {
        guard core.state.attempt == expectedAttempt else { return }
        core.activeToken = nil
        transitionOwnership = nil
        core.state.stop()
        core.systemMetadata.end()
        core.owners.updateContext(core.state.commandContext)
        discardAllPreparedReplacements()
        preparationTask?.cancel(); preparationTask = nil
        seekTask?.cancel(); seekTask = nil
        isOutputPlaying = false; actualRate = 0
        activeAudioStreamInfo = nil
        activeDriverToken = nil
        let media = activeMedia
        activeMedia = nil
        media?.silenceForTeardown()
        await driver.detach()
        if let media {
            try? await media.close()
        }
        await teardownTail?.value
        publish()
    }

    private func tearDownActiveMedia(deactivateAudio: Bool) {
        preparationTask?.cancel(); preparationTask = nil
        seekTask?.cancel(); seekTask = nil
        isOutputPlaying = false; actualRate = 0
        activeAudioStreamInfo = nil
        if activeMedia != nil || activeDriverToken != nil {
            let oldMedia = activeMedia
            let oldToken = activeDriverToken
            activeMedia = nil
            activeDriverToken = nil
            oldMedia?.silenceForTeardown()
            let previous = teardownTail
            let deactivateAttempt = deactivateAudio ? core.state.attempt : nil
            teardownTail = Task { [driver, core] in
                await previous?.value
                if let oldToken {
                    await driver.detach(expectedToken: oldToken)
                }
                try? await oldMedia?.close()
                if let deactivateAttempt { await core.ownership.deactivateAudioIfOwned(attempt: deactivateAttempt) }
            }
        }
    }

    private func discardAllPreparedReplacements() {
        let replacements = Array(preparedReplacements.values)
        preparedReplacements.removeAll()
        replacements.forEach { $0.cancel() }
    }

    private func audioFailure(_ error: Error) -> Error {
        if error is CancellationError { return error }
        if let error = error as? NativePlaybackError { return error }
        if let error = error as? PlaybackNetworkError { return error }
        if error as? AudioCoreError == .cancelled { return CancellationError() }
        if error as? AudioCoreError == .seekFailed { return NativePlaybackError.seekFailed }
        if error as? AudioCoreError == .outputFailed || error as? AudioCoreError == .allocationFailed {
            return NativePlaybackError.outputFailed
        }
        return core.state.isReady ? NativePlaybackError.playbackFailed : NativePlaybackError.preparationFailed
    }

    private func publish(forceTimeSync: Bool = false) {
        core.publish(forceTimeSync: forceTimeSync)
    }

    private func syncNowPlaying(forceTimeSync: Bool) {
        core.syncNowPlaying(forceTimeSync: forceTimeSync)
    }
}
#endif
