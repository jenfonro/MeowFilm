import Foundation
import MeowContracts
import MeowDebug
import MeowRuntime
#if os(iOS)
import UIKit
#endif

@MainActor
extension FilmPlaybackModel {
    func resolveAndPlay(action: String, parameters: RuntimeObject, sessionID: UUID) async throws -> FilmPlaybackSnapshot {
        guard allocatedSessionID == sessionID, !released, !closed || retained else {
            throw FilmPlaybackError(code: "STALE_SESSION")
        }
        let generation = generation
        let admission = UUID()
        guard playbackAdmission == nil else { throw FilmPlaybackError(code: "BUSY") }
        let task = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled, self.generation == generation,
                  !self.closed || self.retained, self.allocatedSessionID == sessionID else {
                throw CancellationError()
            }
            return try await self.resolveAndPlayCore(action: action, parameters: parameters,
                                                     sessionID: sessionID, generation: generation,
                                                     admission: admission)
        }
        playbackAdmission = admission
        playbackTask = task
        defer {
            if playbackTask == task {
                playbackTask = nil
                if playbackAdmission == admission { playbackAdmission = nil }
            }
        }
        return try await task.value
    }

    func resumePlaybackTask(_ task: Task<FilmPlaybackSnapshot, Error>) async throws -> FilmPlaybackSnapshot {
        try await task.value
    }

    private func resolveAndPlayCore(action: String, parameters: RuntimeObject, sessionID: UUID,
                                    generation: UUID, admission: UUID) async throws -> FilmPlaybackSnapshot {
        if nativeStatus == nil { nativeStatus = .preparing }
        var fields = parameters
        let requestedPaused: Bool
        if case .bool(let paused)? = fields["paused"] { requestedPaused = paused }
        else { requestedPaused = action == "prepare" }
        fields["paused"] = .bool(requestedPaused)
        if action == "prepare" { fields["paused"] = .bool(true) }
        if let playbackPreferences, playbackPreferences.preferences == nil {
            try await playbackPreferences.reloadPreferences()
            try Task.checkCancellation()
            guard self.generation == generation, playbackAdmission == admission else { throw CancellationError() }
        }
        var resolveAction = action == "prepare" ? "play" : action
        var resolveParameters = fields
        var previousResolution = liveResolution

        while true {
            var request = resolveParameters
            request["sessionId"] = .string(sessionID.uuidString.lowercased())
            request["action"] = .string(resolveAction)
            if resolveAction == "direct" { request["mode"] = .string("direct") }
            else if request["mode"] == nil { request["mode"] = .string("smart") }
            do {
                let value = try await transport.call("play.resolve", parameters: .object(request))
                try Task.checkCancellation()
                guard self.generation == generation, allocatedSessionID == sessionID,
                      playbackAdmission == admission else { throw CancellationError() }
                let resolution = try FilmPlayResolution(value: value)
                allocatedSessionID = resolution.sessionID
                accept(resolution.snapshot, reconcileMedia: false)
                liveResolution = resolution
                mediaStopped = false
                actionError = nil

                guard let current = resolution.snapshot.current,
                      current.occurrenceID == resolution.occurrenceID,
                      current.candidateID == resolution.candidateID else {
                    throw FilmPlaybackError.invalidResponse
                }
                let paused = current.paused
                let payload = try FilmPlayPayload(value: resolution.play,
                    occurrenceID: resolution.occurrenceID,
                    title: resolution.sourceInfo["title"]?.filmText ?? resolution.snapshot.work.title,
                    position: resolution.resumePosition, paused: paused)
                let preservePosition = !paused && preservesPosition(from: previousResolution, to: resolution)
                let receive: @MainActor (FilmMediaEvent) -> Void = { [weak self] event in
                    self?.receiveMedia(event, resolution: resolution, generation: generation)
                }
                do {
                    try await media.play(resolution, inputs: payload.inputs, paused: paused, model: self,
                                         preservePosition: preservePosition, receive: receive)
                } catch {
                    guard !Self.cancelled(error), self.generation == generation,
                          playbackAdmission == admission else { throw error }
                    guard resolution.mode == "smart" else { throw error }
                    previousResolution = resolution
                    resolveAction = "switch"
                    resolveParameters = ["failedCandidateId": .string(resolution.candidateID),
                                         "paused": .bool(mediaState.paused)]
                    continue
                }
                guard self.generation == generation, playbackAdmission == admission,
                      liveResolution?.occurrenceID == resolution.occurrenceID,
                      media.isCurrent(sessionID: sessionID, occurrenceID: resolution.occurrenceID) else {
                    throw CancellationError()
                }
                nativeStatus = paused ? .paused : .playing
                if !paused { try await reportProgress(force: true) }
                return resolution.snapshot
            } catch {
                if self.generation == generation, playbackAdmission == admission {
                    actionError = Self.failure(error)
                    nativeStatus = .failed
                }
                throw error
            }
        }
    }

    private func preservesPosition(from current: FilmPlayResolution?, to resolution: FilmPlayResolution) -> Bool {
        guard let current, current.sessionID == resolution.sessionID else { return false }
        if current.snapshot.targetID != resolution.snapshot.targetID { return false }
        if current.snapshot.work.kind == .movie && resolution.snapshot.work.kind == .movie { return true }
        if let before = current.snapshot.current?.globalEpisode,
           let after = resolution.snapshot.current?.globalEpisode { return before == after }
        if let beforeSeason = current.snapshot.current?.season,
           let beforeEpisode = current.snapshot.current?.episode,
           let afterSeason = resolution.snapshot.current?.season,
           let afterEpisode = resolution.snapshot.current?.episode {
            return beforeSeason == afterSeason && beforeEpisode == afterEpisode
        }
        return current.candidateID == resolution.candidateID
    }

    private func receiveMedia(_ event: FilmMediaEvent, resolution: FilmPlayResolution, generation: UUID) {
        guard self.generation == generation, liveResolution?.occurrenceID == resolution.occurrenceID,
              allocatedSessionID == resolution.sessionID else { return }
        switch event {
        case .state(let state):
            guard state.sessionID == resolution.sessionID, state.occurrenceID == resolution.occurrenceID else { return }
            mediaState = state
            nativeStatus = state.buffering ? .buffering : state.paused ? .paused : .playing
            queueProgress(state)
        case .started(let occurrenceID):
            guard occurrenceID == resolution.occurrenceID else { return }
            nativeStatus = mediaState.paused ? .paused : .playing
            Task { [weak self] in try? await self?.reportProgress(force: true) }
        case .failed(let occurrenceID, let error):
            guard occurrenceID == resolution.occurrenceID else { return }
            actionError = error; nativeStatus = .failed
            Task { [weak self] in
                guard let self else { return }
                try? await self.reportProgress(force: true)
                if resolution.mode == "smart" {
                    _ = self.send("switch", parameters: [
                        "failedCandidateId": .string(resolution.candidateID),
                        "paused": .bool(self.mediaState.paused),
                    ])
                }
            }
        case .seekFailed(let occurrenceID, let error):
            // Decision 4: post-commit seek failure preserves occurrenceID & confirmedPosition,
            // reports single error, and never triggers smart source switch.
            guard occurrenceID == resolution.occurrenceID else { return }
            actionError = error
        case .ended(let occurrenceID):
            guard occurrenceID == resolution.occurrenceID else { return }
            nativeStatus = .ended
            Task { [weak self] in
                guard let self else { return }
                try? await self.reportProgress(force: true)
                _ = self.send("next")
            }
        case .systemOwnerEnded:
            guard retained, retainedMediaReleaseTask == nil else { return }
            retainedMediaReleaseTask = Task { [weak self] in
                guard let self else { return }
                do { try await self.media.stop(sessionID: resolution.sessionID) }
                catch { self.actionError = Self.failure(error) }
                guard self.liveResolution?.occurrenceID == resolution.occurrenceID else { return }
                self.liveResolution = nil; self.mediaState = FilmMediaState(); self.nativeStatus = nil
                self.mediaStopped = true; self.retained = false
                do {
                    let released = try await self.transport.call("session.release", parameters: .object([
                        "sessionId": .string(resolution.sessionID.uuidString.lowercased()),
                    ]))
                    guard released.filmObject?["released"] == .bool(true) else { throw FilmPlaybackError.invalidResponse }
                    self.released = true; self.closeDrained = true
                } catch { self.actionError = Self.failure(error) }
                self.retainedMediaReleaseTask = nil
            }
        }
    }

    func acceptMediaState(_ state: FilmMediaState, resolution: FilmPlayResolution) {
        guard liveResolution?.occurrenceID == resolution.occurrenceID,
              state.sessionID == resolution.sessionID, state.occurrenceID == resolution.occurrenceID else { return }
        mediaState = state
    }

    private func progressFields(_ resolution: FilmPlayResolution, state: FilmMediaState) -> RuntimeObject {
        ["sessionId": .string(resolution.sessionID.uuidString.lowercased()),
         "occurrenceId": .string(resolution.occurrenceID),
         "position": .number(state.position), "duration": .number(state.duration),
         "paused": .bool(state.paused)]
    }

    private func queueProgress(_ state: FilmMediaState, force: Bool = false) {
        guard let resolution = liveResolution, state.occurrenceID == resolution.occurrenceID else { return }
        let now = ContinuousClock.now
        if !force, lastProgressPaused == state.paused, let lastProgressSentAt,
           lastProgressSentAt.duration(to: now) < .seconds(2) { return }
        lastProgressSentAt = now; lastProgressPaused = state.paused
        enqueue(.init(action: "play.progress", parameters: progressFields(resolution, state: state),
                      key: "play.progress.\(resolution.occurrenceID)", intent: nil, ui: false))
    }

    func reportProgress(force: Bool = false) async throws {
        guard let resolution = liveResolution, let sessionID, resolution.sessionID == sessionID,
              !released, resolution.occurrenceID == mediaState.occurrenceID else { return }
        _ = try await transport.call("play.progress", parameters: .object(progressFields(resolution, state: mediaState)))
        lastProgressSentAt = .now; lastProgressPaused = mediaState.paused
    }

    func flushProgress() async throws {
        guard !released, liveResolution != nil else { return }
        try await reportProgress(force: true)
    }

    func stopMedia(sessionID: UUID, reportProgress: Bool) async throws {
        if reportProgress { try await flushProgress() }
        try await media.stop(sessionID: sessionID)
        if liveResolution?.sessionID == sessionID {
            liveResolution = nil
            mediaState = FilmMediaState()
            nativeStatus = nil
        }
        mediaStopped = true
        await chapterModel.drain()
    }

    public func pauseOrResume() {
        guard !runtimeClosed, let resolution = liveResolution else {
            if canStartPlayback, let sessionID {
                _ = send("play")
            }
            return
        }
        if mediaState.paused { media.resume(sessionID: resolution.sessionID, userInitiated: true) }
        else { _ = media.pause(sessionID: resolution.sessionID) }
    }

    var controlIdentity: FilmPlayerControlIdentity? {
        guard (!closed || retained), !runtimeClosed, let resolution = liveResolution,
              mediaState.sessionID == resolution.sessionID,
              mediaState.occurrenceID == resolution.occurrenceID,
              media.isCurrent(sessionID: resolution.sessionID, occurrenceID: resolution.occurrenceID) else { return nil }
        return .init(sessionID: resolution.sessionID, occurrenceID: resolution.occurrenceID)
    }

    public func seek(to value: Double) {
        guard value.isFinite, let identity = controlIdentity, mediaState.duration > 0 else { return }
        media.seek(sessionID: identity.sessionID, to: min(mediaState.duration, max(0, value)))
    }
    public func seekByStep(forward: Bool) { seek(to: mediaState.position + (forward ? 1 : -1) * playerPreferences.seekStep) }
    public func setRate(_ value: Double) {
        guard value.isFinite, (0.5...actualEngine.maximumRate).contains(value), let identity = controlIdentity else { return }
        cancelTemporaryRate(); guard identity == controlIdentity else { return }
        media.setRate(sessionID: identity.sessionID, rate: value)
    }
    public func setVolume(_ value: Double) {
        guard value.isFinite, let identity = controlIdentity else { return }
        media.setVolume(sessionID: identity.sessionID, volume: min(1, max(0, value)))
    }
    public func selectTrack(id: Int, kind: PlaybackVideoTrack.Kind) async throws {
        guard let identity = controlIdentity else { throw FilmPlaybackError(code: "MEDIA_UNAVAILABLE") }
        try await media.selectTrack(sessionID: identity.sessionID, id: id, kind: kind)
    }
    public func disableSubtitle() throws {
        guard let identity = controlIdentity else { throw FilmPlaybackError(code: "MEDIA_UNAVAILABLE") }
        try media.disableSubtitle(sessionID: identity.sessionID)
    }
    public var currentDiagnostics: PlaybackVideoDiagnostics? {
        guard let identity = controlIdentity else { return mediaState.diagnostics }
        return media.currentDiagnostics(sessionID: identity.sessionID) ?? mediaState.diagnostics
    }

    public var playbackRate: Double { mediaState.rate }

    public func beginTemporaryRate() -> UUID? {
        cancelTemporaryRate(); guard let identity = controlIdentity else { return nil }
        let token = UUID(); heldRate = (token, identity)
        media.setTemporaryRate(sessionID: identity.sessionID, rate: min(playerPreferences.holdRate, actualEngine.maximumRate))
        return token
    }
    public func endTemporaryRate(_ token: UUID) { guard heldRate?.token == token else { return }; cancelTemporaryRate() }
    public func cancelTemporaryRate() {
        guard let heldRate else { return }
        self.heldRate = nil
        guard media.isCurrent(sessionID: heldRate.identity.sessionID, occurrenceID: heldRate.identity.occurrenceID) else { return }
        media.setTemporaryRate(sessionID: heldRate.identity.sessionID, rate: nil)
    }

    public func skipChapter() { if let skipSegment { seek(to: skipSegment.end) } }
    func updateChapters(enabled: Bool? = nil) {
        let current = closed ? nil : controlIdentity
        chapterModel.update(sessionID: current?.sessionID, occurrenceID: current?.occurrenceID,
                            chapters: current == nil ? [] : mediaState.chapters,
                            enabled: enabled ?? playerPreferences.recognizesChapters)
    }
    public func startPictureInPicture() { if !runtimeClosed, let sessionID { media.startPictureInPicture(sessionID: sessionID) } }
    public func stopPictureInPicture() { if let sessionID { media.stopPictureInPicture(sessionID: sessionID) } }
    public var hasSystemOwner: Bool { guard let resolution = liveResolution, !released else { return false }; return media.hasSystemOwner(sessionID: resolution.sessionID) }
    public func applicationDidEnterBackground() async { await close(allowSystemOwner: true) }
    func cancelPlaybackAdmission() { playbackTask?.cancel(); playbackAdmission = nil }
    #if os(iOS)
    public func makeVideoView() -> UIView? { sessionID.map { media.makeVideoView(sessionID: $0) } }
    public func setVideoScale(_ scale: FilmVideoScale) { if let sessionID { media.setVideoScale(sessionID: sessionID, scale: scale) } }
    #endif
}
