import Combine
import Foundation
import MeowContracts
import MeowDebug
import MeowPlayback
import MeowRuntime
#if os(iOS)
import UIKit
#endif

public enum FilmVideoScale: String, CaseIterable, Codable, Sendable {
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
    public var activeURL: URL? = nil
    public var videoFPS: Double = 0
    public var engineVersion: String = ""
    public var decodedQuality: FilmResourceQuality? {
        switch min(videoWidth, videoHeight) {
        case 3200...: return .uhd8K
        case 1560...:
            if diagnostics?.isHDR == true || diagnostics?.dolbyVision == true { return .hdr }
            return videoFPS >= 59 ? .highFrameRate : .uhd
        case 1180...: return .qhd
        case 780...: return .fullHD
        case 520...: return .hd
        default: return nil
        }
    }
    public var qualityBadge: String? {
        guard min(videoWidth, videoHeight) > 0 else { return nil }
        return decodedQuality?.title ?? "\(min(videoWidth, videoHeight))P"
    }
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

    var videoOutput: (any PlaybackVideoOutput)? { playback.currentOutput }
    var preferredRate: Double { playback.preferredRate }
    private let playback: VideoPlaybackCoordinator
    private let preferences: FilmPlayerPreferencesStore
    #if os(iOS)
    let detailPresentationCache = FilmDetailPresentationCache()
    let episodeFocalCache = FilmEpisodeFocalCache()
    private let surface = PlaybackVideoSurface()
    private var stagedWarmOutputs: [ObjectIdentifier: any PlaybackVideoOutput] = [:]
    #endif
    private var preferencesObservation: AnyCancellable?
    private var pending: Media?
    private var current: Media?
    private var lastAttempt: PlayAttempt?

    // A stopped/replaced attempt leaves current before its decoder has closed.
    // Keep it addressable until physical release, or transfer to its model's warm slots.
    private var outputs: [ObjectIdentifier: Media] = [:]
    private var warmRecords: [ObjectIdentifier: Media] = [:]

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
        var sessionID: UUID
        var occurrenceID: String
        let playIdentity: String
        let model: FilmPlaybackModel
        var receive: @MainActor (FilmMediaEvent) -> Void
        var nativeAttempt: PlayAttempt?
        var drainWaiters: [CheckedContinuation<Void, Never>] = []
        var state = FilmMediaState()

        init(sessionID: UUID, occurrenceID: String, playIdentity: String, model: FilmPlaybackModel,
             receive: @escaping @MainActor (FilmMediaEvent) -> Void) {
            self.sessionID = sessionID; self.occurrenceID = occurrenceID; self.playIdentity = playIdentity
            self.model = model; self.receive = receive
            state.sessionID = sessionID; state.occurrenceID = occurrenceID
        }
    }

    private func makeLease(for record: Media, input: PlaybackVideoInput) throws -> PlaybackVideoMediaLease {
        try PlaybackVideoMediaLease(attemptID: record.playIdentity, input: input) { [weak self, weak record] in
            guard let record, let released = self?.outputs.removeValue(forKey: ObjectIdentifier(record)) else { return }
            let waiters = released.drainWaiters
            released.drainWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
        }
    }

    private static func loopbackEntityID(from url: URL) -> String? {
        guard url.scheme == "http", url.host == "127.0.0.1" else { return nil }
        let parts = url.path.split(separator: "/")
        guard parts.count == 1, parts[0].count == 64 else { return nil }
        return String(parts[0])
    }

    func activeVideoCacheEntityID(for model: FilmPlaybackModel) -> String? {
        guard let current, current.model === model,
              let url = current.state.activeURL else { return nil }
        return Self.loopbackEntityID(from: url)
    }

    func isCurrent(sessionID: UUID, occurrenceID: String) -> Bool { current?.sessionID == sessionID && current?.occurrenceID == occurrenceID }
    func adoptSameEntityPlayback(sessionID: UUID, occurrenceID: String, input: PlaybackVideoInput,
                                 model: FilmPlaybackModel,
                                 receive: @escaping @MainActor (FilmMediaEvent) -> Void) -> Bool {
        guard let current, current.model === model,
              current.state.activeURL == input.url,
              Self.loopbackEntityID(from: input.url) != nil else { return false }
        current.sessionID = sessionID
        current.occurrenceID = occurrenceID
        current.receive = receive
        current.state.sessionID = sessionID
        current.state.occurrenceID = occurrenceID
        return true
    }
    func stop(for model: FilmPlaybackModel, occurrenceID: String? = nil) async throws {
        func matches(_ record: Media) -> Bool {
            record.model === model && (occurrenceID == nil || record.occurrenceID == occurrenceID)
        }
        let owned = outputs.values.filter { matches($0) }
        let active = current
        let candidate = pending
        // lease.stop() also tears down unrelated pending and warm outputs. Only
        // signal the owned attempt; an already departing attempt still owes release.
        if let active, matches(active), let attempt = active.nativeAttempt,
           lease.currentAttempt == attempt {
            playback.stop(attempt: attempt)
        }
        var failure: Error?
        if let candidate, matches(candidate), pending === candidate {
            do { try await lease.cancelPending() }
            catch { failure = error }
            if pending === candidate { pending = nil }
        }
        for record in owned {
            await withCheckedContinuation { (waiter: CheckedContinuation<Void, Never>) in
                if outputs[ObjectIdentifier(record)] == nil { waiter.resume() }
                else { record.drainWaiters.append(waiter) }
            }
        }
        if let active, matches(active), current === active { current = nil; lastAttempt = nil }
        if let failure { throw failure }
    }

    func isLocallyDrained(for model: FilmPlaybackModel) -> Bool {
        current?.model !== model && pending?.model !== model &&
            !outputs.values.contains { $0.model === model } && !warmRecords.values.contains { $0.model === model }
    }
    #if os(iOS)
    func makeVideoView(sessionID: UUID) -> UIView { surface }
    func setVideoScale(sessionID: UUID, scale: FilmVideoScale) {
        if current?.sessionID == sessionID { setVideoScale(scale) }
    }
    #endif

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
        lease.onCommitWarmOutput = { [weak self] output in
            guard let self else { return }
            stagedWarmOutputs.removeValue(forKey: ObjectIdentifier(output))
            surface.commitPromoted(output)
            pending?.model.onShortVideoTransitionReset?()
        }
        lease.onRemoveWarmOutput = { [weak self] output in
            self?.stagedWarmOutputs.removeValue(forKey: ObjectIdentifier(output))
            self?.surface.remove(output)
        }
        lease.onRemoveOutput = { [weak self] output in self?.surface.remove(output) }
        lease.onReapplyGravity = { [weak self] in self?.surface.reapplyGravity() }
        lease.restorePictureInPictureUI = { [weak self] in
            guard let self, let record = self.current else { return false }
            let model = record.model
            model.isRestoringPictureInPictureUI = true
            defer { model.isRestoringPictureInPictureUI = false }
            await model.ensureSessionReadyForRestore()
            guard self.current?.model === model, model.hasActivePlaybackSession,
                  let sessionID = model.sessionID else { return false }
            return await self.restoreUI?(sessionID) ?? false
        }
        #endif
        #if os(iOS)
        setVideoScale(preferences.preferences.videoScale)
        #endif
        playback.allowsAutomaticPictureInPicture = preferences.preferences.autoPictureInPicture
        preferencesObservation = preferences.$preferences.removeDuplicates().receive(on: RunLoop.main).sink { [weak self] value in
            guard let self else { return }
            playback.allowsAutomaticPictureInPicture = value.autoPictureInPicture
            #if os(iOS)
            self.setVideoScale(value.videoScale)
            #endif
            guard let attempt = self.lastAttempt, playback.isCurrent(attempt) else { return }
            _ = playback.setNowPlayingVisible(value.showsControlCenter, attempt: attempt)
        }
    }

    private var lease: PlaybackVideoLease!

    private func navigate(_ attempt: PlayAttempt, forward: Bool) -> Bool {
        guard let record = current, record.nativeAttempt == attempt else { return false }
        return record.model.navigateFromSystem(forward: forward)
    }

    func play(_ resolution: FilmPlayResolution, inputs: [PlaybackVideoInput], paused: Bool, model: FilmPlaybackModel,
                      preservePosition: Bool, receive: @escaping @MainActor (FilmMediaEvent) -> Void) async throws {
        guard !inputs.isEmpty else {
            throw FilmPlaybackError.invalidResponse
        }
        let sessionID = resolution.sessionID
        var lastError: Error = FilmPlaybackError(code: "MEDIA_UNAVAILABLE")
        for (index, input) in inputs.enumerated() {
            let identity = "\(resolution.occurrenceID):\(index)"
            let record = Media(sessionID: sessionID, occurrenceID: resolution.occurrenceID,
                               playIdentity: identity, model: model, receive: receive)
            record.state.activeURL = input.url
            let media = try makeLease(for: record, input: input)
            pending = record
            do {
                _ = try await lease.play(media, paused: paused,
                    preservePosition: preservePosition, initialRate: model.hasCommittedMedia ? nil : preferences.preferences.defaultRate,
                    showsNowPlaying: preferences.preferences.showsControlCenter,
                    canCommit: { [weak self] in
                        self?.pending === record && model.hasActivePlaybackSession && model.sessionID == sessionID
                    })
                model.hasCommittedMedia = true
                return
            } catch {
                lastError = error
                if pending === record { pending = nil }
                if FilmPlaybackError.from(error, defaultCode: "MEDIA_INPUT_INVALID").code == "CANCELLED" { throw error }
            }
        }
        throw FilmPlaybackError.from(lastError, defaultCode: "MEDIA_INPUT_INVALID")
    }

    func prewarmSlot(input: PlaybackVideoInput, sessionID: UUID, occurrenceID: String, direction: Int,
                     model: FilmPlaybackModel, receive: @escaping @MainActor (FilmMediaEvent) -> Void) async throws -> PlaybackVideoLease.WarmSlot {
        let record = Media(sessionID: sessionID, occurrenceID: occurrenceID, playIdentity: input.resourceID, model: model, receive: receive)
        record.state.activeURL = input.url
        let media = try makeLease(for: record, input: input)
        let slot = try await lease.prewarmSlot(media) { output in
            #if os(iOS)
            self.stageWarmOutput(output, model: model, direction: direction)
            #endif
        }
        warmRecords[ObjectIdentifier(slot)] = record
        return slot
    }

    func promoteWarmSlot(
        _ slot: PlaybackVideoLease.WarmSlot,
        paused: Bool,
        receive: @escaping @MainActor (FilmMediaEvent) -> Void
    ) async throws -> (promoted: Bool, retainedPrevious: (occurrenceID: String, slot: PlaybackVideoLease.WarmSlot)?) {
        guard let record = warmRecords[ObjectIdentifier(slot)] else { return (false, nil) }
        let previousRecord = current
        record.receive = receive
        pending = record
        do {
            let result = try await lease.promoteWarmSlot(slot, paused: paused,
                retainCurrentAsWarmSlot: previousRecord?.model === record.model)
            warmRecords.removeValue(forKey: ObjectIdentifier(slot))
            var retainedInfo: (occurrenceID: String, slot: PlaybackVideoLease.WarmSlot)?
            if let previousRecord, let retained = result.retainedPrevious {
                previousRecord.nativeAttempt = nil
                if previousRecord.drainWaiters.isEmpty, !Task.isCancelled {
                    outputs.removeValue(forKey: ObjectIdentifier(previousRecord))
                    warmRecords[ObjectIdentifier(retained)] = previousRecord
                    retainedInfo = (previousRecord.occurrenceID, retained)
                } else {
                    try await lease.releaseWarmSlot(retained)
                }
            }
            return (true, retainedInfo)
        } catch {
            warmRecords.removeValue(forKey: ObjectIdentifier(slot))
            if pending === record { pending = nil }
            throw error
        }
    }

    func releaseWarmSlot(_ slot: PlaybackVideoLease.WarmSlot) async throws {
        defer { warmRecords.removeValue(forKey: ObjectIdentifier(slot)) }
        try await lease.releaseWarmSlot(slot)
    }

    private func receive(_ event: PlaybackVideoEvent) {
        let record: Media?
        if let pending, pending.playIdentity == event.attemptID,
           event.nativeAttempt == nil || event.nativeAttempt != current?.nativeAttempt {
            record = pending
        } else {
            record = current?.playIdentity == event.attemptID ? current : nil
        }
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
        record.state.videoFPS = event.videoFPS
        record.state.engineVersion = event.engineVersion
        record.state.rate = playback.effectiveRate; record.state.volume = playback.volume
        record.state.pictureInPictureState = event.pictureInPicture.rawValue
        record.state.pictureInPicture = event.pictureInPicture == .active
        record.state.pictureInPictureAvailable = [.possible, .active].contains(event.pictureInPicture)
        record.receive(.state(record.state))
        switch event.kind {
        case .preparing, .prepared: break
        case .started:
            outputs[ObjectIdentifier(record)] = record
            record.nativeAttempt = event.nativeAttempt ?? record.nativeAttempt
            current = record; pending = nil; lastAttempt = record.nativeAttempt
            record.receive(.state(record.state)); record.receive(.started(occurrenceID: occurrenceID))
        case .progress, .paused: break
        case .stopped:
            if current === record { current = nil; lastAttempt = nil }
        case .failed:
            if current === record {
                let error = event.error ?? .outputFailed
                if error != .cancelled, error != .staleAttempt {
                    let playbackError = FilmPlaybackError.from(error)
                    if !FilmPlaybackError.isCancelled(playbackError) {
                        record.receive(.failed(occurrenceID: occurrenceID, error: playbackError))
                    }
                }
            }
        case .seekFailed:
            if current === record {
                record.receive(.seekFailed(occurrenceID: occurrenceID, error: FilmPlaybackError.from(event.error ?? .seekFailed)))
            }
        case .ended:
            if current === record {
                record.receive(.ended(occurrenceID: occurrenceID))
            }
        case .pictureInPictureChanged:
            if event.pictureInPicture == .failed {
                record.model.reportMediaControlError(FilmPlaybackError.from(PlaybackVideoError.pictureInPictureFailed))
                #if os(iOS)
                if UIApplication.shared.applicationState == .background {
                    Task { await record.model.applicationDidEnterBackground() }
                }
                #endif
            }
        case .systemOwnerEnded:
            record.receive(.systemOwnerEnded(occurrenceID: occurrenceID))
        }
    }

    func pauseForBackground(sessionID: UUID) {
        guard current?.sessionID == sessionID, let attempt = lastAttempt else { return }
        lease.pauseForBackground(attempt: attempt)
    }

    func resumeFromBackgroundSuspend(sessionID: UUID) {
        guard current?.sessionID == sessionID else { return }
        lease.resumeFromBackgroundSuspend()
    }

    func pause(sessionID: UUID) -> Bool {
        guard current?.sessionID == sessionID, let attempt = lastAttempt else { return false }
        return playback.pause(attempt: attempt)
    }
    func setTemporaryRate(sessionID: UUID, rate: Double?) {
        guard current?.sessionID == sessionID, let attempt = lastAttempt else { return }
        do { _ = try playback.setTemporaryVideoRate(rate, attempt: attempt) }
        catch { current?.model.reportMediaControlError(FilmPlaybackError.from(error, defaultCode: "MEDIA_INPUT_INVALID")) }
    }
    @discardableResult
    func resume(sessionID: UUID, userInitiated: Bool) -> Bool {
        guard current?.sessionID == sessionID, let attempt = lastAttempt else { return false }
        return playback.resume(attempt: attempt, userInitiated: userInitiated)
    }
    func deactivateAudioIfEnded(sessionID: UUID) {
        guard current?.sessionID == sessionID, let attempt = lastAttempt else { return }
        playback.deactivateAudioIfEnded(attempt: attempt)
    }
    @discardableResult
    func seek(sessionID: UUID, to position: Double, completion: (@MainActor () -> Void)? = nil) -> Bool {
        guard current?.sessionID == sessionID, let attempt = lastAttempt else { return false }
        return playback.seek(to: position, attempt: attempt, completion: completion)
    }
    func setRate(sessionID: UUID, rate: Double) {
        guard current?.sessionID == sessionID, let attempt = lastAttempt else { return }
        do { _ = try playback.setPreferredRate(rate, attempt: attempt) }
        catch { current?.model.reportMediaControlError(FilmPlaybackError.from(error, defaultCode: "MEDIA_INPUT_INVALID")) }
    }
    func setVolume(sessionID: UUID, volume: Double) { if current?.sessionID == sessionID, let attempt = lastAttempt { _ = playback.setVolume(volume, attempt: attempt) } }
    func muteOutputTemporarily(sessionID: UUID) { if current?.sessionID == sessionID { playback.muteOutputTemporarily(attempt: lastAttempt) } }
    func selectTrack(sessionID: UUID, id: Int, kind: PlaybackVideoTrack.Kind) async throws { guard current?.sessionID == sessionID, let attempt = lastAttempt else { throw FilmPlaybackError(code: "MEDIA_UNAVAILABLE") }; try await lease.selectTrack(id, kind: kind, attempt: attempt) }
    func disableSubtitle(sessionID: UUID) throws { guard current?.sessionID == sessionID, let attempt = lastAttempt else { throw FilmPlaybackError(code: "MEDIA_UNAVAILABLE") }; try lease.disableSubtitle(attempt: attempt) }
    func currentDiagnostics(sessionID: UUID) -> PlaybackVideoDiagnostics? { current?.sessionID == sessionID ? lease.diagnostics : nil }
    func state(sessionID: UUID, occurrenceID: String) -> FilmMediaState? { current?.sessionID == sessionID && current?.occurrenceID == occurrenceID ? current?.state : nil }
    func startPictureInPicture(sessionID: UUID) {
        guard current?.sessionID == sessionID, let attempt = lastAttempt else { return }
        #if os(iOS)
        if !lease.startPictureInPicture(attempt: attempt) {
            current?.model.reportMediaControlError(.init(code: "PICTURE_IN_PICTURE_UNAVAILABLE"))
        }
        #else
        current?.model.reportMediaControlError(.init(code: "PICTURE_IN_PICTURE_UNAVAILABLE"))
        #endif
    }
    func stopPictureInPicture(sessionID: UUID) {
        #if os(iOS)
        if current?.sessionID == sessionID, let attempt = lastAttempt { lease.stopPictureInPicture(attempt: attempt) }
        #endif
    }
    func hasSystemOwner(sessionID: UUID) -> Bool { current?.sessionID == sessionID && lease.canContinueInBackground }
    #if os(iOS)
    func stageWarmOutput(_ output: any PlaybackVideoOutput, model: FilmPlaybackModel, direction: Int) {
        stagedWarmOutputs[ObjectIdentifier(output)] = output
        surface.applyGravity(to: output)
        if let view = output.presentationViewObject as? UIView {
            model.onStageShortVideoWarmView?(view, direction)
        }
    }

    private func setVideoScale(_ scale: FilmVideoScale) {
        switch scale { case .fit: surface.aspect = .fit; case .fill: surface.aspect = .fill; case .stretch: surface.aspect = .stretch }
        for output in stagedWarmOutputs.values { surface.applyGravity(to: output) }
    }
    #endif
    public func close() async throws {
        try await lease.close()
        warmRecords.removeAll()
        pending = nil; current = nil; lastAttempt = nil
        #if os(iOS)
        detailPresentationCache.clear()
        episodeFocalCache.clear()
        #endif
    }

}

public struct FilmPlaybackSegment: Equatable, Sendable {
    public enum Kind: String, Sendable { case intro, outro }
    public let kind: Kind
    public let start: Double
    public let end: Double
    public var title: String { kind == .intro ? "跳过片头" : "跳过片尾" }

    public init(kind: Kind, start: Double, end: Double) {
        self.kind = kind; self.start = start; self.end = end
    }
}

@MainActor
public final class FilmPlaybackChapterModel: ObservableObject {
    @Published public private(set) var segments: [FilmPlaybackSegment] = []
    @Published public private(set) var error: FilmPlaybackError?
    private struct Input: Equatable {
        let sessionID: UUID
        let occurrenceID: String
        let chapters: [PlaybackVideoChapter]
    }
    private let transport: FilmPlaybackTransport
    private var input: Input?
    private(set) var task: Task<Void, Never>?

    public init(transport: FilmPlaybackTransport) { self.transport = transport }

    public func update(sessionID: UUID?, occurrenceID: String?, chapters: [PlaybackVideoChapter], enabled: Bool) {
        let next: Input?
        if enabled, let sessionID, let occurrenceID {
            next = Input(sessionID: sessionID, occurrenceID: occurrenceID, chapters: chapters)
        } else { next = nil }
        guard next != input else { return }
        input = next
        segments = []; error = nil
        guard let next else {
            task = nil
            return
        }
        guard !next.occurrenceID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              chapters.allSatisfy({ $0.start.isFinite && $0.start >= 0 && $0.end.isFinite && $0.end > $0.start }) else {
            error = .init(code: "INVALID_REQUEST")
            task = nil
            return
        }
        let transport = transport
        task = Task { [weak self] in
            guard let self, self.input == next else { return }
            guard !chapters.isEmpty else { return }
            do {
                let value = try await transport.call("play.chapters", parameters: .object([
                    "sessionId": .string(next.sessionID.uuidString.lowercased()),
                    "occurrenceId": .string(next.occurrenceID),
                    "chapters": .array(chapters.map {
                        .object(["title": .string($0.title), "start": .number($0.start), "end": .number($0.end)])
                    }),
                ]))
                let result = try Self.decode(value, chapters: chapters)
                guard self.input == next else { return }
                self.segments = result
            } catch {
                guard self.input == next else { return }
                if !FilmPlaybackError.isCancelled(error), !FilmPlaybackError.isStaleSession(error) { self.error = FilmPlaybackError.from(error, defaultCode: "UPSTREAM_ERROR") }
            }
        }
    }

    func invalidate() async {
        input = nil; segments = []; error = nil
        let activeTask = task
        await activeTask?.value
        if input == nil { task = nil }
    }

    func drain() async { await task?.value }

    private static func decode(_ value: RuntimeValue, chapters: [PlaybackVideoChapter]) throws -> [FilmPlaybackSegment] {
        let fields = try value.filmRequiredObject()
        let rows = try fields.filmArray("segments")
        guard rows.count <= chapters.count else { throw FilmPlaybackError.invalidResponse }
        var result: [FilmPlaybackSegment] = []
        for row in rows {
            let fields = try row.filmRequiredObject()
            guard let kind = FilmPlaybackSegment.Kind(rawValue: try fields.filmString("kind")) else {
                throw FilmPlaybackError.invalidResponse
            }
            let start = try fields.filmNumber("start"), end = try fields.filmNumber("end")
            guard end > start, chapters.contains(where: { $0.start == start && $0.end == end }) else {
                throw FilmPlaybackError.invalidResponse
            }
            let segment = FilmPlaybackSegment(kind: kind, start: start, end: end)
            guard !result.contains(segment) else { throw FilmPlaybackError.invalidResponse }
            result.append(segment)
        }
        return result
    }
}
