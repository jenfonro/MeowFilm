import Combine
import Foundation
import MeowContracts
import MeowDebug
import MeowPlayback
import MeowRuntime
#if os(iOS)
import UIKit
#endif

public enum FilmVideoScale: String, CaseIterable, Sendable {
    case fit, fill, stretch
    public var title: String {
        switch self { case .fit: "原始比例"; case .fill: "填满"; case .stretch: "拉伸" }
    }
}

public struct FilmMediaState: Equatable, Sendable {
    public var occurrenceID: String?
    public var sessionID: UUID?
    public var engine: PlaybackVideoEngine = .ksplayer
    public var chapters: [PlaybackVideoChapter] = []
    public var tracks: [PlaybackVideoTrack] = []
    public var position: Double = 0
    public var duration: Double = 0
    public var bufferedPosition: Double = 0
    public var videoWidth: Int = 0
    public var videoHeight: Int = 0
    public var canSeek = false
    public var paused = true
    public var buffering = false
    public var rate: Double = 1
    public var volume: Double = 1
    public var pictureInPicture = false
    public var pictureInPictureAvailable = false
    public var pictureInPictureState = "unavailable"
    public var diagnostics: PlaybackVideoDiagnostics?
    public init() {}
}

public enum FilmMediaEvent: Sendable {
    case state(FilmMediaState)
    case started(occurrenceID: String)
    case failed(occurrenceID: String, error: FilmPlaybackError)
    case seekFailed(occurrenceID: String, error: FilmPlaybackError)
    case ended(occurrenceID: String)
    case systemOwnerEnded(occurrenceID: String)
}

@MainActor
public final class FilmPlaybackMedia {
    public var currentModel: FilmPlaybackModel? { current?.model }
    public var models: [FilmPlaybackModel] { [pending, current].compactMap { $0?.model } }
    public var restoreUI: (@MainActor (UUID) async -> Bool)?

    private let playback: VideoPlaybackCoordinator
    private let preferences: FilmPlayerPreferencesStore
    #if os(iOS)
    private let surface = PlaybackVideoSurface()
    #endif
    private var preferencesObservation: AnyCancellable?
    weak var model: FilmPlaybackModel?
    private var pending: Media?
    private var current: Media?
    private var lastAttempt: PlayAttempt?

    public func debugSnapshot() -> DebugJSONValue {
        .object([
            "hasPending": .bool(pending != nil),
            "pendingOccurrenceId": .optional(pending?.occurrenceID),
            "hasCurrent": .bool(current != nil),
            "currentOccurrenceId": .optional(current?.occurrenceID),
            "playbackOwner": lease.debugSnapshot(),
        ])
    }

    private final class Media {
        let sessionID: UUID
        let occurrenceID: String
        let playIdentity: String
        let model: FilmPlaybackModel
        let receive: @MainActor (FilmMediaEvent) -> Void
        var nativeAttempt: PlayAttempt?
        var state = FilmMediaState()

        init(sessionID: UUID, occurrenceID: String, playIdentity: String, model: FilmPlaybackModel,
             receive: @escaping @MainActor (FilmMediaEvent) -> Void) {
            self.sessionID = sessionID; self.occurrenceID = occurrenceID; self.playIdentity = playIdentity
            self.model = model; self.receive = receive
            state.sessionID = sessionID; state.occurrenceID = occurrenceID
        }
    }

    @MainActor
    public final class Session {
        public weak var model: FilmPlaybackModel?
        let owner: FilmPlaybackMedia
        public init(owner: FilmPlaybackMedia) { self.owner = owner }
        func play(_ resolution: FilmPlayResolution, inputs: [PlaybackVideoInput], paused: Bool, model: FilmPlaybackModel,
                  preservePosition: Bool, receive: @escaping @MainActor (FilmMediaEvent) -> Void) async throws {
            try await owner.play(resolution, inputs: inputs, paused: paused, model: model,
                                 preservePosition: preservePosition, receive: receive)
        }
        func stop(sessionID: UUID) async throws { try await owner.stop(sessionID: sessionID) }
        func hasMedia(sessionID: UUID) -> Bool { owner.current?.sessionID == sessionID || owner.pending?.sessionID == sessionID }
        func isLocallyDrained(sessionID: UUID) -> Bool { owner.current?.sessionID != sessionID && owner.pending?.sessionID != sessionID }
        func isCurrent(sessionID: UUID, occurrenceID: String) -> Bool { owner.current?.sessionID == sessionID && owner.current?.occurrenceID == occurrenceID }
        func pause(sessionID: UUID) -> Bool { owner.pause(sessionID: sessionID) }
        func resume(sessionID: UUID, userInitiated: Bool) { owner.resume(sessionID: sessionID, userInitiated: userInitiated) }
        func setTemporaryRate(sessionID: UUID, rate: Double?) { owner.setTemporaryRate(sessionID: sessionID, rate: rate) }
        func seek(sessionID: UUID, to position: Double) { owner.seek(sessionID: sessionID, to: position) }
        func setRate(sessionID: UUID, rate: Double) { owner.setRate(sessionID: sessionID, rate: rate) }
        func setVolume(sessionID: UUID, volume: Double) { owner.setVolume(sessionID: sessionID, volume: volume) }
        func selectTrack(sessionID: UUID, id: Int, kind: PlaybackVideoTrack.Kind) async throws { try await owner.selectTrack(sessionID: sessionID, id: id, kind: kind) }
        func disableSubtitle(sessionID: UUID) throws { try owner.disableSubtitle(sessionID: sessionID) }
        func currentDiagnostics(sessionID: UUID) -> PlaybackVideoDiagnostics? { owner.currentDiagnostics(sessionID: sessionID) }
        func currentState(sessionID: UUID) -> FilmMediaState? { owner.current?.sessionID == sessionID ? owner.current?.state : nil }
        func startPictureInPicture(sessionID: UUID) { owner.startPictureInPicture(sessionID: sessionID) }
        func stopPictureInPicture(sessionID: UUID) { owner.stopPictureInPicture(sessionID: sessionID) }
        func hasSystemOwner(sessionID: UUID) -> Bool { owner.hasSystemOwner(sessionID: sessionID) }
        #if os(iOS)
        func makeVideoView(sessionID: UUID) -> UIView { owner.surface }
        func setVideoScale(sessionID: UUID, scale: FilmVideoScale) { owner.setVideoScale(scale) }
        #endif
    }

    public init(playback: VideoPlaybackCoordinator, preferences: FilmPlayerPreferencesStore,
                willCommit: @escaping @MainActor () -> (@MainActor () -> Void)?) throws {
        self.playback = playback; self.preferences = preferences
        lease = try playback.bindVideo(owner: "film", commands: .init(
            previous: { [weak self] attempt in self?.navigate(attempt, forward: false) ?? false },
            next: { [weak self] attempt in self?.navigate(attempt, forward: true) ?? false }
        ), willCommit: willCommit, onEvent: { [weak self] event in self?.receive(event) })
        #if os(iOS)
        lease.onStageOutput = { [weak self] output in self?.surface.stage(output) }
        lease.onCommitOutput = { [weak self] output in self?.surface.commit(output) }
        lease.onRemoveOutput = { [weak self] output in self?.surface.remove(output) }
        lease.onReapplyGravity = { [weak self] in self?.surface.reapplyGravity() }
        lease.restorePictureInPictureUI = { [weak self] in
            guard let self, let sessionID = self.current?.sessionID else { return false }
            return await self.restoreUI?(sessionID) ?? false
        }
        #endif
        preferencesObservation = preferences.$preferences.removeDuplicates().sink { [weak self] value in
            guard let self, let attempt = lastAttempt, playback.isCurrent(attempt) else { return }
            _ = playback.setNowPlayingVisible(value.showsControlCenter, attempt: attempt)
        }
    }

    private var lease: PlaybackVideoLease!

    private func navigate(_ attempt: PlayAttempt, forward: Bool) -> Bool {
        guard let record = current, record.nativeAttempt == attempt else { return false }
        return record.model.navigateFromSystem(forward: forward)
    }


    private func play(_ resolution: FilmPlayResolution, inputs: [PlaybackVideoInput], paused: Bool, model: FilmPlaybackModel,
                      preservePosition: Bool, receive: @escaping @MainActor (FilmMediaEvent) -> Void) async throws {
        guard !inputs.isEmpty else {
            throw FilmPlaybackError.invalidResponse
        }
        let sessionID = resolution.sessionID
        var lastError: Error = FilmPlaybackError(code: "MEDIA_UNAVAILABLE")
        for (index, input) in inputs.enumerated() {
            let identity = "\(resolution.occurrenceID):\(index)"
            let media = try PlaybackVideoMediaLease(attemptID: identity, input: input) {}
            let record = Media(sessionID: sessionID, occurrenceID: resolution.occurrenceID,
                               playIdentity: identity, model: model, receive: receive)
            pending = record
            do {
                let attempt = try await lease.play(media, paused: paused,
                    preservePosition: preservePosition, initialRate: preferences.preferences.defaultRate,
                    showsNowPlaying: preferences.preferences.showsControlCenter)
                record.nativeAttempt = attempt
                current = record; pending = nil; lastAttempt = attempt
                return
            } catch {
                lastError = error
                pending = nil
                if Self.failure(error).code == "CANCELLED" { throw error }
            }
        }
        do {
            try await lease.stop()
            current = nil; lastAttempt = nil
        } catch {
            throw Self.failure(error)
        }
        throw Self.failure(lastError)
    }

    private func receive(_ event: PlaybackVideoEvent) {
        let record = current?.playIdentity == event.attemptID ? current
            : pending?.playIdentity == event.attemptID ? pending : nil
        guard let record else { return }
        let occurrenceID = record.occurrenceID
        record.state.position = event.position
        record.state.duration = event.snapshot.duration ?? 0
        record.state.bufferedPosition = event.bufferedPosition
        record.state.videoWidth = Int(event.videoSize.width); record.state.videoHeight = Int(event.videoSize.height)
        record.state.canSeek = event.canSeek; record.state.paused = event.snapshot.phase == .paused || !event.wantsPlayback
        record.state.buffering = event.isBuffering || event.snapshot.phase == .preparing || event.snapshot.phase == .buffering
        record.state.engine = event.engine; record.state.chapters = event.chapters; record.state.tracks = event.tracks
        record.state.diagnostics = event.diagnostics
        record.state.rate = playback.effectiveRate; record.state.volume = playback.volume
        record.state.pictureInPictureState = event.pictureInPicture.rawValue
        record.state.pictureInPicture = event.pictureInPicture == .active
        record.state.pictureInPictureAvailable = [.possible, .active].contains(event.pictureInPicture)
        record.receive(.state(record.state))
        switch event.kind {
        case .preparing, .prepared: break
        case .started:
            record.nativeAttempt = event.nativeAttempt ?? record.nativeAttempt
            current = record; pending = nil; lastAttempt = record.nativeAttempt
            record.receive(.state(record.state)); record.receive(.started(occurrenceID: occurrenceID))
        case .progress, .paused: break
        case .stopped:
            if current === record { current = nil; lastAttempt = nil }
        case .failed:
            if current === record {
                record.receive(.failed(occurrenceID: occurrenceID, error: Self.failure(event.error ?? .outputFailed)))
            }
        case .seekFailed:
            if current === record {
                record.receive(.seekFailed(occurrenceID: occurrenceID, error: Self.failure(event.error ?? .seekFailed)))
            }
        case .ended:
            if current === record {
                record.receive(.ended(occurrenceID: occurrenceID))
            }
        case .pictureInPictureChanged:
            if event.pictureInPicture == .failed { record.model.reportMediaControlError(Self.failure(PlaybackVideoError.pictureInPictureFailed)) }
        case .systemOwnerEnded:
            record.receive(.systemOwnerEnded(occurrenceID: occurrenceID))
        }
    }

    private func pause(sessionID: UUID) -> Bool {
        guard current?.sessionID == sessionID, let attempt = lastAttempt else { return false }
        return playback.pause(attempt: attempt)
    }
    private func setTemporaryRate(sessionID: UUID, rate: Double?) {
        guard current?.sessionID == sessionID, let attempt = lastAttempt else { return }
        do { _ = try playback.setTemporaryVideoRate(rate, attempt: attempt) }
        catch { current?.model.reportMediaControlError(Self.failure(error)) }
    }
    private func resume(sessionID: UUID, userInitiated: Bool) {
        guard current?.sessionID == sessionID else { return }
        playback.resume(userInitiated: userInitiated)
    }
    private func seek(sessionID: UUID, to position: Double) {
        guard current?.sessionID == sessionID else { return }
        playback.seek(to: position)
    }
    private func setRate(sessionID: UUID, rate: Double) {
        guard current?.sessionID == sessionID, let attempt = lastAttempt else { return }
        do { _ = try playback.setPreferredRate(rate, attempt: attempt) }
        catch { current?.model.reportMediaControlError(Self.failure(error)) }
    }
    private func setVolume(sessionID: UUID, volume: Double) { if current?.sessionID == sessionID, let attempt = lastAttempt { _ = playback.setVolume(volume, attempt: attempt) } }
    private func selectTrack(sessionID: UUID, id: Int, kind: PlaybackVideoTrack.Kind) async throws { guard let attempt = lastAttempt else { throw FilmPlaybackError(code: "MEDIA_UNAVAILABLE") }; try await lease.selectTrack(id, kind: kind, attempt: attempt) }
    private func disableSubtitle(sessionID: UUID) throws { guard let attempt = lastAttempt else { throw FilmPlaybackError(code: "MEDIA_UNAVAILABLE") }; try lease.disableSubtitle(attempt: attempt) }
    private func currentDiagnostics(sessionID: UUID) -> PlaybackVideoDiagnostics? { current?.sessionID == sessionID ? lease.diagnostics : nil }
    private func startPictureInPicture(sessionID: UUID) {
        guard current?.sessionID == sessionID, let attempt = lastAttempt else { return }
        #if os(iOS)
        if !lease.startPictureInPicture(attempt: attempt) {
            current?.model.reportMediaControlError(.init(code: "PICTURE_IN_PICTURE_UNAVAILABLE"))
        }
        #else
        current?.model.reportMediaControlError(.init(code: "PICTURE_IN_PICTURE_UNAVAILABLE"))
        #endif
    }
    private func stopPictureInPicture(sessionID: UUID) {
        #if os(iOS)
        if current?.sessionID == sessionID, let attempt = lastAttempt { lease.stopPictureInPicture(attempt: attempt) }
        #endif
    }
    private func hasSystemOwner(sessionID: UUID) -> Bool { current?.sessionID == sessionID && lease.canContinueInBackground }
    #if os(iOS)
    private func setVideoScale(_ scale: FilmVideoScale) {
        switch scale { case .fit: surface.aspect = .fit; case .fill: surface.aspect = .fill; case .stretch: surface.aspect = .stretch }
    }
    #endif
    private func stop(sessionID: UUID) async throws {
        if current?.sessionID == sessionID { try await lease.stop(); current = nil; lastAttempt = nil }
        if pending?.sessionID == sessionID { try await lease.cancelPending(); pending = nil }
    }
    public func close() async throws { try await lease.close(); pending = nil; current = nil; lastAttempt = nil }
    private func failure(_ error: Error) -> FilmPlaybackError { Self.failure(error) }
    private static func failure(_ error: Error) -> FilmPlaybackError {
        if let error = error as? FilmPlaybackError { return error }
        if error is CancellationError { return .init(code: "CANCELLED") }
        guard let error = error as? PlaybackVideoError else { return .init(code: "MEDIA_INPUT_INVALID") }
        return switch error {
        case .cancelled, .staleAttempt: .init(code: "CANCELLED")
        case .invalidInput: .init(code: "MEDIA_INPUT_INVALID")
        case .inputFailed: .init(code: "MEDIA_READ_FAILED")
        case .unsupportedFormat: .init(code: "MEDIA_FORMAT_UNSUPPORTED")
        case .decodingFailed: .init(code: "MEDIA_DECODING_FAILED")
        case .outputFailed: .init(code: "MEDIA_OUTPUT_FAILED")
        case .seekFailed: .init(code: "MEDIA_SEEK_FAILED")
        case .timedOut: .init(code: "TIMEOUT")
        case .decryptionFailed: .init(code: "MEDIA_DECRYPTION_FAILED")
        case .resourceReleaseFailed: .init(code: "MEDIA_RELEASE_FAILED")
        case .pictureInPictureUnavailable: .init(code: "PICTURE_IN_PICTURE_UNAVAILABLE")
        case .pictureInPictureFailed: .init(code: "PICTURE_IN_PICTURE_FAILED")
        }
    }
}
