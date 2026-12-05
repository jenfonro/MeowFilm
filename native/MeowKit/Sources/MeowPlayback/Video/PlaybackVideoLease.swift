#if os(iOS) || os(macOS)
import Foundation
import CoreGraphics
import MeowContracts
import MeowDebug

/// Product/model-owned lease on `VideoPlaybackCoordinator`. Keep this outside
/// page lifetime when actual PiP is retained; never create one per view.
@MainActor
public final class PlaybackVideoLease {
    public let owner: String
    #if os(iOS)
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
        currentAttempt != nil && active?.hasActivePictureInPicture == true
    }
    public var tracks: [PlaybackVideoTrack] { active?.tracks ?? [] }
    public var diagnostics: PlaybackVideoDiagnostics? { active?.diagnostics }
    public var bufferedPosition: Double { active?.bufferedPosition ?? 0 }
    public var videoSize: CGSize { active?.videoSize ?? .zero }
    public var canSeek: Bool { active?.seekable == true && (active?.duration ?? 0) > 0 }

    private let coordinator: VideoPlaybackCoordinator
    let willCommit: @MainActor () -> (@MainActor () -> Void)?
    private let onEvent: @MainActor (PlaybackVideoEvent) -> Void
    private var binding: PlaybackOwnerLease?
    private var pending: PlaybackVideoTransport?
    private var active: PlaybackVideoTransport?
    private var departingAttemptID: UUID?
    private var departingSystemOwnerEnded = false
    private var retiringTask: Task<Void, Error>?
    private var closed = false

    init(
        coordinator: VideoPlaybackCoordinator,
        owner: String,
        willCommit: @escaping @MainActor () -> (@MainActor () -> Void)? = { nil },
        onEvent: @escaping @MainActor (PlaybackVideoEvent) -> Void
    ) {
        self.coordinator = coordinator
        self.owner = owner
        self.willCommit = willCommit
        self.onEvent = onEvent
    }

    func bind(commands: PlaybackNavigationCommands) throws {
        binding = try coordinator.bindOwner(
            owner: owner,
            commands: commands,
            onPlayPause: { [weak self] attempt, command in
                guard let self, self.currentAttempt == attempt else { return false }
                switch command {
                case .play: return self.coordinator.resume(attempt: attempt)
                case .pause: return self.coordinator.pause(attempt: attempt)
                case .toggle(let wantsPlayback):
                    return wantsPlayback
                        ? self.coordinator.pause(attempt: attempt) : self.coordinator.resume(attempt: attempt)
                }
            },
            onEvent: { [weak self] event in self?.receive(event) }
        )
    }

    public func debugSnapshot() -> DebugJSONValue {
        .object([
            "owner": .string(owner),
            "closed": .bool(closed),
            "activeEngine": .optional(active?.kernel.engine.rawValue),
            "activeAttemptId": .optional(active?.media.attemptID),
            "pendingEngine": .optional(pending?.kernel.engine.rawValue),
            "pendingAttemptId": .optional(pending?.media.attemptID),
            "pipState": .string(pictureInPictureState.rawValue),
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
        _ media: PlaybackVideoMediaLease,
        paused: Bool = false,
        preservePosition: Bool = false,
        initialRate: Double? = nil,
        showsNowPlaying: Bool = true,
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

        var candidate: PlaybackVideoTransport
        do {
            let decoder = try coordinator.makeVideoDecoder(engine: nil)
            candidate = PlaybackVideoTransport(
                media: media,
                input: input,
                decoder: decoder,
                initialRate: initialRate,
                showsNowPlaying: showsNowPlaying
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
            "attemptId": .string(media.attemptID),
            "engine": .string(candidate.kernel.engine.rawValue),
            "preservePosition": .bool(preservePosition),
            "paused": .bool(paused)
        ]))

        do {
            try check(candidate: candidate)

            // Outer loop allows at most one explicit pre-commit fallback from .aether -> .ksplayer.
            decoderPipeline: while true {
                do {
                    emit(.preparing, transport: candidate, wantsPlayback: !paused)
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

                        let donorActive = preservePosition && currentAttempt != nil
                        if donorActive {
                            try await candidate.align(to: coordinator.replacementPosition)
                            try check(candidate: candidate)
                            try checkDeadline(deadline)
                            guard canCommit() else { throw PlaybackVideoError.staleAttempt }
                        }
                        try checkDeadline(deadline)
                        try await candidate.renderFirstVideoFrame()
                        try check(candidate: candidate)
                        try checkDeadline(deadline)
                        guard canCommit() else { throw PlaybackVideoError.staleAttempt }

                        let effectivePaused = donorActive ? coordinator.replacementPaused : paused
                        #if os(iOS)
                        try await coordinator.prepareAudioAdmission(for: owner, paused: effectivePaused)
                        try check(candidate: candidate)
                        try checkDeadline(deadline)
                        guard canCommit(), await coordinator.hasAudioAdmission(paused: effectivePaused) else {
                            throw PlaybackVideoError.staleAttempt
                        }
                        #endif

                        if !donorActive { break commitAdmission }
                        let landed = candidate.position
                        let target = coordinator.replacementPosition
                        let delta = abs(landed - target)
                        alignAttempts += 1
                        let repeatedLanding = lastAlignedPosition.map { abs($0 - landed) < 0.05 } ?? false
                        lastAlignedPosition = landed
                        if !delta.isFinite || delta <= 0.25 || alignAttempts >= 3 || repeatedLanding {
                            break commitAdmission
                        }
                    }
                    try checkDeadline(deadline)
                    break decoderPipeline
                } catch {
                    let mapped = Self.error(error)
                    guard mapped == .unsupportedFormat,
                          candidate.kernel.engine == .aether,
                          !fallbackAttempted,
                          !closed, !Task.isCancelled else {
                        throw error
                    }
                    fallbackAttempted = true
                    DebugRuntime.log(.filmPlayback, sub: "video.lease", event: "decoder.fallback", level: .warn, data: .object([
                        "attemptId": .string(media.attemptID),
                        "from": .string(PlaybackVideoEngine.aether.rawValue),
                        "to": .string(PlaybackVideoEngine.ksplayer.rawValue),
                        "reason": .string("unsupportedFormat")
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
                    let fallbackPosition = preservePosition && currentAttempt != nil
                        ? coordinator.replacementPosition : input.startPosition
                    let fallbackInput = try PlaybackVideoInput(
                        resourceID: input.resourceID,
                        url: input.url,
                        title: input.title,
                        format: input.format,
                        startPosition: fallbackPosition.isFinite && fallbackPosition >= 0 ? fallbackPosition : 0,
                        decryption: input.decryption,
                        requestContext: input.requestContext
                    )
                    let fallbackDecoder = try coordinator.makeVideoDecoder(engine: .ksplayer)
                    let replacement = PlaybackVideoTransport(
                        media: media,
                        input: fallbackInput,
                        decoder: fallbackDecoder,
                        initialRate: initialRate,
                        showsNowPlaying: showsNowPlaying
                    )
                    coordinator.registerCandidate(replacement)
                    pending = replacement
                    candidate = replacement
                    continue decoderPipeline
                }
            }

            let effectivePaused = preservePosition && currentAttempt != nil ? coordinator.replacementPaused : paused
            let attempt = try await coordinator.commitVideo(candidate, lease: self, paused: effectivePaused)
            guard coordinator.isCurrent(attempt), active === candidate else { throw PlaybackVideoError.staleAttempt }
            pending = nil
            DebugRuntime.log(.filmPlayback, sub: "video.lease", event: "play.committed", level: .info, data: .object([
                "attemptId": .string(media.attemptID),
                "engine": .string(candidate.kernel.engine.rawValue),
                "position": .number(candidate.position),
                "duration": .optional(candidate.duration),
                "fallback": .bool(fallbackAttempted)
            ]))
            emit(.started, transport: candidate, attempt: attempt)
            return attempt
        } catch {
            let originalFailure = Self.error(error)
            DebugRuntime.log(.filmPlayback, sub: "video.lease", event: "play.failed", level: .warn, data: .object([
                "attemptId": .string(media.attemptID),
                "engine": .string(candidate.kernel.engine.rawValue),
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
            try await retire(candidate).value
        }
    }

    public func drain() async throws {
        var failure: Error?
        if let retiringTask {
            do { try await retiringTask.value } catch { failure = error }
        }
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
        do { try await drain() } catch { failure = error }
        if active === stopped { active = nil }
        if let id = attempt?.id, departingAttemptID == id {
            departingAttemptID = nil
            departingSystemOwnerEnded = false
        }
        if let failure { throw failure }
    }

    public func close() async throws {
        closed = true
        defer {
            binding?.cancel()
            binding = nil
            departingAttemptID = nil
            departingSystemOwnerEnded = false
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

    func commitOutput(_ output: any PlaybackVideoOutput) {
        #if os(iOS)
        onCommitOutput?(output)
        #endif
    }

    func reapplySurfaceGravity() {
        #if os(iOS)
        onReapplyGravity?()
        #endif
    }

    func installPictureInPictureState(
        _ state: PlaybackVideoPictureInPictureState,
        transport: PlaybackVideoTransport,
        attempt: PlayAttempt
    ) {
        guard active === transport, currentAttempt == attempt else { return }
        pictureInPictureState = state
    }

    func updatePictureInPicture(
        _ state: PlaybackVideoPictureInPictureState,
        transport: PlaybackVideoTransport,
        attempt: PlayAttempt,
        systemOwnerEnded: Bool = false
    ) {
        guard active === transport, currentAttempt == attempt else { return }
        pictureInPictureState = state
        emit(.pictureInPictureChanged, transport: transport, attempt: attempt)
        if systemOwnerEnded, active === transport, currentAttempt == attempt {
            emit(.systemOwnerEnded, transport: transport, attempt: attempt)
        }
    }

    func emitSeekFailed(_ error: PlaybackVideoError, transport: PlaybackVideoTransport, attempt: PlayAttempt?) {
        guard active === transport else { return }
        emit(.seekFailed, transport: transport, attempt: attempt, error: error)
    }

    func detach(_ transport: PlaybackVideoTransport) {
        if active === transport {
            let ended = transport.hasPictureInPictureOwner
            if binding?.isCancelled == false, let attempt = transport.attempt {
                departingAttemptID = attempt.id
                departingSystemOwnerEnded = ended
            }
            active = nil
            pictureInPictureState = .unavailable
        }
        #if os(iOS)
        onRemoveOutput?(transport.output)
        #endif
    }

    func activate(_ transport: PlaybackVideoTransport) {
        if pending === transport { pending = nil }
        active = transport
    }

    private func retire(_ candidate: PlaybackVideoTransport) -> Task<Void, Error> {
        if pending === candidate { pending = nil }
        coordinator.clearCandidate(candidate)
        candidate.cancel()
        #if os(iOS)
        onRemoveOutput?(candidate.output)
        #endif
        let task = Task { [weak self] in
            defer { self?.retiringTask = nil }
            try await candidate.close()
        }
        retiringTask = task
        return task
    }

    private func checkDeadline(_ deadline: ContinuousClock.Instant) throws {
        guard ContinuousClock.now < deadline else { throw PlaybackVideoError.timedOut }
    }

    private func check(candidate: PlaybackVideoTransport) throws {
        try Task.checkCancellation()
        guard !closed, pending === candidate, binding?.isCancelled == false,
              coordinator.acceptsCandidate(candidate) else {
            throw PlaybackVideoError.staleAttempt
        }
    }

    private func receive(_ event: PlaybackEvent) {
        guard let transport = active?.attempt == event.attempt ? active : nil else {
            if let id = departingAttemptID, id == event.attempt.id,
               event.kind == .failed || event.kind == .replaced || event.kind == .stopped,
               departingSystemOwnerEnded {
                departingAttemptID = nil
                departingSystemOwnerEnded = false
                if let active {
                    emit(.systemOwnerEnded, transport: active, attempt: event.attempt, snapshot: event.snapshot,
                         wantsPlayback: event.wantsPlayback)
                }
            }
            return
        }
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
        let systemOwnerEnded = terminal && departingAttemptID == event.attempt.id && departingSystemOwnerEnded
        if terminal && departingAttemptID == event.attempt.id {
            departingAttemptID = nil
            departingSystemOwnerEnded = false
        }
        emit(kind, transport: transport, attempt: event.attempt, snapshot: event.snapshot,
             position: event.position, wantsPlayback: event.wantsPlayback,
             error: event.error.map(Self.error))
        if systemOwnerEnded {
            emit(.systemOwnerEnded, transport: transport, attempt: event.attempt, snapshot: event.snapshot,
                 position: event.position, wantsPlayback: event.wantsPlayback)
        }
    }

    private func emit(
        _ kind: PlaybackVideoEvent.Kind,
        transport: PlaybackVideoTransport,
        attempt: PlayAttempt? = nil,
        snapshot: PlaybackSnapshot? = nil,
        position: Double? = nil,
        wantsPlayback: Bool? = nil,
        error: PlaybackVideoError? = nil
    ) {
        let sample = snapshot ?? (attempt == nil
            ? PlaybackSnapshot(owner: owner, resourceID: transport.media.resourceID,
                               phase: error == nil ? .preparing : .failed)
            : coordinator.snapshot)
        let pip = active === transport
            ? (kind == .started ? transport.pictureInPictureState : pictureInPictureState) : .unavailable
        onEvent(PlaybackVideoEvent(
            attemptID: transport.media.attemptID,
            nativeAttempt: attempt,
            kind: kind,
            snapshot: sample,
            position: position ?? transport.position,
            wantsPlayback: wantsPlayback ?? coordinator.wantsPlayback,
            error: error,
            pictureInPicture: pip,
            engine: transport.kernel.engine,
            chapters: transport.kernel.chapters,
            tracks: transport.tracks,
            bufferedPosition: transport.bufferedPosition,
            isBuffering: transport.isBuffering,
            videoSize: transport.videoSize,
            canSeek: transport.seekable && (transport.duration ?? 0) > 0,
            diagnostics: transport.diagnostics
        ))
    }

    static func error(_ error: Error) -> PlaybackVideoError {
        if error is CancellationError { return .cancelled }
        if let failure = error as? PlaybackVideoError { return failure }
        if error as? NativePlaybackError == .audioSessionUnavailable { return .outputFailed }
        return .inputFailed
    }
}
#endif
