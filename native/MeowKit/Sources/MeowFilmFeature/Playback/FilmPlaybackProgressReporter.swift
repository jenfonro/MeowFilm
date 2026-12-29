import Foundation
import MeowRuntime
import MeowContracts

@MainActor
final class FilmPlaybackProgressReporter {
    var lastSentAt: ContinuousClock.Instant?
    var lastPaused: Bool?
}

@MainActor
extension FilmPlaybackModel {
    func progressFields(_ resolution: FilmPlayResolution, state: FilmMediaState, ended: Bool = false) -> RuntimeObject {
        var fields: RuntimeObject = ["sessionId": .string(resolution.sessionID.uuidString.lowercased()),
         "occurrenceId": .string(resolution.occurrenceID),
         "position": .number(state.position), "duration": .number(state.duration),
         "paused": .bool(state.paused)]
        if ended { fields["ended"] = .bool(true) }
        return fields
    }

    func queueProgress(_ state: FilmMediaState, force: Bool = false) {
        guard let resolution = liveResolution, state.occurrenceID == resolution.occurrenceID else { return }
        let now = ContinuousClock.now
        if !force, progressReporter.lastPaused == state.paused,
           let lastSentAt = progressReporter.lastSentAt,
           lastSentAt.duration(to: now) < .seconds(2) { return }
        progressReporter.lastSentAt = now; progressReporter.lastPaused = state.paused
        enqueue(.init(action: "play.progress", parameters: progressFields(resolution, state: state),
                      key: "play.progress.\(resolution.occurrenceID)", mediaIntent: false, ui: false))
    }

    func reportProgress(force: Bool = false, ended: Bool = false) async throws {
        guard reportsUserProgress, let resolution = liveResolution, let sessionID, resolution.sessionID == sessionID,
              !released, resolution.occurrenceID == mediaState.occurrenceID else { return }
        _ = try await transport.call("play.progress", parameters: .object(progressFields(resolution, state: mediaState, ended: ended)))
        progressReporter.lastSentAt = .now; progressReporter.lastPaused = mediaState.paused
    }

    func flushProgress() async throws {
        guard !released, liveResolution != nil else { return }
        try await reportProgress(force: true)
    }

}
