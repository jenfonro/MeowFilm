import Foundation
import MeowRuntime
import MeowContracts

@MainActor
final class FilmPlaybackProgressReporter {
    static let steadyStateInterval: Duration = .seconds(10)

    var lastSentAt: ContinuousClock.Instant?
    var lastPaused: Bool?
    private(set) var confirmedOccurrenceID: String?
    private(set) var pendingUserSeekID: UUID?
    private(set) var fastStartOccurrenceID: String?
    var fastStartFallbackMeta: FilmFastStartMeta?

    func confirm(occurrenceID: String) { confirmedOccurrenceID = occurrenceID }
    func confirmFastStart(occurrenceID: String) { fastStartOccurrenceID = occurrenceID; confirmedOccurrenceID = occurrenceID }
    func transferConfirmation(from oldID: String, to newID: String) {
        if confirmedOccurrenceID == oldID || fastStartOccurrenceID == oldID {
            confirmedOccurrenceID = newID; if fastStartOccurrenceID == oldID { fastStartOccurrenceID = newID }
        }
    }
    func isConfirmed(for occurrenceID: String) -> Bool { confirmedOccurrenceID == occurrenceID }
    func beginUserSeek() -> UUID { let id = UUID(); pendingUserSeekID = id; return id }
    func confirmUserSeek(_ id: UUID, occurrenceID: String) -> Bool {
        guard pendingUserSeekID == id else { return false }
        pendingUserSeekID = nil
        confirm(occurrenceID: occurrenceID)
        return true
    }
    func clearPendingUserSeek() { pendingUserSeekID = nil }
    func reset() { confirmedOccurrenceID = nil; fastStartOccurrenceID = nil; fastStartFallbackMeta = nil; pendingUserSeekID = nil; lastSentAt = nil; lastPaused = nil }
}

@MainActor
extension FilmPlaybackModel {
    func isResumePositionSettled(_ position: Double, target: Double) -> Bool {
        guard target.isFinite, position.isFinite else { return false }
        guard target > 0 else { return true }
        let minSettled = target >= 2.0 ? max(1.0, target - min(15.0, target * 0.5)) : target * 0.5
        return position > 0 && position >= minSettled
    }

    func confirmProgressIfReady(_ state: FilmMediaState) -> Bool {
        guard let resolution = liveResolution, state.occurrenceID == resolution.occurrenceID,
              progressReporter.confirmedOccurrenceID != resolution.occurrenceID,
              nativeStatus != .failed, !state.buffering, !state.paused,
              isResumePositionSettled(state.position, target: resolution.resumePosition) else { return false }
        if fastStartState?.fastStartOccurrenceID == resolution.occurrenceID {
            progressReporter.confirmFastStart(occurrenceID: resolution.occurrenceID)
        } else {
            progressReporter.confirm(occurrenceID: resolution.occurrenceID)
        }
        return true
    }

    var displayProgress: FilmMediaState {
        if isChangingPlaybackTarget { return mediaState }
        let target = liveResolution?.resumePosition ?? 0
        let confirmed = liveResolution.map { progressReporter.isConfirmed(for: $0.occurrenceID) } ?? false
        if controlIdentity != nil && (confirmed || target <= 0) {
            return mediaState
        }
        var value = mediaState
        if let preview = (snapshot ?? presentation)?.player.resumePreview {
            value.position = preview.position
            value.duration = preview.duration
            value.bufferedPosition = 0
            return value
        }
        value.position = 0
        value.duration = 0
        value.bufferedPosition = 0
        return value
    }

    func progressFields(_ resolution: FilmPlayResolution, state: FilmMediaState, ended: Bool = false) -> RuntimeObject {
        var fields: RuntimeObject = [
            "sessionId": .string(resolution.sessionID.uuidString.lowercased()),
            "position": .number(state.position),
            "duration": .number(state.duration),
            "paused": .bool(state.paused),
        ]
        if ended { fields["ended"] = .bool(true) }
        if let meta = progressReporter.fastStartFallbackMeta {
            fields["fastStartFallback"] = .bool(true)
            fields["fastStartMeta"] = .object(meta.value)
        } else {
            fields["occurrenceId"] = .string(resolution.occurrenceID)
        }
        return fields
    }

    func queueProgress(_ state: FilmMediaState, force: Bool = false) {
        guard let resolution = liveResolution, state.occurrenceID == resolution.occurrenceID,
              progressReporter.isConfirmed(for: resolution.occurrenceID) else { return }
        // Only `.offlineComplete` may send periodic `fastStartFallback` heartbeats without
        // `occurrenceId`. While background fast-start resolve is pending or awaiting same-entity
        // adoption (`fastStartFallbackMeta != nil`), defer here; adoption clears the fallback
        // metadata and immediately reports progress with the real `occurrenceId`.
        if let fastStartState, !fastStartState.phase.isOfflineComplete,
           progressReporter.fastStartFallbackMeta != nil { return }
        let now = ContinuousClock.now
        if !force, progressReporter.lastPaused == state.paused,
           let lastSentAt = progressReporter.lastSentAt,
           lastSentAt.duration(to: now) < FilmPlaybackProgressReporter.steadyStateInterval { return }
        progressReporter.lastSentAt = now; progressReporter.lastPaused = state.paused
        enqueue(.init(action: "play.progress", parameters: progressFields(resolution, state: state),
                      key: "play.progress.\(resolution.occurrenceID)", mediaIntent: false, ui: false))
    }

    func reportProgress(force: Bool = false, ended: Bool = false, userInitiated: Bool? = nil) async throws {
        guard reportsUserProgress(userInitiated: userInitiated ?? userInitiatedPlayback),
              let resolution = liveResolution, let sessionID, resolution.sessionID == sessionID,
              progressReporter.isConfirmed(for: resolution.occurrenceID), !released,
              resolution.occurrenceID == mediaState.occurrenceID else { return }
        if let fastStartState, !fastStartState.phase.isOfflineComplete,
           (!fastStartState.phase.isPending || fastStartState.hasDeferredResolution),
           progressReporter.fastStartFallbackMeta != nil { return }
        _ = try await transport.call("play.progress", parameters: .object(progressFields(resolution, state: mediaState, ended: ended)))
        progressReporter.lastSentAt = .now; progressReporter.lastPaused = mediaState.paused
    }

    func flushProgress(userInitiated: Bool? = nil) async throws {
        guard !released, liveResolution != nil else { return }
        try await reportProgress(force: true, userInitiated: userInitiated)
    }
}
