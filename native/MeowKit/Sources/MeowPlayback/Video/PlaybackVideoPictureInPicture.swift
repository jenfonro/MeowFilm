#if os(iOS)
import Foundation
@preconcurrency import AVKit
import MeowContracts
import MeowDebug

/// One immutable command owner per ContentSource. The OS may retain an older
/// source after the same PiP controller has been rebound to a newer attempt.
@MainActor
final class PlaybackVideoPictureInPictureSource: NSObject {
    weak var transport: PlaybackVideoLease.OutputSession?
    weak var lease: PlaybackVideoLease?
    private weak var coordinator: VideoPlaybackCoordinator?
    let attempt: PlayAttempt

    init(
        transport: PlaybackVideoLease.OutputSession, lease: PlaybackVideoLease, coordinator: VideoPlaybackCoordinator,
        attempt: PlayAttempt
    ) {
        self.transport = transport; self.lease = lease; self.coordinator = coordinator
        self.attempt = attempt
        super.init()
    }
    var isCurrent: Bool { coordinator?.isCurrent(attempt) == true && lease?.currentAttempt == attempt }
    var isBackgroundAudioOnly: Bool { coordinator?.isBackgroundAudioOnly == true }
    func leaveBackgroundAudioOnly() { coordinator?.setBackgroundAudioOnly(false, attempt: attempt) }
    var allowsAutomaticStart: Bool { coordinator?.canStartAutomaticPictureInPicture == true }
    var isPaused: Bool { !isCurrent || coordinator?.wantsPlayback != true }

    func setPlaying(_ playing: Bool) {
        guard isCurrent, let coordinator else { return }
        if coordinator.handleSystemCommand(playing ? .play : .pause, generation: attempt.id, route: nil) {
            lease?.publishExternalPlaybackIntent(attempt: attempt, playing: playing)
        }
    }
    func skip(by interval: Double, completion: @escaping () -> Void) {
        guard isCurrent, let coordinator, let transport else { completion(); return }
        let target = max(0, transport.kernel.position + interval)
        if !coordinator.seek(to: target, attempt: attempt, completion: completion) {
            completion()
        }
    }
}

/// The OS controller may move between successful attempts in ONE video lease.
/// ContentSource delegates do not move: each captures its immutable attempt, so
/// a delayed control from the preceding source cannot operate the new owner.
@MainActor
final class PlaybackVideoPictureInPicture: NSObject, AVPictureInPictureControllerDelegate {
    private var source: PlaybackVideoPictureInPictureSource
    private var controller: AVPictureInPictureController?
    private var observation: NSKeyValueObservation?
    private var closing: [CheckedContinuation<Void, Never>] = []
    private var invalidated = false
    private var startRequested = false
    private var stopRequested = false
    private var rebinding = false
    private var systemOwnerAttempt: PlayAttempt?
    private var didStartActive = false
    private var isRestoringUI = false

    init(
        transport: PlaybackVideoLease.OutputSession, lease: PlaybackVideoLease, coordinator: VideoPlaybackCoordinator,
        attempt: PlayAttempt
    ) {
        source = .init(transport: transport, lease: lease, coordinator: coordinator, attempt: attempt)
        super.init()
        bind(transport: transport)
    }

    private func bind(transport: PlaybackVideoLease.OutputSession) {
        guard AVPictureInPictureController.isPictureInPictureSupported(),
              let content = contentSource(transport) else { return }
        let pip = AVPictureInPictureController(contentSource: content)
        self.controller = pip
        pip.delegate = self
        syncAutomaticStart(allowed: source.allowsAutomaticStart)
        observation = pip.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in self?.publishActualState() }
        }
    }

    private func contentSource(_ transport: PlaybackVideoLease.OutputSession) -> AVPictureInPictureController.ContentSource? {
        if let playerLayer = transport.output.playerLayer { return .init(playerLayer: playerLayer) }
        if let displayLayer = transport.output.displayLayer {
            return .init(sampleBufferDisplayLayer: displayLayer, playbackDelegate: source)
        }
        return nil
    }

    private var isCurrent: Bool { !invalidated && source.isCurrent }
    func syncAutomaticStart(allowed: Bool) {
        guard let controller else { return }
        let enabled = allowed && isCurrent && !stopRequested
        if controller.canStartPictureInPictureAutomaticallyFromInline != enabled {
            controller.canStartPictureInPictureAutomaticallyFromInline = enabled
        }
    }

    var isStartingOrActive: Bool {
        isCurrent && !stopRequested && (startRequested || controller?.isPictureInPictureActive == true)
    }

    var isActive: Bool {
        isCurrent && !startRequested && !stopRequested && controller?.isPictureInPictureActive == true
    }
    var hasSystemOwner: Bool { systemOwnerAttempt != nil || controller?.isPictureInPictureActive == true }
    var state: PlaybackVideoPictureInPictureState {
        guard let controller, !invalidated else { return .unavailable }
        if stopRequested { return .stopping }
        if isActive { return .active }
        if startRequested { return .starting }
        return controller.isPictureInPicturePossible ? .possible : .unavailable
    }

    func rebind(
        transport: PlaybackVideoLease.OutputSession, lease: PlaybackVideoLease, coordinator: VideoPlaybackCoordinator,
        attempt: PlayAttempt
    ) {
        let owned = hasSystemOwner
        let previousTransport = source.transport
        source = .init(transport: transport, lease: lease, coordinator: coordinator, attempt: attempt)
        let content = contentSource(transport)
        if previousTransport !== transport || content == nil {
            previousTransport?.output.setPictureInPictureActive(false)
        }
        guard let content else {
            observation?.invalidate()
            observation = nil
            self.controller?.stopPictureInPicture()
            self.controller?.delegate = nil
            self.controller?.contentSource = nil
            self.controller = nil; startRequested = false; stopRequested = false
            systemOwnerAttempt = nil
            didStartActive = false; isRestoringUI = false
            Task { @MainActor [weak self] in
                guard let self, self.isCurrent, let currentTransport = self.source.transport else { return }
                self.source.lease?.updatePictureInPicture(
                    .unavailable,
                    transport: currentTransport, attempt: self.source.attempt, systemOwnerEnded: owned ? .released : nil
                )
            }
            return
        }
        if owned { systemOwnerAttempt = attempt }
        rebinding = true
        if let pictureInPicture = self.controller {
            pictureInPicture.contentSource = content
        } else {
            bind(transport: transport)
        }
        rebinding = false
        controller?.invalidatePlaybackState()
        if owned || isStartingOrActive { transport.output.setPictureInPictureActive(true) }
        syncAutomaticStart(allowed: source.allowsAutomaticStart)
        Task { @MainActor [weak self] in self?.publishActualState() }
    }

    func start() -> Bool {
        guard isCurrent, let controller, controller.isPictureInPicturePossible,
              !controller.isPictureInPictureActive, !startRequested, !stopRequested else { return false }
        startRequested = true
        DebugRuntime.log(.filmPlayback, sub: "pip", event: "start.request", level: .info, data: .object([
            "attemptId": .optional(source.transport?.media.attemptID)
        ]))
        publishActualState()
        guard isCurrent else { startRequested = false; return false }
        controller.startPictureInPicture()
        return true
    }

    func stop() {
        guard let controller else { return }
        if startRequested || controller.isPictureInPictureActive { stopRequested = true }
        DebugRuntime.log(.filmPlayback, sub: "pip", event: "stop.request", level: .info, data: .object([
            "attemptId": .optional(source.transport?.media.attemptID)
        ]))
        controller.stopPictureInPicture()
    }

    func invalidateState() { controller?.invalidatePlaybackState() }

    func close() async {
        invalidated = true
        didStartActive = false; isRestoringUI = false
        observation?.invalidate()
        observation = nil
        if let controller, controller.isPictureInPictureActive {
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    closing.append(continuation)
                    controller.stopPictureInPicture()
                }
            } onCancel: {
                Task { @MainActor [weak self] in self?.finishClose() }
            }
        }
        controller?.delegate = nil
        controller?.contentSource = nil
        controller = nil
        source.transport?.output.setPictureInPictureActive(false)
        startRequested = false; stopRequested = false; systemOwnerAttempt = nil
    }

    private func publishActualState() {
        publish(state)
    }

    private func publish(_ state: PlaybackVideoPictureInPictureState, endReason: PlaybackVideoEvent.SystemOwnerEndReason? = nil) {
        guard !rebinding, isCurrent, let transport = source.transport else { return }
        transport.output.setPictureInPictureActive(state == .active || state == .starting)
        let ended = systemOwnerAttempt == nil ? nil : endReason
        if state == .active || state == .starting {
            if source.isBackgroundAudioOnly {
                source.leaveBackgroundAudioOnly()
                transport.kernel.setBackgroundAudioOnly(false)
            }
            systemOwnerAttempt = source.attempt
        } else if ended != nil || state == .possible || state == .unavailable { systemOwnerAttempt = nil }
        source.lease?.updatePictureInPicture(
            state,
            transport: transport, attempt: source.attempt, systemOwnerEnded: ended
        )
    }

    func pictureInPictureControllerWillStartPictureInPicture(_ controller: AVPictureInPictureController) {
        startRequested = true
        guard isCurrent else { controller.stopPictureInPicture(); return }
        publishActualState()
    }
    func pictureInPictureControllerDidStartPictureInPicture(_ controller: AVPictureInPictureController) {
        startRequested = false
        DebugRuntime.log(.filmPlayback, sub: "pip", event: "started", level: .info, data: .object([
            "attemptId": .optional(source.transport?.media.attemptID)
        ]))
        guard isCurrent, !stopRequested else { controller.stopPictureInPicture(); return }
        didStartActive = true
        publishActualState()
    }
    func pictureInPictureController(
        _ controller: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error
    ) {
        startRequested = false; stopRequested = false
        DebugRuntime.log(.filmPlayback, sub: "pip", event: "failed", level: .error, data: .object([
            "attemptId": .optional(source.transport?.media.attemptID), "reason": .string(error.localizedDescription)
        ]))
        didStartActive = false; isRestoringUI = false
        publish(.failed, endReason: .failed)
        finishClose()
    }
    func pictureInPictureControllerWillStopPictureInPicture(_ controller: AVPictureInPictureController) {
        stopRequested = true
        publishActualState()
    }
    func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
        startRequested = false; stopRequested = false
        DebugRuntime.log(.filmPlayback, sub: "pip", event: "stopped", level: .info, data: .object([
            "attemptId": .optional(source.transport?.media.attemptID)
        ]))
        let reason: PlaybackVideoEvent.SystemOwnerEndReason = didStartActive && !isRestoringUI ? .stopped : .released
        didStartActive = false; isRestoringUI = false
        publish(state, endReason: reason)
        finishClose()
    }
    func pictureInPictureController(
        _ controller: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
    ) {
        isRestoringUI = true
        let source = source
        Task {
            guard source.isCurrent, let restore = source.lease?.restorePictureInPictureUI else {
                completionHandler(false)
                return
            }
            let restored = await restore()
            completionHandler(restored && source.isCurrent)
        }
    }
    private func finishClose() {
        let waiters = closing
        closing.removeAll()
        waiters.forEach { $0.resume() }
    }
}

extension PlaybackVideoPictureInPictureSource: AVPictureInPictureSampleBufferPlaybackDelegate {
    func pictureInPictureController(_ controller: AVPictureInPictureController, setPlaying playing: Bool) {
        setPlaying(playing)
    }
    func pictureInPictureControllerTimeRangeForPlayback(_ controller: AVPictureInPictureController) -> CMTimeRange {
        guard isCurrent else { return .zero }
        guard let duration = transport?.kernel.duration else {
            return CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity)
        }
        return CMTimeRange(start: .zero, duration: .init(seconds: duration, preferredTimescale: 600))
    }
    func pictureInPictureControllerIsPlaybackPaused(_ controller: AVPictureInPictureController) -> Bool {
        isPaused
    }
    func pictureInPictureController(
        _ controller: AVPictureInPictureController, didTransitionToRenderSize newRenderSize: CMVideoDimensions
    ) {}
    func pictureInPictureController(
        _ controller: AVPictureInPictureController, skipByInterval skipInterval: CMTime,
        completion completionHandler: @escaping () -> Void
    ) {
        skip(by: skipInterval.seconds, completion: completionHandler)
    }
}
#endif
