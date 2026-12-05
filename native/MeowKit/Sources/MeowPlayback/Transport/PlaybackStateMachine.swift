import Foundation
import MeowContracts

/// Failures owned by the native backend. URL/header-bearing decoder/OS errors
/// are deliberately not copied into UI state or logs.
public enum NativePlaybackError: Error, Equatable, LocalizedError, Sendable {
    case preparationFailed
    case playbackFailed
    case seekFailed
    case seekTimedOut
    case audioSessionUnavailable
    case audioSessionDeactivationFailed
    case mediaServicesReset
    case outputFailed
    case resourceReleaseFailed

    public var errorDescription: String? {
        switch self {
        case .preparationFailed: return "媒体加载失败"
        case .playbackFailed: return "播放失败"
        case .seekFailed: return "播放位置调整失败"
        case .seekTimedOut: return "播放位置调整超时"
        case .audioSessionUnavailable: return "系统音频会话不可用"
        case .audioSessionDeactivationFailed: return "系统音频会话释放失败"
        case .mediaServicesReset: return "系统媒体服务已重置，请重新播放"
        case .outputFailed: return "音频输出失败"
        case .resourceReleaseFailed: return "媒体资源释放失败"
        }
    }
}

/// Foundation-only policy. It neither creates a player nor performs any I/O.
/// All asynchronous adapter events carry a resource generation; seeks also
/// carry an operation identity within that generation.
struct PlaybackStateMachine {
    enum ObservedTransport: Equatable {
        case waiting, playing
    }

    private enum Transport: Equatable {
        case paused, waiting, playing
    }

    struct Seek: Equatable, Sendable {
        let generation: UUID
        let id: UUID
        let position: TimeInterval
    }

    private(set) var snapshot = PlaybackSnapshot()
    private(set) var position: TimeInterval = 0
    private(set) var title = ""
    private(set) var error: Error?
    private(set) var attempt: PlayAttempt?
    private(set) var wantsPlayback = false
    private(set) var isReady = false
    private var supportsSeeking = true
    private(set) var isInterrupted = false
    private(set) var requestsAudioAdmission = false
    private(set) var pendingSeek: Seek?
    private(set) var activeSeek: Seek?
    private var interruptedGeneration: UUID?
    private var events: [PlaybackEvent] = []
    private var seekResults: [PlaybackSeekResult] = []
    private var lastReportedTransport: Transport?
    private var lastProgress: (position: TimeInterval, duration: TimeInterval?)?
    private var hasEndedNaturally = false
    private var acceptedRate = 1.0

    var generation: UUID? { attempt?.id }
    var commandContext: PlaybackCommandContext {
        PlaybackCommandContext(attempt: attempt, phase: snapshot.phase, canSeek: canSeek)
    }

    /// Detach before invoking any client; no inout access to this state may
    /// span a reentrant domain callback.
    mutating func takeEvents() -> [PlaybackEvent] {
        let result = events
        events.removeAll(keepingCapacity: true)
        return result
    }

    mutating func takeSeekResults() -> [PlaybackSeekResult] {
        let result = seekResults
        seekResults.removeAll(keepingCapacity: true)
        return result
    }

    var isPlayable: Bool {
        generation != nil && snapshot.phase != .failed && snapshot.phase != .idle
    }

    var shouldPlay: Bool {
        isPlayable && isReady && wantsPlayback && !isInterrupted && !requestsAudioAdmission
            && pendingSeek == nil && activeSeek == nil && snapshot.phase != .ended
    }

    var outstandingSeek: Seek? { pendingSeek ?? activeSeek }
    var canSeek: Bool { isPlayable && isReady && supportsSeeking && snapshot.duration != nil }

    @discardableResult
    mutating func begin(resource: PlaybackResource, owner: String, autoplay: Bool = true,
                        network: PlaybackNetworkOptions = .init()) -> UUID {
        let token = beginIdentity(resourceID: resource.id, title: resource.title, owner: owner, autoplay: autoplay)
        guard isPlayable else { return token }
        do {
            _ = try PlaybackNetworkPlan(resource: resource, options: network)
        } catch {
            fail(error, generation: token)
            return token
        }
        if resource.startPosition > 0 {
            pendingSeek = Seek(generation: token, id: UUID(), position: resource.startPosition)
        }
        updatePendingPhase()
        record(.preparing)
        return token
    }

    /// The already validated video capability does not enter or broaden music's
    /// URL/header policy. Native video admission bypasses music audio validation.
    mutating func beginVideo(resourceID: String, title: String, owner: String, autoplay: Bool) -> UUID {
        let token = beginIdentity(resourceID: resourceID, title: title, owner: owner, autoplay: autoplay)
        guard isPlayable else { return token }
        updatePendingPhase(); record(.preparing)
        return token
    }

    private mutating func beginIdentity(resourceID: String, title: String, owner: String, autoplay: Bool) -> UUID {
        finishOutstandingSeek(.replaced)
        record(.replaced)
        let token = UUID()
        attempt = PlayAttempt(id: token, owner: owner, resourceID: resourceID)
        snapshot = PlaybackSnapshot(owner: owner, resourceID: resourceID, phase: .preparing)
        position = 0
        self.title = title
        error = nil
        wantsPlayback = autoplay
        isReady = false
        supportsSeeking = true
        hasEndedNaturally = false
        acceptedRate = 1
        lastReportedTransport = nil
        lastProgress = nil
        pendingSeek = nil
        activeSeek = nil
        requestsAudioAdmission = false
        // An interruption applies to the audio session, not just the old item.
        // Keep it active across a switch, but never transfer automatic-resume
        // permission from the old resource to the new one.
        if isInterrupted { interruptedGeneration = nil }

        guard !owner.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            fail(ContractError.invalidIdentifier, generation: token)
            return token
        }
        return token
    }

    func accepts(_ token: UUID) -> Bool { generation == token && isPlayable }

    mutating func ready(generation token: UUID, duration: TimeInterval?, seekable: Bool = true) {
        guard accepts(token) else { return }
        let wasReady = isReady
        isReady = true
        supportsSeeking = seekable
        updateTimeline(generation: token, duration: duration)
        if !wasReady {
            updatePendingPhase()
            record(.prepared)
        }
    }

    mutating func updateTimeline(generation token: UUID, duration: TimeInterval?) {
        guard accepts(token) else { return }
        snapshot.duration = Self.validDuration(duration)
        if let duration = snapshot.duration {
            position = min(position, duration)
        }
    }

    mutating func updateCapabilities(generation token: UUID, duration: TimeInterval?, seekable: Bool) {
        guard accepts(token) else { return }
        supportsSeeking = seekable
        updateTimeline(generation: token, duration: duration)
    }

    mutating func pause() {
        guard isPlayable else { return }
        wantsPlayback = false
        requestsAudioAdmission = false
        interruptedGeneration = nil
        lastReportedTransport = .paused
        if snapshot.phase != .ended, snapshot.phase != .paused {
            snapshot.phase = .paused
            record(.paused)
        }
    }

    @discardableResult
    mutating func resume(userInitiated: Bool = false) -> Bool {
        guard isPlayable, let token = generation else { return false }
        let needsTransition = !wantsPlayback || snapshot.phase == .ended
        if snapshot.phase == .ended {
            guard supportsSeeking, snapshot.duration != nil else { return false }
            finishOutstandingSeek(.superseded)
            hasEndedNaturally = false
            pendingSeek = Seek(generation: token, id: UUID(), position: 0)
            activeSeek = nil
            snapshot.phase = .paused
        }
        wantsPlayback = true
        if userInitiated, isInterrupted {
            requestsAudioAdmission = true
        }
        if (error as? NativePlaybackError) == .audioSessionUnavailable {
            error = nil; snapshot.error = nil
        }
        if isInterrupted { interruptedGeneration = token }
        if needsTransition { updatePendingPhase() }
        return true
    }

    mutating func audioSessionActivated(generation token: UUID) {
        guard accepts(token), wantsPlayback else { return }
        if requestsAudioAdmission {
            requestsAudioAdmission = false
            isInterrupted = false
            interruptedGeneration = nil
            updatePendingPhase()
        }
    }

    mutating func audioSessionUnavailable(generation token: UUID) {
        guard accepts(token) else { return }
        error = NativePlaybackError.audioSessionUnavailable
        snapshot.error = error?.localizedDescription
        let alreadyPaused = snapshot.phase == .paused
        pause()
        if alreadyPaused { record(.paused) }
    }

    @discardableResult
    mutating func requestSeek(to position: TimeInterval) -> Bool {
        guard isPlayable, (!isReady || supportsSeeking), let token = generation, position.isFinite, position >= 0 else { return false }
        let wasPlaying = snapshot.phase == .playing
        // Invalidates the preceding seek before the adapter cancels it.
        finishOutstandingSeek(.superseded)
        pendingSeek = Seek(generation: token, id: UUID(), position: position)
        activeSeek = nil
        if snapshot.phase == .ended {
            hasEndedNaturally = false
            snapshot.phase = .paused
        }
        updatePendingPhase()
        if wasPlaying { record(.progress, discontinuity: true) }
        return true
    }

    @discardableResult
    mutating func cancelSeek() -> Bool {
        guard isPlayable, outstandingSeek != nil else { return false }
        finishOutstandingSeek(.cancelled)
        // Cancelling a resume-position seek must not start from an unconfirmed
        // position. Cancellation is not terminal failure, but pauses playback.
        pause()
        return true
    }

    mutating func takeSeekIfPossible() -> Seek? {
        // Ready-to-play alone does not prove that the timeline is seekable.
        guard isPlayable, isReady, let pending = pendingSeek else { return nil }
        guard supportsSeeking else {
            fail(NativePlaybackError.seekFailed, generation: pending.generation)
            return nil
        }
        guard let duration = snapshot.duration else { return nil }
        let seek = Seek(generation: pending.generation, id: pending.id, position: min(pending.position, duration))
        pendingSeek = nil
        activeSeek = seek
        // The adapter pauses while seeking. That implementation pause is not
        // a user pause event; the subsequent actual playing remains observable.
        lastReportedTransport = nil
        updatePendingPhase()
        return seek
    }

    func acceptsSeek(_ seek: Seek) -> Bool {
        accepts(seek.generation) && activeSeek == seek
    }

    mutating func completeSeek(_ seek: Seek, actualPosition: TimeInterval) {
        guard acceptsSeek(seek) else { return }
        guard actualPosition.isFinite, actualPosition >= 0 else {
            fail(NativePlaybackError.seekFailed, generation: seek.generation)
            return
        }
        finishOutstandingSeek(.completed, actualPosition: actualPosition)
        self.position = boundedPosition(actualPosition)
        if let duration = snapshot.duration, self.position >= duration {
            end(generation: seek.generation, naturally: true)
        } else {
            updatePendingPhase()
        }
        recordProgress(discontinuity: true)
    }

    mutating func failSeek(_ seek: Seek, outcome: PlaybackSeekResult.Outcome = .failed) {
        guard acceptsSeek(seek) else { return }
        finishOutstandingSeek(outcome)
        updatePendingPhase()
        recordProgress(force: true, discontinuity: true)
    }

    mutating func seekTimedOut(generation token: UUID, id: UUID) {
        guard accepts(token), outstandingSeek?.id == id else { return }
        fail(NativePlaybackError.seekTimedOut, generation: token)
    }

    mutating func progress(generation token: UUID, position: TimeInterval) {
        guard accepts(token), isReady, snapshot.phase != .ended, position.isFinite, position >= 0,
              outstandingSeek == nil else { return }
        self.position = boundedPosition(position)
        recordProgress()
    }

    /// Observes native output state forwarded by the playback coordinator.
    /// Preparation/seek/interruption pauses do not overwrite user intent.
    mutating func transport(generation token: UUID, state: ObservedTransport, rate: Double = 1) {
        guard accepts(token), isReady, outstandingSeek == nil,
              !isInterrupted, snapshot.phase != .ended else { return }
        switch state {
        case .waiting:
            let changed = snapshot.phase != .buffering || !wantsPlayback
            wantsPlayback = true
            snapshot.phase = .buffering
            if changed { recordProgress(force: true) }
            lastReportedTransport = .waiting
        case .playing:
            guard rate.isFinite, rate > 0 else { return }
            acceptedRate = rate
            wantsPlayback = true
            snapshot.phase = .playing
            if lastReportedTransport != .playing { record(.played) }
            lastReportedTransport = .playing
        }
    }

    mutating func stalled(generation token: UUID) {
        guard accepts(token), wantsPlayback, !isInterrupted, snapshot.phase != .ended else { return }
        let phase: PlaybackPhase = isReady ? .buffering : .preparing
        guard snapshot.phase != phase else { return }
        snapshot.phase = phase
        lastReportedTransport = .waiting
        // A stalled clock does not advance position. Publish the real phase
        // edge now rather than waiting for a later, non-duplicate time sample.
        recordProgress(force: true)
    }

    /// Rate changes are observations, never permission to start.
    mutating func rateChanged(generation token: UUID, rate: Double, position: TimeInterval) {
        guard accepts(token), isReady, outstandingSeek == nil,
              rate.isFinite, rate > 0, rate != acceptedRate,
              position.isFinite, position >= 0 else { return }
        self.position = boundedPosition(position)
        acceptedRate = rate
        recordProgress(discontinuity: true)
    }

    mutating func interruptionBegan() {
        requestsAudioAdmission = false
        guard !isInterrupted else { return }
        isInterrupted = true
        interruptedGeneration = wantsPlayback && isPlayable ? generation : nil
        if isPlayable, snapshot.phase != .ended, snapshot.phase != .paused {
            snapshot.phase = .paused
            lastReportedTransport = .paused
            record(.paused)
        }
    }

    mutating func interruptionEnded(shouldResume: Bool) {
        guard isInterrupted else { return }
        let mayResume = wantsPlayback &&
            (requestsAudioAdmission || shouldResume && interruptedGeneration == generation)
        isInterrupted = false
        interruptedGeneration = nil
        if (error as? NativePlaybackError) == .audioSessionUnavailable {
            error = nil
            snapshot.error = nil
        }
        if isPlayable {
            wantsPlayback = mayResume
            updatePendingPhase()
        }
    }

    mutating func mediaServicesReset() {
        requestsAudioAdmission = false
        isInterrupted = false
        interruptedGeneration = nil
        if let token = generation, isPlayable {
            fail(NativePlaybackError.mediaServicesReset, generation: token)
        }
    }

    @discardableResult
    mutating func end(generation token: UUID, naturally: Bool = true) -> Bool {
        guard accepts(token), outstandingSeek == nil, snapshot.phase != .ended else { return false }
        wantsPlayback = false
        requestsAudioAdmission = false
        interruptedGeneration = nil
        lastReportedTransport = .paused
        snapshot.phase = .ended
        if naturally, !hasEndedNaturally {
            // Latch before publication: an end handler can synchronously play
            // a different item, replay, stop or remove its own registration.
            hasEndedNaturally = true
            record(.ended)
        }
        // The UI may settle at the end, but its immutable event retains the
        // actually observed media position, not a synthesized full duration.
        if let duration = snapshot.duration { self.position = duration }
        return true
    }

    mutating func fail(_ failure: Error, generation token: UUID) {
        guard generation == token, snapshot.phase != .idle, snapshot.phase != .failed else { return }
        finishOutstandingSeek((failure as? NativePlaybackError) == .seekTimedOut ? .timedOut : .failed)
        error = failure
        snapshot.error = failure.localizedDescription
        snapshot.phase = .failed
        wantsPlayback = false
        requestsAudioAdmission = false
        isReady = false
        pendingSeek = nil
        activeSeek = nil
        interruptedGeneration = nil
        // Terminal failure ends the system notification scope. Do not retain
        // an interruption whose eventual end can no longer be observed.
        isInterrupted = false
        lastReportedTransport = nil
        record(.failed)
    }

    @discardableResult
    mutating func stop(owner: String? = nil) -> Bool {
        guard owner == nil || owner == snapshot.owner else { return false }
        finishOutstandingSeek(.stopped)
        record(.stopped)
        attempt = nil
        snapshot = PlaybackSnapshot()
        title = ""
        error = nil
        wantsPlayback = false
        requestsAudioAdmission = false
        isReady = false
        pendingSeek = nil
        activeSeek = nil
        interruptedGeneration = nil
        isInterrupted = false
        lastReportedTransport = nil
        lastProgress = nil
        hasEndedNaturally = false
        acceptedRate = 1
        return true
    }

    private mutating func record(_ kind: PlaybackEvent.Kind, discontinuity: Bool = false) {
        guard let attempt else { return }
        events.append(PlaybackEvent(attempt: attempt, kind: kind, snapshot: snapshot,
                                    position: position, wantsPlayback: wantsPlayback, error: error,
                                    rate: acceptedRate, discontinuity: discontinuity))
    }

    private mutating func finishOutstandingSeek(
        _ outcome: PlaybackSeekResult.Outcome, actualPosition: TimeInterval? = nil
    ) {
        guard let seek = outstandingSeek, let attempt, seek.generation == attempt.id else { return }
        // Clear identities before any cancellation or client delivery can run.
        pendingSeek = nil
        activeSeek = nil
        seekResults.append(PlaybackSeekResult(
            attempt: attempt, operationID: seek.id, outcome: outcome, actualPosition: actualPosition
        ))
    }

    private mutating func recordProgress(force: Bool = false, discontinuity: Bool = false) {
        if !force, !discontinuity, let lastProgress, lastProgress.position == position,
           lastProgress.duration == snapshot.duration { return }
        lastProgress = (position, snapshot.duration)
        record(.progress, discontinuity: discontinuity)
    }

    private static func validDuration(_ value: TimeInterval?) -> TimeInterval? {
        guard let value, value.isFinite, value > 0 else { return nil }
        return value
    }

    private func boundedPosition(_ value: TimeInterval) -> TimeInterval {
        min(value, snapshot.duration ?? value)
    }

    private mutating func updatePendingPhase() {
        guard isPlayable, snapshot.phase != .ended else { return }
        if !wantsPlayback || isInterrupted {
            snapshot.phase = .paused
        } else if !isReady {
            snapshot.phase = .preparing
        } else {
            // Only an actual transport observation can say "playing".
            snapshot.phase = .buffering
        }
    }
}
