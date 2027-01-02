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
    case fit, fill, stretch, aspect16x9 = "16:9", aspect4x3 = "4:3"
    public var title: String {
        switch self { case .fit: "原始比例"; case .fill: "填满"; case .stretch: "拉伸"; case .aspect16x9: "16:9"; case .aspect4x3: "4:3" }
    }
    public func displayRect(in container: CGRect, videoSize: CGSize) -> CGRect {
        guard videoSize.width > 0, videoSize.height > 0 else { return container }
        let ratio: CGFloat
        switch self {
        case .stretch: return container
        case .aspect16x9: ratio = 16.0 / 9.0
        case .aspect4x3: ratio = 4.0 / 3.0
        case .fit, .fill:
            let sx = container.width / videoSize.width, sy = container.height / videoSize.height
            let factor = self == .fit ? min(sx, sy) : max(sx, sy)
            let size = CGSize(width: videoSize.width * factor, height: videoSize.height * factor)
            return CGRect(x: container.midX - size.width / 2, y: container.midY - size.height / 2, width: size.width, height: size.height)
        }
        let size = CGSize(width: min(container.width, container.height * ratio), height: min(container.height, container.width / ratio))
        return CGRect(x: container.midX - size.width / 2, y: container.midY - size.height / 2, width: size.width, height: size.height)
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
    public var displayURL: URL? = nil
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
    public var fileSizeBytes: Int64?
    public var canSeek = false
    public var paused = true
    public var buffering = false
    public var failed = false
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
    case stopped(occurrenceID: String)
    case externalIntentChanged(occurrenceID: String, playing: Bool)
    case pictureInPictureClosedInBackground(occurrenceID: String)
    case systemOwnerEnded(occurrenceID: String)
}

@MainActor
public final class FilmPlaybackMedia {
    public var currentModel: FilmPlaybackModel? { current?.model }
    public var models: [FilmPlaybackModel] { [pending, current].compactMap { $0?.model } }
    public var restoreUI: (@MainActor (UUID) async -> Bool)?
    public var onShortVideoFirstFrameCommitted: (@MainActor () -> Void)?

    var videoOutput: (any PlaybackVideoOutput)? { playback.currentOutput }
    var preferredRate: Double { playback.preferredRate }
    private let playback: VideoPlaybackCoordinator
    private let preferences: FilmPlayerPreferencesStore
    private let videoCache: FilmVideoDiskCache
    private let videoProxy: FilmVideoLoopbackProxy
    #if os(iOS)
    let detailPresentationCache = FilmDetailPresentationCache()
    let episodeFocalCache = FilmEpisodeFocalCache()
    private let surface = PlaybackVideoSurface()
    private var preferredVideoScale: FilmVideoScale = .fit
    private var forcesAspectFit = false
    public var effectiveVideoScale: FilmVideoScale { forcesAspectFit ? .fit : preferredVideoScale }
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
    private var lastCoverageEmission: TimeInterval = 0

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
        var cachedEntityID: String?
        var memoryBufferedPosition: Double = 0
        var lastCacheBlock: Int?
        var terminatedWithURLExpired = false

        init(sessionID: UUID, occurrenceID: String, playIdentity: String, model: FilmPlaybackModel,
             receive: @escaping @MainActor (FilmMediaEvent) -> Void) {
            self.sessionID = sessionID; self.occurrenceID = occurrenceID; self.playIdentity = playIdentity
            self.model = model; self.receive = receive
            state.sessionID = sessionID; state.occurrenceID = occurrenceID
        }
    }

    private func makeLease(for record: Media, input: PlaybackVideoInput) throws -> PlaybackVideoMediaLease {
        try PlaybackVideoMediaLease(attemptID: record.playIdentity, input: input) { [weak self, weak record] in
            guard let record, let owner = self, let released = owner.outputs.removeValue(forKey: ObjectIdentifier(record)) else { return }
            if let entityID = released.cachedEntityID { owner.releaseVideoCacheIfUnused(entityID: entityID) }
            let waiters = released.drainWaiters
            released.drainWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
        }
    }

    nonisolated static func loopbackEntityID(from url: URL) -> String? {
        guard url.scheme == "http", url.host == "127.0.0.1", url.port != nil,
              url.path.range(of: #"^/[0-9a-fA-F]{64}$"#, options: .regularExpression) != nil else { return nil }
        return String(url.path.dropFirst())
    }

    func activeVideoCacheEntityID(for model: FilmPlaybackModel) -> String? {
        guard let current, current.model === model,
              let url = current.state.activeURL else { return nil }
        return Self.loopbackEntityID(from: url)
    }

    func isCurrent(sessionID: UUID, occurrenceID: String) -> Bool { current?.sessionID == sessionID && current?.occurrenceID == occurrenceID }
    func canReuseLivePlayback(for model: FilmPlaybackModel) -> Bool {
        guard let current, current.model === model, !current.terminatedWithURLExpired,
              let attempt = current.nativeAttempt, lease.currentAttempt == attempt,
              !current.state.failed else { return false }
        let phase = playback.snapshot.phase
        return phase != .failed && phase != .ended && phase != .idle
    }
    func adoptSameEntityPlayback(sessionID: UUID, occurrenceID: String, input: FilmPreparedVideoInput,
                                 model: FilmPlaybackModel, preserveDisplayURL: Bool = false,
                                 receive: @escaping @MainActor (FilmMediaEvent) -> Void) -> Bool {
        guard canReuseLivePlayback(for: model), let current,
              current.state.activeURL == input.input.url,
              Self.loopbackEntityID(from: input.input.url) != nil else { return false }
        current.sessionID = sessionID
        current.occurrenceID = occurrenceID
        current.receive = receive
        current.state.sessionID = sessionID
        current.state.occurrenceID = occurrenceID
        if !preserveDisplayURL { current.state.displayURL = input.displayURL }
        current.receive(.state(current.state))
        return true
    }
    func adoptSameEntityPlayback(sessionID: UUID, occurrenceID: String, entityID: String,
                                 displayURL: URL? = nil, model: FilmPlaybackModel,
                                 preserveDisplayURL: Bool = false,
                                 receive: @escaping @MainActor (FilmMediaEvent) -> Void) -> Bool {
        guard canReuseLivePlayback(for: model), let current,
              current.cachedEntityID == entityID else { return false }
        current.sessionID = sessionID
        current.occurrenceID = occurrenceID
        current.receive = receive
        current.state.sessionID = sessionID
        current.state.occurrenceID = occurrenceID
        if !preserveDisplayURL, let displayURL { current.state.displayURL = displayURL }
        current.receive(.state(current.state))
        return true
    }
    func detachDisplayImmediately(for model: FilmPlaybackModel, occurrenceID: String? = nil) {
        guard let record = current, record.model === model,
              occurrenceID == nil || record.occurrenceID == occurrenceID else { return }
        #if os(iOS)
        if let output = videoOutput { surface.remove(output) }
        #endif
        if let attempt = record.nativeAttempt { playback.stop(attempt: attempt) }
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
                videoCache: FilmVideoDiskCache, videoProxy: FilmVideoLoopbackProxy,
                willCommit: @escaping @MainActor () -> (@MainActor () -> Void)?) throws {
        self.playback = playback; self.preferences = preferences
        self.videoCache = videoCache; self.videoProxy = videoProxy
        playback.isLoopbackEntityExpired = { [weak videoCache] entityID in
            videoCache?.isUpstreamExpired(entityID: entityID) ?? false
        }
        lease = try playback.bindVideo(owner: "film", commands: .init(
            previous: { [weak self] attempt in self?.navigate(attempt, forward: false) ?? false },
            next: { [weak self] attempt in self?.navigate(attempt, forward: true) ?? false }
        ), willCommit: willCommit, onEvent: { [weak self] event in self?.receive(event) })
        #if os(iOS)
        videoCache.setCoverageObserver { [weak self] entityID in
            Task { @MainActor [weak self] in self?.refreshDiskCoverage(entityID: entityID) }
        }
        lease.onStageOutput = { [weak self] output in self?.surface.stage(output) }
        lease.onCommitOutput = { [weak self] output in
            guard let self else { return }
            surface.commit(output)
            onShortVideoFirstFrameCommitted?()
        }
        lease.onCommitWarmOutput = { [weak self] output in
            guard let self else { return }
            stagedWarmOutputs.removeValue(forKey: ObjectIdentifier(output))
            surface.commitPromoted(output)
            onShortVideoFirstFrameCommitted?()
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

    func play(_ resolution: FilmPlayResolution, inputs: [FilmPreparedVideoInput], paused: Bool, model: FilmPlaybackModel,
                      preservePosition: Bool, engine: PlaybackVideoEngine? = nil, allowEngineFallback: Bool = true, receive: @escaping @MainActor (FilmMediaEvent) -> Void) async throws {
        guard !inputs.isEmpty else {
            throw FilmPlaybackError.invalidResponse
        }
        let sessionID = resolution.sessionID
        var lastError: Error = FilmPlaybackError(code: "MEDIA_UNAVAILABLE")
        for (index, prepared) in inputs.enumerated() {
            let input = prepared.input
            let identity = "\(resolution.occurrenceID):\(index):\(UUID().uuidString.lowercased())"
            let cachedInput: PlaybackVideoInput
            do { cachedInput = try await self.cachedInput(input, resolution: resolution, model: model) }
            catch let error as FilmVideoDiskCache.UpstreamStatusError { throw error }
            catch { lastError = error; continue }
            let record = Media(sessionID: sessionID, occurrenceID: resolution.occurrenceID,
                               playIdentity: identity, model: model, receive: receive)
            record.state.activeURL = cachedInput.url
            record.state.displayURL = prepared.displayURL
            record.cachedEntityID = Self.loopbackEntityID(from: cachedInput.url)
            if let entityID = record.cachedEntityID {
                await registerUpstreamRefresh(entityID: entityID, resolution: resolution, input: input, model: model)
            }
            let media = try makeLease(for: record, input: cachedInput)
            pending = record
            do {
                _ = try await lease.play(media, paused: paused,
                    preservePosition: preservePosition, initialRate: model.hasCommittedMedia ? nil : preferences.preferences.defaultRate,
                    showsNowPlaying: preferences.preferences.showsControlCenter,
                    engine: engine, allowEngineFallback: allowEngineFallback,
                    canCommit: { [weak self] in
                        self?.pending === record && model.hasActivePlaybackSession && model.sessionID == sessionID
                    })
                model.hasCommittedMedia = true
                return
            } catch {
                if pending === record { pending = nil }
                if let entityID = record.cachedEntityID { releaseVideoCacheIfUnused(entityID: entityID) }
                lastError = error
                if FilmPlaybackError.from(error, defaultCode: "MEDIA_INPUT_INVALID").code == "CANCELLED" { throw error }
            }
        }
        throw FilmPlaybackError.from(lastError, defaultCode: "MEDIA_INPUT_INVALID")
    }

    func prewarmSlot(input prepared: FilmPreparedVideoInput, sessionID: UUID, occurrenceID: String, direction: Int,
                     model: FilmPlaybackModel, receive: @escaping @MainActor (FilmMediaEvent) -> Void) async throws -> PlaybackVideoLease.WarmSlot {
        let input = prepared.input
        let cached = try await prewarmedCachedInput(input)
        let record = Media(sessionID: sessionID, occurrenceID: occurrenceID, playIdentity: input.resourceID, model: model, receive: receive)
        record.state.activeURL = cached.url
        record.state.displayURL = prepared.displayURL
        record.state.position = cached.startPosition
        record.cachedEntityID = Self.loopbackEntityID(from: cached.url)
        let media = try makeLease(for: record, input: cached)
        let slot = try await lease.prewarmSlot(media) { output in
            #if os(iOS)
            self.stageWarmOutput(output, model: model, direction: direction)
            #endif
        }
        if let duration = slot.duration, duration.isFinite, duration > 0 {
            record.state.duration = duration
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
                    #if os(iOS)
                    stagedWarmOutputs[ObjectIdentifier(retained.output)] = retained.output
                    surface.applyGravity(to: retained.output)
                    #endif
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

    func rebindWarmSlot(_ slot: PlaybackVideoLease.WarmSlot, occurrenceID: String) throws {
        guard let record = warmRecords[ObjectIdentifier(slot)] else { throw FilmPlaybackError(code: "MEDIA_UNAVAILABLE") }
        record.occurrenceID = occurrenceID
        record.state.occurrenceID = occurrenceID
    }

    func warmSlotProgress(_ slot: PlaybackVideoLease.WarmSlot) -> (position: Double, duration: Double)? {
        guard let record = warmRecords[ObjectIdentifier(slot)] else { return nil }
        let duration = record.state.duration > 0 ? record.state.duration : (slot.duration ?? 0)
        return (record.state.position, duration.isFinite && duration > 0 ? duration : 0)
    }

    func releaseWarmSlot(_ slot: PlaybackVideoLease.WarmSlot) async throws {
        defer { warmRecords.removeValue(forKey: ObjectIdentifier(slot)) }
        try await lease.releaseWarmSlot(slot)
    }

    private func prewarmedCachedInput(_ input: PlaybackVideoInput) async throws -> PlaybackVideoInput {
        guard Self.loopbackEntityID(from: input.url) == nil, input.format != .hls, input.format != .dash,
              input.decryption == nil, videoCache.isEnabledSnapshot else { return input }
        let isLocalCENC = input.url.host == "127.0.0.1" && input.url.port != nil &&
            input.url.path.range(of: #"^/cenc/[A-Za-z0-9_-]{32}/[A-Za-z0-9_-]{32}/stream\.mp4$"#, options: .regularExpression) != nil
        let isRemoteDirect = input.url.scheme == "http" || input.url.scheme == "https"
        guard isLocalCENC || isRemoteDirect, let entity = try? await videoCache.identify(input.url, headers: input.requestContext.headers) else { return input }
        let localURL = try await videoProxy.open(entity, upstream: input.url, headers: input.requestContext.headers)
        return try PlaybackVideoInput(resourceID: input.resourceID, url: localURL, title: input.title,
            format: input.format == .automatic ? .progressive : input.format, startPosition: input.startPosition,
            decryption: input.decryption, requestContext: input.requestContext)
    }

    func registerUpstreamRefresh(entityID: String, resolution: FilmPlayResolution, input: PlaybackVideoInput, model: FilmPlaybackModel) async {
        guard let play = resolution.play,
              let payload = try? FilmPlayPayload(value: play, occurrenceID: resolution.occurrenceID,
                title: input.title, position: input.startPosition, paused: true),
              payload.addresses.contains(where: { address in
                  (address.input.resourceID == input.resourceID || payload.addresses.count == 1)
                      && address.input.decryption == nil && address.input.format != .hls && address.input.format != .dash
                      && Self.loopbackEntityID(from: address.url) == nil
              }) || payload.addresses.contains(where: {
                  $0.input.decryption == nil && $0.input.format != .hls && $0.input.format != .dash
                      && Self.loopbackEntityID(from: $0.url) == nil
              }) else {
            await videoCache.removeUpstreamRefreshHandler(entityID: entityID)
            return
        }
        let transport = model.transport
        let cache = self.videoCache
        await videoCache.setUpstreamRefreshHandler(forEntityID: entityID) { [weak self, weak model, cache] in
            guard !Task.isCancelled, let model else { return .transientFailure }
            await model.ensureSessionReadyForRestore()
            guard !Task.isCancelled else { return .transientFailure }
            let sessionIsCurrent = await MainActor.run {
                model.hasActivePlaybackSession && model.sessionID == resolution.sessionID
            }
            guard sessionIsCurrent else { return .transientFailure }
            do {
                let refreshed = try await transport.call("play.resolve", parameters: .object([
                    "sessionId": .string(resolution.sessionID.uuidString.lowercased()),
                    "action": .string("refresh_upstream"), "candidateId": .string(resolution.candidateID)
                ]))
                guard let fields = refreshed.filmObject,
                      fields["candidateId"]?.filmText == resolution.candidateID,
                      let value = fields["play"] else { return .expired }
                let refreshedPayload = try FilmPlayPayload(value: value, occurrenceID: resolution.occurrenceID,
                    title: input.title, position: input.startPosition, paused: true)
                guard let address = refreshedPayload.addresses.first(where: {
                    $0.input.decryption == nil && $0.input.format != .hls && $0.input.format != .dash
                        && Self.loopbackEntityID(from: $0.url) == nil
                }) else { return .expired }
                if !Self.isLocalCENCURL(address.upstreamURL) && Self.loopbackEntityID(from: address.upstreamURL) == nil {
                    await MainActor.run { [weak self] in self?.updateDisplayURL(forEntityID: entityID, url: address.upstreamURL) }
                    try? await cache.updateEpisodeDisplayURL(entityID: entityID, url: address.upstreamURL)
                }
                return .refreshed(address.url, address.input.requestContext.headers)
            } catch {
                let code = FilmPlaybackError.from(error, defaultCode: "MEDIA_REFRESH_FAILED").code
                if ["HTTP_401", "HTTP_403", "HTTP_410", "MEDIA_HTTP_UNAUTHORIZED", "MEDIA_HTTP_EXPIRED",
                    "MEDIA_URL_EXPIRED", "MEDIA_RESOURCE_REVOKED", "MEDIA_READ_REVOKED"].contains(code) { return .expired }
                return .transientFailure
            }
        }
    }

    @MainActor
    func updateDisplayURL(forEntityID entityID: String, url: URL) {
        func update(_ record: Media?) {
            guard let record, record.cachedEntityID == entityID,
                  !Self.isLocalCENCURL(url), Self.loopbackEntityID(from: url) == nil else { return }
            record.state.displayURL = url
            if current == nil || current === record { record.receive(.state(record.state)) }
        }
        update(current); update(pending)
        for record in warmRecords.values where record.cachedEntityID == entityID {
            record.state.displayURL = url
        }
    }

    nonisolated static func isLocalCENCURL(_ url: URL) -> Bool {
        url.scheme == "http" && url.host == "127.0.0.1" && url.port != nil
            && url.path.range(of: #"^/cenc/[A-Za-z0-9_-]{32}/[A-Za-z0-9_-]{32}/stream\.mp4$"#, options: .regularExpression) != nil
    }

    private func cachedInput(_ input: PlaybackVideoInput, resolution: FilmPlayResolution, model: FilmPlaybackModel) async throws -> PlaybackVideoInput {
        guard Self.loopbackEntityID(from: input.url) == nil, input.format != .hls, input.format != .dash,
              input.decryption == nil, videoCache.isEnabledSnapshot else { return input }
        let isLocalCENC = Self.isLocalCENCURL(input.url)
        guard isLocalCENC || (resolution.probeMeta == nil && (input.url.scheme == "http" || input.url.scheme == "https")) else { return input }
        let entity: FilmVideoDiskCache.Entity
        do { entity = try await videoCache.identify(input.url, headers: input.requestContext.headers) }
        catch let error as FilmVideoDiskCache.UpstreamStatusError { throw error }
        catch { return input }
        let localURL = try await videoProxy.open(entity, upstream: input.url, headers: input.requestContext.headers)
        return try PlaybackVideoInput(resourceID: input.resourceID, url: localURL, title: input.title,
            format: input.format == .automatic ? .progressive : input.format, startPosition: input.startPosition,
            decryption: input.decryption, requestContext: input.requestContext)
    }

    private func combinedBufferedPosition(_ record: Media, duration: Double) -> Double {
        let disk = record.cachedEntityID.flatMap { videoCache.contiguousBufferedTime(entityID: $0, position: record.state.position, duration: duration) } ?? 0
        let value = max(record.memoryBufferedPosition, disk)
        return duration > 0 ? min(duration, value) : value
    }

    private func terminateURLExpired(_ record: Media) {
        guard !record.terminatedWithURLExpired, let attempt = record.nativeAttempt, let entityID = record.cachedEntityID else { return }
        record.terminatedWithURLExpired = true
        playback.stop(attempt: attempt)
        playback.deactivateAudioIfEnded(attempt: attempt)
        if current === record { current = nil; lastAttempt = nil }
        releaseVideoCacheIfUnused(entityID: entityID)
        record.receive(.failed(occurrenceID: record.occurrenceID, error: FilmPlaybackError(code: "MEDIA_URL_EXPIRED")))
    }

    private func releaseVideoCacheIfUnused(entityID: String) {
        guard current?.cachedEntityID != entityID, pending?.cachedEntityID != entityID,
              !outputs.values.contains(where: { $0.cachedEntityID == entityID }),
              !warmRecords.values.contains(where: { $0.cachedEntityID == entityID }) else { return }
        Task { [videoCache] in
            await videoCache.removeUpstreamRefreshHandler(entityID: entityID)
            try? await videoCache.endPlayback(entityID: entityID)
        }
    }

    private func refreshDiskCoverage(entityID: String) {
        guard let record = current, record.cachedEntityID == entityID, !record.terminatedWithURLExpired else { return }
        let duration = record.state.duration
        let nextBuffered = combinedBufferedPosition(record, duration: duration)
        let reachedDuration = duration > 0 && nextBuffered >= duration && record.state.bufferedPosition < duration
        guard abs(nextBuffered - record.state.bufferedPosition) >= 0.25 || reachedDuration else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard reachedDuration || now - lastCoverageEmission >= 0.25 else { return }
        lastCoverageEmission = now
        record.state.bufferedPosition = nextBuffered
        record.receive(.state(record.state))
    }

    private func updateCacheWindow(for record: Media) {
        let state = record.state
        guard let entityID = record.cachedEntityID, let total = videoProxy.totalBytes(forEntityID: entityID), total > 0,
              state.duration > 0, state.duration.isFinite, state.position.isFinite else { return }
        let ratio = min(1, max(0, state.position / state.duration))
        let bytePosition = ratio == 1 ? total - 1 : Int64(Double(total) * ratio)
        let blockSize = Int64(videoProxy.entity(forEntityID: entityID)?.blockSizeBytes ?? FilmVideoDiskCache.resolvedBlockSizeBytes(forTotalBytes: total))
        let block = Int(bytePosition / blockSize)
        guard block != record.lastCacheBlock else { return }
        record.lastCacheBlock = block
        Task { [weak self, weak record] in
            guard let self, let record, current === record, record.lastCacheBlock == block else { return }
            try? await videoProxy.activate(entityID: entityID, positionBytes: bytePosition)
        }
    }

    private func receive(_ event: PlaybackVideoEvent) {
        let record: Media?
        if let pending, pending.playIdentity == event.attemptID,
           event.nativeAttempt == nil || event.nativeAttempt != current?.nativeAttempt {
            record = pending
        } else {
            record = current?.playIdentity == event.attemptID ? current : nil
        }
        guard let record, !record.terminatedWithURLExpired else { return }
        let occurrenceID = record.occurrenceID
        record.state.position = event.position
        record.state.duration = event.snapshot.duration ?? 0
        record.memoryBufferedPosition = event.bufferedPosition
        record.state.bufferedPosition = combinedBufferedPosition(record, duration: event.snapshot.duration ?? 0)
        record.state.videoWidth = Int(event.videoSize.width); record.state.videoHeight = Int(event.videoSize.height)
        record.state.canSeek = event.canSeek; record.state.paused = event.snapshot.phase == .paused || !event.wantsPlayback
        record.state.buffering = event.isBuffering || event.snapshot.phase == .preparing || event.snapshot.phase == .buffering
        record.state.failed = event.snapshot.phase == .failed
        record.state.engine = event.engine; record.state.chapters = event.chapters; record.state.tracks = event.tracks
        if let diagnostics = event.diagnostics {
            record.state.diagnostics = diagnostics
        } else if event.kind != .progress {
            record.state.diagnostics = nil
        }
        record.state.videoFPS = event.videoFPS
        record.state.fileSizeBytes = event.fileSizeBytes
        record.state.engineVersion = event.engineVersion
        record.state.rate = playback.effectiveRate; record.state.volume = playback.volume
        record.state.pictureInPictureState = event.pictureInPicture.rawValue
        record.state.pictureInPicture = event.pictureInPicture == .active
        record.state.pictureInPictureAvailable = [.possible, .active].contains(event.pictureInPicture)
        if let entityID = record.cachedEntityID, event.kind == .failed,
           !videoProxy.isRecovering(entityID: entityID),
           event.error == .urlExpired || videoCache.isUpstreamExpired(entityID: entityID) {
            terminateURLExpired(record)
            return
        }
        if let entityID = record.cachedEntityID, event.kind == .ended,
           !videoProxy.isRecovering(entityID: entityID),
           videoCache.isUpstreamExpired(entityID: entityID), !videoCache.isTailCached(entityID: entityID),
           record.state.duration > 0, record.state.position + 2.0 < record.state.duration {
            terminateURLExpired(record)
            return
        }
        if event.kind != .started && (current == nil || current === record) {
            record.receive(.state(record.state))
        }
        if current === record, event.kind == .progress || event.kind == .paused {
            updateCacheWindow(for: record)
        }
        switch event.kind {
        case .preparing, .prepared: break
        case .started:
            outputs[ObjectIdentifier(record)] = record
            record.nativeAttempt = event.nativeAttempt ?? record.nativeAttempt
            current = record; pending = nil; lastAttempt = record.nativeAttempt
            record.cachedEntityID = Self.loopbackEntityID(from: record.state.activeURL ?? URL(fileURLWithPath: "/"))
            updateCacheWindow(for: record)
            record.receive(.state(record.state)); record.receive(.started(occurrenceID: occurrenceID))
        case .progress, .paused: break
        case .stopped:
            if current === record {
                current = nil; lastAttempt = nil
                record.receive(.stopped(occurrenceID: occurrenceID))
            }
        case .externalIntentChanged:
            if current === record {
                record.receive(.externalIntentChanged(occurrenceID: occurrenceID, playing: event.wantsPlayback))
            }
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
            if event.pictureInPicture == .starting || event.pictureInPicture == .active {
                record.model.pictureInPictureDidStart()
            }
            if event.pictureInPicture == .failed {
                record.model.reportMediaControlError(FilmPlaybackError.from(PlaybackVideoError.pictureInPictureFailed))
                #if os(iOS)
                if UIApplication.shared.applicationState == .background {
                    Task { await record.model.applicationDidEnterBackground() }
                }
                #endif
            }
        case .systemOwnerEnded(let reason):
            #if os(iOS)
            if reason == .stopped, UIApplication.shared.applicationState == .background {
                record.receive(.pictureInPictureClosedInBackground(occurrenceID: occurrenceID))
            }
            #endif
            record.receive(.systemOwnerEnded(occurrenceID: occurrenceID))
        }
    }

    func setBackgroundAudioOnly(_ enabled: Bool, sessionID: UUID?) {
        guard sessionID == current?.sessionID || sessionID == pending?.sessionID || current == nil else { return }
        playback.setBackgroundAudioOnly(enabled)
    }

    func clearBackgroundAudioOnlyPolicy() { playback.clearBackgroundAudioOnlyPolicy() }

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
    func setVolume(sessionID: UUID, volume: Double, persist: Bool) {
        guard let record = current, record.sessionID == sessionID, let attempt = lastAttempt,
              playback.setVolume(volume, persist: persist, attempt: attempt) else { return }
        record.state.volume = volume
        record.receive(.state(record.state))
    }

    func persistVolume() { Task { await playback.flushVolumePersistence() } }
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

    public func setShortVideoAspectFit(_ enabled: Bool) {
        guard forcesAspectFit != enabled else { return }
        forcesAspectFit = enabled
        applyEffectiveVideoScale()
    }

    private func setVideoScale(_ scale: FilmVideoScale) {
        preferredVideoScale = scale
        applyEffectiveVideoScale()
    }

    private func applyEffectiveVideoScale() {
        switch effectiveVideoScale { case .fit: surface.aspect = .fit; case .fill: surface.aspect = .fill; case .stretch: surface.aspect = .stretch; case .aspect16x9: surface.aspect = .aspect16x9; case .aspect4x3: surface.aspect = .aspect4x3 }
        for output in stagedWarmOutputs.values { surface.applyGravity(to: output) }
    }
    #endif
    public func close() async throws {
        videoCache.setCoverageObserver(nil)
        playback.isLoopbackEntityExpired = nil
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
                let result = try Self.decode(value)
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

    private static func decode(_ value: RuntimeValue) throws -> [FilmPlaybackSegment] {
        let fields = try value.filmRequiredObject()
        let rows = fields["segments"]?.filmArray ?? []
        var result: [FilmPlaybackSegment] = []
        for row in rows {
            guard let fields = row.filmObject,
                  let rawKind = fields["kind"]?.filmText,
                  let kind = FilmPlaybackSegment.Kind(rawValue: rawKind),
                  let start = fields["start"]?.filmNumber,
                  let end = fields["end"]?.filmNumber,
                  start.isFinite, start >= 0, end.isFinite, end > start else {
                continue
            }
            let segment = FilmPlaybackSegment(kind: kind, start: start, end: end)
            if !result.contains(segment) {
                result.append(segment)
            }
        }
        return result
    }
}
