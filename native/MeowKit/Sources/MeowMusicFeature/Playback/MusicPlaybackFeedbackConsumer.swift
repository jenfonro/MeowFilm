import MeowUI
import MeowContracts
import MeowMusicNativeService
import MeowMusicPlatform
import Foundation
import Combine
import MeowPlayback
import MeowDebug

/// One consumer per playback controller. Coalesces steady-state `.progress` samples to
/// 1-second cadence while delivering all discrete state edges and discontinuities immediately.
@MainActor
public final class MusicPlaybackFeedbackConsumer: ObservableObject {
    private static let steadyProgressInterval: TimeInterval = 1.0

    private let service: MusicFeedbackService
    private var tail: Task<Void, Never>?
    private var nativeID: UUID?, attemptID: String?
    private var sequence: UInt64 = 0
    private var played = false, broken = false
    private var lastProgressSubmittedAt: TimeInterval?

    public init(service: MusicFeedbackService) {
        self.service = service
    }

    /// Call before an explicit seek. Native .played is also a fresh baseline,
    /// covering controller/system seek transitions without inventing an interval.
    public func discontinuity() {
        broken = true
        lastProgressSubmittedAt = nil
    }

    @discardableResult
    public func consume(_ event: PlaybackEvent, candidate: MusicPlaybackCandidate, automatic: Bool? = nil,
                        continuing: Bool = false, endingReason: MusicPlaybackFeedbackReport.Reason? = nil,
                        after admission: Task<Void, Never>? = nil) -> Task<Void, Never>? {
        guard event.attempt.owner == "music", event.snapshot.owner == "music",
              event.attempt.resourceID == candidate.resourceId,
              event.snapshot.resourceID == candidate.resourceId else { return nil }
        if nativeID != event.attempt.id {
            nativeID = event.attempt.id; attemptID = candidate.attemptId
            sequence = 0; played = false; broken = true; lastProgressSubmittedAt = nil
        }
        let kind: MusicPlaybackFeedbackSample.Kind
        switch event.kind {
        case .played: kind = .playing; played = true
        case .progress: kind = .progress
        case .paused: kind = .paused
        case .ended: kind = .ended
        case .failed: kind = continuing ? .unavailable : .failed
        case .replaced, .stopped: kind = .stopped
        case .preparing, .prepared: return nil
        }
        let isDiscontinuity = broken || event.discontinuity
        if kind == .progress, !isDiscontinuity, event.snapshot.phase == .playing,
           let last = lastProgressSubmittedAt,
           event.observedAt - last >= 0,
           event.observedAt - last < Self.steadyProgressInterval {
            return tail
        }
        guard sequence < UInt64.max else { broken = true; return nil }
        sequence += 1
        let sample = MusicPlaybackFeedbackSample(attemptID: candidate.attemptId, occurrenceID: candidate.occurrenceId,
            resourceID: candidate.resourceId, nativeAttemptID: event.attempt.id, sequence: sequence,
            observedAt: event.observedAt, kind: kind, position: event.position,
            duration: event.snapshot.duration ?? 0, rate: event.rate,
            running: event.snapshot.phase == .playing, hasPlayed: played,
            discontinuity: isDiscontinuity, automatic: automatic, occurredAt: event.occurredAt,
            reason: endingReason)
        broken = false
        if kind == .progress && event.snapshot.phase == .playing {
            lastProgressSubmittedAt = event.observedAt
        } else {
            lastProgressSubmittedAt = nil
        }
        let previous = tail, own = candidate.attemptId
        tail = Task { [weak self] in
            await previous?.value
            await admission?.value
            guard let self else { return }
            guard own == self.attemptID, !Task.isCancelled else { return }
            do { try await service.consumePlaybackFeedback(sample) }
            catch { DebugRuntime.logError(.musicPlayback, sub: "feedback", event: "consume.failed", error: error) }
        }
        return tail
    }

    public func invalidate(rejecting: Bool = false, reason: MusicPlaybackFeedbackReport.Reason = .interrupt) {
        let previous = tail, retiredAttempt = attemptID
        nativeID = nil
        attemptID = nil
        sequence = 0
        played = false
        broken = true
        lastProgressSubmittedAt = nil
        if rejecting { previous?.cancel() }
        tail = Task { [service] in
            if rejecting {
                await service.rejectPlaybackFeedback(attemptID: retiredAttempt)
            } else {
                await previous?.value
                do { try await service.finishCurrent(reason: reason) }
                catch { DebugRuntime.logError(.musicPlayback, sub: "feedback", event: "finish.failed", error: error) }
            }
        }
    }

    public func finish(reason: MusicPlaybackFeedbackReport.Reason) async throws {
        await tail?.value
        try await service.finishCurrent(reason: reason)
    }

    public func finishForClose(reason: MusicPlaybackFeedbackReport.Reason = .interrupt) async throws {
        await tail?.value
        try await service.finishCurrentLocallyForClose(reason: reason)
    }

    public func flush() async throws {
        await tail?.value
    }
}
