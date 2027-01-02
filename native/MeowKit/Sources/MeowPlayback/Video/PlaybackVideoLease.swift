#if os(iOS) || os(macOS)
import Foundation
import CoreGraphics
import MeowContracts
import MeowDebug

/// Product/model-owned lease on `VideoPlaybackCoordinator`. Keep this outside
/// page lifetime when actual PiP is retained; never create one per view.
@MainActor
public final class PlaybackVideoLease {
    @MainActor public final class WarmSlot {
        public let attemptID: String
        public let resourceID: String
        public var output: any PlaybackVideoOutput
        public var videoSize: CGSize
        public var duration: Double?
        public var isReady: Bool
        public var position: Double { session.kernel.position }
        fileprivate let session: OutputSession
        fileprivate init(session: OutputSession, ready: Bool) {
            self.session = session; self.attemptID = session.media.attemptID; self.resourceID = session.media.resourceID
            self.output = session.output; self.videoSize = session.kernel.videoSize; self.duration = session.kernel.duration; self.isReady = ready
        }
    }
    public let owner: String
    #if os(iOS)
    public var onCommitWarmOutput: (@MainActor (any PlaybackVideoOutput) -> Void)?
    public var onRemoveWarmOutput: (@MainActor (any PlaybackVideoOutput) -> Void)?
    public var onStageOutput: (@MainActor (any PlaybackVideoOutput) -> Void)?
    public var onCommitOutput: (@MainActor (any PlaybackVideoOutput) -> Void)?
    public var onRemoveOutput: (@MainActor (any PlaybackVideoOutput) -> Void)?
    public var onReapplyGravity: (@MainActor () -> Void)?
    public var restorePictureInPictureUI: (@MainActor () async -> Bool)?
    #endif
    public private(set) var pictureInPictureState: PlaybackVideoPictureInPictureState = .unavailable
    public var currentAttempt: PlayAttempt? {
        guard let attempt = active?.attempt, coordinator.isCurrent(attempt) else { return nil }
        return attempt
    }
    public var canContinueInBackground: Bool {
        currentAttempt != nil && active?.hasActiveOrStartingPictureInPicture == true
    }
    public func pauseForBackground(attempt: PlayAttempt) {
        coordinator.pauseForBackground(attempt: attempt)
    }
    public func resumeFromBackgroundSuspend() {
        if let attempt = currentAttempt { coordinator.resumeFromBackgroundSuspend(attempt: attempt) }
    }

    public var tracks: [PlaybackVideoTrack] { active?.kernel.tracks ?? [] }
    public var diagnostics: PlaybackVideoDiagnostics? { active?.kernel.diagnostics }
    public var bufferedPosition: Double { active?.kernel.bufferedPosition ?? 0 }
    public var videoSize: CGSize { active?.kernel.videoSize ?? .zero }
    public var videoFPS: Double { active?.kernel.videoFPS ?? 0 }
    public var engineVersion: String { active?.kernel.engineVersion ?? "" }
    public var canSeek: Bool { active?.kernel.seekable == true && (active?.kernel.duration ?? 0) > 0 }

    private let coordinator: VideoPlaybackCoordinator
    let willCommit: @MainActor () -> (@MainActor () -> Void)?
    private let onEvent: @MainActor (PlaybackVideoEvent) -> Void
    private var binding: PlaybackOwnerLease?
    private var pending: PlaybackVideoLease.OutputSession?
    private var active: PlaybackVideoLease.OutputSession?
    private var departing: (transport: OutputSession, attempt: PlayAttempt, systemOwnerEnded: Bool)?
    private var retiringTasks: [UUID: Task<Void, Error>] = [:]
    private var closed = false
    private var warmSlots: [ObjectIdentifier: WarmSlot] = [:]

    public func prewarmSlot(
        _ media: PlaybackVideoMediaLease, initialRate: Double? = nil, showsNowPlaying: Bool = true,
        onStageWarmOutput: @MainActor (any PlaybackVideoOutput) -> Void
    ) async throws -> WarmSlot {
        guard !closed, let input = media.takeInput() else { throw PlaybackVideoError.staleAttempt }
        func prepare(_ engine: PlaybackVideoEngine?) async throws -> OutputSession {
            let session = OutputSession(media: media, input: input, decoder: try coordinator.makeVideoDecoder(engine: engine, bufferPolicy: coordinator.videoBufferPolicy.diskCacheEnabled ? .lightweightPrewarmDiskCached : .lightweightPrewarm),
                                        initialRate: initialRate, showsNowPlaying: showsNowPlaying)
            do {
                try await session.prepare()
                try Task.checkCancellation()
                session.output.volume = 0
                onStageWarmOutput(session.output)
                try await session.kernel.renderFirstVideoFrame()
                try Task.checkCancellation()
                try session.kernel.setRate(0)
                guard !closed else { throw PlaybackVideoError.staleAttempt }
                return session
            } catch {
                removeWarmOutput(session.output)
                await session.closeLocal()
                if Self.error(error) == .unsupportedFormat, session.kernel.engine == .aether, engine == nil {
                    try Task.checkCancellation()
                    return try await prepare(.ksplayer)
                }
                throw error
            }
        }
        do {
            let session = try await prepare(nil)
            let slot = WarmSlot(session: session, ready: true)
            warmSlots[ObjectIdentifier(slot)] = slot
            return slot
        } catch {
            try? await media.close()
            throw error
        }
    }

    private func removeWarmOutput(_ output: any PlaybackVideoOutput) {
        #if os(iOS)
        onRemoveWarmOutput?(output)
        #endif
    }

    public func promoteWarmSlot(_ slot: PlaybackVideoLease.WarmSlot, paused: Bool = false, retainCurrentAsWarmSlot: Bool = true) async throws -> (attempt: PlayAttempt, retainedPrevious: PlaybackVideoLease.WarmSlot?) {
        guard warmSlots.removeValue(forKey: ObjectIdentifier(slot)) != nil else { throw PlaybackVideoError.staleAttempt }
        let result: (attempt: PlayAttempt, retained: OutputSession?)
        do {
            result = try await coordinator.commitWarmSlot(slot.session, lease: self, paused: paused, retainCurrent: retainCurrentAsWarmSlot)
        } catch {
            removeWarmOutput(slot.session.output)
            throw error
        }
        try slot.session.kernel.setBufferPolicy(coordinator.videoBufferPolicy)
        var retained: PlaybackVideoLease.WarmSlot?
        if let session = result.retained {
            try? session.kernel.setBufferPolicy(coordinator.videoBufferPolicy.diskCacheEnabled ? .lightweightPrewarmDiskCached : .lightweightPrewarm)
            try? session.kernel.setRate(0); session.output.volume = 0
            let retainedSlot = WarmSlot(session: session, ready: true)
            retained = retainedSlot
            warmSlots[ObjectIdentifier(retainedSlot)] = retainedSlot
        }
        emit(.started, transport: slot.session, attempt: result.attempt)
        return (result.attempt, retained)
    }

    public func releaseWarmSlot(_ slot: PlaybackVideoLease.WarmSlot) async throws {
        warmSlots.removeValue(forKey: ObjectIdentifier(slot))
        removeWarmOutput(slot.session.output)
        try await slot.session.close()
    }

    init(
        coordinator: VideoPlaybackCoordinator, owner: String,
        willCommit: @escaping @MainActor () -> (@MainActor () -> Void)? = { nil },
        onEvent: @escaping @MainActor (PlaybackVideoEvent) -> Void
    ) {
        self.coordinator = coordinator; self.owner = owner; self.willCommit = willCommit
        self.onEvent = onEvent
    }

    func bind(commands: PlaybackNavigationCommands) throws {
        binding = try coordinator.bindOwner(
            owner: owner, commands: commands,
            onPlayPause: { [weak self] attempt, command in
                guard let self, self.currentAttempt == attempt else { return false }
                let accepted: Bool
                switch command {
                case .play: accepted = self.coordinator.resume(attempt: attempt)
                case .pause: accepted = self.coordinator.pause(attempt: attempt)
                case .toggle(let wantsPlayback):
                    accepted = wantsPlayback
                        ? self.coordinator.pause(attempt: attempt) : self.coordinator.resume(attempt: attempt)
                }
                if accepted { self.coordinator.publishExternalPlaybackIntent(attempt: attempt, playing: self.coordinator.wantsPlayback) }
                return accepted
            },
            onEvent: { [weak self] event in self?.receive(event) }
        )
    }

    public func debugSnapshot() -> DebugJSONValue {
        .object([
            "owner": .string(owner), "closed": .bool(closed), "activeEngine": .optional(active?.kernel.engine.rawValue),
            "activeAttemptId": .optional(active?.media.attemptID),
            "pendingEngine": .optional(pending?.kernel.engine.rawValue),
            "pendingAttemptId": .optional(pending?.media.attemptID), "pipState": .string(pictureInPictureState.rawValue),
            "canContinueInBackground": .bool(canContinueInBackground)
        ])
    }

    /// Only call for a formal prepareOnly=false runtime attempt. This is silent
    /// decode/seek, real video output, then native owner commit. A new call
    /// immediately revokes the preceding candidate, not the healthy donor.
    /// When the optional Aether kernel rejects an unsupported format before commit,
    /// performs an explicit, observable fallback to KSPlayer on the same media receipt.
    @discardableResult
    public func play(
        _ media: PlaybackVideoMediaLease, paused: Bool = false, preservePosition: Bool = false,
        initialRate: Double? = nil, showsNowPlaying: Bool = true,
        engine: PlaybackVideoEngine? = nil, allowEngineFallback: Bool = true,
        waitForCommit: @escaping @MainActor () async throws -> Void = {},
        canCommit: @escaping @MainActor () -> Bool = { true }
    ) async throws -> PlayAttempt {
        guard !closed, binding?.isCancelled == false else {
            try await media.close()
            throw PlaybackVideoError.staleAttempt
        }
        guard let input = media.takeInput() else { throw PlaybackVideoError.staleAttempt }

        if let preceding = pending {
            try? await retire(preceding).value
        }

        var candidate: PlaybackVideoLease.OutputSession
        do {
            let decoder = try coordinator.makeVideoDecoder(engine: engine, bufferPolicy: coordinator.videoBufferPolicy)
            candidate = PlaybackVideoLease.OutputSession(
                media: media, input: input, decoder: decoder, initialRate: initialRate, showsNowPlaying: showsNowPlaying
            )
        } catch {
            let failure = Self.error(error)
            try? await media.close()
            throw failure
        }

        coordinator.registerCandidate(candidate)
        pending = candidate
        var fallbackAttempted = false

        DebugRuntime.log(.filmPlayback, sub: "video.lease", event: "play.begin", level: .info, data: .object([
            "attemptId": .string(media.attemptID), "engine": .string(candidate.kernel.engine.rawValue),
            "preservePosition": .bool(preservePosition), "paused": .bool(paused)
        ]))

        do {
            try check(candidate: candidate)

            // Outer loop allows at most one explicit pre-commit fallback from .aether -> .ksplayer.
            decoderPipeline: while true {
                do {
                    emit(.preparing, transport: candidate, wantsPlayback: !paused)
                    if coordinator.isBackgroundAudioOnly, active?.hasActiveOrStartingPictureInPicture != true {
                        candidate.kernel.setBackgroundAudioOnly(true)
                    }
                    try await candidate.prepare()
                    try check(candidate: candidate)
                    emit(.prepared, transport: candidate, wantsPlayback: !paused)
                    #if os(iOS)
                    onStageOutput?(candidate.output)
                    #endif
                    var deadline = ContinuousClock.now.advanced(by: .seconds(15))
                    var alignAttempts = 0
                    var lastAlignedPosition: Double?

                    commitAdmission: while true {
                        try checkDeadline(deadline)
                        let waitingSince = ContinuousClock.now
                        try await waitForCommit()
                        deadline = deadline.advanced(by: waitingSince.duration(to: ContinuousClock.now))
                        try check(candidate: candidate)
                        try checkDeadline(deadline)
                        guard canCommit() else { throw PlaybackVideoError.staleAttempt }

                        let donorActive = preservePosition && currentAttempt != nil && coordinator.hasActiveReplacementDonor
                        var didSeek = false
                        var alignElapsed = Duration.zero
                        if donorActive {
                            didSeek = candidate.kernel.seekable
                            let alignStartedAt = ContinuousClock.now
                            try await candidate.kernel.align(to: coordinator.replacementPosition)
                            alignElapsed = alignStartedAt.duration(to: ContinuousClock.now)
                            try check(candidate: candidate)
                            guard canCommit() else { throw PlaybackVideoError.staleAttempt }
                        }
                        try await candidate.kernel.renderFirstVideoFrame()
                        try check(candidate: candidate)
                        guard canCommit() else { throw PlaybackVideoError.staleAttempt }

                        let effectivePaused = donorActive ? coordinator.replacementPaused : paused
                        #if os(iOS)
                        try await coordinator.prepareAudioAdmission(for: owner, paused: effectivePaused)
                        try check(candidate: candidate)
                        guard canCommit(), await coordinator.hasAudioAdmission(paused: effectivePaused) else {
                            throw PlaybackVideoError.staleAttempt
                        }
                        #endif

                        if !donorActive { break commitAdmission }
                        let landed = candidate.kernel.position
                        let target = coordinator.replacementPosition
                        let delta = abs(landed - target)
                        alignAttempts += 1
                        let repeatedLanding = lastAlignedPosition.map { abs($0 - landed) < 0.05 } ?? false
                        lastAlignedPosition = landed
                        let alignElapsedSeconds = Double(alignElapsed.components.seconds)
                            + Double(alignElapsed.components.attoseconds) / 1_000_000_000_000_000_000
                        let remaining = ContinuousClock.now.duration(to: deadline)
                        let cannotConvergeWithinBudget = didSeek && (remaining <= .zero || remaining < alignElapsed)
                        let donorDriftExceedsTolerance = didSeek && !effectivePaused && alignElapsed >= .seconds(1)
                            && alignElapsedSeconds * max(coordinator.effectiveRate, 1.0) >= 2.0
                        if !delta.isFinite || delta <= 0.25 || alignAttempts >= 3 || repeatedLanding
                            || cannotConvergeWithinBudget || donorDriftExceedsTolerance {
                            break commitAdmission
                        }
                    }
                    break decoderPipeline
                } catch {
                    let mapped = Self.error(error)
                    guard allowEngineFallback, mapped == .unsupportedFormat,
                          candidate.kernel.engine == .aether,
                          !fallbackAttempted,
                          !closed, !Task.isCancelled else {
                        throw error
                    }
                    fallbackAttempted = true
                    DebugRuntime.log(.filmPlayback, sub: "video.lease", event: "decoder.fallback", level: .warn, data: .object([
                        "attemptId": .string(media.attemptID), "from": .string(PlaybackVideoEngine.aether.rawValue),
                        "to": .string(PlaybackVideoEngine.ksplayer.rawValue), "reason": .string("unsupportedFormat")
                    ]))
                    let failing = candidate
                    #if os(iOS)
                    onRemoveOutput?(failing.output)
                    #endif
                    coordinator.clearCandidate(failing)
                    if pending === failing { pending = nil }
                    await failing.closeLocal()
                    try Task.checkCancellation()
                    guard !closed, binding?.isCancelled == false else {
                        throw PlaybackVideoError.staleAttempt
                    }
                    let fallbackPosition = preservePosition && currentAttempt != nil && coordinator.hasActiveReplacementDonor
                        ? coordinator.replacementPosition : input.startPosition
                    let fallbackInput = try PlaybackVideoInput(
                        resourceID: input.resourceID, url: input.url, title: input.title, format: input.format,
                        startPosition: fallbackPosition.isFinite && fallbackPosition >= 0 ? fallbackPosition : 0,
                        decryption: input.decryption, requestContext: input.requestContext
                    )
                    let fallbackDecoder = try coordinator.makeVideoDecoder(engine: .ksplayer, bufferPolicy: coordinator.videoBufferPolicy)
                    let replacement = PlaybackVideoLease.OutputSession(
                        media: media, input: fallbackInput, decoder: fallbackDecoder, initialRate: initialRate,
                        showsNowPlaying: showsNowPlaying
                    )
                    if coordinator.isBackgroundAudioOnly, active?.hasActiveOrStartingPictureInPicture != true {
                        replacement.kernel.setBackgroundAudioOnly(true)
                    }
                    coordinator.registerCandidate(replacement)
                    pending = replacement
                    candidate = replacement
                    continue decoderPipeline
                }
            }

            let effectivePaused = preservePosition && currentAttempt != nil && coordinator.hasActiveReplacementDonor
                ? coordinator.replacementPaused : paused
            let attempt = try await coordinator.commitVideo(candidate, lease: self, paused: effectivePaused)
            guard coordinator.isCurrent(attempt), active === candidate else { throw PlaybackVideoError.staleAttempt }
            pending = nil
            DebugRuntime.log(.filmPlayback, sub: "video.lease", event: "play.committed", level: .info, data: .object([
                "attemptId": .string(media.attemptID), "engine": .string(candidate.kernel.engine.rawValue),
                "position": .number(candidate.kernel.position), "duration": .optional(candidate.kernel.duration),
                "fallback": .bool(fallbackAttempted)
            ]))
            emit(.started, transport: candidate, attempt: attempt)
            return attempt
        } catch {
            let originalFailure = Self.error(error)
            DebugRuntime.log(.filmPlayback, sub: "video.lease", event: "play.failed", level: .warn, data: .object([
                "attemptId": .string(media.attemptID), "engine": .string(candidate.kernel.engine.rawValue),
                "error": .string(String(describing: originalFailure))
            ]))
            if pending === candidate, !closed, originalFailure != .cancelled, originalFailure != .staleAttempt {
                emit(.failed, transport: candidate, wantsPlayback: false, error: originalFailure)
            }
            var releaseError: PlaybackVideoError?
            do { try await retire(candidate).value } catch { releaseError = Self.error(error) }
            if originalFailure == .cancelled || originalFailure == .staleAttempt, let releaseError {
                throw releaseError
            }
            throw originalFailure
        }
    }

    public func cancelPending() async throws {
        if let candidate = pending {
            _ = retire(candidate)
        }
        try await drainRetiringTasks()
    }

    public func drain() async throws {
        var failure: Error?
        do { try await drainRetiringTasks() } catch { failure = error }
        do { try await coordinator.drainVideo() } catch { if failure == nil { failure = error } }
        if let failure { throw failure }
    }

    public func stop() async throws {
        let stopped = active
        let attempt = currentAttempt
        if let candidate = pending {
            _ = retire(candidate)
        }
        if let attempt { coordinator.stop(attempt: attempt) }
        var failure: Error?
        let slots = Array(warmSlots.values)
        warmSlots.removeAll()
        for slot in slots { do { try await releaseWarmSlot(slot) } catch { if failure == nil { failure = error } } }
        do { try await drain() } catch { if failure == nil { failure = error } }
        if active === stopped { active = nil }
        if let id = attempt?.id, departing?.attempt.id == id { departing = nil }
        if let failure { throw failure }
    }

    public func close() async throws {
        closed = true
        defer {
            binding?.cancel(); binding = nil
            departing = nil
        }
        try await stop()
    }

    public func selectTrack(_ id: Int, kind: PlaybackVideoTrack.Kind, attempt: PlayAttempt) async throws {
        guard currentAttempt == attempt, let active else { throw PlaybackVideoError.staleAttempt }
        try await active.selectTrack(id, kind: kind)
        emit(.progress, transport: active, attempt: attempt)
    }

    public func disableSubtitle(attempt: PlayAttempt) throws {
        guard currentAttempt == attempt, let active else { throw PlaybackVideoError.staleAttempt }
        try active.disableSubtitle()
        emit(.progress, transport: active, attempt: attempt)
    }

    #if os(iOS)
    @discardableResult
    public func startPictureInPicture(attempt: PlayAttempt) -> Bool {
        guard currentAttempt == attempt, let active else { return false }
        return active.startPictureInPicture(attempt: attempt)
    }
    public func stopPictureInPicture(attempt: PlayAttempt) {
        guard currentAttempt == attempt else { return }
        active?.stopPictureInPicture()
    }
    #endif

    func commitOutput(_ output: any PlaybackVideoOutput, promoted: Bool) {
        #if os(iOS)
        if promoted { onCommitWarmOutput?(output) }
        else { onCommitOutput?(output) }
        #endif
    }

    func reapplySurfaceGravity() {
        #if os(iOS)
        onReapplyGravity?()
        #endif
    }

    func installPictureInPictureState(
        _ state: PlaybackVideoPictureInPictureState, transport: PlaybackVideoLease.OutputSession, attempt: PlayAttempt
    ) {
        guard active === transport, currentAttempt == attempt else { return }
        pictureInPictureState = state
    }

    func updatePictureInPicture(
        _ state: PlaybackVideoPictureInPictureState, transport: PlaybackVideoLease.OutputSession, attempt: PlayAttempt,
        systemOwnerEnded: PlaybackVideoEvent.SystemOwnerEndReason? = nil
    ) {
        guard active === transport, currentAttempt == attempt else { return }
        pictureInPictureState = state
        emit(.pictureInPictureChanged, transport: transport, attempt: attempt)
        if let systemOwnerEnded, active === transport, currentAttempt == attempt {
            emit(.systemOwnerEnded(systemOwnerEnded), transport: transport, attempt: attempt)
        }
    }

    func publishExternalPlaybackIntent(attempt: PlayAttempt, playing: Bool) {
        guard let active, currentAttempt == attempt else { return }
        emit(.externalIntentChanged, transport: active, attempt: attempt, wantsPlayback: playing)
    }

    func emitSeekFailed(_ error: PlaybackVideoError, transport: PlaybackVideoLease.OutputSession, attempt: PlayAttempt?) {
        guard active === transport else { return }
        emit(.seekFailed, transport: transport, attempt: attempt, error: error)
    }

    func detach(_ transport: PlaybackVideoLease.OutputSession) {
        if active === transport {
            let ended = transport.hasPictureInPictureOwner
            if binding?.isCancelled == false, let attempt = transport.attempt {
                departing = (transport, attempt, ended)
            }
            active = nil
            pictureInPictureState = .unavailable
        }
        #if os(iOS)
        onRemoveOutput?(transport.output)
        #endif
    }

    func activate(_ transport: PlaybackVideoLease.OutputSession) {
        if pending === transport { pending = nil }
        active = transport
    }

    private func retire(_ candidate: PlaybackVideoLease.OutputSession) -> Task<Void, Error> {
        if pending === candidate { pending = nil }
        coordinator.clearCandidate(candidate)
        candidate.cancel()
        #if os(iOS)
        onRemoveOutput?(candidate.output)
        #endif
        let id = UUID()
        let task = Task { [weak self] in
            defer { self?.retiringTasks.removeValue(forKey: id) }
            try await candidate.close()
        }
        retiringTasks[id] = task
        return task
    }

    private func drainRetiringTasks() async throws {
        let tasks = Array(retiringTasks.values)
        var failure: Error?
        for task in tasks {
            do { try await task.value } catch { if failure == nil { failure = error } }
        }
        if let failure { throw failure }
    }

    private func checkDeadline(_ deadline: ContinuousClock.Instant) throws {
        guard ContinuousClock.now < deadline else { throw PlaybackVideoError.timedOut }
    }

    private func check(candidate: PlaybackVideoLease.OutputSession) throws {
        try Task.checkCancellation()
        guard !closed, pending === candidate, binding?.isCancelled == false,
              coordinator.acceptsCandidate(candidate) else {
            throw PlaybackVideoError.staleAttempt
        }
    }

    private func receive(_ event: PlaybackEvent) {
        let matchedDeparting = departing.flatMap { $0.attempt.id == event.attempt.id ? $0 : nil }
        guard let transport = (active?.attempt == event.attempt ? active : nil) ?? matchedDeparting?.transport else { return }
        let kind: PlaybackVideoEvent.Kind
        switch event.kind {
        case .progress, .played: kind = .progress
        case .paused: kind = .paused
        case .ended: kind = .ended
        case .failed: kind = .failed
        case .replaced, .stopped: kind = .stopped
        case .preparing, .prepared: return
        }
        let terminal = event.kind == .failed || event.kind == .replaced || event.kind == .stopped
        let systemOwnerEnded = terminal && matchedDeparting?.systemOwnerEnded == true
        if terminal && matchedDeparting != nil { departing = nil }
        emit(kind, transport: transport, attempt: event.attempt, snapshot: event.snapshot,
             position: event.position, wantsPlayback: event.wantsPlayback, error: event.error.map(Self.error),
             includeDiagnostics: event.kind != .progress)
        if systemOwnerEnded {
            emit(.systemOwnerEnded(.released), transport: transport, attempt: event.attempt, snapshot: event.snapshot,
                 position: event.position, wantsPlayback: event.wantsPlayback)
        }
    }

    private func emit(
        _ kind: PlaybackVideoEvent.Kind, transport: PlaybackVideoLease.OutputSession, attempt: PlayAttempt? = nil,
        snapshot: PlaybackSnapshot? = nil, position: Double? = nil, wantsPlayback: Bool? = nil,
        error: PlaybackVideoError? = nil, includeDiagnostics: Bool = true
    ) {
        let sample = snapshot ?? (attempt == nil
            ? PlaybackSnapshot(owner: owner, resourceID: transport.media.resourceID,
                               phase: error == nil ? .preparing : .failed,
                               duration: transport.kernel.duration)
            : coordinator.snapshot)
        let pip = active === transport
            ? (kind == .started ? transport.pictureInPictureState : pictureInPictureState) : .unavailable
        onEvent(PlaybackVideoEvent(
            attemptID: transport.media.attemptID, nativeAttempt: attempt, kind: kind, snapshot: sample,
            position: position ?? transport.kernel.position, wantsPlayback: wantsPlayback ?? coordinator.wantsPlayback,
            error: error, pictureInPicture: pip, engine: transport.kernel.engine, chapters: transport.kernel.chapters,
            tracks: transport.kernel.tracks, bufferedPosition: transport.kernel.bufferedPosition,
            isBuffering: transport.kernel.isBuffering, videoSize: transport.kernel.videoSize,
            videoFPS: transport.kernel.videoFPS, engineVersion: transport.kernel.engineVersion,
            canSeek: transport.kernel.seekable && (transport.kernel.duration ?? 0) > 0,
            diagnostics: includeDiagnostics ? transport.kernel.diagnostics : nil,
            fileSizeBytes: transport.kernel.fileSizeBytes
        ))
    }

    static func error(_ error: Error) -> PlaybackVideoError {
        if error is CancellationError { return .cancelled }
        if let failure = error as? PlaybackVideoError { return failure }
        if error as? NativePlaybackError == .audioSessionUnavailable { return .outputFailed }
        return .inputFailed
    }
}
extension PlaybackVideoLease {
    @MainActor
    final class OutputSession {
        let media: PlaybackVideoMediaLease
        let title: String
        let initialRate: Double?
        let showsNowPlaying: Bool
        let kernel: any PlaybackVideoDecoding
        var output: any PlaybackVideoOutput { kernel.output }
        private var input: PlaybackVideoInput?
        private var cancelled = false
        private var localClosing: Task<Void, Never>?
        private var closing: Task<Void, Error>?
        private(set) var attempt: PlayAttempt?
        #if os(iOS)
        private var pictureInPicture: PlaybackVideoPictureInPicture?
        #endif

        init(
            media: PlaybackVideoMediaLease, input: PlaybackVideoInput, decoder: any PlaybackVideoDecoding,
            initialRate: Double? = nil, showsNowPlaying: Bool = true
        ) {
            self.media = media; self.input = input; self.title = input.title
            self.initialRate = initialRate; self.showsNowPlaying = showsNowPlaying; self.kernel = decoder
        }

        func prepare() async throws {
            guard let input else { throw PlaybackVideoError.staleAttempt }
            // Drop credential-bearing input immediately regardless of success or failure.
            self.input = nil
            let format: String?
            switch input.format {
            case .hls: format = "hls"
            case .dash: format = "dash"
            default: format = nil
            }
            do {
                try await kernel.prepare(
                    url: input.url, format: format,
                    clearKeys: input.decryption?.withKeyMaterial { $0 } ?? [:],
                    position: input.startPosition, headers: input.requestContext.headers
                )
            } catch {
                throw PlaybackVideoLease.error(error)
            }
        }

        func validateForCommit() throws {
            do { try kernel.validateForCommit() }
            catch { throw PlaybackVideoLease.error(error) }
        }
        func commit(attempt: PlayAttempt, rate: Float, volume: Float) {
            self.attempt = attempt
            kernel.commit(rate: rate, volume: volume)
        }
        func selectTrack(_ id: Int, kind: PlaybackVideoTrack.Kind) async throws {
            do { try await kernel.selectTrack(id, kind: kind) }
            catch { throw PlaybackVideoLease.error(error) }
        }
        func disableSubtitle() throws {
            do { try kernel.disableSubtitle() }
            catch { throw PlaybackVideoLease.error(error) }
        }

        func cancel() {
            guard !cancelled else { return }
            cancelled = true
            input = nil; output.onDisplayLayerChanged = nil
            #if os(iOS)
            pictureInPicture?.stop()
            #endif
            kernel.cancel()
        }

        func closeLocal() async {
            if localClosing == nil {
                cancel()
                let kernel = kernel
                #if os(iOS)
                let pictureInPicture = pictureInPicture
                self.pictureInPicture = nil
                #endif
                localClosing = Task {
                    #if os(iOS)
                    await pictureInPicture?.close()
                    #endif
                    await kernel.close()
                }
            }
            await localClosing!.value
        }

        func close() async throws {
            if closing == nil {
                cancel()
                let media = media
                closing = Task { [self] in
                    await closeLocal()
                    do { try await media.close() }
                    catch { throw PlaybackVideoError.resourceReleaseFailed }
                }
            }
            try await closing!.value
        }

        #if os(iOS)
        var hasActiveOrStartingPictureInPicture: Bool { pictureInPicture?.isStartingOrActive == true }
        func syncAutomaticPictureInPicture(allowed: Bool) { pictureInPicture?.syncAutomaticStart(allowed: allowed) }
        var hasPictureInPictureOwner: Bool { pictureInPicture?.hasSystemOwner == true }
        var pictureInPictureState: PlaybackVideoPictureInPictureState { pictureInPicture?.state ?? .unavailable }
        func takeActivePictureInPicture() -> PlaybackVideoPictureInPicture? {
            guard let pictureInPicture, pictureInPicture.isStartingOrActive else { return nil }
            self.pictureInPicture = nil
            return pictureInPicture
        }
        func adoptPictureInPicture(_ controller: PlaybackVideoPictureInPicture) {
            pictureInPicture = controller
        }
        func installPictureInPicture(
            lease: PlaybackVideoLease, coordinator: VideoPlaybackCoordinator, attempt: PlayAttempt
        ) {
            if let pictureInPicture {
                pictureInPicture.rebind(transport: self, lease: lease, coordinator: coordinator, attempt: attempt)
            } else {
                pictureInPicture = PlaybackVideoPictureInPicture(
                    transport: self, lease: lease, coordinator: coordinator, attempt: attempt
                )
            }
            lease.installPictureInPictureState(
                pictureInPicture?.state ?? .unavailable,
                transport: self, attempt: attempt
            )
            output.onDisplayLayerChanged = { [weak self, weak lease, weak coordinator] in
                guard let self, let lease, let coordinator, coordinator.isCurrent(attempt) else { return }
                lease.reapplySurfaceGravity()
                self.pictureInPicture?.rebind(transport: self, lease: lease, coordinator: coordinator, attempt: attempt)
            }
        }
        func startPictureInPicture(attempt: PlayAttempt) -> Bool {
            guard self.attempt == attempt else { return false }
            return pictureInPicture?.start() ?? false
        }
        func stopPictureInPicture() { pictureInPicture?.stop() }
        func updatePictureInPicture() { pictureInPicture?.invalidateState() }
        #else
        var hasActiveOrStartingPictureInPicture: Bool { false }
        var hasPictureInPictureOwner: Bool { false }
        var pictureInPictureState: PlaybackVideoPictureInPictureState { .unavailable }
        func installPictureInPicture(
            lease: PlaybackVideoLease, coordinator: VideoPlaybackCoordinator, attempt: PlayAttempt
        ) {
            lease.installPictureInPictureState(.unavailable, transport: self, attempt: attempt)
        }
        func updatePictureInPicture() {}
        #endif
    }
}
#endif
