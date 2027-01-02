import Combine
import Foundation
import MeowContracts
import MeowDebug
import MeowPlayback
import MeowRuntime
#if os(iOS)
import UIKit
#endif

/// High-frequency playback telemetry store (position, buffering, rate, chapters, preferences).
/// Observed exclusively by active video player UI (`FilmPlayerViewController`) so playback
/// ticks never wake browsing or detail pages.
@MainActor
public final class FilmMediaStateStore: ObservableObject {
    enum Change { case presentation, playbackProgress }
    let didChange = PassthroughSubject<Change, Never>()
    @Published public internal(set) var mediaState = FilmMediaState() {
        didSet {
            guard oldValue != mediaState else { return }
            var presentation = oldValue
            presentation.position = mediaState.position
            presentation.bufferedPosition = mediaState.bufferedPosition
            // Live diagnostic counters are consumed by the info panel, not the controls.
            presentation.diagnostics = mediaState.diagnostics
            let progressOnly = presentation == mediaState && oldValue.decodedQuality == mediaState.decodedQuality &&
                oldValue.diagnostics?.lastErrorCode == mediaState.diagnostics?.lastErrorCode
            didChange.send(progressOnly ? .playbackProgress : .presentation)
        }
    }
    @Published public internal(set) var nativeStatus: FilmPlaybackStatus? {
        didSet { didChange.send(.presentation) }
    }

    public init() {}

    func notifyChange() {
        objectWillChange.send()
        didChange.send(.presentation)
    }
}

public struct FilmSwitchUndoContext: Equatable, Sendable {
    let previousCandidateID: String
    let switchedOccurrenceID: String
    let fallbackPosition: Double
}

public enum FilmSwitchFeedbackState: Equatable, Sendable {
    case none
    case searching
    case failed(message: String)
    case succeeded(undo: FilmSwitchUndoContext)
}

public enum FilmPlaybackStatus: Equatable {
    case idle, loading, searching, preparing, buffering, playing, paused, ended, unavailable, failed
    public var title: String? {
        switch self {
        case .idle: nil
        case .loading: "加载中"
        case .searching: "匹配片源"
        case .preparing: "准备中"
        case .buffering: "缓冲中"
        case .playing: "播放中"
        case .paused: "已暂停"
        case .ended: "播放结束"
        case .unavailable: "暂无可用视频源"
        case .failed: "播放失败"
        }
    }
    public var busy: Bool { self == .loading || self == .searching || self == .preparing || self == .buffering }
}

/// Node owns keyword sessions, smart list, matching, freshness, and persistent playback facts.
/// This owner holds one observation and one admitted native preparation at a time.
enum FilmFastStartPhase {
    case pending
    case standby(FilmPlayResolution)
    case offlineComplete

    var isPending: Bool {
        if case .pending = self { return true }
        return false
    }

    var isOfflineComplete: Bool {
        if case .offlineComplete = self { return true }
        return false
    }

    var standbyResolution: FilmPlayResolution? {
        if case .standby(let resolution) = self { return resolution }
        return nil
    }
}

struct FilmFastStartState {
    let entityID: String
    let fastStartOccurrenceID: String
    let cached: FastStartCacheCandidate
    let sessionID: UUID
    let mode: String
    let canAutoSwitch: Bool
    var phase: FilmFastStartPhase
    var downloadTriggered: Bool
    var activeResolution: FilmPlayResolution?
    var pendingDisplayURL: URL?
    var pendingEntity: FilmVideoDiskCache.Entity?
    var pendingRefreshInput: PlaybackVideoInput?
    var needsSameEntityAdoptOnCommit: Bool
    var pendingDifferentEntity: (resolved: FilmPlayResolution, identified: FilmVideoDiskCache.Entity, address: FilmPlayAddress)?
    var pendingNonCached: (resolved: FilmPlayResolution, payload: FilmPlayPayload)?

    var hasDeferredResolution: Bool {
        needsSameEntityAdoptOnCommit || pendingDifferentEntity != nil || pendingNonCached != nil
    }
}

@MainActor
public final class FilmPlaybackModel: ObservableObject {
    private struct PrewarmTarget: Equatable {
        let sessionID: UUID
        let targetID: String
        let mode: String
        let selectedItemID: String?
        let season: Int?
        let episode: Int?
        let globalEpisode: Int?
        let sourceID: String?
        let lineID: String?

        static func from(_ snapshot: FilmPlaybackSnapshot) -> Self {
            let selectedItem = snapshot.directory.items.first(where: \.active)
            return Self(sessionID: snapshot.sessionID, targetID: snapshot.targetID, mode: snapshot.player.mode,
                        selectedItemID: selectedItem?.id,
                        season: selectedItem?.season ?? snapshot.directory.selectedSeason,
                        episode: selectedItem?.episode, globalEpisode: selectedItem?.globalEpisode,
                        sourceID: snapshot.sourceMenu.selectedID, lineID: snapshot.lineMenu.selectedID)
        }
    }
    private struct CommittedRecoveryContext {
        let original: FilmPlayResolution
        let position: Double
        let paused: Bool
        let runtimeRebind: Bool
        let triggerCode: String?
    }

    /// High-frequency playback telemetry store (only observed by `FilmPlayerViewController`).
    public let mediaStore = FilmMediaStateStore()
    @Published public private(set) var snapshot: FilmPlaybackSnapshot?
    @Published public internal(set) var presentation: FilmPlaybackSnapshot?
    @Published public private(set) var opening = false
    @Published public private(set) var desiredPlaying = false
    @Published public internal(set) var errorState = FilmPlaybackErrorState()
    @Published public private(set) var presentationStatus: FilmPlaybackStatus?
    @Published public private(set) var switchFeedback: FilmSwitchFeedbackState = .none
    @Published public private(set) var switchingEngine: PlaybackVideoEngine?
    @Published public var requestedShortVideoMode: Bool = false
    var userInitiatedPlayback = false
    func reportsUserProgress(userInitiated: Bool) -> Bool {
        userInitiated && !runtimeClosed && liveResolution != nil && liveResolution?.sessionID == allocatedSessionID
    }
    var reportsUserProgress: Bool { reportsUserProgress(userInitiated: userInitiatedPlayback) }
    public var activeDisplayItem: FilmDirectoryItem? {
        guard let items = presentation?.directory.items else { return nil }
        return items.first(where: \.active) ?? items.first
    }
    var suspended = false
    var acknowledgedErrorTokens: Set<String> = []
    public internal(set) var mediaState: FilmMediaState {
        get { mediaStore.mediaState }
        set {
            let oldValue = mediaStore.mediaState
            mediaStore.mediaState = newValue
            if let heldRate, heldRate.identity != controlIdentity || oldValue.engine != newValue.engine {
                cancelTemporaryRate()
            }
            updateChapters()
        }
    }
    var nativeStatus: FilmPlaybackStatus? {
        get { mediaStore.nativeStatus }
        set {
            let coarse = newValue == .buffering ? presentationStatus : newValue
            setNativeStatus(newValue, coarsePresentation: coarse)
        }
    }
    func setNativeStatus(_ status: FilmPlaybackStatus?, coarsePresentation: FilmPlaybackStatus?) {
        if mediaStore.nativeStatus != status {
            mediaStore.nativeStatus = status
        }
        if presentationStatus != coarsePresentation {
            presentationStatus = coarsePresentation
        }
    }

    private func isSilentRuntimeRecoveryError(_ error: Error) -> Bool {
        ["SESSION_NOT_FOUND", "OBSERVATION_CLOSED"].contains(FilmPlaybackError.from(error).code)
    }

    public var playbackStatus: FilmPlaybackStatus {
        if let nativeStatus { return nativeStatus }
        if restorePresentation != nil { return .idle }
        if snapshot?.noSources == true { return snapshot?.sourcesPending == true ? .idle : .unavailable }
        switch executionStage {
        case "loading", "cached", "history", "manual": return .loading
        case "searching": return .searching
        case "resolving", "pending": return .preparing
        case "ended": return .ended
        case "unavailable": return .unavailable
        case "error": return .failed
        default: return .idle
        }
    }

    public var canControlPlayback: Bool { controlIdentity != nil }

    func playbackInputs(for payload: FilmPlayPayload, routeKey: Optional<String>, probeMeta: RuntimeObject?, resolution: FilmPlayResolution? = nil, activateWindow: Bool = false, allowReuseActiveEntity: Bool = false) async throws -> [FilmPreparedVideoInput] {
        guard let routeKey, let probeMeta, probeMeta["acceptRanges"] == .bool(true) else { return payload.preparedInputs }
        guard let sessionID = allocatedSessionID else { throw FilmPlaybackError(code: "STALE_SESSION") }
        guard videoCache.isEnabledSnapshot else { return payload.preparedInputs }
        var result: [FilmPreparedVideoInput] = []
        result.reserveCapacity(payload.preparedInputs.count)
        var identifiedPrimary = false
        for prepared in payload.preparedInputs {
            let input = prepared.input
            guard !identifiedPrimary, input.format != .hls, input.format != .dash,
                  input.url.scheme == "http" || input.url.scheme == "https" else {
                result.append(prepared)
                continue
            }
            identifiedPrimary = true
            let entity = try await videoCache.identify(input.url, headers: input.requestContext.headers)
            _ = try await transport.call("play.resolve", parameters: .object([
                "sessionId": .string(sessionID.uuidString.lowercased()),
                "action": .string("route.identity"), "routeKey": .string(routeKey),
                "entityId": .string(entity.id), "probeMeta": .object(probeMeta),
            ]))
            try Task.checkCancellation()
            let localURL: URL
            let isCurrentActiveEntity = allowReuseActiveEntity && activeVideoCacheEntityID == entity.id
                && media.activeVideoCacheEntityID(for: self) == entity.id
            if !activateWindow || isCurrentActiveEntity {
                localURL = try await videoProxy.open(entity, upstream: input.url, headers: input.requestContext.headers)
                try await videoCache.bind(routeKey: routeKey, to: entity)
            } else {
                localURL = try await videoProxy.bind(routeKey: routeKey, entity: entity, upstream: input.url,
                                                     headers: input.requestContext.headers)
                if Task.isCancelled {
                    Task { [videoCache] in try? await videoCache.endPlayback(entityID: entity.id) }
                    throw CancellationError()
                }
                activeVideoCacheEntityID = entity.id
            }
            if let resolution {
                try await upsertEpisodeBinding(resolution: resolution, entity: entity, routeKey: routeKey, displayURL: prepared.displayURL)
            }
            videoProxy.setUpstreamUnrecoverableHandler(entityID: entity.id) { [weak self] failedEntityID in
                guard let self else { return false }
                return await self.recoverUpstreamExpiry(entityID: failedEntityID)
            }
            result.append(FilmPreparedVideoInput(input: try PlaybackVideoInput(resourceID: input.resourceID, url: localURL, title: input.title,
                format: input.format == .automatic ? .progressive : input.format,
                startPosition: input.startPosition, decryption: input.decryption,
                requestContext: input.requestContext), displayURL: prepared.displayURL))
        }
        return result
    }

    struct ShortVideoNeighborChromeSnapshot: Equatable {
        let available: Bool
        let title: String
        let position: Double
        let duration: Double
        let hasReadyWarmSlot: Bool
    }

    struct ShortVideoPreloadInput {
        let prepared: FilmPreparedVideoInput
        let cacheTarget: (entity: FilmVideoDiskCache.Entity, sourceURL: URL, sourceHeaders: [String: String])?
    }

    private func shortVideoActiveDirectoryIndex(in snap: FilmPlaybackSnapshot) -> Int? {
        let items = snap.directory.items
        if let active = items.firstIndex(where: \.active) { return active }
        let current = liveResolution?.snapshot.current ?? snap.current
        return current.flatMap { cur in
            items.firstIndex { item in
                if let ep = cur.episode, let itemEp = item.episode, ep == itemEp {
                    return cur.season == nil || item.season == nil || cur.season == item.season
                }
                return !cur.candidateID.isEmpty && item.candidateID == cur.candidateID
            }
        }
    }

    func canSwipeShortVideo(direction: Int) -> Bool {
        guard direction == -1 || direction == 1, let snap = snapshot ?? presentation else { return false }
        if let pending = shortVideoPendingTargetIndex, !snap.directory.items.isEmpty {
            return snap.directory.items.indices.contains(pending + direction)
        }
        return direction > 0 ? snap.player.canNext : snap.player.canPrevious
    }

    private func resetShortVideoStepTracking() {
        shortVideoPendingTargetIndex = nil
        shortVideoDispatchedStepIndex = nil
    }

    static func shortVideoEpisodeOrder(globalEpisode: Int?, season: Int?, episode: Int?, fallbackIndex: Int?) -> Int {
        if let global = globalEpisode, global > 0 { return global }
        if let season, season > 1, let episode, episode > 0 { return (season - 1) * 10_000 + episode }
        if let episode, episode > 0 { return episode }
        if let fallbackIndex, fallbackIndex >= 0 { return fallbackIndex + 1 }
        return 1
    }

    func shortVideoEpisodeOrder(for snapshot: FilmPlaybackSnapshot?, current: FilmPlayerCurrent?) -> Int {
        let items = snapshot?.directory.items ?? []
        let activeIndex = items.firstIndex(where: \.active) ?? current.flatMap { cur in
            items.firstIndex { item in
                if let ep = cur.episode, let itemEp = item.episode, ep == itemEp {
                    return cur.season == nil || item.season == nil || cur.season == item.season
                }
                return !cur.candidateID.isEmpty && item.candidateID == cur.candidateID
            }
        }
        return Self.shortVideoEpisodeOrder(
            globalEpisode: current?.globalEpisode,
            season: current?.season ?? snapshot?.player.activeSeason ?? snapshot?.directory.selectedSeason,
            episode: current?.episode ?? snapshot?.player.activeEpisode,
            fallbackIndex: activeIndex
        )
    }

    func shortVideoNeighborEpisodeOrder(direction: Int) -> Int? {
        guard direction == -1 || direction == 1, let snap = snapshot ?? presentation else { return nil }
        let items = snap.directory.items
        let current = liveResolution?.snapshot.current ?? snap.current
        let activeIndex = items.firstIndex(where: \.active) ?? current.flatMap { cur in
            items.firstIndex { item in
                if let ep = cur.episode, let itemEp = item.episode, ep == itemEp {
                    return cur.season == nil || item.season == nil || cur.season == item.season
                }
                return !cur.candidateID.isEmpty && item.candidateID == cur.candidateID
            }
        }
        if let activeIndex {
            let targetIndex = activeIndex + direction
            if items.indices.contains(targetIndex) {
                let item = items[targetIndex]
                return Self.shortVideoEpisodeOrder(
                    globalEpisode: item.globalEpisode,
                    season: item.season ?? snap.directory.selectedSeason,
                    episode: item.episode,
                    fallbackIndex: targetIndex
                )
            }
        }
        return max(1, shortVideoEpisodeOrder(for: snap, current: current) + direction)
    }

    func savedShortVideoPausedRecord(sessionID: UUID, direction: Int?, episodeOrder: Int?) -> (position: Double, duration: Double)? {
        guard snapshot?.player.shortVideo == true else { return nil }
        if let direction,
           let slot = isPromotingHotShortVideoTarget
               ? shortVideoPreloadCoordinator?.warmSlot(offset: direction)
               : shortVideoWarmSlot(offset: direction),
           let progress = media.warmSlotProgress(slot),
           progress.position.isFinite, progress.position > 0.5,
           progress.duration <= 0 || progress.position < progress.duration - 1.5 {
            return progress
        }
        if let episodeOrder,
           let saved = videoCache.shortVideoPausedPosition(sessionID: sessionID, episodeOrder: episodeOrder),
           saved.positionSec.isFinite, saved.positionSec > 0.5,
           saved.durationSec <= 0 || saved.positionSec < saved.durationSec - 1.5 {
            return (saved.positionSec, saved.durationSec.isFinite && saved.durationSec > 0 ? saved.durationSec : 0)
        }
        return nil
    }

    func savedShortVideoPosition(sessionID: UUID, direction: Int?, episodeOrder: Int?) -> Double? {
        savedShortVideoPausedRecord(sessionID: sessionID, direction: direction, episodeOrder: episodeOrder)?.position
    }

    func shortVideoNeighborChrome(direction: Int) -> ShortVideoNeighborChromeSnapshot {
        guard direction == -1 || direction == 1, let snap = snapshot ?? presentation else {
            return ShortVideoNeighborChromeSnapshot(available: false, title: "", position: 0, duration: 0, hasReadyWarmSlot: false)
        }
        let items = snap.directory.items
        let current = liveResolution?.snapshot.current ?? snap.current
        let baseIndex = shortVideoPendingTargetIndex ?? shortVideoActiveDirectoryIndex(in: snap)
        let targetIndex = baseIndex.map { $0 + direction }
        let available: Bool = if shortVideoPendingTargetIndex != nil, !items.isEmpty {
            targetIndex.map { items.indices.contains($0) } ?? false
        } else {
            direction > 0 ? snap.player.canNext : snap.player.canPrevious
        }
        guard available else {
            return ShortVideoNeighborChromeSnapshot(available: false, title: "", position: 0, duration: 0, hasReadyWarmSlot: false)
        }
        let targetItem = targetIndex.flatMap { items.indices.contains($0) ? items[$0] : nil }
        let title: String
        if snap.work.kind == .movie {
            title = ""
        } else if let ep = targetItem?.episode, ep > 0 {
            title = "第\(ep)集"
        } else if let label = targetItem?.numberLabel, !label.isEmpty {
            title = label
        } else if let itemTitle = targetItem?.title, !itemTitle.isEmpty {
            title = itemTitle
        } else if let currentEp = snap.player.activeEpisode ?? current?.episode, currentEp > 0 {
            title = "第\(max(1, currentEp + direction))集"
        } else {
            title = ""
        }
        let slot = shortVideoWarmSlot(offset: direction)
        let ready = slot?.isReady == true
        let targetOrder: Int? = if let targetIndex, let targetItem {
            Self.shortVideoEpisodeOrder(
                globalEpisode: targetItem.globalEpisode,
                season: targetItem.season ?? snap.directory.selectedSeason,
                episode: targetItem.episode,
                fallbackIndex: targetIndex
            )
        } else if shortVideoPendingTargetIndex == nil {
            shortVideoNeighborEpisodeOrder(direction: direction)
        } else {
            nil
        }
        let sessionID = allocatedSessionID ?? snap.sessionID
        let position: Double
        let duration: Double
        if let slot, let progress = media.warmSlotProgress(slot), progress.position > 0 || progress.duration > 0 {
            position = progress.position
            duration = progress.duration
        } else if let targetOrder, let saved = videoCache.shortVideoPausedPosition(sessionID: sessionID, episodeOrder: targetOrder) {
            position = saved.positionSec.isFinite && saved.positionSec > 0 ? saved.positionSec : 0
            duration = saved.durationSec.isFinite && saved.durationSec > 0 ? saved.durationSec : 0
        } else {
            position = 0
            duration = (slot?.duration).flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? 0
        }
        return ShortVideoNeighborChromeSnapshot(available: true, title: title, position: position, duration: duration, hasReadyWarmSlot: ready)
    }

    private static func safeNonLoopbackDisplayURL(_ url: URL) -> URL? {
        guard !FilmPlaybackMedia.isLocalCENCURL(url),
              FilmPlaybackMedia.loopbackEntityID(from: url) == nil else { return nil }
        return url
    }

    func findFullyCachedShortVideoNeighbor(direction: Int) async throws -> (entity: FilmVideoDiskCache.Entity, binding: EpisodeCacheBinding, input: FilmPreparedVideoInput)? {
        guard direction == -1 || direction == 1, let snapshot,
              snapshot.player.shortVideo,
              !(snapshot.current == nil && snapshot.player.history?.hasSourceBinding == false),
              let activeIndex = snapshot.directory.items.firstIndex(where: \.active) else { return nil }
        let targetIndex = activeIndex + direction
        guard snapshot.directory.items.indices.contains(targetIndex) else { return nil }
        let item = snapshot.directory.items[targetIndex]
        let kind = snapshot.work.kind == .movie ? "movie" : "tv"
        let targetID = snapshot.work.targetID.hasPrefix("work:") ? snapshot.work.targetID : snapshot.targetID
        let directCandidateID = snapshot.player.mode == "direct" ? item.candidateID : nil
        guard let cached = try await videoCache.findFullyCachedEpisodeEntity(
            targetID: targetID, contentKind: kind, season: item.season, episode: item.episode,
            globalEpisode: item.globalEpisode, directCandidateID: directCandidateID,
            maxBytes: 200 * 1024 * 1024
        ) else { return nil }
        guard cached.0.id != activeVideoCacheEntityID,
              cached.0.id != media.activeVideoCacheEntityID(for: self) else { return nil }
        let currentOrder = shortVideoEpisodeOrder(for: snapshot, current: snapshot.current)
        let targetOrder = Self.shortVideoEpisodeOrder(
            globalEpisode: item.globalEpisode,
            season: item.season,
            episode: item.episode,
            fallbackIndex: max(0, currentOrder + direction - 1)
        )
        let savedRecord = videoCache.shortVideoPausedPosition(sessionID: snapshot.sessionID, episodeOrder: targetOrder)
        let savedPosition: Double = {
            guard let savedRecord, savedRecord.positionSec.isFinite, savedRecord.positionSec > 0.5,
                  savedRecord.durationSec <= 0 || savedRecord.positionSec < savedRecord.durationSec - 1.5 else { return 0 }
            return savedRecord.positionSec
        }()
        let startPositionBytes: Int64 = {
            guard savedPosition > 0, let savedDur = savedRecord?.durationSec, savedDur.isFinite, savedDur > 0,
                  cached.0.totalBytes > 0 else { return 0 }
            let ratio = min(1.0, max(0.0, savedPosition / savedDur))
            return min(cached.0.totalBytes - 1, max(0, Int64(floor(ratio * Double(cached.0.totalBytes)))))
        }()
        let localURL = try await videoProxy.openPending(cached.0, completeToTail: true,
            startPositionBytes: startPositionBytes,
            onStandbyActivationNeeded: { [weak self] entityID in
                guard let self else { return false }
                return await self.handleStandbyActivationNeeded(entityID: entityID)
            },
            onUpstreamUnrecoverable: { [weak self] entityID in
                guard let self else { return false }
                return await self.recoverUpstreamExpiry(entityID: entityID)
            })
        let input = try PlaybackVideoInput(resourceID: "short-video-local:\(cached.0.id)", url: localURL,
            title: item.title.isEmpty ? snapshot.work.title : item.title, format: .progressive,
            startPosition: savedPosition, decryption: nil, requestContext: try PlaybackVideoRequestContext(headers: [:]))
        let prepared = FilmPreparedVideoInput(input: input,
            displayURL: URL(string: cached.1.displayURL) ?? localURL)
        await videoCache.registerShortVideoEntity(sessionID: snapshot.sessionID.uuidString.lowercased(), entityID: cached.0.id,
            season: cached.1.season, episode: cached.1.episode, globalEpisode: cached.1.globalEpisode,
            fallbackEpisodeOrder: targetOrder, isCurrent: false)
        return (cached.0, cached.1, prepared)
    }

    func prepareShortVideoPreloadInputs(_ payload: FilmPlayPayload, neighbor: FilmPrefetchedNeighbor) async throws -> [ShortVideoPreloadInput] {
        let routeKey = neighbor.routeKey ?? ""
        if neighbor.probeMeta != nil {
            let prepared = try await playbackInputs(for: payload, routeKey: neighbor.routeKey, probeMeta: neighbor.probeMeta)
            var result: [ShortVideoPreloadInput] = []
            result.reserveCapacity(prepared.count)
            var registeredEntityIDs: Set<String> = []
            for (index, item) in prepared.enumerated() {
                var target: (entity: FilmVideoDiskCache.Entity, sourceURL: URL, sourceHeaders: [String: String])?
                if let entityID = FilmPlaybackMedia.loopbackEntityID(from: item.input.url) {
                    let entity: FilmVideoDiskCache.Entity?
                    if let cached = videoProxy.entity(forEntityID: entityID) {
                        entity = cached
                    } else if !routeKey.isEmpty {
                        entity = try await videoCache.entity(forRouteKey: routeKey)
                    } else {
                        entity = nil
                    }
                    if let entity {
                        if registeredEntityIDs.insert(entity.id).inserted {
                            try await registerShortVideoPreloadEntity(entity, neighbor: neighbor, routeKey: routeKey,
                                displayURL: Self.safeNonLoopbackDisplayURL(item.displayURL) ?? item.displayURL)
                        }
                        if payload.preparedInputs.indices.contains(index) {
                            let source = payload.preparedInputs[index].input
                            if source.url.scheme == "http" || source.url.scheme == "https" {
                                target = (entity, source.url, source.requestContext.headers)
                            }
                        }
                    }
                }
                result.append(ShortVideoPreloadInput(prepared: item, cacheTarget: target))
            }
            return result
        }
        guard videoCache.isEnabledSnapshot,
              let snapshot, snapshot.current != nil else {
            return payload.preparedInputs.map { ShortVideoPreloadInput(prepared: $0, cacheTarget: nil) }
        }
        let targetID = snapshot.work.targetID.hasPrefix("work:") ? snapshot.work.targetID : snapshot.targetID
        guard targetID.hasPrefix("work:") else {
            return payload.preparedInputs.map { ShortVideoPreloadInput(prepared: $0, cacheTarget: nil) }
        }
        var result: [ShortVideoPreloadInput] = []
        result.reserveCapacity(payload.preparedInputs.count)
        var identifiedPrimary = false
        for prepared in payload.preparedInputs {
            let input = prepared.input
            let localCENC = FilmPlaybackMedia.isLocalCENCURL(input.url)
            guard !identifiedPrimary,
                  input.url.scheme == "http" || input.url.scheme == "https" || localCENC,
                  input.format != .hls, input.format != .dash, input.decryption == nil else {
                result.append(ShortVideoPreloadInput(prepared: prepared, cacheTarget: nil))
                continue
            }
            identifiedPrimary = true
            let entity = try await videoCache.identify(input.url, headers: input.requestContext.headers)
            let localURL = try await videoProxy.open(entity, upstream: input.url, headers: input.requestContext.headers)
            if !routeKey.isEmpty {
                try await videoCache.bind(routeKey: routeKey, to: entity)
            }
            try await registerShortVideoPreloadEntity(entity, neighbor: neighbor, routeKey: routeKey,
                displayURL: Self.safeNonLoopbackDisplayURL(prepared.displayURL) ?? prepared.displayURL)
            let cachedPrepared = FilmPreparedVideoInput(input: try PlaybackVideoInput(resourceID: input.resourceID, url: localURL,
                title: input.title, format: input.format == .automatic ? .progressive : input.format,
                startPosition: input.startPosition, decryption: input.decryption, requestContext: input.requestContext),
                displayURL: prepared.displayURL)
            result.append(ShortVideoPreloadInput(
                prepared: cachedPrepared,
                cacheTarget: (entity, input.url, input.requestContext.headers)
            ))
        }
        return result
    }

    private func registerShortVideoPreloadEntity(_ entity: FilmVideoDiskCache.Entity,
                                                  neighbor: FilmPrefetchedNeighbor,
                                                  routeKey: String, displayURL: URL) async throws {
        guard let snapshot else { return }
        let targetID = snapshot.work.targetID.hasPrefix("work:") ? snapshot.work.targetID : snapshot.targetID
        guard targetID.hasPrefix("work:") else { return }
        let kind = snapshot.work.kind == .movie ? "movie" : "tv"
        let season = kind == "movie" ? 0 : neighbor.season ?? 0
        let episode = kind == "movie" ? 0 : neighbor.episode ?? 0
        let scope = neighbor.mode == "direct" ? "direct:\(neighbor.candidateID)"
            : kind == "movie" ? "movie" : "tv:s\(season):e\(episode)"
        let sourceKey = neighbor.sourceInfo["sourceKey"]?.filmText ?? ""
        let fallback = snapshot.directory.items.firstIndex(where: \.active).map { $0 + neighbor.direction + 1 }
            ?? max(1, neighbor.direction + 1)
        try await videoCache.upsertEpisodeEntity(EpisodeCacheBinding(
            targetID: targetID, episodeScope: scope, entityID: entity.id, contentKind: kind,
            season: season, episode: episode, globalEpisode: neighbor.globalEpisode ?? 0,
            candidateID: neighbor.candidateID, routeKey: routeKey,
            qualityKey: FilmResourceQuality.normalizedKey(from: snapshot.player.activeQuality),
            panProvider: neighbor.sourceInfo["provider"]?.filmText ?? snapshot.player.activePan,
            sourceKey: sourceKey, sourceLabel: neighbor.sourceInfo["sourceLabel"]?.filmText ?? "",
            siteLabel: neighbor.sourceInfo["siteLabel"]?.filmText ?? "", lineLabel: neighbor.sourceInfo["lineLabel"]?.filmText ?? "",
            filePath: neighbor.sourceInfo["path"]?.filmText ?? "", fileName: neighbor.sourceInfo["fileName"]?.filmText ?? "",
            displayURL: displayURL.absoluteString, durationSec: 0
        ), entity: entity)
        await videoCache.registerShortVideoEntity(sessionID: neighbor.sessionID.uuidString.lowercased(), entityID: entity.id,
            season: season, episode: episode, globalEpisode: neighbor.globalEpisode ?? 0,
            fallbackEpisodeOrder: max(1, fallback), isCurrent: false)
    }

    private func upsertEpisodeBinding(resolution: FilmPlayResolution, entity: FilmVideoDiskCache.Entity,
                                      routeKey: String?, displayURL: URL,
                                      replacedEntityID: String? = nil) async throws {
        guard let current = resolution.snapshot.current else { return }
        let targetID = resolution.snapshot.work.targetID.hasPrefix("work:")
            ? resolution.snapshot.work.targetID : resolution.snapshot.targetID
        guard targetID.hasPrefix("work:") else { return }
        let kind = resolution.snapshot.work.kind == .movie ? "movie" : "tv"
        let season = kind == "movie" ? 0 : (current.season ?? 0)
        let episode = kind == "movie" ? 0 : (current.episode ?? 0)
        let scope = resolution.mode == "direct" ? "direct:\(current.candidateID)"
            : kind == "movie" ? "movie" : "tv:s\(season):e\(episode)"
        let sourceKey = resolution.sourceInfo["sourceKey"]?.filmText ?? ""
        let qualityKey: String = {
            let fromActive = FilmResourceQuality.normalizedKey(from: resolution.snapshot.player.activeQuality)
            if !fromActive.isEmpty { return fromActive }
            let fromCurrent = FilmResourceQuality.normalizedKey(from: current.quality)
            if !fromCurrent.isEmpty { return fromCurrent }
            return resolution.snapshot.player.activeQuality
        }()
        let durationSec = current.duration > 0 ? current.duration : (mediaState.duration.isFinite && mediaState.duration > 0 ? mediaState.duration : 0)
        try await videoCache.upsertEpisodeEntity(EpisodeCacheBinding(
            targetID: targetID, episodeScope: scope, entityID: entity.id,
            contentKind: kind, season: season, episode: episode, globalEpisode: current.globalEpisode ?? 0,
            candidateID: current.candidateID, routeKey: routeKey ?? resolution.routeKey ?? "", qualityKey: qualityKey,
            panProvider: current.provider ?? resolution.snapshot.player.activePan,
            sourceKey: sourceKey, sourceLabel: current.sourceLabel,
            siteLabel: current.siteLabel ?? "", lineLabel: current.lineLabel ?? "",
            filePath: current.path ?? "", fileName: current.fileName ?? "",
            displayURL: displayURL.absoluteString, durationSec: durationSec
        ), entity: entity)
        if resolution.snapshot.player.shortVideo {
            let fallback = resolution.snapshot.directory.items.firstIndex(where: \.active).map { $0 + 1 } ?? 1
            await videoCache.registerShortVideoEntity(sessionID: resolution.sessionID.uuidString.lowercased(), entityID: entity.id,
                season: season, episode: episode, globalEpisode: current.globalEpisode ?? 0, fallbackEpisodeOrder: fallback,
                swipeDirection: shortVideoPreloadCoordinator?.lastSwipeDirection ?? 0, isCurrent: true,
                replacedEntityID: replacedEntityID)
        }
    }

    private func cancelFastStart(cancelWaiters: Bool = true) {
        fastStartTask?.cancel()
        fastStartTask = nil
        let previous = fastStartState
        fastStartState = nil
        progressReporter.fastStartFallbackMeta = nil
        if cancelWaiters, let entityID = previous?.entityID {
            Task { [videoCache, videoProxy] in
                await videoCache.cancelPendingWaiters(entityID: entityID)
                videoProxy.setUpstreamUnrecoverableHandler(entityID: entityID, handler: nil)
            }
        }
    }

    private func cancelExpiryRecovery() {
        expiryRecoveryTask?.cancel()
        expiryRecoveryTask = nil
        expiryRecoveryEntityID = nil
    }

    private func clearActiveVideoCacheEntity() {
        cancelFastStart(cancelWaiters: false)
        cancelExpiryRecovery()
        failedExpiryRecoveryOccurrenceID = nil
        guard let previous = activeVideoCacheEntityID else { return }
        activeVideoCacheEntityID = nil
        Task { [videoCache, videoProxy] in
            videoProxy.setUpstreamUnrecoverableHandler(entityID: previous, handler: nil)
            await videoCache.cancelPendingWaiters(entityID: previous)
            try? await videoCache.endPlayback(entityID: previous)
        }
    }

    public var hasInFlightOrActivePlayback: Bool {
        canControlPlayback || (!runtimeClosed && (committingResolution != nil || playbackTask != nil || playbackStatus.busy))
    }

    var isSilentlyRecoveringPresentation: Bool {
        guard !closed, observationError == nil, actionError == nil,
              let presentation, !presentation.noSources else { return false }
        return recoveryTask != nil || foregroundCheck != nil || reopeningTask != nil ||
            openingTask != nil || restoringRead || runtimeClosed
    }

    public var canStartPlayback: Bool {
        if isSilentlyRecoveringPresentation { return true }
        guard executionStage != nil, !restoringRead else { return false }
        return !(snapshot?.noSources == true && snapshot?.sourcesPending != true)
    }

    public var canSelectFromPresentation: Bool {
        guard let presentation, !presentation.directory.loading, presentation.directory.error == nil else { return false }
        guard !(presentation.noSources && !presentation.sourcesPending) else { return false }
        return (executionStage != nil && !restoringRead) || isSilentlyRecoveringPresentation
    }

    public var canRetryMedia: Bool {
        executionStage != nil && snapshot?.player.canRetry == true
    }

    public var directoryHasNoVideoSource: Bool {
        presentation?.noSources == true
    }

    public var playerPreferences: FilmPlayerPreferences { preferencesStore.preferences }
    public var actualEngine: PlaybackVideoEngine { mediaState.engine }
    public var availableRates: [Double] {
        [0.5, 0.75] + FilmPlayerPreferences.defaultRates(for: actualEngine)
    }
    public var skipSegment: FilmPlaybackSegment? {
        guard controlIdentity != nil else { return nil }
        return chapterModel.segments.first { mediaState.position >= $0.start && mediaState.position < $0.end }
    }
    public var sessionID: UUID? { allocatedSessionID }
    var fastStartState: FilmFastStartState?
    var fastStartTask: Task<Void, Never>?
    private var expiryRecoveryTask: Task<Bool, Never>?
    private var expiryRecoveryEntityID: String?
    private var failedExpiryRecoveryOccurrenceID: String?
    public internal(set) var liveResolution: FilmPlayResolution?
    var committingResolution: FilmPlayResolution?
    public var hasPlayableResolution: Bool { executionStage != nil && snapshot?.noSources != true && (liveResolution != nil || snapshot?.current != nil) }
    var restoringRead: Bool { restorePresentation != nil }
    public var executionStage: String? {
        guard !closed, !runtimeClosed, observationError == nil else { return nil }
        if restorePresentation != nil { return nil }
        return snapshot?.stage
    }
    public var isReleased: Bool { released && mediaStopped }
    public var canLeave: Bool {
        (isReleased || runtimeClosed && closeDrained) && media.isLocallyDrained(for: self)
    }

    let transport: FilmPlaybackTransport
    let makeRequest: @Sendable () async throws -> FilmPlaybackRequest
    let videoCache: FilmVideoDiskCache
    let videoProxy: FilmVideoLoopbackProxy
    private var activeVideoCacheEntityID: String?
    let searchContext: FilmSearchContext?
    var restorePresentation: FilmPlaybackSnapshot?
    let media: FilmPlaybackMedia
    private weak var panAccounts: PanAccountsModel?
    let preferencesStore: FilmPlayerPreferencesStore
    let playbackPreferences: FilmPlaybackSettingsModel?
    let chapterModel: FilmPlaybackChapterModel
    private var preferencesObservation: AnyCancellable?
    private var chaptersObservation: AnyCancellable?
    private var chapterErrorObservation: AnyCancellable?
    private var playbackPreferencesObservation: AnyCancellable?
    private var playbackPreferencesLoad: Task<Void, Never>?
    var hasCommittedMedia = false
    var heldRate: (token: UUID, identity: FilmPlayerControlIdentity)?
    var allocatedSessionID: UUID?
    var openingTask: Task<Void, Never>?
    var observationTask: Task<Void, Never>?
    private var singleStreamReconnectPending = false
    var runtimeClosureTask: Task<Void, Never>?
    var runtimeAvailabilityTask: Task<Void, Never>?
    var runtimeClosed = false
    var isRestoringPictureInPictureUI = false
    private var foregroundCheck: Task<Void, Never>?
    @Published public private(set) var isBackgroundAudioOnlyActive = false
    var backgroundPaused = false
    var needsRecoveryOnResume = false
    var pendingPausedSeekPosition: Double?
    var recoveryTask: Task<Void, Never>?
    var retainedMediaReleaseTask: Task<Void, Never>?
    var presentationOwners = Set<UUID>()
    var closingTask: Task<Void, Never>?
    var reopeningTask: Task<Void, Never>?
    var closed = false
    var retained = false
    #if os(iOS)
    private var backgroundTransitionTask: UIBackgroundTaskIdentifier = .invalid
    #endif
    var released = false
    var hasSessionBeenOpened = false
    private var prewarmedResolution: (target: PrewarmTarget, resolution: FilmPlayResolution, resolvedAt: ContinuousClock.Instant)?
    private var prewarmTask: (target: PrewarmTarget, task: Task<FilmPlayResolution, Error>)?
    private var initialPrewarmConsumedSessionID: UUID?
    private var switchFeedbackDismissTask: Task<Void, Never>?
    private var pendingSwitchCancel: (previousCandidateID: String, previousOccurrenceID: String, fallbackPosition: Double)?
    private var lastCommittedInputs: (occurrenceID: String, candidateID: String, inputs: [FilmPreparedVideoInput])?
    var playbackTask: Task<FilmPlaybackSnapshot, Error>?
    private var activeEngineSwitchTask: Task<FilmPlaybackSnapshot, Error>?
    var isChangingPlaybackTarget = false
    internal private(set) var isPromotingHotShortVideoTarget = false
    var pendingOpenActionTask: Task<Void, Never>? {
        didSet {
            if (oldValue != nil) != (pendingOpenActionTask != nil) {
                mediaStore.notifyChange()
            }
        }
    }
    private var pendingOpenActionID: UUID?
    private var sessionReadyWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    var stoppingMedia: Task<Void, Never>?
    private var playerExitTask: Task<Void, Never>?
    var shortVideoEpisodeCache: FilmPlayPayloadCache?
    var shortVideoPreloadCoordinator: ShortVideoPreloadCoordinator?
    var shortVideoPrewarmTask: Task<Void, Never>?
    private var shortVideoPrewarmTaskID: UUID?
    private var drainingShortVideoPrewarmTask: Task<Void, Never>?
    private var shortVideoPrewarmFailureUntil: ContinuousClock.Instant?
    private var shortVideoPendingTargetIndex: Int?
    private var shortVideoDispatchedStepIndex: Int?
    var onShortVideoAutoAdvanceRequested: (() -> Bool)?
    var onShortVideoTransitionReset: ((_ onlyIfHoldingTarget: Bool) -> Void)?
    #if os(iOS)
    var onStageShortVideoWarmView: ((UIView, Int) -> Void)?
    #endif
    var commandWorker: Task<Void, Never>?
    var queuedCommands: [Command] = []
    var mediaStopped = true
    var closeDrained = false
    let progressReporter = FilmPlaybackProgressReporter()

    struct Command {
        let action: String
        let parameters: RuntimeObject
        let key: String
        let mediaIntent: Bool
        let ui: Bool
    }

    public init(transport: FilmPlaybackTransport, media: FilmPlaybackMedia,
                searchContext: FilmSearchContext? = nil,
                playerPreferences: FilmPlayerPreferencesStore? = nil, panAccounts: PanAccountsModel? = nil,
                playbackPreferences: FilmPlaybackSettingsModel? = nil,
                videoCache: FilmVideoDiskCache, videoProxy: FilmVideoLoopbackProxy,
                request: @escaping @Sendable () async throws -> FilmPlaybackRequest) {
        self.transport = transport; self.media = media; makeRequest = request
        self.videoCache = videoCache; self.videoProxy = videoProxy
        self.searchContext = searchContext
        self.panAccounts = panAccounts
        preferencesStore = playerPreferences ?? FilmPlayerPreferencesStore()
        self.playbackPreferences = playbackPreferences
        chapterModel = FilmPlaybackChapterModel(transport: transport)
        var previousPreferences = preferencesStore.preferences
        preferencesObservation = preferencesStore.$preferences.receive(on: RunLoop.main).removeDuplicates().dropFirst().sink { [weak self] value in
            guard let self else { return }
            if !previousPreferences.hasSameGestureSettings(as: value) {
                self.cancelTemporaryRate()
            }
            if previousPreferences.recognizesChapters != value.recognizesChapters {
                self.updateChapters(enabled: value.recognizesChapters)
            }
            if previousPreferences.backgroundPlayback, !value.backgroundPlayback,
               self.isBackgroundAudioOnlyActive, self.isApplicationInBackground, !self.hasSystemOwner {
                Task { [weak self] in
                    guard let self, self.isBackgroundAudioOnlyActive, self.isApplicationInBackground, !self.hasSystemOwner else { return }
                    await self.pauseForBackgroundTransition()
                }
            }
            previousPreferences = value
            self.mediaStore.notifyChange()
        }
        chaptersObservation = chapterModel.$segments.dropFirst().sink { [weak self] _ in
            self?.mediaStore.notifyChange()
        }
        chapterErrorObservation = chapterModel.$error.compactMap { $0 }.sink { [weak self] error in
            self?.actionError = error
        }
        playbackPreferencesObservation = playbackPreferences?.$preferences.receive(on: RunLoop.main).compactMap { $0 }
            .sink { [weak self] _ in self?.schedulePurePrewarmIfNeeded() }
        _ = startPlaybackPreferencesLoadIfNeeded()
    }

    private func startPlaybackPreferencesLoadIfNeeded() -> Task<Void, Never>? {
        guard let playbackPreferences, playbackPreferences.preferences == nil else { return nil }
        if let existing = playbackPreferencesLoad { return existing }
        let task = Task { [weak self] in
            guard let self else { return }
            defer { self.playbackPreferencesLoad = nil }
            do { try await playbackPreferences.reloadPreferences() }
            catch {
                guard !self.closed, !Task.isCancelled, !FilmPlaybackError.isCancelled(error) else { return }
                self.actionError = FilmPlaybackError.from(error)
                DebugRuntime.logError(.filmPlayback, sub: "session", event: "preferences.reload.error", error: error)
            }
        }
        playbackPreferencesLoad = task
        return task
    }

    private func schedulePurePrewarmIfNeeded() {
        guard fastStartState == nil else { return }
        guard !isBackgroundAudioOnlyActive else { return }
        guard playbackPreferences?.preferences?.iosAutoPrepare == true,
              hasSessionBeenOpened, !suspended, !hasSystemOwner, !userInitiatedPlayback,
              liveResolution == nil, playbackTask == nil, restorePresentation == nil,
              snapshot?.noSources != true, snapshot?.sourcesPending != true, !closed, !runtimeClosed,
              let snapshot, snapshot.stage == "idle", snapshot.current == nil else { return }
        let target = PrewarmTarget.from(snapshot)
        guard initialPrewarmConsumedSessionID != snapshot.sessionID else { return }
        if let cached = prewarmedResolution, cached.target == target,
           cached.resolvedAt.duration(to: .now) <= .seconds(180),
           cached.resolution.occurrenceID == snapshot.current?.occurrenceID { return }
        if prewarmTask?.target == target { return }
        initialPrewarmConsumedSessionID = snapshot.sessionID
        prewarmTask?.task.cancel()
        prewarmedResolution = nil
        let task = Task<FilmPlayResolution, Error> { [weak self] in
            guard let self else { throw CancellationError() }
            let fields: RuntimeObject = [
                "sessionId": .string(target.sessionID.uuidString.lowercased()),
                "action": .string("play"),
                "paused": .bool(true), "prewarm": .bool(true),
            ]
            let value = try await self.transport.call("play.resolve", parameters: .object(fields))
            try Task.checkCancellation()
            return try FilmPlayResolution(value: value)
        }
        prewarmTask = (target, task)
        Task { [weak self] in
            do {
                let resolution = try await task.value
                guard let self, self.prewarmTask?.target == target,
                      PrewarmTarget.from(self.snapshot ?? resolution.snapshot) == target,
                      !self.closed, !self.runtimeClosed else { return }
                self.prewarmedResolution = (target, resolution, .now)
                self.accept(resolution.snapshot, reconcileMedia: false)
            } catch {
                guard let self else { return }
                DebugRuntime.log(.filmPlayback, sub: "session", event: "prewarm.error", level: .debug,
                                 data: .object(["sessionId": .string(target.sessionID.uuidString.lowercased())]))
            }
            if self?.prewarmTask?.target == target { self?.prewarmTask = nil }
        }
    }

    private func matchesPrewarmTarget(_ target: PrewarmTarget, resolveAction: String,
                                      resolveParameters: RuntimeObject, didRetryExpired: Bool) -> Bool {
        guard resolveAction == "play", !didRetryExpired,
              ["direct", "sourceKey", "detailId", "lineId", "playFlag", "playId", "pan", "quality", "failedCandidateId"]
                .allSatisfy({ resolveParameters[$0] == nil }),
              (resolveParameters["mode"] == nil || resolveParameters["mode"] == .string(target.mode)),
              resolveParameters["itemId"] == nil || resolveParameters["itemId"] == target.selectedItemID.map(RuntimeValue.string),
              resolveParameters["season"] == nil || resolveParameters["season"] == target.season.map { RuntimeValue.number(Double($0)) },
              resolveParameters["episode"] == nil || resolveParameters["episode"] == target.episode.map { RuntimeValue.number(Double($0)) },
              resolveParameters["globalEpisode"] == nil || resolveParameters["globalEpisode"] == target.globalEpisode.map { RuntimeValue.number(Double($0)) },
              let current = snapshot, PrewarmTarget.from(current) == target else { return false }
        return true
    }

    private func clearPurePrewarm(resetSessionLatch: Bool = false) {
        prewarmTask?.task.cancel()
        prewarmTask = nil
        prewarmedResolution = nil
        if resetSessionLatch { initialPrewarmConsumedSessionID = nil }
    }

    private func resumeSessionReadyWaiters() {
        guard !sessionReadyWaiters.isEmpty else { return }
        let waiters = Array(sessionReadyWaiters.values)
        sessionReadyWaiters.removeAll()
        for continuation in waiters {
            continuation.resume()
        }
    }

    private func waitInSessionReadyWaiters(while predicate: () -> Bool) async {
        while predicate() {
            let id = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    if Task.isCancelled || !predicate() {
                        continuation.resume()
                    } else {
                        self.sessionReadyWaiters[id] = continuation
                    }
                }
            } onCancel: {
                Task { @MainActor [weak self] in
                    self?.sessionReadyWaiters.removeValue(forKey: id)?.resume()
                }
            }
        }
    }

    private func waitForSessionExecutionReadyIfNeeded() async {
        await waitInSessionReadyWaiters {
            !Task.isCancelled && (!closed || retained) && !released && observationError == nil && actionError == nil &&
                (runtimeClosed || recoveryTask != nil || foregroundCheck != nil || reopeningTask != nil || openingTask != nil)
        }
    }

    private func waitForRestoreSettlementIfNeeded() async {
        await waitInSessionReadyWaiters {
            !Task.isCancelled && hasActivePlaybackSession && observationError == nil && restorePresentation != nil
        }
    }

    private func waitForPendingSourcesIfNeeded() async {
        await waitInSessionReadyWaiters {
            !Task.isCancelled && hasActivePlaybackSession && observationError == nil && snapshot?.sourcesPending == true
        }
    }

    private func cancelPendingOpenAction() {
        pendingOpenActionID = nil
        pendingOpenActionTask?.cancel()
        pendingOpenActionTask = nil
    }

    @discardableResult
    private func replacePendingOpenAction(_ operation: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let token = UUID()
        pendingOpenActionTask?.cancel()
        pendingOpenActionID = token
        let task = Task { [weak self] in
            defer {
                if let self, self.pendingOpenActionID == token {
                    self.pendingOpenActionID = nil
                    self.pendingOpenActionTask = nil
                }
            }
            await operation()
        }
        pendingOpenActionTask = task
        return task
    }

    @discardableResult
    public func open(restoreOnly: Bool = false) -> Task<Void, Never>? {
        acknowledgedErrorTokens.removeAll()
        if retained, closingTask == nil { closed = false; retained = false }
        if let recoveryTask { return recoveryTask }
        if runtimeClosed { return recoverRuntime() }
        if closingTask != nil { return reopenAfterDrain() }
        if closed && closingTask == nil { closed = false }
        if snapshot != nil && (liveResolution != nil || prewarmTask != nil || prewarmedResolution != nil || opening), observationTask != nil { return openingTask }
        if let openingTask { return openingTask }
        guard !closed else { return nil }
        if snapshot != nil {
            openingTask = Task { [weak self] in
                guard let self else { return }
                defer {
                    self.openingTask = nil
                    self.resumeSessionReadyWaiters()
                }
                if let load = self.startPlaybackPreferencesLoadIfNeeded() { await load.value }
                guard !self.closed, !Task.isCancelled else { return }
                self.observeRuntimeClosure(); self.observe(); self.schedulePurePrewarmIfNeeded()
            }
            return openingTask
        }
        if allocatedSessionID != nil { return reopenAfterDrain() }
        return openSession(restoreOnly: restoreOnly)
    }

    // Opening the runtime session must not reclaim a retained PiP for the detail UI.
    private func openSession(restoreOnly: Bool) -> Task<Void, Never>? {
        opening = true; actionError = nil
        acknowledgedErrorTokens.removeAll()
        if liveResolution == nil { userInitiatedPlayback = false }
        openingTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.opening = false
                self.openingTask = nil
                self.resumeSessionReadyWaiters()
            }
            do {
                _ = self.startPlaybackPreferencesLoadIfNeeded()
                let previous = self.presentation
                var request = try await self.makeRequest()
                request.restoreOnly = restoreOnly || previous != nil
                var hydrate = (previous?.hydrate ?? self.presentation?.hydrate)?.filmObject ?? [:]
                let position = self.pendingPausedSeekPosition ?? self.mediaState.position
                hydrate["position"] = .number(position.isFinite ? max(0, position) : 0)
                hydrate["paused"] = .bool(!self.desiredPlaying)
                if restoreOnly, let resolution = self.liveResolution,
                   let sourceKey = resolution.sourceInfo["sourceKey"],
                   let detailID = resolution.sourceInfo["detailId"] {
                    let lineID = resolution.sourceInfo["lineId"]
                    var sourceFilter: RuntimeObject = ["sourceKey": sourceKey, "detailId": detailID]
                    var affinity = sourceFilter
                    if let lineID { sourceFilter["lineId"] = lineID; affinity["lineId"] = lineID }
                    var playIntent = hydrate["playIntent"]?.filmObject ?? [:]
                    playIntent["sourceFilter"] = .object(sourceFilter)
                    hydrate["playIntent"] = .object(playIntent)
                    hydrate["affinity"] = .object(affinity)
                }
                request.hydrate = .object(hydrate)
                self.restorePresentation = request.restoreOnly ? previous : nil
                guard !self.closed || self.retained, !Task.isCancelled else {
                    self.restorePresentation = nil
                    return
                }
                let value = try await self.transport.call("session.open", parameters: request.value)
                if let id = value.filmObject?["sessionId"]?.filmText.flatMap(UUID.init(uuidString:)) {
                    self.allocatedSessionID = id
                }
                let snapshot = try FilmPlaybackSnapshot(value: value)
                self.allocatedSessionID = snapshot.sessionID
                if request.restoreOnly {
                    self.initialPrewarmConsumedSessionID = snapshot.sessionID
                }
                self.hasSessionBeenOpened = true
                DebugRuntime.log(.filmPlayback, sub: "session", event: "open.ok", level: .debug, data: .object([
                    "sessionId": .string(snapshot.sessionID.uuidString.lowercased()),
                    "targetId": .string(snapshot.targetID),
                    "restoreOnly": .bool(request.restoreOnly),
                ]))
                self.observeRuntimeClosure()
                guard !self.closed || self.retained, !Task.isCancelled else {
                    self.restorePresentation = nil
                    return
                }
                self.accept(snapshot)
                self.observe()
            } catch {
                self.restorePresentation = nil
                if !self.closed || self.retained, !FilmPlaybackError.isCancelled(error), !self.isSilentRuntimeRecoveryError(error) {
                    self.actionError = FilmPlaybackError.from(error)
                    DebugRuntime.logError(.filmPlayback, sub: "session", event: "open.error", error: error)
                    self.observeRuntimeClosure()
                }
            }
        }
        return openingTask
    }

    private func reopenAfterDrain() -> Task<Void, Never>? {
        if let reopeningTask { return reopeningTask }
        reopeningTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if !Task.isCancelled { self.reopeningTask = nil }
                self.resumeSessionReadyWaiters()
            }
            while let closingTask = self.closingTask {
                await closingTask.value
                guard !Task.isCancelled else { return }
                self.closingTask = nil
                break
            }
            guard !Task.isCancelled else { return }
            if self.retained {
                self.closed = false; self.retained = false
                self.restorePresentation = nil
                self.observe()
                return
            }
            if !self.isReleased { await self.closeSession() }
            guard !Task.isCancelled, self.isReleased else { return }
            self.closingTask = nil
            await self.transport.renew()
            self.resetSession()
            await self.open(restoreOnly: true)?.value
        }
        return reopeningTask
    }

    private func resetSession() {
        pendingPausedSeekPosition = nil
        backgroundPaused = false; needsRecoveryOnResume = false
        closed = false; retained = false; released = false
        closeDrained = false
        allocatedSessionID = nil; hasSessionBeenOpened = false; snapshot = nil
        lastCommittedInputs = nil
        activeEngineSwitchTask = nil; switchingEngine = nil
        isPromotingHotShortVideoTarget = false
        resetShortVideoStepTracking()
        cancelShortVideoPrewarm()
        restorePresentation = nil
        observationError = nil; actionError = nil
        mediaStopError = nil; sessionReleaseError = nil
        liveResolution = nil; clearActiveVideoCacheEntity(); clearPurePrewarm(resetSessionLatch: true); mediaStopped = true
        mediaState = FilmMediaState(); nativeStatus = nil
        userInitiatedPlayback = false; acknowledgedErrorTokens.removeAll()
        clearSwitchFeedback(); requestedShortVideoMode = false
        resumeSessionReadyWaiters()
    }

    public func switchEngine(to target: PlaybackVideoEngine) async {
        if preferencesStore.preferences.engine != target {
            guard await preferencesStore.set(\.engine, target) else { return }
        }
        guard canControlPlayback, let prior = liveResolution else { return }
        if actualEngine == target && switchingEngine == nil { return }
        cancelTemporaryRate()
        clearSwitchFeedback()
        let prewarmToDrain = cancelShortVideoPrewarm()
        let previousAudioTrackID = mediaState.tracks.first(where: { $0.kind == .audio && $0.isEnabled })?.id
        let previousSubtitleTrackID = mediaState.tracks.first(where: { $0.kind == .subtitle && $0.isEnabled })?.id
        let hadSubtitleTracks = mediaState.tracks.contains(where: { $0.kind == .subtitle })
        playbackTask?.cancel()
        var task: Task<FilmPlaybackSnapshot, Error>?
        task = Task<FilmPlaybackSnapshot, Error> { @MainActor [weak self] in
            guard let self, let owner = task else { throw CancellationError() }
            defer {
                if self.activeEngineSwitchTask == owner {
                    self.activeEngineSwitchTask = nil
                    self.switchingEngine = nil
                    if self.committingResolution?.sessionID == prior.sessionID,
                       self.committingResolution?.occurrenceID == prior.occurrenceID { self.committingResolution = nil }
                }
                if self.playbackTask == owner { self.playbackTask = nil }
            }
            do {
                await prewarmToDrain?.value
                try? await self.shortVideoPreloadCoordinator?.releaseOutsideWindow(keeping: [])
                let startPosition = self.pendingPausedSeekPosition ?? self.mediaState.position
                let inputs: [FilmPreparedVideoInput]
                if let committed = self.lastCommittedInputs, committed.occurrenceID == prior.occurrenceID {
                    let entityID = self.activeVideoCacheEntityID ?? self.media.activeVideoCacheEntityID(for: self)
                    inputs = try committed.inputs.map { prepared in
                        let input = prepared.input
                        let url = entityID.map { id in Self.isLoopbackURL(input.url) ? (self.videoProxy.currentURL(forEntityID: id) ?? input.url) : input.url } ?? input.url
                        return FilmPreparedVideoInput(input: try PlaybackVideoInput(resourceID: input.resourceID, url: url,
                            title: input.title, format: input.format, startPosition: startPosition,
                            decryption: input.decryption, requestContext: input.requestContext), displayURL: prepared.displayURL)
                    }
                } else {
                    guard let priorPlay = prior.play else { throw FilmPlaybackError(code: "MEDIA_UNAVAILABLE") }
                    let payload = try FilmPlayPayload(value: priorPlay, occurrenceID: prior.occurrenceID,
                        title: prior.snapshot.work.title, position: startPosition, paused: !self.desiredPlaying)
                    inputs = try await self.playbackInputs(for: payload, routeKey: prior.routeKey, probeMeta: prior.probeMeta,
                        activateWindow: false, allowReuseActiveEntity: true)
                }
                try Task.checkCancellation()
                let receive: @MainActor (FilmMediaEvent) -> Void = { [weak self] event in self?.receiveMedia(event, resolution: prior) }
                self.committingResolution = prior
                try await self.media.play(prior, inputs: inputs, paused: !self.desiredPlaying, model: self,
                    preservePosition: true, engine: target, allowEngineFallback: false, receive: receive)
                guard self.playbackTask == owner, self.activeEngineSwitchTask == owner, !Task.isCancelled,
                      self.media.isCurrent(sessionID: prior.sessionID, occurrenceID: prior.occurrenceID) else { throw CancellationError() }
                self.lastCommittedInputs = (prior.occurrenceID, prior.candidateID, inputs)
                try? await self.shortVideoPreloadCoordinator?.releaseOutsideWindow(keeping: [])
                if let state = self.media.state(sessionID: prior.sessionID, occurrenceID: prior.occurrenceID) { self.mediaState = state }
                self.nativeStatus = self.mediaState.paused ? .paused : .playing
                if let previousAudioTrackID,
                   self.mediaState.tracks.contains(where: { $0.kind == .audio && $0.id == previousAudioTrackID && !$0.isEnabled }) {
                    try? await self.selectTrack(id: previousAudioTrackID, kind: .audio)
                }
                if hadSubtitleTracks {
                    if let previousSubtitleTrackID,
                       self.mediaState.tracks.contains(where: { $0.kind == .subtitle && $0.id == previousSubtitleTrackID && !$0.isEnabled }) {
                        try? await self.selectTrack(id: previousSubtitleTrackID, kind: .subtitle)
                    } else if previousSubtitleTrackID == nil,
                              self.mediaState.tracks.contains(where: { $0.kind == .subtitle && $0.isEnabled }) {
                        try? self.disableSubtitle()
                    }
                }
                self.mediaStore.notifyChange()
                return self.snapshot ?? prior.snapshot
            } catch {
                if !FilmPlaybackError.isCancelled(error), !Task.isCancelled,
                   self.playbackTask == owner, self.activeEngineSwitchTask == owner {
                    self.actionError = FilmPlaybackError.from(error)
                }
                throw error
            }
        }
        guard let owner = task else { return }
        playbackTask = owner
        activeEngineSwitchTask = owner
        switchingEngine = target
        _ = await owner.result
    }

    public func acknowledgeError(token: String) {
        acknowledgedErrorTokens.insert(token)
        let code = String(token.split(separator: ":").last ?? "")
        if actionError?.code == code { actionError = nil }
        if observationError?.code == code { observationError = nil }
        if mediaStopError?.code == code { mediaStopError = nil }
        if sessionReleaseError?.code == code { sessionReleaseError = nil }
        objectWillChange.send()
    }
    public func acknowledgeError() {
        if let notice = currentErrorNotice { acknowledgeError(token: notice.token) }
        actionError = nil; mediaStopError = nil; sessionReleaseError = nil
    }
    public func reportMediaControlError(_ error: FilmPlaybackError) { actionError = error }

    public func reconnect() {
        if runtimeClosed { _ = recoverRuntime(); return }
        guard !closed, snapshot != nil else { return }
        if let observationTask { observationTask.cancel() }
        else { observe() }
    }

    public func setPresentationVisible(_ visible: Bool, owner: UUID) {
        if visible {
            suspended = false
            presentationOwners.insert(owner)
        } else { presentationOwners.remove(owner) }
        if presentationOwners.isEmpty {
            cancelTemporaryRate()
            observationTask?.cancel()
        } else if runtimeClosed, !closed || retained {
            _ = recoverRuntime()
        } else if observationTask == nil, snapshot != nil, !closed || retained {
            observe()
        }
    }

    private var keepsNativePlayback: Bool { liveResolution != nil || preservesSystemPlaybackAcrossForeground }

    private var needsRuntimeConnection: Bool {
        keepsNativePlayback || !presentationOwners.isEmpty
    }

    private var isUsingDiskCacheLoopback: Bool { activeVideoCacheEntityID != nil || media.activeVideoCacheEntityID(for: self) != nil }
    private var usesNodeLoopbackStream: Bool { usesLoopbackStream && !isUsingDiskCacheLoopback }
    private static func isLoopbackURL(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        return ["127.0.0.1", "localhost", "::1", "[::1]"].contains(host)
    }
    private var usesLoopbackStream: Bool {
        guard let host = mediaState.activeURL?.host?.lowercased() else { return false }
        return ["127.0.0.1", "localhost", "::1", "[::1]"].contains(host)
    }

    public func runtimeDidBecomeAvailable() {
        guard foregroundCheck == nil else { return }
        guard needsRuntimeConnection, !suspended, runtimeAvailabilityTask == nil else { return }
        runtimeAvailabilityTask = Task { [weak self] in
            guard let self else { return }
            defer { if !Task.isCancelled { self.runtimeAvailabilityTask = nil } }
            await self.synchronizeRuntimeConnection()
            guard !Task.isCancelled, !self.suspended, !self.presentationOwners.isEmpty,
                  !self.runtimeClosed, self.allocatedSessionID == nil, self.openingTask == nil,
                  self.actionError != nil || self.observationError != nil else { return }
            await self.transport.renew()
            guard !Task.isCancelled, !self.presentationOwners.isEmpty else { return }
            self.observationError = nil
            _ = self.open(restoreOnly: self.presentation != nil)
        }
    }

    private func synchronizeRuntimeConnection() async {
        let observing = runtimeClosureTask
        if let borrowed = await transport.borrowedProducer(), borrowed.isClosed, !runtimeClosed {
            await observing?.value
        }
        guard !Task.isCancelled, !suspended, needsRuntimeConnection else { return }
        if runtimeClosed { await recoverRuntime()?.value }
        else { await recoveryTask?.value }
    }

    private func recoverRuntime() -> Task<Void, Never>? {
        if let recoveryTask { return recoveryTask }
        recoveryTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.recoveryTask = nil
                self.resumeSessionReadyWaiters()
            }
            await self.closingTask?.value
            guard !Task.isCancelled, !self.suspended, self.canLeave || self.keepsNativePlayback else { return }
            let keepingNative = self.keepsNativePlayback
            let shortVideo = self.requestedShortVideoMode || self.snapshot?.player.shortVideo == true
            if keepingNative {
                self.observationTask?.cancel()
                let playback = self.playbackTask
                playback?.cancel()
                self.queuedCommands.removeAll()
                self.commandWorker?.cancel()
                self.resumeSessionReadyWaiters()
                await self.observationTask?.value
                _ = await playback?.result
                if self.playbackTask == playback {
                    self.playbackTask = nil
                    self.clearSwitchFeedback()
                }
                await self.commandWorker?.value
                await self.openingTask?.value
            }
            do {
                try Task.checkCancellation()
                await self.transport.renew()
                guard let client = try await self.transport.producer(), !client.isClosed else {
                    throw FilmPlaybackError.closed
                }
                guard !Task.isCancelled, !self.suspended, !keepingNative || self.keepsNativePlayback else { return }
                self.closingTask = nil
                if keepingNative {
                    // Retire only the Node identity. Native state and controls remain live throughout.
                    self.allocatedSessionID = nil
                    self.hasSessionBeenOpened = false
                    self.requestedShortVideoMode = shortVideo
                    self.observationError = nil
                } else {
                    self.resetSession()
                }
                self.runtimeClosed = false
                await self.openSession(restoreOnly: true)?.value
                guard !Task.isCancelled else { return }
                guard self.hasSessionBeenOpened else {
                    self.runtimeClosed = true
                    self.pendingPausedSeekPosition = nil
                    if !Task.isCancelled, self.actionError == nil, self.observationError == nil {
                        self.observationError = FilmPlaybackError.closed
                    }
                    return
                }
                guard keepingNative, self.hasActivePlaybackSession else { return }
                if self.snapshot?.player.shortVideo != shortVideo {
                    await self.enqueueAction("shortvideo", parameters: ["enabled": .bool(shortVideo)], ui: false)?.value
                }
                guard !Task.isCancelled, self.hasActivePlaybackSession, !self.suspended,
                      self.preservesSystemPlaybackAcrossForeground, self.desiredPlaying, !self.backgroundPaused,
                      self.usesNodeLoopbackStream || self.needsRecoveryOnResume, self.playbackTask == nil else { return }
                self.retryCommittedPlayback(position: self.pendingPausedSeekPosition ?? self.mediaState.position, paused: false)
            } catch {
                self.pendingPausedSeekPosition = nil
                if !FilmPlaybackError.isCancelled(error) {
                    self.observationError = FilmPlaybackError.from(error)
                    DebugRuntime.logError(.filmPlayback, sub: "session", event: "runtime.recover.error", error: error)
                }
            }
        }
        return recoveryTask
    }

    private func observeRuntimeClosure() {
        guard runtimeClosureTask == nil, !runtimeClosed,
              let wait = transport.runtimeClosure else { return }
        runtimeClosureTask = Task { [weak self] in
            do {
                try await wait()
                try Task.checkCancellation()
            } catch {
                if let self, !Task.isCancelled {
                    self.runtimeClosureTask = nil
                    if !FilmPlaybackError.from(error).isCancellationError {
                        self.observationError = FilmPlaybackError.from(error)
                        self.resumeSessionReadyWaiters()
                    }
                }
                return
            }
            guard let self, !Task.isCancelled else { return }
            DebugRuntime.log(.filmPlayback, sub: "session", event: "runtime.closed", level: .warn)
            self.runtimeClosureTask = nil
            self.invalidateExecution()
        }
    }

    private func invalidateExecution() {
        runtimeClosed = true
        allocatedSessionID = nil
        hasSessionBeenOpened = false
        observationTask?.cancel()
        observationTask = nil
        closeDrained = media.isLocallyDrained(for: self)
        updateChapters()
        if keepsNativePlayback {
            if usesNodeLoopbackStream { needsRecoveryOnResume = true }
        } else { mediaStopped = true }
        resumeSessionReadyWaiters()
    }

    private func restoreMissingSession(_ error: Error, id: UUID) -> Bool {
        guard FilmPlaybackError.from(error).code == "SESSION_NOT_FOUND", allocatedSessionID == id,
              !closed || retained else { return false }
        runtimeClosureTask?.cancel()
        runtimeClosureTask = nil
        invalidateExecution()
        if needsRuntimeConnection { _ = recoverRuntime() }
        return true
    }

    private func observe() {
        guard !runtimeClosed, !suspended, observationTask == nil, !presentationOwners.isEmpty, let current = snapshot, !closed || retained else { return }
        observationError = nil
        observationTask = Task { [weak self, transport] in
            do {
                try await transport.snapshots(sessionID: current.sessionID, after: current.sequence) { [weak self] value in
                    try await self?.receive(value)
                }
            } catch {
                if let self, (!self.closed || self.retained), !Task.isCancelled, !FilmPlaybackError.isCancelled(error) {
                    if self.restoreMissingSession(error, id: current.sessionID) { return }
                    if FilmPlaybackError.from(error).code == "RUNTIME_CONNECTION_FAILED" {
                        if self.suspended || self.isApplicationInBackground { self.observationTask = nil; return }
                        let failedClient = await transport.borrowedProducer()
                        let health = await failedClient?.verifyHealthAfterConnectionLost() ?? .unavailable
                        guard !Task.isCancelled, !self.runtimeClosed else { self.observationTask = nil; return }
                        switch health {
                        case .healthy:
                            guard !self.singleStreamReconnectPending else {
                                self.observationTask = nil
                                self.observationError = FilmPlaybackError.from(error)
                                self.resumeSessionReadyWaiters()
                                return
                            }
                            self.singleStreamReconnectPending = true
                            do {
                                let value = try FilmPlaybackSnapshot(value: await transport.call("session.snapshot", parameters: .object([
                                    "sessionId": .string(current.sessionID.uuidString.lowercased())
                                ])))
                                try Task.checkCancellation()
                                self.accept(value)
                                self.observationTask = nil
                                self.observe()
                                return
                            } catch {
                                guard !Task.isCancelled, !FilmPlaybackError.isCancelled(error) else {
                                    self.observationTask = nil
                                    return
                                }
                                if !self.restoreMissingSession(error, id: current.sessionID) {
                                    self.observationTask = nil
                                    self.observationError = FilmPlaybackError.from(error)
                                    self.resumeSessionReadyWaiters()
                                }
                            }
                        case .rebound, .restarted:
                            self.observationTask = nil
                            return
                        case .unavailable:
                            self.observationError = FilmPlaybackError.from(error)
                            self.resumeSessionReadyWaiters()
                        }
                    } else if !self.runtimeClosed && !self.isSilentRuntimeRecoveryError(error) {
                        self.observationError = FilmPlaybackError.from(error)
                        self.resumeSessionReadyWaiters()
                    }
                    DebugRuntime.logError(.filmPlayback, sub: "session", event: "observe.error", error: error)
                }
            }
            guard let self else { return }
            self.observationTask = nil
            if Task.isCancelled, !self.closed, !self.presentationOwners.isEmpty { self.observe() }
        }
    }

    private func receive(_ value: FilmPlaybackSnapshot) throws {
        guard !closed || retained, !Task.isCancelled else { throw CancellationError() }
        guard value.sessionID == allocatedSessionID else { throw FilmPlaybackError.invalidResponse }
        accept(value)
    }

    func accept(_ value: FilmPlaybackSnapshot, reconcileMedia: Bool = true) {
        guard value.sessionID == allocatedSessionID else { return }
        if let current = snapshot, current.sessionID == value.sessionID, value.sequence <= current.sequence { return }
        let wasShortVideo = snapshot?.player.shortVideo == true
        let canNextChanged = snapshot?.player.canNext != value.player.canNext
        let canPreviousChanged = snapshot?.player.canPrevious != value.player.canPrevious
        let shortVideoAvailabilityChanged = canNextChanged || canPreviousChanged
        if shortVideoAvailabilityChanged {
            shortVideoPrewarmFailureUntil = nil
            if canNextChanged { shortVideoPreloadCoordinator?.invalidateSettledDirection(1) }
            if canPreviousChanged { shortVideoPreloadCoordinator?.invalidateSettledDirection(-1) }
        }
        let sourcesRecovered = (snapshot?.noSources == true && !value.noSources)
            || (snapshot?.sourcesPending == true && !value.sourcesPending)
        if value.lineMenu.options != snapshot?.lineMenu.options {
            for provider in Set(value.lineMenu.options.compactMap(\.provider)) { panAccounts?.verifyIfNeeded(provider) }
        }
        let displayedValue: FilmPlaybackSnapshot
        if let fastStart = fastStartState, value.current == nil {
            let pos = mediaState.position > 0 ? mediaState.position : (liveResolution?.resumePosition ?? 0)
            displayedValue = value.applyingFastStartDisplay(
                fastStart.cached.binding,
                occurrenceID: fastStart.fastStartOccurrenceID,
                position: pos
            )
        } else {
            displayedValue = value
        }
        snapshot = displayedValue
        if displayedValue.player.shortVideo {
            let targetID = displayedValue.work.targetID.hasPrefix("work:") ? displayedValue.work.targetID : displayedValue.targetID
            let current = displayedValue.current
            let order: Int
            if let global = current?.globalEpisode, global > 0 { order = global }
            else if let season = current?.season, season > 1, let episode = current?.episode, episode > 0 { order = (season - 1) * 10_000 + episode }
            else if let episode = current?.episode, episode > 0 { order = episode }
            else { order = (displayedValue.directory.items.firstIndex(where: \.active) ?? 0) + 1 }
            Task { try? await videoCache.enterShortVideoSession(sessionID: displayedValue.sessionID.uuidString.lowercased(), targetID: targetID, currentEpisodeOrder: order, swipeDirection: shortVideoPreloadCoordinator?.lastSwipeDirection ?? 0) }
        } else if wasShortVideo {
            Task { await videoCache.exitShortVideoSession(sessionID: value.sessionID.uuidString.lowercased()) }
        }
        isChangingPlaybackTarget = false
        singleStreamReconnectPending = false
        if let target = prewarmedResolution?.target ?? prewarmTask?.target,
           PrewarmTarget.from(displayedValue) != target {
            clearPurePrewarm(resetSessionLatch: false)
        }
        if sourcesRecovered {
            if let code = actionError?.code, code == "NO_VIDEO_SOURCES" || code == "NO_MATCH" {
                actionError = nil
            }
        }
        if let previous = restorePresentation {
            if displayedValue.isSettledForDetailRestore || displayedValue.directory.error != nil {
                restorePresentation = nil
                if let error = displayedValue.directory.error ?? (displayedValue.noSources ? nil : displayedValue.error) {
                    actionError = FilmPlaybackError(code: error)
                }
                let next = displayedValue.retainingLoadedPresentation(previous)
                presentation = next
            }
        } else {
            let next = displayedValue.retainingLoadedPresentation(presentation)
            presentation = next
        }
        reconcilePendingSwitchCancel(with: displayedValue, mayConfirmOriginal: true)
        if reconcileMedia { reconcileMediaState(with: displayedValue) }
        if wasShortVideo && !value.player.shortVideo {
            shortVideoPrewarmTask?.cancel()
            clearPurePrewarm()
            Task { @MainActor [weak self] in
                guard let self, self.snapshot?.player.shortVideo != true else { return }
                await self.clearShortVideoSessionCache()
                self.mediaStore.notifyChange()
            }
        } else if (!wasShortVideo || shortVideoAvailabilityChanged) && value.player.shortVideo, let active = liveResolution {
            considerShortVideoPrewarm(mediaState, resolution: active)
        }
        updateChapters()
        schedulePurePrewarmIfNeeded()
        resumeSessionReadyWaiters()
    }

    private func reconcileMediaState(with value: FilmPlaybackSnapshot) {
        guard fastStartState == nil, expiryRecoveryTask == nil else { return }
        guard !runtimeClosed, !backgroundPaused, !needsRecoveryOnResume, recoveryTask == nil,
              let liveResolution, liveResolution.sessionID == value.sessionID,
              value.current?.occurrenceID != liveResolution.occurrenceID,
              playbackTask == nil, value.current == nil, stoppingMedia == nil else { return }
        let previousOccurrenceID = liveResolution.occurrenceID
        stoppingMedia = Task { [weak self, media] in
            guard let self else { return }
            defer { self.stoppingMedia = nil }
            do {
                try await media.stop(for: self, occurrenceID: previousOccurrenceID)
                guard self.liveResolution?.sessionID == value.sessionID,
                      self.liveResolution?.occurrenceID == previousOccurrenceID else { return }
                self.liveResolution = nil
                self.clearActiveVideoCacheEntity()
                self.mediaState = FilmMediaState()
                self.nativeStatus = nil
                self.mediaStopped = true
            } catch {
                self.actionError = FilmPlaybackError.from(error)
            }
        }
    }

    public func pauseAudioForShortVideoSlide() {
        guard let resolution = liveResolution, media.isCurrent(sessionID: resolution.sessionID, occurrenceID: resolution.occurrenceID) else { return }
        media.muteOutputTemporarily(sessionID: resolution.sessionID)
    }

    public func detachDisplayForShortVideoTransition() {
        guard let resolution = liveResolution else { return }
        let occurrenceID = resolution.occurrenceID
        isChangingPlaybackTarget = true
        liveResolution = nil
        if committingResolution?.occurrenceID == occurrenceID { committingResolution = nil }
        progressReporter.reset()
        mediaState = FilmMediaState()
        nativeStatus = nil
        hasCommittedMedia = false
        mediaStopped = true
        clearActiveVideoCacheEntity()
        media.detachDisplayImmediately(for: self, occurrenceID: occurrenceID)
    }

    @discardableResult
    func cancelShortVideoPrewarm() -> Task<Void, Never>? {
        let previousDraining = drainingShortVideoPrewarmTask
        let current = shortVideoPrewarmTask
        previousDraining?.cancel()
        current?.cancel()
        shortVideoPrewarmTask = nil
        shortVideoPrewarmTaskID = nil
        shortVideoPrewarmFailureUntil = nil
        let combined: Task<Void, Never>?
        if let previousDraining, let current {
            combined = Task {
                await previousDraining.value
                await current.value
            }
        } else {
            combined = current ?? previousDraining
        }
        drainingShortVideoPrewarmTask = combined
        return combined
    }

    private func clearShortVideoSessionCache() async {
        resetShortVideoStepTracking()
        let prewarm = cancelShortVideoPrewarm()
        clearPurePrewarm()
        let coordinator = shortVideoPreloadCoordinator
        let cache = shortVideoEpisodeCache
        shortVideoPreloadCoordinator = nil
        shortVideoEpisodeCache = nil
        await prewarm?.value
        if drainingShortVideoPrewarmTask == prewarm { drainingShortVideoPrewarmTask = nil }
        if let sessionID = allocatedSessionID { await videoCache.exitShortVideoSession(sessionID: sessionID.uuidString.lowercased()) }
        do {
            if let coordinator { try await coordinator.close() }
            else { try cache?.close() }
        } catch { actionError = FilmPlaybackError.from(error) }
    }

    public func close(allowSystemOwner: Bool = false) async {
        clearSwitchFeedback()
        cancelTemporaryRate()
        pendingPausedSeekPosition = nil
        closed = true
        retained = allowSystemOwner && hasSystemOwner
        observationTask?.cancel()
        let hadUserPlayback = userInitiatedPlayback
        if !retained {
            desiredPlaying = false
            userInitiatedPlayback = false
            cancelPendingOpenAction()
            recoveryTask?.cancel()
            foregroundCheck?.cancel()
            foregroundCheck = nil
        }
        await chapterModel.invalidate()
        runtimeAvailabilityTask?.cancel()
        runtimeAvailabilityTask = nil
        reopeningTask?.cancel()
        reopeningTask = nil
        resumeSessionReadyWaiters()
        await closeSession(allowSystemOwner: allowSystemOwner, flushesUserProgress: hadUserPlayback)
    }

    /// Leaves the player back to the detail page: stops native output, reports the last
    /// progress and releases the active stream route, while the detail SSE, snapshot and
    /// allocated session stay intact for a warm re-entry.
    @discardableResult
    func beginPlayerExit() -> Task<Void, Never>? {
        clearSwitchFeedback()
        pendingPausedSeekPosition = nil
        if let playerExitTask { return playerExitTask }
        releaseBackgroundPause()
        cancelTemporaryRate()
        endBackgroundTransitionTask()
        let keepForSystemOwner = hasSystemOwner
        if !keepForSystemOwner { clearBackgroundAudioOnly() }
        let hadUserPlayback = userInitiatedPlayback
        let priorPlayback: Task<FilmPlaybackSnapshot, Error>?
        if keepForSystemOwner {
            priorPlayback = nil
        } else {
            desiredPlaying = false
            userInitiatedPlayback = false
            cancelPendingOpenAction()
            cancelShortVideoPrewarm()
            priorPlayback = playbackTask
            priorPlayback?.cancel()
            if playbackTask != nil {
                playbackTask = nil
            }
            if let sessionID = nativeMediaSessionID {
                _ = media.pause(sessionID: sessionID)
                media.muteOutputTemporarily(sessionID: sessionID)
            }
        }
        let task = Task { [self] in
            await runPlayerExit(allowSystemOwner: true, capturedPlayback: priorPlayback, useCaptured: true, flushesUserProgress: hadUserPlayback)
            playerExitTask = nil
            if runtimeClosed, !closed, !presentationOwners.isEmpty { _ = recoverRuntime() }
        }
        playerExitTask = task
        return task
    }

    public func exitPlayer(allowSystemOwner: Bool = true) async {
        if allowSystemOwner, let playerExitTask {
            await playerExitTask.value
            return
        }
        await runPlayerExit(allowSystemOwner: allowSystemOwner, capturedPlayback: nil, useCaptured: false, flushesUserProgress: userInitiatedPlayback)
    }

    private func runPlayerExit(
        allowSystemOwner: Bool,
        capturedPlayback: Task<FilmPlaybackSnapshot, Error>?,
        useCaptured: Bool,
        flushesUserProgress: Bool
    ) async {
        pendingPausedSeekPosition = nil
        cancelTemporaryRate()
        if allowSystemOwner && hasSystemOwner { return }
        defer { resumeSessionReadyWaiters() }
        cancelPendingOpenAction()
        cancelShortVideoPrewarm()
        clearPurePrewarm()
        let targetPlayback = useCaptured ? capturedPlayback : playbackTask
        if let targetPlayback {
            targetPlayback.cancel()
            if playbackTask == targetPlayback {
                playbackTask = nil
            }
            _ = await targetPlayback.result
        }
        let shouldStop = !useCaptured || (!userInitiatedPlayback && playbackTask == nil)
        if shouldStop {
            desiredPlaying = false
            actionError = nil
            isPromotingHotShortVideoTarget = false
        }
        queuedCommands.removeAll { $0.mediaIntent || $0.action == "play.progress" }
        guard shouldStop else { return }
        var nativeStopError: Error?
        if flushesUserProgress { try? await flushProgress(userInitiated: true) }
        cancelFastStart()
        cancelExpiryRecovery()
        if let entityID = activeVideoCacheEntityID {
            await videoCache.cancelPendingWaiters(entityID: entityID)
        }
        do { try await media.stop(for: self) }
        catch { nativeStopError = error }
        await clearShortVideoSessionCache()
        if runtimeClosed, media.isLocallyDrained(for: self) { closeDrained = true }
        if let nativeStopError {
            mediaStopError = FilmPlaybackError.from(nativeStopError)
            mediaStopped = false
        } else {
            backgroundPaused = false
            needsRecoveryOnResume = false
            suspended = false
            liveResolution = nil
            clearActiveVideoCacheEntity()
            mediaState = FilmMediaState()
            nativeStatus = nil
            mediaStopped = true
            hasCommittedMedia = false
        }
        if playbackTask == nil {
            actionError = nil
            userInitiatedPlayback = false
        }
        if let sessionID, !runtimeClosed, !released, !closed, closingTask == nil, playbackTask == nil, recoveryTask == nil {
            requestedShortVideoMode = false
            if snapshot?.player.shortVideo == true {
                await enqueueAction("shortvideo", parameters: ["enabled": .bool(false)], ui: false)?.value
            }
            if let stopped = try? await callCommand("stop", fields: [:], sessionID: sessionID) {
                accept(stopped, reconcileMedia: false)
            }
        }
    }

    private func closeSession(allowSystemOwner: Bool = false, flushesUserProgress: Bool? = nil) async {
        let shouldFlushUserProgress = flushesUserProgress ?? userInitiatedPlayback
        if !allowSystemOwner || !hasSystemOwner { clearBackgroundAudioOnly() }
        pendingPausedSeekPosition = nil
        releaseBackgroundPause()
        endBackgroundTransitionTask()
        while let closingTask {
            await closingTask.value
            guard !Task.isCancelled else { return }
            let keep = allowSystemOwner && hasSystemOwner
            if retained && keep || isReleased && media.isLocallyDrained(for: self) { return }
            self.closingTask = nil
        }
        let needsNativeStop = !closeDrained || !mediaStopped ||
            !media.isLocallyDrained(for: self)
        closed = true
        clearSwitchFeedback()
        clearPurePrewarm(resetSessionLatch: true)
        closeDrained = false
        retained = allowSystemOwner && hasSystemOwner
        let activePlayback = playbackTask
        if !retained {
            isPromotingHotShortVideoTarget = false
            cancelShortVideoPrewarm()
            activePlayback?.cancel()
        }
        observationTask?.cancel()
        commandWorker?.cancel()
        resumeSessionReadyWaiters()
        let keepNative = retained
        closingTask = Task { [self] in
            await playerExitTask?.value; playerExitTask = nil
            await observationTask?.value; observationTask = nil
            _ = await stoppingMedia?.value; stoppingMedia = nil
            _ = await openingTask?.value
            if !keepNative, let activePlayback {
                do { _ = try await resumePlaybackTask(activePlayback) }
                catch { if !FilmPlaybackError.isCancelled(error) { actionError = FilmPlaybackError.from(error) } }
                if playbackTask == activePlayback { playbackTask = nil }
            }
            queuedCommands.removeAll { $0.ui || $0.action == "play.progress" || !keepNative && $0.mediaIntent }
            commandWorker?.cancel()
            resumeSessionReadyWaiters()
            _ = await commandWorker?.value; commandWorker = nil
            let releaseID = allocatedSessionID ?? liveResolution?.sessionID
            var failure: FilmPlaybackError?
            do { if !keepNative, shouldFlushUserProgress { try await flushProgress(userInitiated: true) } }
            catch { if !FilmPlaybackError.isCancelled(error), !FilmPlaybackError.isStaleSession(error) { failure = failure ?? FilmPlaybackError.from(error) } }
            if !keepNative {
                cancelFastStart()
                cancelExpiryRecovery()
                if let entityID = activeVideoCacheEntityID {
                    await videoCache.cancelPendingWaiters(entityID: entityID)
                }
            }
            if !keepNative, needsNativeStop {
                do {
                    try await media.stop(for: self)
                    mediaStopped = true; mediaStopError = nil
                } catch {
                    mediaStopped = false; mediaStopError = FilmPlaybackError.from(error)
                    failure = mediaStopError
                    DebugRuntime.logError(.filmPlayback, sub: "session", event: "close.mediaStop.error", error: error)
                }
            }
            _ = await commandWorker?.value
            if keepNative {
                do { if shouldFlushUserProgress { try await flushProgress(userInitiated: true) } }
                catch { if !FilmPlaybackError.isCancelled(error), !FilmPlaybackError.isStaleSession(error) { failure = failure ?? FilmPlaybackError.from(error) } }
            }
            if !keepNative { await clearShortVideoSessionCache() }
            if !keepNative, media.isLocallyDrained(for: self) {
                liveResolution = nil; clearActiveVideoCacheEntity(); mediaState = FilmMediaState(); nativeStatus = nil
            }
            if releaseID == nil && !keepNative { released = true }
            if !released, let sessionID = releaseID, !keepNative || (playbackTask == nil && !runtimeClosed) {
                do {
                    let receipt = try await transport.call("session.release", parameters: .object([
                        "sessionId": .string(sessionID.uuidString.lowercased()), "keepMedia": .bool(keepNative),
                    ]))
                    guard receipt.filmObject?[keepNative ? "retained" : "released"] == .bool(true) else {
                        throw FilmPlaybackError.invalidResponse
                    }
                    released = !keepNative
                    sessionReleaseError = nil
                } catch {
                    if FilmPlaybackError.isStaleSession(error) {
                        released = !keepNative
                    } else if !FilmPlaybackError.isCancelled(error) {
                        sessionReleaseError = FilmPlaybackError.from(error)
                        failure = failure ?? sessionReleaseError
                        DebugRuntime.logError(.filmPlayback, sub: "session", event: "close.release.error", error: error)
                    }
                }
            }
            if let failure { actionError = failure }
            if keepNative { observe() }
            if !keepNative, isReleased {
                let wait = runtimeClosureTask
                runtimeClosureTask = nil
                wait?.cancel()
                await wait?.value
            }
            if !keepNative { closeDrained = true }
        }
        await closingTask?.value
    }

    static let mediaActions: Set<String> = ["play", "select.item", "pan", "quality", "switch", "undo_switch", "block", "next", "previous", "media.retry", "stop"]
    nonisolated deinit {
        MainActor.assumeIsolated {
            self.fastStartTask?.cancel()
            self.expiryRecoveryTask?.cancel()
            self.foregroundCheck?.cancel()
            self.runtimeAvailabilityTask?.cancel()
            self.recoveryTask?.cancel()
            self.runtimeClosureTask?.cancel()
            self.pendingOpenActionTask?.cancel()
            self.shortVideoPrewarmTask?.cancel()
            self.drainingShortVideoPrewarmTask?.cancel()
            self.observationTask?.cancel(); self.commandWorker?.cancel()
            self.resumeSessionReadyWaiters()
        }
    }
}

@MainActor
extension FilmPlaybackModel {
    /// One serial RPC worker. UI intents coalesce by operation group while each
    /// resolve is allowed to publish one complete occurrence.
    @discardableResult
    public func send(_ action: String, parameters: RuntimeObject = [:]) -> Task<Void, Never>? {
        acknowledgedErrorTokens.removeAll()
        if Self.mediaActions.contains(action) {
            pendingPausedSeekPosition = nil
        }
        DebugRuntime.log(.filmPlayback, sub: "session", event: "action.\(action)", level: .debug, data: .object([
            "action": .string(action),
            "sessionId": .optional(sessionID?.uuidString.lowercased()),
        ]))
        if Self.resolveActions.contains(action) || action == "block" { cancelTemporaryRate() }
        if action == "stop" { desiredPlaying = false }
        if action == "stop", closed || closingTask != nil || openingTask != nil || reopeningTask != nil {
            cancelPendingOpenAction()
            return Task { [weak self] in
                guard let self else { return }
                await self.close()
            }
        }
        if action == "pause" { pausePlayback(); return nil }
        if action == "resume" { activatePlayback(); return nil }
        let ui = !Self.mediaActions.contains(action)
        if ui {
            guard !closed, !released,
                  hasActivePlaybackSession || runtimeClosed || recoveryTask != nil ||
                  foregroundCheck != nil || reopeningTask != nil || openingTask != nil else { return nil }
            return enqueueAction(action, parameters: parameters, ui: true)
        }
        let waitsForSourcePool = !["stop", "undo_switch", "media.retry"].contains(action)
        let needsWait = runtimeClosed || recoveryTask != nil || openingTask != nil ||
            reopeningTask != nil || foregroundCheck != nil ||
            (action != "stop" && restoringRead) ||
            (waitsForSourcePool && snapshot?.sourcesPending == true)
        if needsWait {
            return replacePendingOpenAction { [weak self] in
                guard let self else { return }
                await self.ensureSessionReadyForRestore()
                await self.reopeningTask?.value
                await self.openingTask?.value
                await self.commandWorker?.value
                if action != "stop" {
                    await self.waitForRestoreSettlementIfNeeded()
                }
                if waitsForSourcePool {
                    await self.waitForPendingSourcesIfNeeded()
                }
                guard !Task.isCancelled else { return }
                let terminalNoSources = self.snapshot?.noSources == true && self.snapshot?.sourcesPending != true
                guard self.hasActivePlaybackSession, action == "stop" || !terminalNoSources else {
                    if !self.hasVideoOutput { self.onShortVideoTransitionReset?(true) }
                    return
                }
                if await self.enqueueAction(action, parameters: parameters, ui: false)?.value == nil,
                   !self.hasVideoOutput {
                    self.onShortVideoTransitionReset?(true)
                }
            }
        }
        let previousToken = pendingOpenActionID
        let previousTask = pendingOpenActionTask
        guard hasActivePlaybackSession else {
            cancelPendingOpenAction()
            return nil
        }
        let result = enqueueAction(action, parameters: parameters, ui: false)
        if let previousToken, pendingOpenActionID == previousToken {
            previousTask?.cancel()
            pendingOpenActionID = nil
            pendingOpenActionTask = nil
        }
        return result
    }

    public func navigateFromSystem(forward: Bool) -> Bool {
        guard hasActivePlaybackSession, let resolution = liveResolution,
              media.isCurrent(sessionID: resolution.sessionID, occurrenceID: resolution.occurrenceID) else { return false }
        if isApplicationInBackground && (hasSystemOwner || isBackgroundAudioOnlyActive) { beginBackgroundTransitionTask() }
        enqueueAction(forward ? "next" : "previous", parameters: [:], ui: false)
        return true
    }

    @discardableResult
    func enqueueAction(_ action: String, parameters: RuntimeObject, ui: Bool) -> Task<Void, Never>? {
        if Self.resolveActions.contains(action) || action == "block" {
            return launchMediaIntent(action, parameters: parameters, ui: ui)
        }
        if ["browse.season", "browse.source", "browse.line", "select.item"].contains(action) {
            clearPurePrewarm(resetSessionLatch: false)
            initialPrewarmConsumedSessionID = allocatedSessionID
        }
        let mediaIntent = action == "stop"
        if mediaIntent { pendingPausedSeekPosition = nil; cancelPlaybackAdmission() }
        let browsing = action.hasPrefix("browse.")
        if browsing, restorePresentation != nil {
            restorePresentation = nil
            resumeSessionReadyWaiters()
        }
        let key = browsing ? "browse.selection" : !mediaIntent ? action : "media.intent"
        enqueue(.init(action: action, parameters: parameters, key: key, mediaIntent: mediaIntent, ui: ui))
        return commandWorker
    }

    func cancelPlaybackAdmission() {
        cancelShortVideoPrewarm()
        playbackTask?.cancel()
    }

    /// Media intents supersede the previous one immediately: the old task is cancelled,
    /// the new `play.resolve` is sent to Node right away, and late results from the old
    /// task are discarded because it no longer owns `playbackTask`.
    @discardableResult
    private func launchMediaIntent(_ action: String, parameters: RuntimeObject, ui: Bool, overrideStartPosition: Double? = nil,
                                   recovery: CommittedRecoveryContext? = nil) -> Task<Void, Never>? {
        guard let sessionID = allocatedSessionID, hasActivePlaybackSession else { return nil }
        let replacesPlaybackTarget = ["next", "previous", "select.item"].contains(action)
        let previousResolution = replacesPlaybackTarget ? liveResolution : nil
        let hotShortVideoTarget = snapshot?.player.shortVideo == true && (action == "next" || action == "previous") &&
            shortVideoWarmSlot(offset: action == "next" ? 1 : -1)?.isReady == true
        let preservesPictureInPictureTarget = replacesPlaybackTarget && previousResolution != nil && !hotShortVideoTarget && hasSystemOwner
        let defersPreviousTeardown = hotShortVideoTarget || preservesPictureInPictureTarget
        isPromotingHotShortVideoTarget = hotShortVideoTarget
        let previousState = mediaState
        let previousEntityID = activeVideoCacheEntityID ?? media.activeVideoCacheEntityID(for: self)
        let previousWasEnded = nativeStatus == .ended
        let previousShortVideoOrder: Int? = (snapshot?.player.shortVideo == true && replacesPlaybackTarget && previousResolution != nil)
            ? shortVideoEpisodeOrder(for: snapshot, current: previousResolution?.snapshot.current ?? snapshot?.current)
            : nil
        let prewarmTaskToDrain = cancelShortVideoPrewarm()
        let previousProgressWasConfirmed = previousResolution.map { progressReporter.isConfirmed(for: $0.occurrenceID) } ?? false
        let previousProgressFields = previousResolution.map { progressFields($0, state: previousState, ended: previousWasEnded) }
        let previousReportsProgress = reportsUserProgress
        if let previousShortVideoOrder, previousState.videoWidth > 0 || previousState.duration > 0 {
            let pos = previousState.position
            let dur = previousState.duration.isFinite && previousState.duration > 0 ? previousState.duration : 0
            if previousWasEnded || (dur > 0 && pos >= dur - 1.5) || !pos.isFinite || pos <= 0.5 {
                Task { [videoCache] in await videoCache.clearShortVideoPausedPosition(sessionID: sessionID, episodeOrder: previousShortVideoOrder) }
            } else {
                Task { [videoCache] in
                    await videoCache.recordShortVideoPausedPosition(
                        sessionID: sessionID, episodeOrder: previousShortVideoOrder,
                        entityID: previousEntityID, positionSec: pos, durationSec: dur
                    )
                }
            }
        }
        cancelFastStart(cancelWaiters: !hotShortVideoTarget)
        cancelExpiryRecovery()
        failedExpiryRecoveryOccurrenceID = nil
        pendingPausedSeekPosition = nil
        clearSwitchFeedback()
        let isManualSwitchAction = ["switch", "pan", "quality"].contains(action)
        let switchDonor = isManualSwitchAction && hasVideoOutput ? liveResolution : nil
        let switchStartPosition = mediaState.position
        if switchDonor != nil { switchFeedback = .searching }
        actionError = nil
        if action != "media.retry" { lastCommittedInputs = nil }
        if ["play", "select.item", "next", "previous"].contains(action) { userInitiatedPlayback = true }
        if ["switch", "pan", "quality", "block", "next", "previous"].contains(action),
           nativeStatus == .failed || mediaStopped || liveResolution == nil {
            desiredPlaying = true
            userInitiatedPlayback = true
        }
        let request = action == "block"
            ? ("switch", RuntimeObject())
            : makeResolveRequest(action, parameters: parameters)
        let resolveAction = request.0
        let resolveParameters = request.1
        if snapshot?.player.shortVideo == true, replacesPlaybackTarget {
            if action == "next" || action == "previous" {
                let delta = action == "next" ? 1 : -1
                if let snap = snapshot, let baseIndex = shortVideoPendingTargetIndex ?? shortVideoActiveDirectoryIndex(in: snap) {
                    shortVideoPendingTargetIndex = baseIndex + delta
                } else {
                    shortVideoPendingTargetIndex = nil
                }
            } else {
                resetShortVideoStepTracking()
            }
            if !hotShortVideoTarget {
                shortVideoPreloadCoordinator?.invalidateNeighborsForTransition()
            }
        }
        let detachPreviousOccurrenceID = (snapshot?.player.shortVideo == true && (action == "next" || action == "previous") && !defersPreviousTeardown)
            ? previousResolution?.occurrenceID : nil
        if let previousResolution {
            isChangingPlaybackTarget = true
            if !defersPreviousTeardown {
                liveResolution = nil
                if committingResolution?.occurrenceID == previousResolution.occurrenceID { committingResolution = nil }
                progressReporter.reset()
                mediaState = FilmMediaState()
                nativeStatus = nil
                hasCommittedMedia = false
                mediaStopped = true
                clearActiveVideoCacheEntity()
                mediaStore.notifyChange()
            }
        }
        if let detachPreviousOccurrenceID {
            media.detachDisplayImmediately(for: self, occurrenceID: detachPreviousOccurrenceID)
        }
        queuedCommands.removeAll { $0.mediaIntent || $0.action == "play.progress" }
        if action == "media.retry" {
            shortVideoPreloadCoordinator?.invalidateSettledDirections()
        }
        playbackTask?.cancel()
        if snapshot?.player.shortVideo == true, action == "next" || action == "previous" {
            let direction = action == "next" ? 1 : -1
            shortVideoPreloadCoordinator?.noteSwipe(direction: direction)
        }
        var task: Task<FilmPlaybackSnapshot, Error>?
        task = Task<FilmPlaybackSnapshot, Error> { @MainActor [weak self] in
            guard let self, let owner = task, !Task.isCancelled,
                  self.playbackTask == owner, self.allocatedSessionID == sessionID,
                  !self.closed || self.retained else {
                throw CancellationError()
            }
            await self.playerExitTask?.value
            try Task.checkCancellation()
            guard self.hasActivePlaybackSession, self.allocatedSessionID == sessionID else { throw CancellationError() }
            if let previousResolution {
                if previousProgressWasConfirmed, previousReportsProgress,
                   previousResolution.sessionID == sessionID, let previousProgressFields {
                    do { _ = try await self.transport.call("play.progress", parameters: .object(previousProgressFields)) }
                    catch {
                        if !FilmPlaybackError.isCancelled(error), !FilmPlaybackError.isStaleSession(error),
                           self.playbackTask == owner, !Task.isCancelled {
                            self.actionError = FilmPlaybackError.from(error)
                        }
                    }
                }
                guard self.playbackTask == owner, !Task.isCancelled else { throw CancellationError() }
                if !defersPreviousTeardown {
                    try await self.media.stop(for: self, occurrenceID: previousResolution.occurrenceID)
                    guard self.playbackTask == owner, !Task.isCancelled else { throw CancellationError() }
                    await prewarmTaskToDrain?.value
                    try? await self.shortVideoPreloadCoordinator?.releaseOutsideWindow(keeping: [])
                }
            }
            if !hotShortVideoTarget, previousResolution == nil {
                await prewarmTaskToDrain?.value
                try? await self.shortVideoPreloadCoordinator?.releaseOutsideWindow(keeping: [])
            }
            do {
                let snapshot: FilmPlaybackSnapshot
                if action == "block" {
                    snapshot = try await self.blockAndSwitch(parameters: parameters, sessionID: sessionID, owner: owner)
                } else {
                    snapshot = try await self.resolveAndPlayCore(action: resolveAction, parameters: resolveParameters,
                        sessionID: sessionID, owner: owner, overrideStartPosition: overrideStartPosition,
                        recovery: recovery, replacedResolution: previousResolution)
                }
                guard self.playbackTask == owner, !Task.isCancelled else { throw CancellationError() }
                self.accept(snapshot, reconcileMedia: false)
                if self.switchFeedback == .searching, let switchDonor, let active = self.liveResolution,
                   active.occurrenceID != switchDonor.occurrenceID {
                    self.showSwitchFeedback(.succeeded(undo: FilmSwitchUndoContext(previousCandidateID: switchDonor.candidateID,
                        switchedOccurrenceID: active.occurrenceID, fallbackPosition: switchStartPosition)), seconds: 5)
                }
                return snapshot
            } catch {
                if self.playbackTask == owner, self.hasActivePlaybackSession, self.allocatedSessionID == sessionID,
                   !Task.isCancelled, !FilmPlaybackError.isCancelled(error) {
                    self.isChangingPlaybackTarget = false
                    self.pendingPausedSeekPosition = nil
                    let donorStillPlaying = previousResolution == nil && !self.backgroundPaused && !self.needsRecoveryOnResume
                        && self.nativeStatus != .ended && self.nativeStatus != .failed
                        && self.liveResolution != nil && self.media.canReuseLivePlayback(for: self)
                    if !donorStillPlaying { self.desiredPlaying = false }
                    if let donor = self.liveResolution,
                       previousResolution != nil || action == "media.retry" || donor.sessionID != sessionID || self.backgroundPaused || self.needsRecoveryOnResume {
                        do { try await self.stopMedia(reportProgress: false) }
                        catch { self.mediaStopError = FilmPlaybackError.from(error) }
                        if self.playbackTask == owner, !Task.isCancelled, !FilmPlaybackError.isStaleSession(error) {
                            self.nativeStatus = .failed
                        }
                    }
                }
                throw error
            }
        }
        playbackTask = task
        guard let owned = task else { return nil }
        return Task<Void, Never> { @MainActor [weak self] in
            var failedError: Error?
            do { _ = try await owned.value }
            catch { failedError = error }
            guard let self, self.playbackTask == owned else { return }
            self.playbackTask = nil
            self.isChangingPlaybackTarget = false
            self.isPromotingHotShortVideoTarget = false
            self.resetShortVideoStepTracking()
            if let error = failedError {
                if !self.restoreMissingSession(error, id: sessionID),
                   !FilmPlaybackError.isCancelled(error),
                   self.allocatedSessionID == sessionID,
                   !FilmPlaybackError.isStaleSession(error) {
                    let failure = self.contextualError(error, action: action, isRecovery: recovery != nil)
                    if !isManualSwitchAction || switchDonor == nil || !self.handleSwitchNoMatch(failure) {
                        self.actionError = failure
                    }
                }
                if !FilmPlaybackError.isCancelled(error), !self.hasVideoOutput {
                    self.onShortVideoTransitionReset?(true)
                }
            }
            if self.switchFeedback == .searching { self.switchFeedback = .none }
            if self.snapshot?.current == nil, let snapshot = self.snapshot {
                self.reconcileMediaState(with: snapshot)
            }
        }
    }

    private func clearSwitchFeedback() {
        switchFeedbackDismissTask?.cancel()
        switchFeedbackDismissTask = nil
        pendingSwitchCancel = nil
        if switchFeedback != .none { switchFeedback = .none }
    }

    private func showSwitchFeedback(_ state: FilmSwitchFeedbackState, seconds: Int) {
        if switchFeedback == state { return }
        clearSwitchFeedback()
        switchFeedback = state
        switchFeedbackDismissTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) }
            catch { return }
            self?.clearSwitchFeedback()
        }
    }

    private static func switchNoMatchMessage(for code: String) -> String? {
        switch code {
        case "NO_MATCH": return "暂无匹配片源"
        case "NO_MATCH_SWITCH": return "暂无其他可用片源"
        case "NO_MATCH_PAN": return "暂无匹配网盘片源"
        case "NO_MATCH_QUALITY": return "暂无匹配画质片源"
        default: return nil
        }
    }

    private func handleSwitchNoMatch(_ error: FilmPlaybackError) -> Bool {
        guard let message = Self.switchNoMatchMessage(for: error.code),
              !backgroundPaused, !needsRecoveryOnResume, hasVideoOutput,
              switchFeedback == .searching || switchFeedback == .failed(message: message) else { return false }
        showSwitchFeedback(.failed(message: message), seconds: 3)
        return true
    }

    public func cancelActiveSourceSwitch() {
        guard switchFeedback == .searching, let donor = liveResolution else { return }
        clearSwitchFeedback()
        pendingSwitchCancel = (donor.candidateID, donor.occurrenceID, mediaState.position)
        playbackTask?.cancel()
        if let snapshot { reconcilePendingSwitchCancel(with: snapshot, mayConfirmOriginal: false) }
    }

    private func reconcilePendingSwitchCancel(with value: FilmPlaybackSnapshot, mayConfirmOriginal: Bool) {
        guard let cancel = pendingSwitchCancel, let current = value.current else { return }
        if current.occurrenceID != cancel.previousOccurrenceID {
            pendingSwitchCancel = nil
            undoLastSourceSwitch(to: cancel.previousCandidateID,
                                 position: mediaState.position > 0 ? mediaState.position : cancel.fallbackPosition)
        } else if mayConfirmOriginal, value.stage == "playing" {
            pendingSwitchCancel = nil
        }
    }

    public func undoLastSourceSwitch() {
        guard case .succeeded(let undo) = switchFeedback,
              liveResolution?.occurrenceID == undo.switchedOccurrenceID else { return }
        undoLastSourceSwitch(to: undo.previousCandidateID,
                             position: mediaState.position > 0 ? mediaState.position : undo.fallbackPosition)
    }

    private func undoLastSourceSwitch(to candidateID: String, position: Double) {
        launchMediaIntent("undo_switch", parameters: ["candidateId": .string(candidateID), "position": .number(position)],
                          ui: true, overrideStartPosition: position)
    }

    private func contextualError(_ error: Error, action: String, isRecovery: Bool = false) -> FilmPlaybackError {
        let failure = FilmPlaybackError.from(error)
        if isRecovery || action == "media.retry" { return .init(code: "MEDIA_URL_EXPIRED") }
        guard failure.code == "NO_MATCH" else { return failure }
        switch action {
        case "pan": return .init(code: "NO_MATCH_PAN")
        case "quality": return .init(code: "NO_MATCH_QUALITY")
        case "switch", "block": return .init(code: "NO_MATCH_SWITCH")
        default: return failure
        }
    }

    func enqueue(_ command: Command) {
        if let index = queuedCommands.firstIndex(where: { $0.key == command.key }) {
            queuedCommands[index] = command
        } else if !command.ui, let index = queuedCommands.firstIndex(where: { $0.ui }) {
            queuedCommands.insert(command, at: index)
        } else { queuedCommands.append(command) }
        if commandWorker == nil {
            commandWorker = Task { [weak self] in
                guard let self else { return }
                await self.runCommands()
            }
        }
    }

    private func runCommands() async {
        defer { commandWorker = nil }
        while !queuedCommands.isEmpty, !released, (!closed || retained), !Task.isCancelled {
            if runtimeClosed || recoveryTask != nil || foregroundCheck != nil || reopeningTask != nil || openingTask != nil {
                await waitForSessionExecutionReadyIfNeeded()
                guard !Task.isCancelled, !released, (!closed || retained) else { break }
            }
            if queuedCommands.first?.action == "select.item", restorePresentation != nil {
                await waitForRestoreSettlementIfNeeded()
                guard !Task.isCancelled, !released, (!closed || retained) else { break }
            }
            if let headAction = queuedCommands.first?.action,
               ["shortvideo", "episodes.more", "search.more"].contains(headAction),
               snapshot?.sourcesPending == true {
                await waitForPendingSourcesIfNeeded()
                guard !Task.isCancelled, !released, (!closed || retained) else { break }
            }
            guard !queuedCommands.isEmpty else { break }
            guard let sessionID = allocatedSessionID, hasActivePlaybackSession else { break }
            let command = queuedCommands.removeFirst()
            if command.ui && closed { continue }
            do {
                if command.action == "play.progress" {
                    guard reportsUserProgress else { continue }
                    try await transport.call("play.progress", parameters: .object(command.parameters))
                    continue
                }
                if command.action == "stop" {
                    try await stopMedia(reportProgress: true)
                    userInitiatedPlayback = false
                    liveResolution = nil
                    mediaState = FilmMediaState()
                    nativeStatus = nil
                    mediaStopped = true
                }
                let value = try await callCommand(command.action, fields: command.parameters, sessionID: sessionID)
                guard allocatedSessionID == sessionID else { continue }
                if command.ui, closed { continue }
                accept(value, reconcileMedia: true)
                if command.action == "shortvideo", command.parameters["enabled"] == .bool(false) {
                    await clearShortVideoSessionCache()
                }
            } catch {
                if command.ui, closed { continue }
                if restoreMissingSession(error, id: sessionID) { continue }
                if !FilmPlaybackError.isCancelled(error), allocatedSessionID == sessionID,
                   !queuedCommands.contains(where: { $0.key == command.key }),
                   !FilmPlaybackError.isStaleSession(error) {
                    actionError = FilmPlaybackError.from(error)
                }
            }
        }
    }

    private func makeResolveRequest(_ action: String, parameters: RuntimeObject) -> (String, RuntimeObject) {
        var request = parameters
        switch action {
        case "play":
            return ("play", request)
        case "select.item":
            return directOrEpisodeRequest(parameters)
        case "pan":
            if let provider = request["provider"] { request["pan"] = provider; request["provider"] = nil }
            return ("pan", request)
        case "quality":
            return ("quality", request)
        case "switch", "undo_switch":
            return (action, request)
        case "media.retry":
            return ("retry", request)
        case "next", "previous":
            return (action, request)
        default:
            preconditionFailure("Unexpected resolve action: \(action)")
        }
    }

    private func directOrEpisodeRequest(_ parameters: RuntimeObject) -> (String, RuntimeObject) {
        if let direct = parameters["direct"]?.filmObject {
            return ("direct", ["direct": .object(direct)])
        }
        guard let itemID = parameters["itemId"]?.filmText else { return ("direct", parameters) }
        if itemID.hasPrefix("ep:") {
            let values = itemID.dropFirst(3).split(separator: ":").compactMap { Int($0) }
            guard values.count >= 2 else { return ("direct", ["itemId": .string(itemID)]) }
            var request: RuntimeObject = [
                "season": .number(Double(values[0])), "episode": .number(Double(values[1])),
            ]
            if values.count > 2 { request["globalEpisode"] = .number(Double(values[2])) }
            return ("play", request)
        }
        if itemID.hasPrefix("smart:") {
            let values = itemID.dropFirst(6).split(separator: ":").compactMap { Int($0) }
            guard values.count == 2 else { return ("direct", ["itemId": .string(itemID)]) }
            return ("play", [
                "season": .number(Double(values[0])), "episode": .number(Double(values[1])),
            ])
        }
        return ("direct", ["itemId": .string(itemID)])
    }

    private func blockAndSwitch(parameters: RuntimeObject, sessionID: UUID,
                                owner: Task<FilmPlaybackSnapshot, Error>) async throws -> FilmPlaybackSnapshot {
        guard playbackTask == owner, !Task.isCancelled else { throw CancellationError() }
        let current = snapshot?.current
        guard let candidateID = liveResolution?.candidateID ?? current?.candidateID,
              let occurrenceIDValue = liveResolution?.occurrenceID ?? current?.occurrenceID else {
            throw FilmPlaybackError(code: "MEDIA_UNAVAILABLE")
        }
        let occurrenceID = parameters["occurrenceId"]?.filmText ?? occurrenceIDValue
        let wholeItem = parameters["wholeItem"] == .bool(true)
        let paused = mediaState.paused
        do {
            let blocked = try await transport.call("play.block", parameters: .object([
                "sessionId": .string(sessionID.uuidString.lowercased()),
                "occurrenceId": .string(occurrenceID),
                "wholeItem": .bool(wholeItem),
            ]))
            guard playbackTask == owner, !Task.isCancelled else { throw CancellationError() }
            try await stopMedia(reportProgress: false)
            guard playbackTask == owner, !Task.isCancelled else { throw CancellationError() }
            guard let rawSnapshot = blocked.filmObject?["snapshot"] else { throw FilmPlaybackError.invalidResponse }
            let blockedSnapshot = try FilmPlaybackSnapshot(value: rawSnapshot)
            guard blockedSnapshot.sessionID == sessionID else { throw FilmPlaybackError.invalidResponse }
            accept(blockedSnapshot, reconcileMedia: false)
            playbackPreferences?.notifyLibraryMutated()
            let snapshot = try await resolveAndPlayCore(action: "switch", parameters: [
                "failedCandidateId": .string(candidateID),
                "paused": .bool(paused),
            ], sessionID: sessionID, owner: owner)
            guard playbackTask == owner, !Task.isCancelled else { throw CancellationError() }
            return snapshot
        } catch {
            if playbackTask == owner, mediaStopped, !FilmPlaybackError.isCancelled(error) {
                actionError = FilmPlaybackError.from(error); nativeStatus = .failed
            }
            throw error
        }
    }

    private func callCommand(_ action: String, fields: RuntimeObject, sessionID: UUID) async throws -> FilmPlaybackSnapshot {
        var fields = fields
        fields["sessionId"] = .string(sessionID.uuidString.lowercased()); fields["action"] = .string(action)
        let value = try FilmPlaybackSnapshot(value: await transport.call("session.command", parameters: .object(fields)))
        guard value.sessionID == sessionID else { throw FilmPlaybackError.invalidResponse }
        return value
    }

    public func inspectSource(sourceID: String, refresh: Bool = false) async throws -> FilmSourceInspectResult {
        guard let sessionID = allocatedSessionID, hasActivePlaybackSession else {
            throw FilmPlaybackError(code: "SESSION_NOT_FOUND")
        }
        try Task.checkCancellation()
        let fields: RuntimeObject = [
            "sessionId": .string(sessionID.uuidString.lowercased()),
            "sourceId": .string(sourceID),
            "refresh": .bool(refresh),
        ]
        let value = try await transport.call("browse.inspect", parameters: .object(fields))
        try Task.checkCancellation()
        let result = try FilmSourceInspectResult(value: value)
        guard result.sessionID == sessionID else { throw FilmPlaybackError.invalidResponse }
        return result
    }

    public func commitBrowseSource(sourceID: String, lineID: String? = nil, season: Int? = nil) async throws {
        guard let sessionID = allocatedSessionID, hasActivePlaybackSession else {
            throw FilmPlaybackError(code: "SESSION_NOT_FOUND")
        }
        try Task.checkCancellation()
        var fields: RuntimeObject = [
            "sourceId": .string(sourceID),
        ]
        if let lineID, !lineID.isEmpty {
            fields["lineId"] = .string(lineID)
        }
        if let season {
            fields["season"] = .number(Double(season))
        }
        clearPurePrewarm(resetSessionLatch: false)
        initialPrewarmConsumedSessionID = sessionID
        let next = try await callCommand("browse.source", fields: fields, sessionID: sessionID)
        try Task.checkCancellation()
        guard allocatedSessionID == sessionID, !closed || retained else {
            throw FilmPlaybackError(code: "CANCELLED")
        }
        if restorePresentation != nil {
            restorePresentation = nil
            resumeSessionReadyWaiters()
        }
        accept(next, reconcileMedia: false)
    }

    @discardableResult
    public func selectItem(_ itemID: String) -> Task<Void, Never>? {
        desiredPlaying = true
        userInitiatedPlayback = true
        acknowledgedErrorTokens.removeAll()
        let direct = (snapshot?.directory.items ?? []).first(where: { $0.id == itemID })?.direct
            ?? (snapshot?.directory.rawItems ?? []).first(where: { $0.id == itemID })?.direct
        if !runtimeClosed,
           let resolution = liveResolution,
           media.isCurrent(sessionID: resolution.sessionID, occurrenceID: resolution.occurrenceID),
           direct == nil,
           resolution.mode == "smart",
           let resolvedCurrent = resolution.snapshot.current,
           snapshot?.sourceMenu.selectedID == resolution.snapshot.sourceMenu.selectedID,
           snapshot?.lineMenu.selectedID == resolution.snapshot.lineMenu.selectedID,
           snapshot?.current?.occurrenceID == resolution.occurrenceID,
           snapshot?.current?.candidateID == resolution.candidateID,
           matchesCurrentEpisode(itemID: itemID, resolvedCurrent: resolvedCurrent) {
            activatePlayback()
            return nil
        }
        var fields: RuntimeObject = ["itemId": .string(itemID)]
        if let direct {
            fields["direct"] = .object(direct)
        }
        return send("select.item", parameters: fields)
    }

    private func matchesCurrentEpisode(itemID: String, resolvedCurrent: FilmPlayerCurrent) -> Bool {
        if snapshot?.directory.items.contains(where: { $0.id == itemID && $0.active }) == true {
            return true
        }
        if itemID.hasPrefix("ep:") {
            let values = itemID.dropFirst(3).split(separator: ":").compactMap { Int($0) }
            guard values.count >= 2 else { return false }
            guard resolvedCurrent.season == values[0], resolvedCurrent.episode == values[1] else { return false }
            if values.count > 2, let global = resolvedCurrent.globalEpisode {
                return global == values[2]
            }
            return true
        }
        if itemID.hasPrefix("smart:") {
            let values = itemID.dropFirst(6).split(separator: ":").compactMap { Int($0) }
            guard values.count == 2 else { return false }
            return resolvedCurrent.season == values[0] && resolvedCurrent.episode == values[1]
        }
        return false
    }

    @discardableResult
    public func command(_ action: String, parameters: RuntimeObject = [:]) -> Task<Void, Never>? {
        acknowledgedErrorTokens.removeAll()
        if action == "media.retry", snapshot?.player.canRetry != true { return nil }
        actionError = nil
        return send(action, parameters: parameters)
    }

    private static let resolveActions: Set<String> = [
        "play", "select.item", "pan", "quality", "switch", "undo_switch", "next", "previous", "media.retry",
    ]
}

@MainActor
extension FilmPlaybackModel {
    func resumePlaybackTask(_ task: Task<FilmPlaybackSnapshot, Error>) async throws -> FilmPlaybackSnapshot {
        try await task.value
    }

    func recoverUpstreamExpiry(entityID: String, excludeCandidateIDs: [String] = [],
                               skipSameSourceRefresh: Bool? = nil) async -> Bool {
        if let existing = expiryRecoveryTask, expiryRecoveryEntityID == entityID {
            return await existing.value
        }
        let task = Task<Bool, Never> { @MainActor [weak self] in
            guard let self else { return false }
            return await self.performUpstreamExpiryRecovery(
                entityID: entityID,
                excludeCandidateIDs: excludeCandidateIDs,
                skipSameSourceRefresh: skipSameSourceRefresh
            )
        }
        expiryRecoveryTask = task
        expiryRecoveryEntityID = entityID
        let result = await task.value
        if expiryRecoveryTask == task {
            expiryRecoveryTask = nil
            expiryRecoveryEntityID = nil
        }
        return result
    }

    private func firstCacheableAddress(in payload: FilmPlayPayload) -> FilmPlayAddress? {
        payload.addresses.first(where: {
            $0.input.decryption == nil && $0.input.format != .hls && $0.input.format != .dash
                && FilmPlaybackMedia.loopbackEntityID(from: $0.url) == nil
                && ($0.url.scheme == "http" || $0.url.scheme == "https")
        })
    }

    private func lockedQualityKey(for resolution: FilmPlayResolution) -> String {
        let candidates: [String?] = [
            fastStartState?.cached.binding.qualityKey,
            snapshot?.player.activeQuality,
            resolution.snapshot.player.activeQuality,
            resolution.snapshot.current?.quality,
            mediaState.decodedQuality?.rawValue,
        ]
        for candidate in candidates {
            let key = FilmResourceQuality.normalizedKey(from: candidate)
            if !key.isEmpty { return key }
        }
        return ""
    }

    private func commitFastStartUpstreamActivation(entityID: String, sessionID: UUID,
                                                   resolved: FilmPlayResolution,
                                                   displayURL: URL?,
                                                   entity: FilmVideoDiskCache.Entity?) async {
        guard allocatedSessionID == sessionID else { return }
        if let displayURL {
            media.updateDisplayURL(forEntityID: entityID, url: displayURL)
            if let entity {
                try? await upsertEpisodeBinding(resolution: resolved, entity: entity,
                                                routeKey: resolved.routeKey, displayURL: displayURL)
            } else {
                try? await videoCache.updateEpisodeDisplayURL(entityID: entityID, url: displayURL)
            }
        }
        do {
            let updated = try await transport.upstreamActivated(sessionID: sessionID, occurrenceID: resolved.occurrenceID)
            if fastStartState?.entityID == entityID { fastStartState = nil }
            accept(updated, reconcileMedia: false)
        } catch {
            if fastStartState?.entityID == entityID { fastStartState = nil }
        }
    }

    private func handleFastStartDownloadTriggered(entityID: String) async {
        guard var state = fastStartState, state.entityID == entityID, !state.downloadTriggered else { return }
        state.downloadTriggered = true
        fastStartState = state
        guard let sessionID = allocatedSessionID, state.sessionID == sessionID else { return }
        guard let resolved = state.activeResolution, !state.needsSameEntityAdoptOnCommit else { return }
        await commitFastStartUpstreamActivation(
            entityID: entityID,
            sessionID: sessionID,
            resolved: resolved,
            displayURL: state.pendingDisplayURL,
            entity: state.pendingEntity
        )
    }

    private func handleStandbyActivationNeeded(entityID: String) async -> Bool {
        if fastStartState == nil, liveResolution?.mediaResolved == false,
           media.activeVideoCacheEntityID(for: self) == entityID {
            return await recoverUpstreamExpiry(entityID: entityID, skipSameSourceRefresh: false)
        }
        guard let state = fastStartState, state.entityID == entityID,
              let sessionID = allocatedSessionID, state.sessionID == sessionID,
              hasActivePlaybackSession else { return false }
        switch state.phase {
        case .standby(let standbyResolved):
            if !standbyResolved.mediaResolved {
                return await recoverUpstreamExpiry(entityID: entityID,
                    excludeCandidateIDs: [standbyResolved.candidateID], skipSameSourceRefresh: false)
            }
            let currentPosition = mediaState.position.isFinite && mediaState.position >= 0 ? mediaState.position : standbyResolved.resumePosition
            let currentPaused = !desiredPlaying
            let title = standbyResolved.sourceInfo["title"]?.filmText ?? standbyResolved.snapshot.work.title
            guard let standbyPlay = standbyResolved.play else { return await recoverUpstreamExpiry(entityID: entityID,
                excludeCandidateIDs: [standbyResolved.candidateID], skipSameSourceRefresh: false) }
            if let payload = try? FilmPlayPayload(value: standbyPlay, occurrenceID: standbyResolved.occurrenceID,
                                                  title: title, position: currentPosition, paused: currentPaused) {
                if let address = firstCacheableAddress(in: payload) {
                    let isLocalCENC = FilmPlaybackMedia.isLocalCENCURL(address.url)
                    let safeDisplayURL = Self.safeNonLoopbackDisplayURL(address.upstreamURL)
                    if let identified = try? await videoCache.identify(address.url, headers: address.input.requestContext.headers) {
                        guard !Task.isCancelled, self.allocatedSessionID == sessionID,
                              self.fastStartState?.entityID == entityID else { return false }
                        if !isLocalCENC, let routeKey = standbyResolved.routeKey, let probeMeta = standbyResolved.probeMeta {
                            _ = try? await transport.call("play.resolve", parameters: .object([
                                "sessionId": .string(sessionID.uuidString.lowercased()),
                                "action": .string("route.identity"), "routeKey": .string(routeKey),
                                "entityId": .string(identified.id), "probeMeta": .object(probeMeta),
                            ]))
                        }
                        if identified.id == entityID {
                            if !isLocalCENC, let routeKey = standbyResolved.routeKey, !routeKey.isEmpty {
                                try? await videoCache.bind(routeKey: routeKey, to: identified)
                            }
                            await media.registerUpstreamRefresh(entityID: entityID, resolution: standbyResolved,
                                                                input: address.input, model: self)
                            if var latest = fastStartState, latest.entityID == entityID {
                                latest.activeResolution = standbyResolved
                                latest.pendingDisplayURL = safeDisplayURL
                                latest.pendingEntity = identified
                                fastStartState = latest
                            }
                            await videoProxy.swapUpstream(entityID: entityID, url: address.url,
                                                          headers: address.input.requestContext.headers,
                                                          displayURL: safeDisplayURL?.absoluteString ?? "")
                            return true
                        }
                        let switched = await switchToDifferentEntity(
                            resolved: standbyResolved, identified: identified, address: address,
                            oldEntityID: entityID, oldRouteKey: state.cached.binding.routeKey,
                            oldOccurrenceID: standbyResolved.occurrenceID, sessionID: sessionID
                        )
                        if switched { return true }
                    }
                } else {
                    let switched = await switchToNonCachedResolution(
                        resolved: standbyResolved, payload: payload,
                        oldEntityID: entityID, oldRouteKey: state.cached.binding.routeKey,
                        oldOccurrenceID: standbyResolved.occurrenceID, sessionID: sessionID
                    )
                    if switched { return true }
                }
            }
            return await recoverUpstreamExpiry(entityID: entityID, excludeCandidateIDs: [standbyResolved.candidateID],
                                               skipSameSourceRefresh: false)
        case .offlineComplete:
            return await recoverUpstreamExpiry(entityID: entityID, skipSameSourceRefresh: true)
        case .pending:
            return false
        }
    }

    private func switchToDifferentEntity(resolved: FilmPlayResolution, identified: FilmVideoDiskCache.Entity,
                                         address: FilmPlayAddress, oldEntityID: String, oldRouteKey: String,
                                         oldOccurrenceID: String, sessionID: UUID) async -> Bool {
        guard !Task.isCancelled, allocatedSessionID == sessionID, hasActivePlaybackSession else { return false }
        let currentPosition = mediaState.position.isFinite && mediaState.position >= 0 ? mediaState.position : resolved.resumePosition
        let currentPaused = !desiredPlaying
        let isLocalCENC = FilmPlaybackMedia.isLocalCENCURL(address.url)
        let safeDisplayURL = Self.safeNonLoopbackDisplayURL(address.upstreamURL)
        do {
            let newLocalURL = try await videoProxy.open(identified, upstream: address.url, headers: address.input.requestContext.headers)
            if !isLocalCENC, let routeKey = resolved.routeKey, !routeKey.isEmpty {
                try? await videoCache.bind(routeKey: routeKey, to: identified)
            }
            let effectiveDisplayURL = safeDisplayURL ?? mediaState.displayURL ?? address.upstreamURL
            try? await upsertEpisodeBinding(resolution: resolved, entity: identified,
                                            routeKey: isLocalCENC ? "" : resolved.routeKey, displayURL: effectiveDisplayURL,
                                            replacedEntityID: oldEntityID)
            videoProxy.setUpstreamUnrecoverableHandler(entityID: identified.id) { [weak self] failedID in
                guard let self else { return false }
                return await self.recoverUpstreamExpiry(entityID: failedID)
            }
            let newInput = try PlaybackVideoInput(
                resourceID: address.input.resourceID, url: newLocalURL, title: address.input.title,
                format: address.input.format == .automatic ? .progressive : address.input.format,
                startPosition: currentPosition, decryption: address.input.decryption,
                requestContext: address.input.requestContext
            )
            let prepared = FilmPreparedVideoInput(input: newInput, displayURL: effectiveDisplayURL)
            let receive: @MainActor (FilmMediaEvent) -> Void = { [weak self] event in
                self?.receiveMedia(event, resolution: resolved)
            }
            committingResolution = resolved
            defer {
                if committingResolution?.sessionID == resolved.sessionID,
                   committingResolution?.occurrenceID == resolved.occurrenceID { committingResolution = nil }
            }
            try await media.play(resolved, inputs: [prepared], paused: currentPaused, model: self,
                                 preservePosition: true, receive: receive)
            guard !Task.isCancelled, allocatedSessionID == sessionID, hasActivePlaybackSession,
                  media.isCurrent(sessionID: sessionID, occurrenceID: resolved.occurrenceID) else { return false }
            progressReporter.fastStartFallbackMeta = nil
            progressReporter.transferConfirmation(from: oldOccurrenceID, to: resolved.occurrenceID)
            queuedCommands.removeAll { $0.action == "play.progress" }
            liveResolution = resolved
            activeVideoCacheEntityID = identified.id
            lastCommittedInputs = (resolved.occurrenceID, resolved.candidateID, [prepared])
            fastStartState = nil
            failedExpiryRecoveryOccurrenceID = nil
            backgroundPaused = false
            needsRecoveryOnResume = false
            mediaStopped = false
            videoProxy.closeEntity(oldEntityID)
            try? await videoCache.discardEntity(entityID: oldEntityID)
            if !oldRouteKey.isEmpty { try? await transport.invalidateRoute(sessionID: sessionID, routeKey: oldRouteKey) }
            if let updated = try? await transport.upstreamActivated(sessionID: sessionID, occurrenceID: resolved.occurrenceID) {
                accept(updated, reconcileMedia: false)
            } else {
                accept(resolved.snapshot, reconcileMedia: false)
            }
            if let state = media.state(sessionID: sessionID, occurrenceID: resolved.occurrenceID) {
                _ = confirmProgressIfReady(state)
                mediaState = state
            }
            nativeStatus = mediaState.paused ? .paused : .playing
            mediaStore.notifyChange()
            return true
        } catch {
            return false
        }
    }

    private func switchToNonCachedResolution(resolved: FilmPlayResolution, payload: FilmPlayPayload,
                                             oldEntityID: String?, oldRouteKey: String,
                                             oldOccurrenceID: String, sessionID: UUID) async -> Bool {
        guard !Task.isCancelled, allocatedSessionID == sessionID, hasActivePlaybackSession else { return false }
        let currentPaused = !desiredPlaying
        let receive: @MainActor (FilmMediaEvent) -> Void = { [weak self] event in
            self?.receiveMedia(event, resolution: resolved)
        }
        committingResolution = resolved
        defer {
            if committingResolution?.sessionID == resolved.sessionID,
               committingResolution?.occurrenceID == resolved.occurrenceID { committingResolution = nil }
        }
        do {
            try await media.play(resolved, inputs: payload.preparedInputs, paused: currentPaused, model: self,
                                 preservePosition: true, receive: receive)
            guard !Task.isCancelled, allocatedSessionID == sessionID, hasActivePlaybackSession,
                  media.isCurrent(sessionID: sessionID, occurrenceID: resolved.occurrenceID) else { return false }
            progressReporter.fastStartFallbackMeta = nil
            progressReporter.transferConfirmation(from: oldOccurrenceID, to: resolved.occurrenceID)
            queuedCommands.removeAll { $0.action == "play.progress" }
            liveResolution = resolved
            activeVideoCacheEntityID = media.activeVideoCacheEntityID(for: self)
            lastCommittedInputs = (resolved.occurrenceID, resolved.candidateID, payload.preparedInputs)
            fastStartState = nil
            failedExpiryRecoveryOccurrenceID = nil
            backgroundPaused = false
            needsRecoveryOnResume = false
            mediaStopped = false
            if let oldEntityID, oldEntityID != activeVideoCacheEntityID {
                videoProxy.closeEntity(oldEntityID)
                try? await videoCache.discardEntity(entityID: oldEntityID)
            }
            if !oldRouteKey.isEmpty { try? await transport.invalidateRoute(sessionID: sessionID, routeKey: oldRouteKey) }
            if let updated = try? await transport.upstreamActivated(sessionID: sessionID, occurrenceID: resolved.occurrenceID) {
                accept(updated, reconcileMedia: false)
            } else {
                accept(resolved.snapshot, reconcileMedia: false)
            }
            if let state = media.state(sessionID: sessionID, occurrenceID: resolved.occurrenceID) {
                _ = confirmProgressIfReady(state)
                mediaState = state
            }
            nativeStatus = mediaState.paused ? .paused : .playing
            mediaStore.notifyChange()
            return true
        } catch {
            return false
        }
    }

    private func performUpstreamExpiryRecovery(entityID: String, excludeCandidateIDs: [String],
                                               skipSameSourceRefresh: Bool?) async -> Bool {
        guard let sessionID = allocatedSessionID, hasActivePlaybackSession,
              let resolution = liveResolution, resolution.sessionID == sessionID,
              activeVideoCacheEntityID == entityID || media.activeVideoCacheEntityID(for: self) == entityID else { return false }
        let currentPosition = mediaState.position.isFinite && mediaState.position >= 0 ? mediaState.position : resolution.resumePosition
        let currentPaused = !desiredPlaying
        let oldRouteKey = resolution.routeKey ?? fastStartState?.cached.binding.routeKey ?? ""
        let oldOccurrenceID = resolution.occurrenceID
        let title = resolution.sourceInfo["title"]?.filmText ?? resolution.snapshot.work.title

        // Step 0: If cache refresh already resolved a valid URL belonging to a different entity, switch directly.
        if let refreshedDifferent = await videoCache.consumeRefreshedDifferentEntity(forEntityID: entityID) {
            if let context = try? PlaybackVideoRequestContext(headers: refreshedDifferent.headers),
               let videoInput = try? PlaybackVideoInput(
                resourceID: "\(resolution.occurrenceID):refreshed", url: refreshedDifferent.url, title: title,
                format: .progressive, startPosition: currentPosition, decryption: nil, requestContext: context
               ) {
                let address = FilmPlayAddress(label: "", url: refreshedDifferent.url,
                                              input: videoInput, upstreamURL: refreshedDifferent.url)
                if await switchToDifferentEntity(resolved: resolution, identified: refreshedDifferent.entity,
                                                 address: address, oldEntityID: entityID,
                                                 oldRouteKey: oldRouteKey, oldOccurrenceID: oldOccurrenceID,
                                                 sessionID: sessionID) {
                    return true
                }
            }
        }

        // Step 1: Same-source refresh_upstream (skipped if cache already confirmed expired via refresh_upstream).
        let cacheAlreadyConfirmedExpired = await videoCache.hasUpstreamRefreshHandler(entityID: entityID)
            && videoCache.isUpstreamExpired(entityID: entityID)
        let isOfflineComplete = fastStartState?.phase.isOfflineComplete == true
        let shouldTrySameSourceRefresh: Bool = {
            if skipSameSourceRefresh == true { return false }
            if cacheAlreadyConfirmedExpired { return false }
            guard !isOfflineComplete, !resolution.candidateID.isEmpty,
                  snapshot?.current?.candidateID == resolution.candidateID else { return false }
            return true
        }()
        if shouldTrySameSourceRefresh {
            if let refreshed = try? await transport.call("play.resolve", parameters: .object([
                "sessionId": .string(sessionID.uuidString.lowercased()),
                "action": .string("refresh_upstream"),
                "candidateId": .string(resolution.candidateID),
            ])), let fields = refreshed.filmObject,
               fields["candidateId"]?.filmText == resolution.candidateID,
               let playValue = fields["play"],
               let payload = try? FilmPlayPayload(value: playValue, occurrenceID: resolution.occurrenceID,
                                                  title: title, position: currentPosition, paused: currentPaused),
               let address = firstCacheableAddress(in: payload),
               let identified = try? await videoCache.identify(address.url, headers: address.input.requestContext.headers) {
                guard !Task.isCancelled, allocatedSessionID == sessionID, hasActivePlaybackSession else { return false }
                if identified.id == entityID {
                    let safeDisplayURL = Self.safeNonLoopbackDisplayURL(address.upstreamURL)
                    await videoProxy.swapUpstream(entityID: entityID, url: address.url,
                                                  headers: address.input.requestContext.headers,
                                                  displayURL: safeDisplayURL?.absoluteString ?? "")
                    if let safeDisplayURL {
                        media.updateDisplayURL(forEntityID: entityID, url: safeDisplayURL)
                        try? await videoCache.updateEpisodeDisplayURL(entityID: entityID, url: safeDisplayURL)
                    }
                    if let updated = try? await transport.upstreamActivated(sessionID: sessionID, occurrenceID: resolution.occurrenceID) {
                        accept(updated, reconcileMedia: false)
                    }
                    fastStartState = nil
                    failedExpiryRecoveryOccurrenceID = nil
                    mediaStore.notifyChange()
                    return true
                }
                if await switchToDifferentEntity(resolved: resolution, identified: identified, address: address,
                                                 oldEntityID: entityID, oldRouteKey: oldRouteKey,
                                                 oldOccurrenceID: oldOccurrenceID, sessionID: sessionID) {
                    return true
                }
            }
        }

        // Step 2: Lock-quality auto-switch deduplicated loop.
        let canAutoSwitch = resolution.canAutoSwitch && (snapshot?.player.canAutoSwitch ?? resolution.canAutoSwitch)
        let lockedQuality = lockedQualityKey(for: resolution)
        guard canAutoSwitch, !lockedQuality.isEmpty else {
            failedExpiryRecoveryOccurrenceID = oldOccurrenceID
            return false
        }
        var attemptedCandidates: [String] = []
        func appendAttempted(_ id: String?) {
            guard let id, !id.isEmpty, !attemptedCandidates.contains(id) else { return }
            attemptedCandidates.append(id)
        }
        appendAttempted(resolution.candidateID)
        appendAttempted(fastStartState?.cached.binding.candidateID)
        for id in excludeCandidateIDs { appendAttempted(id) }

        while !Task.isCancelled {
            guard allocatedSessionID == sessionID, hasActivePlaybackSession, !closed || retained else { return false }
            let switchRequest: RuntimeObject = [
                "sessionId": .string(sessionID.uuidString.lowercased()),
                "action": .string("switch"),
                "mode": .string("smart"),
                "lockQuality": .string(lockedQuality),
                "excludeCandidateIds": .array(attemptedCandidates.map(RuntimeValue.string)),
                "position": .number(currentPosition),
                "paused": .bool(currentPaused),
                "failureCode": .string("MEDIA_URL_EXPIRED"),
            ]
            let resolved: FilmPlayResolution
            do {
                let value = try await transport.call("play.resolve", parameters: .object(switchRequest))
                resolved = try FilmPlayResolution(value: value)
            } catch {
                break
            }
            guard !Task.isCancelled, allocatedSessionID == sessionID, hasActivePlaybackSession,
                  resolved.sessionID == sessionID else { return false }
            if attemptedCandidates.contains(resolved.candidateID) { break }
            appendAttempted(resolved.candidateID)

            let candidateTitle = resolved.sourceInfo["title"]?.filmText ?? resolved.snapshot.work.title
            guard let play = resolved.play,
                  let payload = try? FilmPlayPayload(value: play, occurrenceID: resolved.occurrenceID,
                                                     title: candidateTitle, position: currentPosition,
                                                     paused: currentPaused) else { continue }
            if let address = firstCacheableAddress(in: payload) {
                let isLocalCENC = FilmPlaybackMedia.isLocalCENCURL(address.url)
                let safeDisplayURL = Self.safeNonLoopbackDisplayURL(address.upstreamURL)
                let identified: FilmVideoDiskCache.Entity
                do {
                    identified = try await videoCache.identify(address.url, headers: address.input.requestContext.headers)
                } catch {
                    if Task.isCancelled { return false }
                    continue
                }
                guard !Task.isCancelled, allocatedSessionID == sessionID, hasActivePlaybackSession else { return false }
                if !isLocalCENC, let routeKey = resolved.routeKey, let probeMeta = resolved.probeMeta {
                    _ = try? await transport.call("play.resolve", parameters: .object([
                        "sessionId": .string(sessionID.uuidString.lowercased()),
                        "action": .string("route.identity"), "routeKey": .string(routeKey),
                        "entityId": .string(identified.id), "probeMeta": .object(probeMeta),
                    ]))
                }
                if identified.id == entityID {
                    if !isLocalCENC, let routeKey = resolved.routeKey, !routeKey.isEmpty {
                        try? await videoCache.bind(routeKey: routeKey, to: identified)
                    }
                    let effectiveDisplayURL = safeDisplayURL ?? mediaState.displayURL ?? address.upstreamURL
                    try? await upsertEpisodeBinding(resolution: resolved, entity: identified,
                                                    routeKey: isLocalCENC ? "" : resolved.routeKey, displayURL: effectiveDisplayURL)
                    progressReporter.fastStartFallbackMeta = nil
                    progressReporter.transferConfirmation(from: oldOccurrenceID, to: resolved.occurrenceID)
                    queuedCommands.removeAll { $0.action == "play.progress" }
                    liveResolution = resolved
                    let receive: @MainActor (FilmMediaEvent) -> Void = { [weak self] event in
                        self?.receiveMedia(event, resolution: resolved)
                    }
                    _ = media.adoptSameEntityPlayback(
                        sessionID: resolved.sessionID, occurrenceID: resolved.occurrenceID,
                        entityID: entityID, displayURL: safeDisplayURL, model: self,
                        preserveDisplayURL: safeDisplayURL == nil, receive: receive
                    )
                    await media.registerUpstreamRefresh(entityID: entityID, resolution: resolved,
                                                        input: address.input, model: self)
                    await videoProxy.swapUpstream(entityID: entityID, url: address.url,
                                                  headers: address.input.requestContext.headers,
                                                  displayURL: safeDisplayURL?.absoluteString ?? "")
                    if let updated = try? await transport.upstreamActivated(sessionID: sessionID, occurrenceID: resolved.occurrenceID) {
                        accept(updated, reconcileMedia: false)
                    } else {
                        accept(resolved.snapshot, reconcileMedia: false)
                    }
                    fastStartState = nil
                    failedExpiryRecoveryOccurrenceID = nil
                    mediaStore.notifyChange()
                    return true
                }
                if await switchToDifferentEntity(resolved: resolved, identified: identified, address: address,
                                                 oldEntityID: entityID, oldRouteKey: oldRouteKey,
                                                 oldOccurrenceID: oldOccurrenceID, sessionID: sessionID) {
                    return true
                }
            } else {
                if await switchToNonCachedResolution(resolved: resolved, payload: payload,
                                                     oldEntityID: entityID, oldRouteKey: oldRouteKey,
                                                     oldOccurrenceID: oldOccurrenceID, sessionID: sessionID) {
                    return true
                }
            }
        }
        failedExpiryRecoveryOccurrenceID = oldOccurrenceID
        return false
    }

    private func recoverNonCachedUpstreamExpiry(resolution: FilmPlayResolution, position: Double, paused: Bool) async -> Bool {
        guard let sessionID = allocatedSessionID, hasActivePlaybackSession,
              resolution.sessionID == sessionID else { return false }
        let currentPosition = position.isFinite && position >= 0 ? position : resolution.resumePosition
        let title = resolution.sourceInfo["title"]?.filmText ?? resolution.snapshot.work.title
        // Step 1: Same-source refresh_upstream
        if !resolution.candidateID.isEmpty, snapshot?.current?.candidateID == resolution.candidateID {
            if let refreshed = try? await transport.call("play.resolve", parameters: .object([
                "sessionId": .string(sessionID.uuidString.lowercased()),
                "action": .string("refresh_upstream"),
                "candidateId": .string(resolution.candidateID),
            ])), let fields = refreshed.filmObject,
               fields["candidateId"]?.filmText == resolution.candidateID,
               let playValue = fields["play"],
               let payload = try? FilmPlayPayload(value: playValue, occurrenceID: resolution.occurrenceID,
                                                  title: title, position: currentPosition, paused: paused) {
                let receive: @MainActor (FilmMediaEvent) -> Void = { [weak self] event in
                    self?.receiveMedia(event, resolution: resolution)
                }
                if (try? await media.play(resolution, inputs: payload.preparedInputs, paused: paused, model: self,
                                          preservePosition: true, receive: receive)) != nil,
                   allocatedSessionID == sessionID, media.isCurrent(sessionID: sessionID, occurrenceID: resolution.occurrenceID) {
                    liveResolution = resolution
                    lastCommittedInputs = (resolution.occurrenceID, resolution.candidateID, payload.preparedInputs)
                    mediaStopped = false
                    if let state = media.state(sessionID: sessionID, occurrenceID: resolution.occurrenceID) { mediaState = state }
                    nativeStatus = mediaState.paused ? .paused : .playing
                    return true
                }
            }
        }
        // Step 2: Lock-quality switch loop
        let canAutoSwitch = resolution.canAutoSwitch && (snapshot?.player.canAutoSwitch ?? resolution.canAutoSwitch)
        let lockedQuality = lockedQualityKey(for: resolution)
        guard canAutoSwitch, !lockedQuality.isEmpty else { return false }
        var attemptedCandidates: [String] = []
        if !resolution.candidateID.isEmpty { attemptedCandidates.append(resolution.candidateID) }
        while !Task.isCancelled {
            guard allocatedSessionID == sessionID, hasActivePlaybackSession else { return false }
            let switchRequest: RuntimeObject = [
                "sessionId": .string(sessionID.uuidString.lowercased()),
                "action": .string("switch"),
                "mode": .string("smart"),
                "lockQuality": .string(lockedQuality),
                "excludeCandidateIds": .array(attemptedCandidates.map(RuntimeValue.string)),
                "position": .number(currentPosition),
                "paused": .bool(paused),
                "failureCode": .string("MEDIA_URL_EXPIRED"),
            ]
            let resolved: FilmPlayResolution
            do {
                let value = try await transport.call("play.resolve", parameters: .object(switchRequest))
                resolved = try FilmPlayResolution(value: value)
            } catch { break }
            guard !Task.isCancelled, allocatedSessionID == sessionID, resolved.sessionID == sessionID else { return false }
            if attemptedCandidates.contains(resolved.candidateID) { break }
            attemptedCandidates.append(resolved.candidateID)
            let candidateTitle = resolved.sourceInfo["title"]?.filmText ?? resolved.snapshot.work.title
            guard let play = resolved.play,
                  let payload = try? FilmPlayPayload(value: play, occurrenceID: resolved.occurrenceID,
                                                     title: candidateTitle, position: currentPosition, paused: paused) else { continue }
            if await switchToNonCachedResolution(resolved: resolved, payload: payload,
                                                 oldEntityID: nil, oldRouteKey: resolution.routeKey ?? "",
                                                 oldOccurrenceID: resolution.occurrenceID, sessionID: sessionID) {
                return true
            }
        }
        return false
    }

    private func terminateWithURLExpired(resolution: FilmPlayResolution, error: FilmPlaybackError) {
        desiredPlaying = false
        actionError = FilmPlaybackError(code: "MEDIA_URL_EXPIRED")
        nativeStatus = .failed
        mediaStopped = media.isLocallyDrained(for: self)
        clearActiveVideoCacheEntity()
        finishBackgroundPlayback(sessionID: resolution.sessionID)
        if reportsUserProgress {
            Task { [weak self] in await self?.reportProgressWithFeedback() }
        }
        _ = error
    }

    private func tryFastStartFromLocalCache(action: String, parameters: RuntimeObject, sessionID: UUID,
                                            owner: Task<FilmPlaybackSnapshot, Error>,
                                            overrideStartPosition: Double?,
                                            recovery: CommittedRecoveryContext?,
                                            previousResolution: FilmPlayResolution?) async throws -> FilmPlaybackSnapshot? {
        guard recovery == nil, overrideStartPosition == nil, fastStartState == nil,
              videoCache.isEnabledSnapshot,
              ["play", "direct", "next", "previous", "episode", "season"].contains(action),
              parameters["refresh"] != .bool(true),
              parameters["failedCandidateId"] == nil,
              let currentSnapshot = snapshot else { return nil }
        guard currentSnapshot.player.history?.hasSourceBinding != false else { return nil }
        let targetID = currentSnapshot.work.targetID.hasPrefix("work:")
            ? currentSnapshot.work.targetID : currentSnapshot.targetID
        guard targetID.hasPrefix("work:") else { return nil }

        let history = currentSnapshot.player.history
        var contentKind = currentSnapshot.work.kind == .movie ? "movie" : "tv"
        var season: Int? = nil
        var episode: Int? = nil
        var globalEpisode: Int? = nil
        var directCandidateID: String? = nil
        var lookupHistory: PlayerHistory? = nil

        var targetItemIndex: Int? = nil

        if action == "next" || action == "previous" {
            let items = currentSnapshot.directory.items
            let currentIndex: Int? = (currentSnapshot.player.shortVideo ? shortVideoDispatchedStepIndex : nil)
                ?? items.firstIndex(where: \.active) ?? {
                guard let prev = previousResolution?.snapshot.current else { return nil }
                return items.firstIndex { item in
                    if let ep = prev.episode, let itemEp = item.episode, ep == itemEp {
                        return prev.season == nil || item.season == nil || prev.season == item.season
                    }
                    return !prev.candidateID.isEmpty && item.candidateID == prev.candidateID
                }
            }()
            guard let currentIndex else { return nil }
            let targetIndex = action == "next" ? currentIndex + 1 : currentIndex - 1
            guard items.indices.contains(targetIndex) else { return nil }
            targetItemIndex = targetIndex
            let targetItem = items[targetIndex]
            if currentSnapshot.player.mode == "direct" {
                guard let candID = targetItem.candidateID, !candID.isEmpty else { return nil }
                directCandidateID = candID
            } else {
                contentKind = currentSnapshot.work.kind == .movie ? "movie" : "tv"
                season = targetItem.season ?? currentSnapshot.directory.selectedSeason ?? 0
                episode = targetItem.episode ?? 0
                globalEpisode = targetItem.globalEpisode
                if contentKind == "tv", (episode ?? 0) <= 0 { return nil }
            }
            lookupHistory = nil
        } else if action == "direct" || (action == "play" && currentSnapshot.player.mode == "direct"
                                         && parameters["season"] == nil && parameters["episode"] == nil
                                         && parameters["mode"] != .string("smart")) {
            let itemID = parameters["itemId"]?.filmText
            let resolvedCand: String? = {
                if let itemID {
                    if itemID.hasPrefix("cand:") { return String(itemID.dropFirst(5)) }
                    if let idx = currentSnapshot.directory.items.firstIndex(where: { $0.id == itemID }) {
                        targetItemIndex = idx
                        return currentSnapshot.directory.items[idx].candidateID
                    }
                    if let item = currentSnapshot.directory.rawItems.first(where: { $0.id == itemID }) {
                        return item.candidateID
                    }
                }
                if parameters["direct"] != nil { return nil }
                if let idx = currentSnapshot.directory.items.firstIndex(where: \.active) {
                    targetItemIndex = idx
                    return currentSnapshot.directory.items[idx].candidateID
                }
                return history?.candidateID
            }()
            guard let resolvedCand, !resolvedCand.isEmpty else { return nil }
            directCandidateID = resolvedCand
            if previousResolution == nil, history?.candidateID == resolvedCand {
                lookupHistory = history
            }
        } else if let explicitSeason = parameters["season"]?.filmInteger,
                  let explicitEpisode = parameters["episode"]?.filmInteger, explicitEpisode > 0 {
            contentKind = "tv"
            season = explicitSeason
            episode = explicitEpisode
            globalEpisode = parameters["globalEpisode"]?.filmInteger
            targetItemIndex = currentSnapshot.directory.items.firstIndex {
                $0.episode == explicitEpisode && ($0.season == nil || $0.season == explicitSeason)
            }
            if previousResolution == nil, let history,
               history.episode == explicitEpisode,
               history.season == nil || history.season == explicitSeason {
                lookupHistory = history
            }
        } else {
            guard let workKind = currentSnapshot.work.kind else { return nil }
            contentKind = workKind == .movie ? "movie" : "tv"
            if contentKind == "movie" {
                season = 0
                episode = 0
                lookupHistory = previousResolution == nil ? history : nil
            } else {
                let activeIdx = currentSnapshot.directory.items.firstIndex(where: \.active)
                targetItemIndex = activeIdx
                let activeItem = activeIdx.map { currentSnapshot.directory.items[$0] }
                let resolvedSeason = currentSnapshot.player.activeSeason ?? activeItem?.season ?? history?.season ?? 0
                let resolvedEpisode = currentSnapshot.player.activeEpisode ?? activeItem?.episode ?? history?.episode ?? 0
                guard resolvedEpisode > 0 else { return nil }
                season = resolvedSeason
                episode = resolvedEpisode
                globalEpisode = activeItem?.globalEpisode ?? (history?.episode == resolvedEpisode ? history?.globalEpisode : nil)
                if previousResolution == nil, let history,
                   history.episode == resolvedEpisode,
                   history.season == nil || history.season == resolvedSeason {
                    lookupHistory = history
                }
            }
        }

        let targetShortVideoOrder: Int?
        let shortVideoSavedRecord: (position: Double, duration: Double)?
        if currentSnapshot.player.shortVideo {
            let targetItem = targetItemIndex.flatMap {
                currentSnapshot.directory.items.indices.contains($0) ? currentSnapshot.directory.items[$0] : nil
            }
            let order = Self.shortVideoEpisodeOrder(
                globalEpisode: globalEpisode ?? targetItem?.globalEpisode,
                season: season ?? targetItem?.season ?? currentSnapshot.directory.selectedSeason,
                episode: episode ?? targetItem?.episode,
                fallbackIndex: targetItemIndex
            )
            targetShortVideoOrder = order
            let requestedPos = parameters["position"]?.filmNumber.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
            let pausedRecord = savedShortVideoPausedRecord(sessionID: sessionID, direction: nil, episodeOrder: order)
            if let requestedPos {
                shortVideoSavedRecord = (requestedPos, pausedRecord?.duration ?? 0)
            } else {
                shortVideoSavedRecord = pausedRecord
            }
            if lookupHistory == nil, let saved = shortVideoSavedRecord, saved.position > 0 {
                lookupHistory = try? PlayerHistory(.object([
                    "position": .number(saved.position),
                    "duration": .number(saved.duration),
                    "ended": .bool(false),
                ]))
            }
        } else {
            targetShortVideoOrder = nil
            shortVideoSavedRecord = nil
        }

        let prefs = playbackPreferences?.preferences ?? .defaults
        let cached = try? await videoCache.findFastStartCandidate(
            targetID: targetID,
            contentKind: contentKind,
            season: season,
            episode: episode,
            globalEpisode: globalEpisode,
            directCandidateID: directCandidateID,
            history: lookupHistory,
            preferences: prefs,
            includePartialCandidates: prefs.historyFastStart
        )
        try Task.checkCancellation()
        guard self.hasActivePlaybackSession, self.allocatedSessionID == sessionID,
              self.playbackTask == owner else { throw CancellationError() }
        guard let cached else { return nil }

        clearPurePrewarm()
        let fastStartOccurrenceID = "faststart-\(UUID().uuidString.lowercased())"
        let estimatedPosition: Double = {
            if let saved = shortVideoSavedRecord, saved.position.isFinite, saved.position > 0 {
                let dur = saved.duration > 0 ? saved.duration : cached.binding.durationSec
                return dur.isFinite && dur > 0 ? min(saved.position, dur) : saved.position
            }
            guard let h = lookupHistory, !h.ended, h.position.isFinite, h.position > 0 else { return 0 }
            if h.duration.isFinite, h.duration > 0 { return min(h.position, h.duration) }
            return h.position
        }()
        let startPositionBytes: Int64 = {
            if cached.admission.startBlock > 0 {
                return Int64(cached.admission.startBlock) * Int64(cached.entity.blockSizeBytes)
            }
            let dur = shortVideoSavedRecord.flatMap { $0.duration > 0 ? $0.duration : nil } ?? cached.binding.durationSec
            guard estimatedPosition > 0, dur.isFinite, dur > 0, cached.entity.totalBytes > 0 else { return 0 }
            let ratio = min(1.0, max(0.0, estimatedPosition / dur))
            return min(cached.entity.totalBytes - 1, max(0, Int64(floor(ratio * Double(cached.entity.totalBytes)))))
        }()
        let mode = directCandidateID != nil ? "direct" : "smart"
        let canAutoSwitch = mode == "smart" && currentSnapshot.player.canAutoSwitch
        let displaySnapshot = currentSnapshot.applyingFastStartDisplay(
            cached.binding, occurrenceID: fastStartOccurrenceID, position: estimatedPosition
        )
        let syntheticResolution = FilmPlayResolution(
            sessionID: sessionID,
            occurrenceID: fastStartOccurrenceID,
            candidateID: cached.binding.candidateID,
            mode: mode,
            canAutoSwitch: canAutoSwitch,
            play: .object([:]),
            sourceInfo: [
                "sourceKey": .string(cached.binding.sourceKey),
                "title": .string(currentSnapshot.work.title),
            ],
            resumePosition: estimatedPosition,
            routeKey: cached.binding.routeKey.isEmpty ? nil : cached.binding.routeKey,
            probeMeta: nil,
            entityID: cached.entity.id,
            snapshot: displaySnapshot
        )
        let fallbackMeta = FilmFastStartMeta(
            sourceKey: cached.binding.sourceKey,
            candidateID: cached.binding.candidateID,
            lineLabel: cached.binding.lineLabel,
            fileName: cached.binding.fileName,
            season: cached.binding.season,
            episode: cached.binding.episode,
            globalEpisode: cached.binding.globalEpisode
        )

        let localURL: URL
        do {
            localURL = try await videoProxy.openPending(
                cached.entity,
                completeToTail: cached.admission.completeToTail,
                startPositionBytes: startPositionBytes,
                onDownloadTriggered: { [weak self] triggeredEntityID in
                    Task { @MainActor [weak self] in
                        await self?.handleFastStartDownloadTriggered(entityID: triggeredEntityID)
                    }
                },
                onStandbyActivationNeeded: { [weak self] standbyEntityID in
                    guard let self else { return false }
                    return await self.handleStandbyActivationNeeded(entityID: standbyEntityID)
                },
                onUpstreamUnrecoverable: { [weak self] failedEntityID in
                    guard let self else { return false }
                    return await self.recoverUpstreamExpiry(entityID: failedEntityID)
                }
            )
        } catch {
            if FilmPlaybackError.isCancelled(error) || Task.isCancelled { throw error }
            return nil
        }

        let displayURL = URL(string: cached.binding.displayURL) ?? localURL
        let preparedInput: FilmPreparedVideoInput
        do {
            let input = try PlaybackVideoInput(
                resourceID: "\(fastStartOccurrenceID):0",
                url: localURL,
                title: currentSnapshot.work.title,
                format: .progressive,
                startPosition: estimatedPosition,
                decryption: nil,
                requestContext: try PlaybackVideoRequestContext(headers: [:])
            )
            preparedInput = FilmPreparedVideoInput(input: input, displayURL: displayURL)
        } catch {
            videoProxy.closeEntity(cached.entity.id)
            return nil
        }

        fastStartState = FilmFastStartState(
            entityID: cached.entity.id,
            fastStartOccurrenceID: fastStartOccurrenceID,
            cached: cached,
            sessionID: sessionID,
            mode: mode,
            canAutoSwitch: canAutoSwitch,
            phase: .pending,
            downloadTriggered: false,
            activeResolution: nil,
            pendingDisplayURL: nil,
            pendingEntity: nil,
            pendingRefreshInput: nil,
            needsSameEntityAdoptOnCommit: false,
            pendingDifferentEntity: nil,
            pendingNonCached: nil
        )
        progressReporter.fastStartFallbackMeta = fallbackMeta
        snapshot = displaySnapshot
        presentation = displaySnapshot.retainingLoadedPresentation(presentation)
        activeVideoCacheEntityID = cached.entity.id

        // Start background resolve immediately in parallel with local fast-start so
        // partial-cache reads beyond cached blocks never deadlock waiting for upstream.
        var backgroundParameters = parameters
        if currentSnapshot.player.shortVideo, estimatedPosition > 0, backgroundParameters["position"] == nil {
            backgroundParameters["position"] = .number(estimatedPosition)
        }
        if currentSnapshot.player.shortVideo, action == "next" || action == "previous", let targetItemIndex {
            shortVideoDispatchedStepIndex = targetItemIndex
        }
        fastStartTask?.cancel()
        fastStartTask = Task { @MainActor [weak self] in
            await self?.runBackgroundFastStartResolve(
                sessionID: sessionID,
                resolveAction: action,
                resolveParameters: backgroundParameters,
                cached: cached,
                fastStartOccurrenceID: fastStartOccurrenceID
            )
        }

        let paused = !desiredPlaying
        let receive: @MainActor (FilmMediaEvent) -> Void = { [weak self] event in
            self?.receiveMedia(event, resolution: syntheticResolution)
        }
        committingResolution = syntheticResolution
        defer {
            if committingResolution?.sessionID == syntheticResolution.sessionID,
               committingResolution?.occurrenceID == syntheticResolution.occurrenceID { committingResolution = nil }
        }
        isPromotingHotShortVideoTarget = false
        nativeStatus = .preparing
        do {
            try await media.play(syntheticResolution, inputs: [preparedInput], paused: paused, model: self,
                                 preservePosition: false, receive: receive)
        } catch {
            if FilmPlaybackError.isCancelled(error) || Task.isCancelled {
                cancelFastStart()
                throw error
            }
            // FS-2: Never destroy valid disk cache entities or episode bindings on local play
            // failure/timeout; only clean up the transient fast-start binding and fall back.
            cancelFastStart()
            videoProxy.closeEntity(cached.entity.id)
            await videoCache.clearPendingBinding(entityID: cached.entity.id)
            try? await videoCache.endPlayback(entityID: cached.entity.id)
            activeVideoCacheEntityID = nil
            snapshot = currentSnapshot
            presentation = currentSnapshot.retainingLoadedPresentation(presentation)
            nativeStatus = nil
            return nil
        }
        guard self.hasActivePlaybackSession, self.allocatedSessionID == sessionID,
              self.playbackTask == owner, !Task.isCancelled,
              media.isCurrent(sessionID: sessionID, occurrenceID: fastStartOccurrenceID) else {
            throw CancellationError()
        }
        if desiredPlaying, paused { _ = media.resume(sessionID: sessionID, userInitiated: true) }
        if !desiredPlaying, !paused { _ = media.pause(sessionID: sessionID) }
        isChangingPlaybackTarget = false
        resetShortVideoStepTracking()
        liveResolution = syntheticResolution
        lastCommittedInputs = (fastStartOccurrenceID, cached.binding.candidateID, [preparedInput])
        backgroundPaused = false
        needsRecoveryOnResume = false
        endBackgroundTransitionTask()
        mediaStopped = false

        await applyDeferredFastStartResolutionIfNeeded(
            entityID: cached.entity.id,
            fastStartOccurrenceID: fastStartOccurrenceID,
            sessionID: sessionID
        )
        guard self.hasActivePlaybackSession, self.allocatedSessionID == sessionID,
              self.playbackTask == owner, !Task.isCancelled else {
            throw CancellationError()
        }
        if let resolution = liveResolution,
           let state = media.state(sessionID: resolution.sessionID, occurrenceID: resolution.occurrenceID) {
            _ = confirmProgressIfReady(state)
            mediaState = state
        }
        nativeStatus = mediaState.paused ? .paused : .playing
        if currentSnapshot.player.shortVideo, let currentEntityID = activeVideoCacheEntityID {
            let swipeDir = action == "next" ? 1 : (action == "previous" ? -1 : (shortVideoPreloadCoordinator?.lastSwipeDirection ?? 0))
            await videoCache.registerShortVideoEntity(
                sessionID: sessionID.uuidString.lowercased(), entityID: currentEntityID,
                season: cached.binding.season, episode: cached.binding.episode, globalEpisode: cached.binding.globalEpisode,
                fallbackEpisodeOrder: targetShortVideoOrder ?? 1, swipeDirection: swipeDir, isCurrent: true
            )
        }
        mediaStore.notifyChange()
        return self.snapshot ?? displaySnapshot
    }

    private func applyDeferredFastStartResolutionIfNeeded(entityID: String, fastStartOccurrenceID: String, sessionID: UUID) async {
        guard allocatedSessionID == sessionID, hasActivePlaybackSession,
              var state = fastStartState, state.entityID == entityID,
              state.fastStartOccurrenceID == fastStartOccurrenceID else { return }

        if let pendingDiff = state.pendingDifferentEntity {
            state.pendingDifferentEntity = nil
            fastStartState = state
            let switched = await switchToDifferentEntity(
                resolved: pendingDiff.resolved, identified: pendingDiff.identified, address: pendingDiff.address,
                oldEntityID: entityID, oldRouteKey: state.cached.binding.routeKey,
                oldOccurrenceID: fastStartOccurrenceID, sessionID: sessionID
            )
            if !switched {
                let recovered = await recoverUpstreamExpiry(
                    entityID: entityID, excludeCandidateIDs: [pendingDiff.resolved.candidateID],
                    skipSameSourceRefresh: true
                )
                if !recovered {
                    await videoCache.failPendingUpstream(entityID: entityID,
                                                         error: FilmVideoDiskCache.UpstreamExpiredError())
                }
            }
            return
        }

        if let pendingNonCached = state.pendingNonCached {
            state.pendingNonCached = nil
            fastStartState = state
            let switched = await switchToNonCachedResolution(
                resolved: pendingNonCached.resolved, payload: pendingNonCached.payload,
                oldEntityID: entityID, oldRouteKey: state.cached.binding.routeKey,
                oldOccurrenceID: fastStartOccurrenceID, sessionID: sessionID
            )
            if !switched {
                let recovered = await recoverUpstreamExpiry(
                    entityID: entityID, excludeCandidateIDs: [pendingNonCached.resolved.candidateID],
                    skipSameSourceRefresh: true
                )
                if !recovered {
                    await videoCache.failPendingUpstream(entityID: entityID,
                                                         error: FilmVideoDiskCache.UpstreamExpiredError())
                }
            }
            return
        }

        guard state.needsSameEntityAdoptOnCommit, let resolved = state.activeResolution else { return }
        state.needsSameEntityAdoptOnCommit = false
        if !resolved.mediaResolved {
            state.phase = .standby(resolved)
            state.activeResolution = resolved
        }
        let alreadyTriggered = state.downloadTriggered
        let refreshInput = state.pendingRefreshInput
        let pendingURL = state.pendingDisplayURL
        let pendingEntity = state.pendingEntity
        state.pendingRefreshInput = nil
        fastStartState = state

        progressReporter.fastStartFallbackMeta = nil
        progressReporter.transferConfirmation(from: fastStartOccurrenceID, to: resolved.occurrenceID)
        queuedCommands.removeAll { $0.action == "play.progress" }
        shortVideoPreloadCoordinator?.rebindAnchorOccurrenceID(from: fastStartOccurrenceID, to: resolved.occurrenceID)
        liveResolution = resolved
        let receive: @MainActor (FilmMediaEvent) -> Void = { [weak self] event in
            self?.receiveMedia(event, resolution: resolved)
        }
        _ = media.adoptSameEntityPlayback(
            sessionID: resolved.sessionID,
            occurrenceID: resolved.occurrenceID,
            entityID: entityID,
            model: self,
            preserveDisplayURL: true,
            receive: receive
        )
        if let committed = lastCommittedInputs, committed.occurrenceID == fastStartOccurrenceID {
            lastCommittedInputs = (resolved.occurrenceID, resolved.candidateID, committed.inputs)
        }
        accept(resolved.snapshot, reconcileMedia: false)
        if !resolved.mediaResolved {
            await videoCache.installStandbyDeferred(entityID: entityID)
        }
        if let refreshInput {
            await media.registerUpstreamRefresh(entityID: entityID, resolution: resolved,
                                                input: refreshInput, model: self)
        }
        guard allocatedSessionID == sessionID, hasActivePlaybackSession,
              liveResolution?.occurrenceID == resolved.occurrenceID else { return }
        if !resolved.mediaResolved, await videoCache.hasPendingWaiters(entityID: entityID) {
            _ = await handleStandbyActivationNeeded(entityID: entityID)
        }
        if alreadyTriggered {
            await commitFastStartUpstreamActivation(
                entityID: entityID,
                sessionID: sessionID,
                resolved: resolved,
                displayURL: pendingURL,
                entity: pendingEntity
            )
        }
        if reportsUserProgress && progressReporter.isConfirmed(for: resolved.occurrenceID) {
            await reportProgressWithFeedback()
        }
        considerShortVideoPrewarm(mediaState, resolution: resolved)
    }

    private func runBackgroundFastStartResolve(sessionID: UUID, resolveAction: String,
                                               resolveParameters: RuntimeObject,
                                               cached: FastStartCacheCandidate,
                                               fastStartOccurrenceID: String) async {
        defer {
            if fastStartState == nil || fastStartState?.fastStartOccurrenceID == fastStartOccurrenceID {
                fastStartTask = nil
            }
        }
        let branch: FilmFastStartCache.Branch = cached.admission.isFullyCached ? .complete : .partial
        let normalizedQuality = FilmResourceQuality.normalizedKey(from: cached.binding.qualityKey)
        let fastStartCache = FilmFastStartCache(
            entityID: cached.entity.id,
            branch: branch,
            candidateID: cached.binding.candidateID,
            routeKey: cached.binding.routeKey,
            quality: normalizedQuality.isEmpty ? cached.binding.qualityKey : normalizedQuality,
            panProvider: cached.binding.panProvider,
            sourceKey: cached.binding.sourceKey,
            sourceLabel: cached.binding.sourceLabel,
            siteLabel: cached.binding.siteLabel,
            lineLabel: cached.binding.lineLabel,
            path: cached.binding.filePath,
            fileName: cached.binding.fileName,
            displayURL: cached.binding.displayURL,
            skipMediaResolve: cached.admission.isFullyCached
        )
        var request = resolveParameters
        request["sessionId"] = .string(sessionID.uuidString.lowercased())
        request["action"] = .string(resolveAction)
        if resolveAction == "direct" {
            request["mode"] = .string("direct")
        } else if request["mode"] == nil,
                  resolveAction != "play" || request["season"] != nil || request["episode"] != nil {
            request["mode"] = .string("smart")
        }
        request["paused"] = .bool(!desiredPlaying)
        request["fastStartCache"] = .object(fastStartCache.value)

        var resolvedCandidateIDToExclude: [String] = []
        do {
            panAccounts?.verifyIfNeeded(cached.binding.panProvider.isEmpty ? snapshot?.player.activePan : cached.binding.panProvider)
            let value = try await transport.call("play.resolve", parameters: .object(request))
            try Task.checkCancellation()
            let resolved = try FilmPlayResolution(value: value)
            guard !Task.isCancelled, allocatedSessionID == sessionID, hasActivePlaybackSession,
                  let state = fastStartState, state.entityID == cached.entity.id,
                  state.fastStartOccurrenceID == fastStartOccurrenceID else { return }

            let hasPendingReader = await videoCache.hasPendingWaiters(entityID: cached.entity.id)
            let useBranch1 = !resolved.mediaResolved || (cached.admission.completeToTail && !cached.admission.isFullyCached && !state.downloadTriggered && !hasPendingReader)
            if useBranch1 {
                await videoCache.installStandbyDeferred(entityID: cached.entity.id)
                guard !Task.isCancelled, allocatedSessionID == sessionID, hasActivePlaybackSession,
                      var standbyState = fastStartState, standbyState.entityID == cached.entity.id,
                      standbyState.fastStartOccurrenceID == fastStartOccurrenceID else { return }
                standbyState.phase = .standby(resolved)
                standbyState.activeResolution = resolved
                let mediaReady = media.canReuseLivePlayback(for: self)
                    && liveResolution?.occurrenceID == fastStartOccurrenceID
                if !mediaReady {
                    standbyState.needsSameEntityAdoptOnCommit = true
                    fastStartState = standbyState
                    return
                }
                fastStartState = standbyState
                progressReporter.fastStartFallbackMeta = nil
                progressReporter.transferConfirmation(from: fastStartOccurrenceID, to: resolved.occurrenceID)
                queuedCommands.removeAll { $0.action == "play.progress" }
                shortVideoPreloadCoordinator?.rebindAnchorOccurrenceID(from: fastStartOccurrenceID, to: resolved.occurrenceID)
                liveResolution = resolved
                let receive: @MainActor (FilmMediaEvent) -> Void = { [weak self] event in
                    self?.receiveMedia(event, resolution: resolved)
                }
                _ = media.adoptSameEntityPlayback(
                    sessionID: resolved.sessionID,
                    occurrenceID: resolved.occurrenceID,
                    entityID: cached.entity.id,
                    model: self,
                    preserveDisplayURL: true,
                    receive: receive
                )
                if let committed = lastCommittedInputs, committed.occurrenceID == fastStartOccurrenceID {
                    lastCommittedInputs = (resolved.occurrenceID, resolved.candidateID, committed.inputs)
                }
                accept(resolved.snapshot, reconcileMedia: false)
                if !resolved.mediaResolved && hasPendingReader {
                    _ = await handleStandbyActivationNeeded(entityID: cached.entity.id)
                }
                if reportsUserProgress && progressReporter.isConfirmed(for: resolved.occurrenceID) {
                    await reportProgressWithFeedback()
                }
                considerShortVideoPrewarm(mediaState, resolution: resolved)
                return
            }

            // Branch 2: partial cache or reader already waiting on an uncached block.
            let currentPosition = mediaState.position.isFinite && mediaState.position >= 0 ? mediaState.position : resolved.resumePosition
            let currentPaused = !desiredPlaying
            let title = resolved.sourceInfo["title"]?.filmText ?? resolved.snapshot.work.title
            guard let resolvedPlay = resolved.play else { throw FilmPlaybackError.invalidResponse }
            let payload = try FilmPlayPayload(value: resolvedPlay, occurrenceID: resolved.occurrenceID,
                                              title: title, position: currentPosition, paused: currentPaused)
            if let address = firstCacheableAddress(in: payload) {
                let isLocalCENC = FilmPlaybackMedia.isLocalCENCURL(address.url)
                let safeDisplayURL = Self.safeNonLoopbackDisplayURL(address.upstreamURL)
                resolvedCandidateIDToExclude = [resolved.candidateID]
                let identified = try await videoCache.identify(address.url, headers: address.input.requestContext.headers)
                try Task.checkCancellation()
                guard allocatedSessionID == sessionID, hasActivePlaybackSession,
                      let latestState = fastStartState, latestState.entityID == cached.entity.id,
                      latestState.fastStartOccurrenceID == fastStartOccurrenceID else { return }
                if !isLocalCENC, let routeKey = resolved.routeKey, let probeMeta = resolved.probeMeta {
                    _ = try? await transport.call("play.resolve", parameters: .object([
                        "sessionId": .string(sessionID.uuidString.lowercased()),
                        "action": .string("route.identity"), "routeKey": .string(routeKey),
                        "entityId": .string(identified.id), "probeMeta": .object(probeMeta),
                    ]))
                }
                if identified.id == cached.entity.id {
                    if !isLocalCENC, let routeKey = resolved.routeKey, !routeKey.isEmpty {
                        try? await videoCache.bind(routeKey: routeKey, to: identified)
                    }
                    guard !Task.isCancelled, allocatedSessionID == sessionID, hasActivePlaybackSession,
                          var currentState = fastStartState, currentState.entityID == cached.entity.id,
                          currentState.fastStartOccurrenceID == fastStartOccurrenceID else { return }
                    let alreadyTriggered = currentState.downloadTriggered
                    currentState.activeResolution = resolved
                    currentState.pendingDisplayURL = safeDisplayURL
                    currentState.pendingEntity = identified
                    let mediaReady = media.canReuseLivePlayback(for: self)
                        && liveResolution?.occurrenceID == fastStartOccurrenceID
                    if !mediaReady {
                        currentState.pendingRefreshInput = address.input
                        currentState.needsSameEntityAdoptOnCommit = true
                        fastStartState = currentState
                        await videoProxy.swapUpstream(entityID: cached.entity.id, url: address.url,
                                                      headers: address.input.requestContext.headers,
                                                      displayURL: safeDisplayURL?.absoluteString ?? "")
                        return
                    }
                    fastStartState = currentState
                    progressReporter.fastStartFallbackMeta = nil
                    progressReporter.transferConfirmation(from: fastStartOccurrenceID, to: resolved.occurrenceID)
                    queuedCommands.removeAll { $0.action == "play.progress" }
                    shortVideoPreloadCoordinator?.rebindAnchorOccurrenceID(from: fastStartOccurrenceID, to: resolved.occurrenceID)
                    liveResolution = resolved
                    let receive: @MainActor (FilmMediaEvent) -> Void = { [weak self] event in
                        self?.receiveMedia(event, resolution: resolved)
                    }
                    _ = media.adoptSameEntityPlayback(
                        sessionID: resolved.sessionID,
                        occurrenceID: resolved.occurrenceID,
                        entityID: cached.entity.id,
                        model: self,
                        preserveDisplayURL: true,
                        receive: receive
                    )
                    if let committed = lastCommittedInputs, committed.occurrenceID == fastStartOccurrenceID {
                        lastCommittedInputs = (resolved.occurrenceID, resolved.candidateID, committed.inputs)
                    }
                    await media.registerUpstreamRefresh(entityID: cached.entity.id, resolution: resolved,
                                                        input: address.input, model: self)
                    accept(resolved.snapshot, reconcileMedia: false)
                    await videoProxy.swapUpstream(entityID: cached.entity.id, url: address.url,
                                                  headers: address.input.requestContext.headers,
                                                  displayURL: safeDisplayURL?.absoluteString ?? "")
                    if alreadyTriggered {
                        await commitFastStartUpstreamActivation(
                            entityID: cached.entity.id,
                            sessionID: sessionID,
                            resolved: resolved,
                            displayURL: safeDisplayURL,
                            entity: identified
                        )
                    }
                    if reportsUserProgress && progressReporter.isConfirmed(for: resolved.occurrenceID) {
                        await reportProgressWithFeedback()
                    }
                    considerShortVideoPrewarm(mediaState, resolution: resolved)
                    return
                }
                let mediaReady = media.canReuseLivePlayback(for: self)
                    && liveResolution?.occurrenceID == fastStartOccurrenceID
                if !mediaReady {
                    if var deferredState = fastStartState, deferredState.entityID == cached.entity.id,
                       deferredState.fastStartOccurrenceID == fastStartOccurrenceID {
                        deferredState.pendingDifferentEntity = (resolved, identified, address)
                        fastStartState = deferredState
                    }
                    return
                }
                let switched = await switchToDifferentEntity(
                    resolved: resolved, identified: identified, address: address,
                    oldEntityID: cached.entity.id, oldRouteKey: cached.binding.routeKey,
                    oldOccurrenceID: fastStartOccurrenceID, sessionID: sessionID
                )
                if switched { return }
                throw FilmPlaybackError(code: "MEDIA_URL_EXPIRED")
            } else {
                resolvedCandidateIDToExclude = [resolved.candidateID]
                let mediaReady = media.canReuseLivePlayback(for: self)
                    && liveResolution?.occurrenceID == fastStartOccurrenceID
                if !mediaReady {
                    if var deferredState = fastStartState, deferredState.entityID == cached.entity.id,
                       deferredState.fastStartOccurrenceID == fastStartOccurrenceID {
                        deferredState.pendingNonCached = (resolved, payload)
                        fastStartState = deferredState
                    }
                    return
                }
                let switched = await switchToNonCachedResolution(
                    resolved: resolved, payload: payload,
                    oldEntityID: cached.entity.id, oldRouteKey: cached.binding.routeKey,
                    oldOccurrenceID: fastStartOccurrenceID, sessionID: sessionID
                )
                if switched { return }
                throw FilmPlaybackError(code: "MEDIA_URL_EXPIRED")
            }
        } catch {
            guard !Task.isCancelled, !FilmPlaybackError.isCancelled(error),
                  allocatedSessionID == sessionID, hasActivePlaybackSession,
                  var state = fastStartState, state.entityID == cached.entity.id,
                  state.fastStartOccurrenceID == fastStartOccurrenceID else { return }
            let hasPendingReader = await videoCache.hasPendingWaiters(entityID: cached.entity.id)
            if cached.admission.completeToTail && !state.downloadTriggered && !hasPendingReader {
                state.phase = .offlineComplete
                fastStartState = state
                await videoCache.installOfflineComplete(entityID: cached.entity.id)
                return
            }
            if !media.canReuseLivePlayback(for: self) || liveResolution?.occurrenceID != fastStartOccurrenceID {
                await videoCache.failPendingUpstream(entityID: cached.entity.id,
                                                     error: FilmVideoDiskCache.UpstreamExpiredError())
                return
            }
            let recovered = await recoverUpstreamExpiry(
                entityID: cached.entity.id,
                excludeCandidateIDs: resolvedCandidateIDToExclude,
                skipSameSourceRefresh: true
            )
            if !recovered {
                await videoCache.failPendingUpstream(entityID: cached.entity.id,
                                                     error: FilmVideoDiskCache.UpstreamExpiredError())
            }
        }
    }

    private func resolveAndPlayCore(action: String, parameters: RuntimeObject, sessionID: UUID,
                                    owner: Task<FilmPlaybackSnapshot, Error>, overrideStartPosition: Double? = nil,
                                    recovery: CommittedRecoveryContext? = nil,
                                    replacedResolution: FilmPlayResolution? = nil) async throws -> FilmPlaybackSnapshot {
        var fields = parameters
        let requestedPaused: Bool
        if case .bool(let paused)? = fields["paused"] { requestedPaused = paused }
        else { requestedPaused = false }
        fields["paused"] = .bool(requestedPaused)
        if let load = startPlaybackPreferencesLoadIfNeeded() {
            await load.value
            try Task.checkCancellation()
            guard self.allocatedSessionID == sessionID, self.playbackTask == owner,
                  !Task.isCancelled else { throw CancellationError() }
        }
        var resolveAction = action
        var resolveParameters = fields
        var previousResolution = liveResolution
        var lastMediaError: Error?
        var didRetryExpired = false
        let cacheEntityID = activeVideoCacheEntityID ?? media.activeVideoCacheEntityID(for: self)
        let liveCacheURL = cacheEntityID.flatMap { videoProxy.currentURL(forEntityID: $0) }
        let cacheRouteIsHealthy = cacheEntityID.map {
            !videoCache.isUpstreamExpired(entityID: $0) && liveCacheURL != nil
        } ?? true
        if action == "retry", let recovery, !recovery.runtimeRebind,
           recovery.original.sessionID == sessionID,
           !(usesNodeLoopbackStream && needsRecoveryOnResume), cacheRouteIsHealthy,
           !["HTTP_401", "HTTP_403", "HTTP_410", "MEDIA_HTTP_UNAUTHORIZED", "MEDIA_HTTP_EXPIRED",
             "MEDIA_URL_EXPIRED", "MEDIA_RESOURCE_REVOKED", "MEDIA_READ_REVOKED", "URL_EXPIRED", "UPSTREAM_EXPIRED", "MEDIA_UPSTREAM_EXPIRED"].contains(recovery.triggerCode ?? ""),
           let prior = liveResolution, prior.occurrenceID == recovery.original.occurrenceID,
           let committed = lastCommittedInputs, committed.occurrenceID == prior.occurrenceID {
            let position = recovery.position
            let positionedInputs = try committed.inputs.map { prepared in
                let input = prepared.input
                let url = cacheEntityID.map { _ in Self.isLoopbackURL(input.url) ? (liveCacheURL ?? input.url) : input.url } ?? input.url
                return FilmPreparedVideoInput(input: try PlaybackVideoInput(resourceID: input.resourceID, url: url, title: input.title,
                    format: input.format, startPosition: position, decryption: input.decryption,
                    requestContext: input.requestContext), displayURL: prepared.displayURL)
            }
            do {
                let receive: @MainActor (FilmMediaEvent) -> Void = { [weak self] event in
                    self?.receiveMedia(event, resolution: prior)
                }
                committingResolution = prior
                defer {
                    if committingResolution?.sessionID == prior.sessionID,
                       committingResolution?.occurrenceID == prior.occurrenceID { committingResolution = nil }
                }
                nativeStatus = .preparing
                try await media.play(prior, inputs: positionedInputs, paused: recovery.paused, model: self,
                                     preservePosition: false, receive: receive)
                try Task.checkCancellation()
                guard self.playbackTask == owner, self.hasActivePlaybackSession,
                      media.isCurrent(sessionID: sessionID, occurrenceID: prior.occurrenceID) else { throw CancellationError() }
                liveResolution = prior
                lastCommittedInputs = (prior.occurrenceID, prior.candidateID, positionedInputs)
                activeVideoCacheEntityID = media.activeVideoCacheEntityID(for: self)
                backgroundPaused = false
                needsRecoveryOnResume = false
                mediaStopped = false
                if let state = media.state(sessionID: sessionID, occurrenceID: prior.occurrenceID) { mediaState = state }
                nativeStatus = mediaState.paused ? .paused : .playing
                if let entityID = activeVideoCacheEntityID { await videoCache.resumePrefetchIfNeeded(entityID: entityID) }
                return self.snapshot ?? prior.snapshot
            } catch {
                guard !FilmPlaybackError.isCancelled(error), self.playbackTask == owner,
                      self.hasActivePlaybackSession, !Task.isCancelled else { throw error }
            }
        }

        let shortVideoDirection = resolveAction == "next" ? 1 : (resolveAction == "previous" ? -1 : nil)
        let shortVideoCoordinator = shortVideoDirection.flatMap { direction in
            snapshot?.player.shortVideo == true ? shortVideoPreloadCoordinator : nil
        }
        let hasReadyTargetWarmSlot = isPromotingHotShortVideoTarget &&
            (shortVideoDirection.flatMap { shortVideoCoordinator?.warmSlot(offset: $0) }?.isReady == true)
        if !hasReadyTargetWarmSlot,
           let fastStartSnapshot = try await tryFastStartFromLocalCache(
                action: resolveAction, parameters: resolveParameters, sessionID: sessionID, owner: owner,
                overrideStartPosition: overrideStartPosition, recovery: recovery,
                previousResolution: replacedResolution ?? previousResolution) {
            return fastStartSnapshot
        }

        while true {
            let requestShortVideoDirection = resolveAction == "next" ? 1 : (resolveAction == "previous" ? -1 : nil)
            let requestShortVideoCoordinator = requestShortVideoDirection.flatMap { direction in
                snapshot?.player.shortVideo == true ? shortVideoPreloadCoordinator : nil
            }
            let allowsAutoSwitch = recovery == nil && resolveAction != "retry" && resolveAction != "undo_switch"
            var prefetchedResolution: FilmPlayResolution?
            var inflightPrewarm: (target: PrewarmTarget, task: Task<FilmPlayResolution, Error>)?
            if resolveAction == "play", !didRetryExpired,
               let target = prewarmedResolution?.target,
               matchesPrewarmTarget(target, resolveAction: resolveAction, resolveParameters: resolveParameters,
                                    didRetryExpired: didRetryExpired),
               let cached = prewarmedResolution, cached.resolvedAt.duration(to: .now) <= .seconds(180),
               snapshot?.current?.occurrenceID == cached.resolution.occurrenceID {
                prewarmedResolution = nil
                    prefetchedResolution = cached.resolution
            } else if resolveAction == "play", !didRetryExpired,
                      let inflight = prewarmTask,
                      matchesPrewarmTarget(inflight.target, resolveAction: resolveAction,
                                           resolveParameters: resolveParameters, didRetryExpired: didRetryExpired) {
                inflightPrewarm = inflight
            } else {
                clearPurePrewarm()
            }
            var request = resolveParameters
            request["sessionId"] = .string(sessionID.uuidString.lowercased())
            request["action"] = .string(resolveAction)
            if resolveAction == "direct" { request["mode"] = .string("direct") }
            else if request["mode"] == nil,
                    resolveAction != "play" || request["season"] != nil || request["episode"] != nil {
                request["mode"] = .string("smart")
            }
            // A hot Node session can keep its UUID across rebind. Do not promote
            // a suspended occurrence after route revocation or native failure.
            let rebuildingRoute = resolveAction == "play" && needsRecoveryOnResume &&
                liveResolution?.sessionID == sessionID && snapshot?.current?.occurrenceID == liveResolution?.occurrenceID
            request["paused"] = .bool(!desiredPlaying || rebuildingRoute)
            let requestShortVideoTargetIndex: Int? = {
                guard snapshot?.player.shortVideo == true, let dir = requestShortVideoDirection,
                      let snap = snapshot, !snap.directory.items.isEmpty else { return nil }
                guard let baseIndex = shortVideoDispatchedStepIndex ?? shortVideoActiveDirectoryIndex(in: snap) else { return nil }
                let targetIndex = baseIndex + dir
                return snap.directory.items.indices.contains(targetIndex) ? targetIndex : nil
            }()
            let shortVideoTargetOrder: Int? = {
                guard snapshot?.player.shortVideo == true,
                      ["next", "previous", "episode", "play", "direct"].contains(resolveAction) else { return nil }
                if requestShortVideoDirection != nil {
                    guard let targetIndex = requestShortVideoTargetIndex,
                          let snap = snapshot, snap.directory.items.indices.contains(targetIndex) else { return nil }
                    let item = snap.directory.items[targetIndex]
                    return Self.shortVideoEpisodeOrder(
                        globalEpisode: item.globalEpisode,
                        season: item.season ?? snap.directory.selectedSeason,
                        episode: item.episode,
                        fallbackIndex: targetIndex
                    )
                }
                if let ep = resolveParameters["episode"]?.filmInteger, ep > 0 {
                    return Self.shortVideoEpisodeOrder(
                        globalEpisode: resolveParameters["globalEpisode"]?.filmInteger,
                        season: resolveParameters["season"]?.filmInteger ?? snapshot?.directory.selectedSeason,
                        episode: ep,
                        fallbackIndex: nil
                    )
                }
                if let itemID = resolveParameters["itemId"]?.filmText,
                   let idx = snapshot?.directory.items.firstIndex(where: { $0.id == itemID }),
                   let item = snapshot?.directory.items[idx] {
                    return Self.shortVideoEpisodeOrder(
                        globalEpisode: item.globalEpisode,
                        season: item.season ?? snapshot?.directory.selectedSeason,
                        episode: item.episode,
                        fallbackIndex: idx
                    )
                }
                return shortVideoEpisodeOrder(for: snapshot, current: snapshot?.current)
            }()
            let shortVideoSavedRecord = savedShortVideoPausedRecord(
                sessionID: sessionID,
                direction: isPromotingHotShortVideoTarget ? requestShortVideoDirection : nil,
                episodeOrder: shortVideoTargetOrder
            )
            let shortVideoSavedPosition = shortVideoSavedRecord?.position
            if request["position"] == nil, overrideStartPosition == nil,
               let savedPos = shortVideoSavedPosition, savedPos > 0 {
                request["position"] = .number(savedPos)
            }
            if let direction = requestShortVideoDirection,
               let local = requestShortVideoCoordinator?.localWarmCandidate(offset: direction),
               requestShortVideoCoordinator?.hasLocalWarmSlot(offset: direction) == true {
                let binding = local.binding
                request["fastStartCache"] = .object(FilmFastStartCache(
                    entityID: local.entity.id, branch: .complete, candidateID: binding.candidateID,
                    routeKey: binding.routeKey, quality: binding.qualityKey, panProvider: binding.panProvider,
                    sourceKey: binding.sourceKey, sourceLabel: binding.sourceLabel, siteLabel: binding.siteLabel,
                    lineLabel: binding.lineLabel, path: binding.filePath, fileName: binding.fileName,
                    displayURL: binding.displayURL, skipMediaResolve: true).value)
            }
            do {
                if prefetchedResolution == nil, let inflightPrewarm {
                    do {
                        let resolution = try await inflightPrewarm.task.value
                        if matchesPrewarmTarget(inflightPrewarm.target, resolveAction: resolveAction,
                                                resolveParameters: resolveParameters, didRetryExpired: didRetryExpired) {
                            prefetchedResolution = resolution
                            if prewarmTask?.target == inflightPrewarm.target { prewarmTask = nil }
                            if prewarmedResolution?.target == inflightPrewarm.target { prewarmedResolution = nil }
                        }
                    } catch {
                        if prewarmTask?.target == inflightPrewarm.target { prewarmTask = nil }
                        if prewarmedResolution?.target == inflightPrewarm.target { prewarmedResolution = nil }
                        if Task.isCancelled || self.playbackTask != owner { throw error }
                    }
                }
                let resolution: FilmPlayResolution
                if let prefetchedResolution {
                    resolution = prefetchedResolution
                } else {
                    if let targetIndex = requestShortVideoTargetIndex, !didRetryExpired {
                        shortVideoDispatchedStepIndex = targetIndex
                    }
                    panAccounts?.verifyIfNeeded(request["pan"]?.filmText ?? snapshot?.current?.provider ?? snapshot?.player.activePan)
                    let value = try await transport.call("play.resolve", parameters: .object(request))
                    resolution = try FilmPlayResolution(value: value)
                }
                try Task.checkCancellation()
                guard self.hasActivePlaybackSession, self.allocatedSessionID == sessionID,
                      self.playbackTask == owner, resolution.sessionID == sessionID else { throw CancellationError() }
                if let recovery, !isSameCommittedFile(recovery.original, resolution, runtimeRebind: recovery.runtimeRebind) {
                    throw FilmPlaybackError(code: "MEDIA_URL_EXPIRED")
                }
                let canAutoSwitch = allowsAutoSwitch && resolution.canAutoSwitch
                accept(resolution.snapshot, reconcileMedia: false)
                actionError = nil

                guard let current = resolution.snapshot.current,
                      current.occurrenceID == resolution.occurrenceID,
                      current.candidateID == resolution.candidateID else {
                    throw FilmPlaybackError.invalidResponse
                }
                let paused = !desiredPlaying
                if !resolution.mediaResolved, let direction = requestShortVideoDirection,
                   let coordinator = requestShortVideoCoordinator,
                   coordinator.hasLocalWarmSlot(offset: direction),
                   let local = coordinator.localWarmCandidate(offset: direction) {
                    let receive: @MainActor (FilmMediaEvent) -> Void = { [weak self] event in
                        self?.receiveMedia(event, resolution: resolution)
                    }
                    committingResolution = resolution
                    defer {
                        if committingResolution?.sessionID == resolution.sessionID,
                           committingResolution?.occurrenceID == resolution.occurrenceID { committingResolution = nil }
                    }
                    let promoted = try await coordinator.promote(resolution.occurrenceID, direction: direction,
                        paused: paused, previousOffset: -direction, receive: receive)
                    isPromotingHotShortVideoTarget = false
                    guard promoted, media.isCurrent(sessionID: sessionID, occurrenceID: resolution.occurrenceID) else {
                        throw FilmPlaybackError(code: "MEDIA_UNAVAILABLE")
                    }
                    guard self.hasActivePlaybackSession, self.allocatedSessionID == sessionID,
                          self.playbackTask == owner, !Task.isCancelled else {
                        throw CancellationError()
                    }
                    if desiredPlaying, paused { _ = media.resume(sessionID: sessionID, userInitiated: true) }
                    if !desiredPlaying, !paused { _ = media.pause(sessionID: sessionID) }
                    await videoCache.installStandbyDeferred(entityID: local.entity.id)
                    progressReporter.reset()
                    isChangingPlaybackTarget = false
                    resetShortVideoStepTracking()
                    liveResolution = resolution
                    lastCommittedInputs = (resolution.occurrenceID, resolution.candidateID, [local.input])
                    activeVideoCacheEntityID = media.activeVideoCacheEntityID(for: self) ?? local.entity.id
                    hasCommittedMedia = true
                    accept(resolution.snapshot, reconcileMedia: false)
                    let fallbackOrder = resolution.snapshot.directory.items.firstIndex(where: \.active).map { $0 + 1 } ?? 1
                    await videoCache.registerShortVideoEntity(
                        sessionID: resolution.sessionID.uuidString.lowercased(), entityID: local.entity.id,
                        season: local.binding.season, episode: local.binding.episode, globalEpisode: local.binding.globalEpisode,
                        fallbackEpisodeOrder: fallbackOrder, swipeDirection: direction, isCurrent: true
                    )
                    let windowPosBytes: Int64 = {
                        guard let saved = shortVideoSavedRecord, saved.position > 0, local.entity.totalBytes > 0 else { return 0 }
                        let dur = saved.duration > 0 ? saved.duration : local.binding.durationSec
                        guard dur.isFinite, dur > 0 else { return 0 }
                        let ratio = min(1.0, max(0.0, saved.position / dur))
                        return min(local.entity.totalBytes - 1, max(0, Int64(floor(ratio * Double(local.entity.totalBytes)))))
                    }()
                    try? await videoCache.updatePlaybackWindow(for: local.entity, positionBytes: windowPosBytes, completeToTail: true)
                    mediaStopped = false
                    backgroundPaused = false
                    needsRecoveryOnResume = false
                    endBackgroundTransitionTask()
                    if let state = media.state(sessionID: sessionID, occurrenceID: resolution.occurrenceID) {
                        _ = confirmProgressIfReady(state)
                        mediaState = state
                    }
                    nativeStatus = mediaState.paused ? .paused : .playing
                    mediaStore.notifyChange()
                    if await videoCache.hasPendingWaiters(entityID: local.entity.id) {
                        _ = await handleStandbyActivationNeeded(entityID: local.entity.id)
                    }
                    considerShortVideoPrewarm(mediaState, resolution: resolution)
                    if reportsUserProgress && !mediaState.paused { await reportProgressWithFeedback() }
                    return self.snapshot ?? resolution.snapshot
                }
                guard let resolutionPlay = resolution.play else { throw FilmPlaybackError.invalidResponse }
                // Node promotes an existing prewarm in place. Keep its prepared native lease.
                if overrideStartPosition == nil, !paused, !needsRecoveryOnResume, liveResolution?.occurrenceID == resolution.occurrenceID,
                   media.isCurrent(sessionID: sessionID, occurrenceID: resolution.occurrenceID),
                   media.resume(sessionID: sessionID, userInitiated: true) {
                    liveResolution = resolution
                    return self.snapshot ?? resolution.snapshot
                }
                let cache: FilmPlayPayloadCache
                if let existing = shortVideoEpisodeCache { cache = existing }
                else {
                    cache = FilmPlayPayloadCache(sessionID: sessionID)
                    shortVideoEpisodeCache = cache
                }
                let effectiveStartPosition = overrideStartPosition ?? shortVideoSavedPosition ?? resolution.resumePosition
                let payload: FilmPlayPayload
                if overrideStartPosition != nil || shortVideoSavedPosition != nil {
                    payload = try FilmPlayPayload(value: resolutionPlay,
                        occurrenceID: resolution.occurrenceID,
                        title: resolution.sourceInfo["title"]?.filmText ?? resolution.snapshot.work.title,
                        position: effectiveStartPosition, paused: paused)
                } else if let cached = cache.payload(for: resolution.occurrenceID) { payload = cached }
                else {
                    payload = try FilmPlayPayload(value: resolutionPlay,
                        occurrenceID: resolution.occurrenceID,
                        title: resolution.sourceInfo["title"]?.filmText ?? resolution.snapshot.work.title,
                        position: resolution.resumePosition, paused: paused)
                    cache.insert(payload, for: resolution.occurrenceID)
                }
                let inputs: [FilmPreparedVideoInput]
                do {
                    inputs = try await playbackInputs(for: payload, routeKey: resolution.routeKey,
                        probeMeta: resolution.probeMeta, resolution: resolution, activateWindow: false,
                        allowReuseActiveEntity: recovery == nil && resolveAction != "retry"
                            && !needsRecoveryOnResume && media.canReuseLivePlayback(for: self))
                } catch {
                    guard !FilmPlaybackError.isCancelled(error), self.allocatedSessionID == sessionID,
                          self.playbackTask == owner, !Task.isCancelled else { throw error }
                    if canAutoSwitch, resolution.mode == "smart", let status = actualFailureStatus(error) {
                        lastMediaError = error
                        previousResolution = resolution
                        resolveAction = "switch"
                        resolveParameters = ["failedCandidateId": .string(resolution.candidateID),
                            "failureCode": .string("HTTP_\(status)"), "failureStatus": .number(Double(status)),
                            "paused": .bool(requestedPaused)]
                        if let routeKey = resolution.routeKey { resolveParameters["routeKey"] = .string(routeKey) }
                        continue
                    }
                    throw error
                }
                let preservePosition = overrideStartPosition == nil && !paused && !needsRecoveryOnResume &&
                    preservesPosition(from: previousResolution, to: resolution) && preservesPosition(from: liveResolution, to: resolution)
                let receive: @MainActor (FilmMediaEvent) -> Void = { [weak self] event in
                    self?.receiveMedia(event, resolution: resolution)
                }
                committingResolution = resolution
                defer { if committingResolution?.sessionID == resolution.sessionID, committingResolution?.occurrenceID == resolution.occurrenceID { committingResolution = nil } }
                var didPromoteWarmSlot = false
                if self.snapshot?.player.shortVideo == true, (action == "next" || action == "previous"),
                   let coordinator = try? ensureShortVideoPreloadCoordinator(sessionID: sessionID),
                   (coordinator.hasWarmSlot(resolution.occurrenceID) ||
                    (isPromotingHotShortVideoTarget && coordinator.warmSlot(offset: action == "next" ? 1 : -1)?.isReady == true)) {
                    do {
                        didPromoteWarmSlot = try await coordinator.promote(
                            resolution.occurrenceID,
                            direction: action == "next" ? 1 : -1,
                            paused: paused,
                            previousOffset: action == "next" ? -1 : 1,
                            receive: receive
                        )
                    } catch {
                        if FilmPlaybackError.isCancelled(error) || Task.isCancelled { throw error }
                        cache.invalidate(occurrenceID: resolution.occurrenceID)
                    }
                }
                if didPromoteWarmSlot {
                    progressReporter.reset()
                    isChangingPlaybackTarget = false
                    isPromotingHotShortVideoTarget = false
                } else {
                    isPromotingHotShortVideoTarget = false
                    if let replaced = replacedResolution, liveResolution?.occurrenceID == replaced.occurrenceID, !hasSystemOwner {
                        liveResolution = nil
                        progressReporter.reset()
                        mediaState = FilmMediaState()
                        nativeStatus = nil
                        hasCommittedMedia = false
                        mediaStopped = true
                        clearActiveVideoCacheEntity()
                        media.detachDisplayImmediately(for: self, occurrenceID: replaced.occurrenceID)
                        try await media.stop(for: self, occurrenceID: replaced.occurrenceID)
                        guard self.playbackTask == owner, !Task.isCancelled else { throw CancellationError() }
                        try? await shortVideoPreloadCoordinator?.releaseOutsideWindow(keeping: [])
                    }
                    let reusedEntity = replacedResolution == nil && inputs.count == 1 && recovery == nil && resolveAction != "retry" && !needsRecoveryOnResume
                        && media.canReuseLivePlayback(for: self)
                        && media.adoptSameEntityPlayback(
                            sessionID: resolution.sessionID, occurrenceID: resolution.occurrenceID,
                            input: inputs[0], model: self, receive: receive)
                    if !reusedEntity {
                        nativeStatus = .preparing
                        do {
                            try await media.play(resolution, inputs: inputs, paused: paused, model: self,
                                                 preservePosition: preservePosition, receive: receive)
                        } catch {
                        guard !FilmPlaybackError.isCancelled(error), self.allocatedSessionID == sessionID,
                              self.playbackTask == owner, !Task.isCancelled else { throw error }
                        if canAutoSwitch, resolution.mode == "smart", let status = actualFailureStatus(error) {
                            lastMediaError = error
                            previousResolution = resolution
                            nativeStatus = nil
                            resolveAction = "switch"
                            resolveParameters = ["failedCandidateId": .string(resolution.candidateID),
                                "failureCode": .string("HTTP_\(status)"), "failureStatus": .number(Double(status)),
                                "paused": .bool(requestedPaused)]
                            if let routeKey = resolution.routeKey { resolveParameters["routeKey"] = .string(routeKey) }
                            continue
                        }
                        if recovery == nil, resolveAction != "retry", resolveAction != "undo_switch", isExpiredMediaError(error) {
                            cache.invalidate(occurrenceID: resolution.occurrenceID)
                            if !didRetryExpired {
                                didRetryExpired = true
                                previousResolution = resolution
                                continue
                            }
                        }
                        guard canAutoSwitch, resolution.mode == "smart" else { throw error }
                        lastMediaError = error
                        previousResolution = resolution
                        nativeStatus = nil
                        resolveAction = "switch"
                        resolveParameters = ["failedCandidateId": .string(resolution.candidateID),
                                             "failureCode": .string(FilmPlaybackError.from(error).code),
                                             "paused": .bool(requestedPaused)]
                        if let routeKey = resolution.routeKey { resolveParameters["routeKey"] = .string(routeKey) }
                        if let status = actualFailureStatus(error) { resolveParameters["failureStatus"] = .number(Double(status)) }
                        continue
                        }
                    }
                }
                guard self.hasActivePlaybackSession, self.allocatedSessionID == sessionID, self.playbackTask == owner, !Task.isCancelled,
                      media.isCurrent(sessionID: sessionID, occurrenceID: resolution.occurrenceID) else {
                    throw CancellationError()
                }
                if desiredPlaying, paused { _ = media.resume(sessionID: sessionID, userInitiated: true) }
                if !desiredPlaying, !paused { _ = media.pause(sessionID: sessionID) }
                if replacedResolution != nil && liveResolution?.occurrenceID == replacedResolution?.occurrenceID {
                    progressReporter.reset()
                }
                isChangingPlaybackTarget = false
                resetShortVideoStepTracking()
                liveResolution = resolution
                lastCommittedInputs = (resolution.occurrenceID, resolution.candidateID, inputs)
                if let committedEntityID = media.activeVideoCacheEntityID(for: self) {
                    activeVideoCacheEntityID = committedEntityID
                    if didPromoteWarmSlot, resolution.mediaResolved, let prepared = inputs.first {
                        await media.registerUpstreamRefresh(entityID: committedEntityID, resolution: resolution,
                            input: prepared.input, model: self)
                    }
                    videoProxy.setUpstreamUnrecoverableHandler(entityID: committedEntityID) { [weak self] failedEntityID in
                        guard let self else { return false }
                        return await self.recoverUpstreamExpiry(entityID: failedEntityID)
                    }
                    if resolution.probeMeta == nil, let entity = videoProxy.entity(forEntityID: committedEntityID),
                       let displayURL = mediaState.displayURL ?? inputs.first?.displayURL {
                        if let routeKey = resolution.routeKey, !routeKey.isEmpty {
                            try? await videoCache.bind(routeKey: routeKey, to: entity)
                        }
                        try? await upsertEpisodeBinding(resolution: resolution, entity: entity,
                                                        routeKey: resolution.routeKey, displayURL: displayURL)
                    }
                } else if didPromoteWarmSlot {
                    activeVideoCacheEntityID = nil
                } else {
                    clearActiveVideoCacheEntity()
                }
                backgroundPaused = false
                needsRecoveryOnResume = false
                endBackgroundTransitionTask()
                if snapshot?.player.shortVideo == true, !didPromoteWarmSlot {
                    try? await shortVideoPreloadCoordinator?.releaseOutsideWindow(keeping: [])
                }
                mediaStopped = false
                if let state = media.state(sessionID: sessionID, occurrenceID: resolution.occurrenceID) {
                    _ = confirmProgressIfReady(state)
                    mediaState = state
                }
                nativeStatus = mediaState.paused ? .paused : .playing
                mediaStore.notifyChange()
                considerShortVideoPrewarm(mediaState, resolution: resolution)
                if reportsUserProgress && !mediaState.paused { await reportProgressWithFeedback() }
                return self.snapshot ?? resolution.snapshot
            } catch {
                if self.playbackTask == owner { self.isPromotingHotShortVideoTarget = false }
                if restoreMissingSession(error, id: sessionID) { throw CancellationError() }
                if runtimeClosed && isSilentRuntimeRecoveryError(error) { throw CancellationError() }
                if FilmPlaybackError.isCancelled(error) || FilmPlaybackError.isStaleSession(error) {
                    if self.playbackTask == owner {
                        if activeVideoCacheEntityID != media.activeVideoCacheEntityID(for: self) {
                            clearActiveVideoCacheEntity()
                        }
                        if liveResolution == nil {
                            mediaState = FilmMediaState()
                            nativeStatus = nil
                        }
                    }
                    throw error
                }
                let resolvedError = contextualError(error, action: action, isRecovery: recovery != nil)
                let finalError = (resolvedError.code == "NO_MATCH" || resolvedError.code == "MEDIA_UNAVAILABLE") && lastMediaError != nil
                    ? FilmPlaybackError.from(lastMediaError!) : resolvedError
                guard self.hasActivePlaybackSession, self.allocatedSessionID == sessionID,
                      self.playbackTask == owner, !Task.isCancelled else { throw CancellationError() }
                let donorStillPlaying = replacedResolution == nil && !backgroundPaused && !needsRecoveryOnResume &&
                    nativeStatus != .ended && nativeStatus != .failed &&
                    (liveResolution.map {
                        $0.sessionID == sessionID && media.isCurrent(sessionID: $0.sessionID, occurrenceID: $0.occurrenceID)
                    } ?? false)
                if ["switch", "pan", "quality"].contains(action), donorStillPlaying, handleSwitchNoMatch(resolvedError) { throw resolvedError }
                actionError = finalError
                if activeVideoCacheEntityID != media.activeVideoCacheEntityID(for: self) || !donorStillPlaying {
                    clearActiveVideoCacheEntity()
                }
                endBackgroundTransitionTask()
                if !donorStillPlaying {
                    if let nativeMediaSessionID { finishBackgroundPlayback(sessionID: nativeMediaSessionID) }
                    nativeStatus = finalError.code == "NO_MATCH" || finalError.code == "NO_VIDEO_SOURCES" ? nil : .failed
                }
                throw finalError
            }
        }
    }

    private func isExpiredMediaError(_ error: Error) -> Bool {
        let code = FilmPlaybackError.from(error).code
        return ["MEDIA_HTTP_UNAUTHORIZED", "MEDIA_HTTP_EXPIRED", "MEDIA_RESOURCE_REVOKED", "MEDIA_READ_REVOKED", "HTTP_401", "HTTP_403", "HTTP_410"].contains(code)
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

    private func actualFailureStatus(_ error: Error) -> Int? {
        if let status = error as? FilmVideoDiskCache.UpstreamStatusError,
           [401, 403, 410].contains(status.statusCode) { return status.statusCode }
        switch FilmPlaybackError.from(error).code {
        case "HTTP_401": return 401
        case "HTTP_403": return 403
        case "HTTP_410": return 410
        default: return nil
        }
    }

    private func reportProgressWithFeedback(ended: Bool = false) async {
        do { try await reportProgress(force: true, ended: ended) }
        catch { if !FilmPlaybackError.isCancelled(error), !FilmPlaybackError.isStaleSession(error) { actionError = FilmPlaybackError.from(error) } }
    }

    private func clearBackgroundAudioOnly() {
        if isBackgroundAudioOnlyActive {
            isBackgroundAudioOnlyActive = false
            media.clearBackgroundAudioOnlyPolicy()
        }
    }

    private func finishBackgroundPlayback(sessionID: UUID) {
        clearBackgroundAudioOnly()
        endBackgroundTransitionTask()
        media.deactivateAudioIfEnded(sessionID: sessionID)
    }

    func finishShortVideoAutoAdvance() {
        if let sessionID = nativeMediaSessionID { finishBackgroundPlayback(sessionID: sessionID) }
        else { endBackgroundTransitionTask() }
    }

    private func receiveMedia(_ event: FilmMediaEvent, resolution: FilmPlayResolution) {
        func matches(_ value: FilmPlayResolution?) -> Bool {
            value?.sessionID == resolution.sessionID && value?.occurrenceID == resolution.occurrenceID
        }
        guard matches(liveResolution) || matches(committingResolution) else { return }
        switch event {
        case .state(let state):
            guard state.sessionID == resolution.sessionID, state.occurrenceID == resolution.occurrenceID else { return }
            let justConfirmed = confirmProgressIfReady(state)
            let previousState = mediaState
            mediaState = state
            if activeVideoCacheEntityID == nil, matches(liveResolution),
               media.isCurrent(sessionID: resolution.sessionID, occurrenceID: resolution.occurrenceID) {
                activeVideoCacheEntityID = media.activeVideoCacheEntityID(for: self)
            }
            if state.failed { nativeStatus = .failed } else if nativeStatus != .failed { nativeStatus = state.buffering ? .buffering : state.paused ? .paused : .playing }
            if matches(liveResolution), reportsUserProgress, !isChangingPlaybackTarget,
               justConfirmed || state.paused != previousState.paused || state.position != previousState.position {
                queueProgress(state, force: justConfirmed)
            }
            if !isChangingPlaybackTarget || matches(committingResolution) { considerShortVideoPrewarm(state, resolution: resolution) }
        case .started(let occurrenceID):
            guard occurrenceID == resolution.occurrenceID else { return }
            let justConfirmed = confirmProgressIfReady(mediaState)
            guard desiredPlaying, !mediaState.paused else { return }
            nativeStatus = mediaState.paused ? .paused : .playing
            if justConfirmed { mediaStore.notifyChange() }
            Task { [weak self] in
                guard let self, self.reportsUserProgress else { return }
                if let fastStartState = self.fastStartState, !fastStartState.phase.isOfflineComplete,
                   self.progressReporter.fastStartFallbackMeta != nil { return }
                await self.reportProgressWithFeedback()
            }
        case .externalIntentChanged(let occurrenceID, let playing):
            guard occurrenceID == resolution.occurrenceID, matches(liveResolution) else { return }
            desiredPlaying = playing
            if !playing { endBackgroundTransitionTask() }
        case .stopped(let occurrenceID):
            guard occurrenceID == resolution.occurrenceID, matches(liveResolution),
                  committingResolution == nil, stoppingMedia == nil else { return }
            clearBackgroundAudioOnly()
            endBackgroundTransitionTask()
            desiredPlaying = false
            backgroundPaused = false
            liveResolution = nil
            clearActiveVideoCacheEntity()
            mediaState = FilmMediaState()
            nativeStatus = nil
            mediaStopped = true
            hasCommittedMedia = false
        case .pictureInPictureClosedInBackground(let occurrenceID):
            guard occurrenceID == resolution.occurrenceID, !closed, !isRestoringPictureInPictureUI, isApplicationInBackground else { return }
            Task { [weak self] in
                guard let self, !self.closed, self.isApplicationInBackground,
                      self.liveResolution?.occurrenceID == occurrenceID else { return }
                await self.pauseForBackgroundTransition()
            }
        case .failed(let occurrenceID, let error):
            guard occurrenceID == resolution.occurrenceID else { return }
            guard !FilmPlaybackError.isCancelled(error) else { return }
            guard matches(liveResolution), !isChangingPlaybackTarget, !closed || retained, playerExitTask == nil || hasSystemOwner else { return }
            if backgroundPaused && !desiredPlaying { needsRecoveryOnResume = true; return }
            if runtimeClosed || recoveryTask != nil {
                // A direct stream can fail before the new Node session is ready.
                // The recovering owner consumes this intent only while still playing.
                needsRecoveryOnResume = true
                return
            }
            let failureCode = FilmPlaybackError.from(error).code
            if failureCode == "MEDIA_URL_EXPIRED" {
                let entityID = activeVideoCacheEntityID ?? media.activeVideoCacheEntityID(for: self)
                if entityID == nil, failedExpiryRecoveryOccurrenceID != occurrenceID,
                   hasActivePlaybackSession, userInitiatedPlayback {
                    failedExpiryRecoveryOccurrenceID = occurrenceID
                    let position = mediaState.position
                    let paused = !desiredPlaying
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        let recovered = await self.recoverNonCachedUpstreamExpiry(
                            resolution: resolution, position: position, paused: paused
                        )
                        if !recovered, self.liveResolution?.occurrenceID == occurrenceID {
                            self.terminateWithURLExpired(resolution: resolution, error: error)
                        }
                    }
                    return
                }
                terminateWithURLExpired(resolution: resolution, error: error)
                return
            }
            if failureCode == "MEDIA_OUTPUT_FAILED" || failureCode == "MEDIA_RELEASE_FAILED" ||
                failureCode.hasPrefix("PICTURE_IN_PICTURE_") {
                actionError = error
                nativeStatus = .failed
                finishBackgroundPlayback(sessionID: resolution.sessionID)
                return
            }
            nativeStatus = .failed
            Task { [weak self] in
                guard let self, self.reportsUserProgress else { return }
                await self.reportProgressWithFeedback()
            }
            guard hasActivePlaybackSession, userInitiatedPlayback else {
                finishBackgroundPlayback(sessionID: resolution.sessionID)
                return
            }
            if isApplicationInBackground && (hasSystemOwner || isBackgroundAudioOnlyActive) { beginBackgroundTransitionTask() }
            if !retryCommittedPlayback(position: mediaState.position, paused: !desiredPlaying, error: error), playbackTask == nil {
                finishBackgroundPlayback(sessionID: resolution.sessionID)
            }

        case .seekFailed(let occurrenceID, let error):
            progressReporter.clearPendingUserSeek()
            guard occurrenceID == resolution.occurrenceID, matches(liveResolution),
                  !FilmPlaybackError.isCancelled(error) else { return }
            if !desiredPlaying, pendingPausedSeekPosition != nil {
                replacePausedStream()
            } else {
                actionError = error
            }
        case .ended(let occurrenceID):
            guard occurrenceID == resolution.occurrenceID else { return }
            guard !(isChangingPlaybackTarget && matches(liveResolution)) else { return }
            nativeStatus = .ended
            if snapshot?.player.shortVideo == true {
                let sid = resolution.sessionID
                let order = shortVideoEpisodeOrder(for: resolution.snapshot, current: resolution.snapshot.current)
                Task { [videoCache] in await videoCache.clearShortVideoPausedPosition(sessionID: sid, episodeOrder: order) }
            }
            guard desiredPlaying else {
                clearActiveVideoCacheEntity()
                finishBackgroundPlayback(sessionID: resolution.sessionID)
                return
            }
            var handledByNextAction = false
            if snapshot?.player.canNext == true {
                if snapshot?.player.shortVideo != true || onShortVideoAutoAdvanceRequested?() != true {
                    if isApplicationInBackground && (hasSystemOwner || isBackgroundAudioOnlyActive) { beginBackgroundTransitionTask() }
                    if enqueueAction("next", parameters: [:], ui: false) != nil {
                        handledByNextAction = true
                    } else {
                        clearActiveVideoCacheEntity()
                        finishBackgroundPlayback(sessionID: resolution.sessionID)
                    }
                }
            } else {
                clearActiveVideoCacheEntity()
                finishBackgroundPlayback(sessionID: resolution.sessionID)
            }
            if !handledByNextAction {
                Task { [weak self] in
                    guard let self, self.reportsUserProgress else { return }
                    await self.reportProgressWithFeedback(ended: true)
                }
            }
        case .systemOwnerEnded:
            guard closed, retained, retainedMediaReleaseTask == nil else { return }
            retained = false
            desiredPlaying = false
            pendingPausedSeekPosition = nil
            cancelPendingOpenAction()
            recoveryTask?.cancel()
            cancelPlaybackAdmission()
            queuedCommands.removeAll { $0.mediaIntent }
            endBackgroundTransitionTask()
            retainedMediaReleaseTask = Task { [self] in
                defer { retainedMediaReleaseTask = nil }
                _ = await playbackTask?.result
                await commandWorker?.value
                await recoveryTask?.value
                guard closed, !retained else { return }
                await closeSession()
            }
        }
    }

    func stopMedia(reportProgress: Bool) async throws {
        isPromotingHotShortVideoTarget = false
        progressReporter.clearPendingUserSeek()
        clearSwitchFeedback()
        clearBackgroundAudioOnly()
        pendingPausedSeekPosition = nil
        releaseBackgroundPause()
        endBackgroundTransitionTask()
        var failure: Error?
        if reportProgress && reportsUserProgress {
            do { try await flushProgress() } catch { failure = error }
        }
        cancelFastStart()
        cancelExpiryRecovery()
        if let entityID = activeVideoCacheEntityID {
            await videoCache.cancelPendingWaiters(entityID: entityID)
        }
        do { try await media.stop(for: self) }
        catch { if failure == nil { failure = error } }
        await clearShortVideoSessionCache()
        if media.isLocallyDrained(for: self) {
            progressReporter.reset()
            liveResolution = nil
            clearActiveVideoCacheEntity()
            mediaState = FilmMediaState()
            nativeStatus = nil
        }
        needsRecoveryOnResume = false
        mediaStopped = media.isLocallyDrained(for: self)
        await chapterModel.drain()
        if let failure { throw failure }
    }

    public func previewSelectItem(_ itemID: String) {
        pendingPausedSeekPosition = nil
        guard canSelectFromPresentation, let directory = presentation?.directory,
              let item = directory.items.first(where: { $0.id == itemID })
                ?? directory.rawItems.first(where: { $0.id == itemID }) else { return }
        if !hasSystemOwner {
            if prewarmTask?.target.selectedItemID != itemID || prewarmedResolution?.target.selectedItemID != itemID {
                clearPurePrewarm(resetSessionLatch: false)
                initialPrewarmConsumedSessionID = allocatedSessionID
            }
            userInitiatedPlayback = false
        }
        actionError = nil
        var fields: RuntimeObject = ["itemId": .string(itemID)]
        if let direct = item.direct { fields["direct"] = .object(direct) }
        // Bypass select.item's player resolve path. accept() prepares the new idle intent.
        enqueue(.init(action: "select.item", parameters: fields, key: "browse.selection", mediaIntent: false, ui: true))
    }

    public func enterShortVideoAndPlay() {
        startSelection(shortVideo: true)
    }

    public func playSelection() {
        startSelection(shortVideo: false)
    }

    private func startSelection(shortVideo: Bool) {
        clearSwitchFeedback()
        desiredPlaying = true
        userInitiatedPlayback = true
        pendingPausedSeekPosition = nil
        requestedShortVideoMode = shortVideo
        cancelShortVideoPrewarm()
        playbackTask?.cancel()
        playbackTask = nil
        let pending = shortVideo || snapshot?.player.shortVideo == true
            ? command("shortvideo", parameters: ["enabled": .bool(shortVideo)]) : commandWorker
        replacePendingOpenAction { [weak self] in
            await self?.playerExitTask?.value
            await pending?.value
            guard let self, !Task.isCancelled, !self.closed, !self.suspended, self.userInitiatedPlayback else { return }
            if let item = self.activeDisplayItem, !item.active, self.presentation?.directory.selectedSeason != nil {
                self.selectItem(item.id)
            } else {
                self.activatePlayback()
            }
        }
    }

    public func pausePlayback() {
        endBackgroundTransitionTask()
        desiredPlaying = false
        if let resolution = liveResolution ?? committingResolution,
           media.isCurrent(sessionID: resolution.sessionID, occurrenceID: resolution.occurrenceID) {
            _ = media.pause(sessionID: resolution.sessionID)
        }
    }

    public func activatePlayback() {
        pendingPausedSeekPosition = nil
        desiredPlaying = true
        userInitiatedPlayback = true
        let needsAsyncWait = playerExitTask != nil || runtimeClosed || recoveryTask != nil ||
            foregroundCheck != nil || reopeningTask != nil || openingTask != nil ||
            restoringRead || commandWorker != nil ||
            (liveResolution == nil && snapshot?.sourcesPending == true)
        if needsAsyncWait {
            replacePendingOpenAction { [weak self] in
                guard let self else { return }
                await self.playerExitTask?.value
                await self.ensureSessionReadyForRestore()
                await self.reopeningTask?.value
                await self.openingTask?.value
                await self.commandWorker?.value
                await self.waitForRestoreSettlementIfNeeded()
                if self.liveResolution == nil {
                    await self.waitForPendingSourcesIfNeeded()
                }
                guard !Task.isCancelled, self.hasActivePlaybackSession, self.desiredPlaying, !self.suspended else { return }
                self.resumeOrReplace()
            }
        } else {
            let previousToken = pendingOpenActionID
            let previousTask = pendingOpenActionTask
            resumeOrReplace()
            if let previousToken, pendingOpenActionID == previousToken {
                previousTask?.cancel()
                pendingOpenActionID = nil
                pendingOpenActionTask = nil
            }
        }
    }

    @discardableResult
    private func retryCommittedPlayback(position: Double, paused: Bool, error: Error? = nil) -> Bool {
        guard let resolution = liveResolution, playbackTask == nil else { return false }
        let target = position.isFinite ? max(0, position) : 0
        let runtimeRebind = resolution.sessionID != allocatedSessionID
        let recovery = CommittedRecoveryContext(original: resolution, position: target, paused: paused,
            runtimeRebind: runtimeRebind, triggerCode: error.map { FilmPlaybackError.from($0).code })
        let action = runtimeRebind ? "play" : "media.retry"
        var parameters: RuntimeObject = ["paused": .bool(paused)]
        if action == "media.retry" { parameters["position"] = .number(target) }
        return launchMediaIntent(action, parameters: parameters, ui: false,
                                 overrideStartPosition: target, recovery: recovery) != nil
    }

    private func isSameCommittedFile(_ prior: FilmPlayResolution, _ refreshed: FilmPlayResolution,
                                     runtimeRebind: Bool) -> Bool {
        if prior.candidateID == refreshed.candidateID { return true }
        guard runtimeRebind,
              prior.snapshot.targetID == refreshed.snapshot.targetID,
              let oldCurrent = prior.snapshot.current, let newCurrent = refreshed.snapshot.current,
              prior.sourceInfo["sourceKey"] == refreshed.sourceInfo["sourceKey"],
              prior.sourceInfo["detailId"] == refreshed.sourceInfo["detailId"],
              prior.sourceInfo["lineId"] == refreshed.sourceInfo["lineId"],
              oldCurrent.season == newCurrent.season, oldCurrent.episode == newCurrent.episode,
              oldCurrent.globalEpisode == newCurrent.globalEpisode,
              let oldFile = oldCurrent.fileName ?? oldCurrent.path,
              let newFile = newCurrent.fileName ?? newCurrent.path else { return false }
        return oldFile == newFile
    }

    private func resumeOrReplace() {
        if let playbackTask, !playbackTask.isCancelled, liveResolution == nil || committingResolution != nil || needsRecoveryOnResume { return }
        if let resolution = liveResolution {
            releaseBackgroundPause()
            if needsRecoveryOnResume { retryCommittedPlayback(position: mediaState.position, paused: false) }
            else if !media.resume(sessionID: resolution.sessionID, userInitiated: true) {
                retryCommittedPlayback(position: mediaState.position, paused: false)
            }
            return
        }
        if let sessionID = mediaState.sessionID, let occurrenceID = mediaState.occurrenceID, media.isCurrent(sessionID: sessionID, occurrenceID: occurrenceID) {
            media.resume(sessionID: sessionID, userInitiated: true)
        } else if let preparing = committingResolution, media.isCurrent(sessionID: preparing.sessionID, occurrenceID: preparing.occurrenceID) {
            media.resume(sessionID: preparing.sessionID, userInitiated: true)
        } else if hasActivePlaybackSession, !(snapshot?.noSources == true && snapshot?.sourcesPending != true) {
            _ = send("play", parameters: ["paused": .bool(false)])
        }
    }

    public func pauseOrResume() {
        guard !suspended else { return }
        if desiredPlaying || (liveResolution != nil && !mediaState.paused) {
            pausePlayback()
        } else {
            activatePlayback()
        }
    }

    func currentEpisodeTotalBytes(state: FilmMediaState, resolution: FilmPlayResolution) -> Int64? {
        if let entityID = media.activeVideoCacheEntityID(for: self), let bytes = videoProxy.totalBytes(forEntityID: entityID) { return bytes }
        if let bytes = resolution.probeMeta?["totalBytes"]?.filmInteger, bytes > 0 { return Int64(bytes) }
        return state.fileSizeBytes
    }

    private func considerShortVideoPrewarm(_ state: FilmMediaState, resolution: FilmPlayResolution) {
        guard !isBackgroundAudioOnlyActive,
              let snapshot,
              snapshot.player.shortVideo, !suspended, !runtimeClosed,
              resolution.sessionID == allocatedSessionID,
              snapshot.current?.occurrenceID == resolution.occurrenceID,
              liveResolution?.occurrenceID == resolution.occurrenceID,
              state.occurrenceID == resolution.occurrenceID,
              shortVideoPrewarmTask == nil else { return }
        let canNext = snapshot.player.canNext
        let canPrevious = snapshot.player.canPrevious
        guard canNext || canPrevious else { return }
        if let coordinator = shortVideoPreloadCoordinator,
           !coordinator.hasPendingPrewarmWork(for: resolution.occurrenceID, canNext: canNext, canPrevious: canPrevious) {
            return
        }
        guard shortVideoPrewarmFailureUntil.map({ ContinuousClock.now >= $0 }) ?? true,
              currentEpisodeTotalBytes(state: state, resolution: resolution).map({ $0 <= 200 * 1024 * 1024 }) == true else { return }
        scheduleShortVideoPrewarm(from: resolution, payload: shortVideoEpisodeCache?.payload(for: resolution.occurrenceID))
    }

    private func scheduleShortVideoPrewarm(from resolution: FilmPlayResolution, payload: FilmPlayPayload?) {
        guard !isBackgroundAudioOnlyActive, shortVideoPrewarmTask == nil else { return }
        guard let coordinator = try? ensureShortVideoPreloadCoordinator(sessionID: resolution.sessionID) else { return }
        let sessionID = resolution.sessionID
        let anchorOccurrenceID = resolution.occurrenceID
        let fallbackTitle = resolution.sourceInfo["title"]?.filmText ?? resolution.snapshot.work.title
        let previousDraining = drainingShortVideoPrewarmTask
        drainingShortVideoPrewarmTask = nil
        let taskID = UUID()
        shortVideoPrewarmTaskID = taskID
        shortVideoPrewarmTask = Task { @MainActor [weak self, weak coordinator] in
            guard let self else { return }
            defer {
                if self.shortVideoPrewarmTaskID == taskID {
                    self.shortVideoPrewarmTask = nil
                    self.shortVideoPrewarmTaskID = nil
                    if !Task.isCancelled, let active = self.liveResolution,
                       active.occurrenceID != anchorOccurrenceID {
                        self.considerShortVideoPrewarm(self.mediaState, resolution: active)
                    }
                }
            }
            await previousDraining?.value
            guard !Task.isCancelled, let coordinator, self.allocatedSessionID == sessionID,
                  self.liveResolution?.occurrenceID == anchorOccurrenceID,
                  self.snapshot?.player.shortVideo == true else { return }
            await coordinator.prewarmNeighbors(
                from: resolution,
                fallbackTitle: fallbackTitle,
                model: self,
                isCurrentAnchor: { [weak self] in
                    self?.allocatedSessionID == sessionID &&
                    self?.liveResolution?.occurrenceID == anchorOccurrenceID &&
                    self?.snapshot?.player.shortVideo == true
                },
                onSlotReady: { [weak self] in self?.mediaStore.notifyChange() }
            )
            if coordinator.lastPrewarmFailed { self.shortVideoPrewarmFailureUntil = .now + .seconds(3) }
        }
    }

    private func ensureShortVideoPreloadCoordinator(sessionID: UUID) throws -> ShortVideoPreloadCoordinator {
        if let coordinator = shortVideoPreloadCoordinator {
            if coordinator.neighborProvider == nil {
                coordinator.neighborProvider = FilmShortVideoNeighborProvider(transport: transport)
            }
            return coordinator
        }
        let cache: FilmPlayPayloadCache
        if let existing = shortVideoEpisodeCache { cache = existing }
        else { cache = FilmPlayPayloadCache(sessionID: sessionID) }
        shortVideoEpisodeCache = cache
        let coordinator = ShortVideoPreloadCoordinator(
            cache: cache,
            media: media,
            neighborProvider: FilmShortVideoNeighborProvider(transport: transport)
        )
        shortVideoPreloadCoordinator = coordinator
        return coordinator
    }

    func shortVideoWarmSlot(offset: Int) -> PlaybackVideoLease.WarmSlot? {
        guard !isChangingPlaybackTarget,
              shortVideoPendingTargetIndex == nil,
              shortVideoDispatchedStepIndex == nil,
              let anchorID = liveResolution?.occurrenceID,
              let coordinator = shortVideoPreloadCoordinator,
              coordinator.isAnchored(to: anchorID) else { return nil }
        return coordinator.warmSlot(offset: offset)
    }

    var shortVideoControlIdentity: FilmPlayerControlIdentity? {
        guard let snapshot, let occurrence = snapshot.current?.occurrenceID else { return nil }
        return .init(sessionID: snapshot.sessionID, occurrenceID: occurrence)
    }

    var controlIdentity: FilmPlayerControlIdentity? {
        guard (!closed || retained), !suspended, let resolution = liveResolution,
              media.isCurrent(sessionID: resolution.sessionID, occurrenceID: resolution.occurrenceID) else { return nil }
        return .init(sessionID: resolution.sessionID, occurrenceID: resolution.occurrenceID)
    }

    public func seek(to value: Double) {
        guard value.isFinite, let identity = controlIdentity, mediaState.duration > 0 else { return }
        let target = min(mediaState.duration, max(0, value))
        guard !desiredPlaying else {
            let seekID = progressReporter.beginUserSeek()
            media.seek(sessionID: identity.sessionID, to: target) { [weak self] in
                Task { @MainActor in
                    guard let self, self.controlIdentity == identity,
                          self.progressReporter.confirmUserSeek(seekID, occurrenceID: identity.occurrenceID) else { return }
                    self.mediaStore.notifyChange()
                    self.queueProgress(self.mediaState, force: true)
                }
            }
            return
        }
        pendingPausedSeekPosition = target
        if needsRecoveryOnResume {
            replacePausedStream()
        } else if let foregroundCheck, usesNodeLoopbackStream || isUsingDiskCacheLoopback {
            replacePendingOpenAction { [weak self] in
                await foregroundCheck.value
                guard let self, !Task.isCancelled, self.controlIdentity == identity,
                      let target = self.pendingPausedSeekPosition else { return }
                if self.needsRecoveryOnResume { self.replacePausedStream() }
                else { self.seekPausedNative(to: target, identity: identity) }
            }
        } else {
            seekPausedNative(to: target, identity: identity)
        }
    }

    private func seekPausedNative(to target: Double, identity: FilmPlayerControlIdentity) {
        let seekID = progressReporter.beginUserSeek()
        let accepted = media.seek(sessionID: identity.sessionID, to: target) { [weak self] in
            // The coordinator delivers completion before emitting seekFailed in the same turn.
            Task { @MainActor in
                guard let self, self.controlIdentity == identity, !self.needsRecoveryOnResume,
                      self.pendingPausedSeekPosition == target,
                      self.progressReporter.confirmUserSeek(seekID, occurrenceID: identity.occurrenceID) else { return }
                self.pendingPausedSeekPosition = nil
                self.mediaStore.notifyChange()
                self.queueProgress(self.mediaState, force: true)
            }
        }
        if !accepted { progressReporter.clearPendingUserSeek(); replacePausedStream() }
    }

    private func replacePausedStream() {
        guard pendingPausedSeekPosition != nil, !desiredPlaying else { return }
        needsRecoveryOnResume = true
        replacePendingOpenAction { [weak self] in
            guard let self else { return }
            await self.ensureSessionReadyForRestore()
            guard !Task.isCancelled, let target = self.pendingPausedSeekPosition else { return }
            self.pendingPausedSeekPosition = nil
            guard !self.desiredPlaying, !self.suspended, self.hasActivePlaybackSession else { return }
            self.retryCommittedPlayback(position: target, paused: true)
        }
    }

    public func seekByStep(forward: Bool) {
        seek(to: (pendingPausedSeekPosition ?? mediaState.position) + (forward ? 1 : -1) * playerPreferences.seekStep)
    }
    public func setRate(_ value: Double) {
        guard value.isFinite, (0.5...actualEngine.maximumRate).contains(value), let identity = controlIdentity else { return }
        cancelTemporaryRate(); guard identity == controlIdentity else { return }
        media.setRate(sessionID: identity.sessionID, rate: value)
    }
    public func setVolume(_ value: Double, persist: Bool = true) {
        guard value.isFinite, let identity = controlIdentity else { return }
        media.setVolume(sessionID: identity.sessionID, volume: min(1, max(0, value)), persist: persist)
    }
    public func persistVolume() { media.persistVolume() }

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

    func playbackTime(_ value: Double) -> String {
        let seconds = value.isFinite && value >= 0 ? Int(min(value, Double(Int32.max))) : 0
        return seconds >= 3600 ? String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60) :
            String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

    // The media address is UI-only and deliberately absent from this debug projection.
    var statsRows: [(name: String, value: String)] {
        let state = mediaState
        var resolution: [String] = []
        if state.videoWidth > 0 && state.videoHeight > 0 {
            resolution.append("\(state.videoWidth)×\(state.videoHeight)")
        }
        if state.videoFPS > 0 {
            resolution.append(String(format: "%.4gfps", state.videoFPS))
        }
        if let diagnostics = state.diagnostics {
            resolution.append(diagnostics.dolbyVision ? "Dolby Vision" : diagnostics.isHDR ? "HDR" : "SDR")
        }
        let current = snapshot?.current
        let provider = current?.provider ?? snapshot?.player.activePan
        let source = current?.siteLabel.flatMap { $0.isEmpty ? nil : $0 } ?? snapshot?.player.activeSourceLabel
        let pan = provider.flatMap(FilmPanProvider.init(rawValue:))?.shortTitle ?? current?.lineLabel
        return [
            ("Player version", state.engineVersion.isEmpty ? state.engine.title : state.engineVersion),
            ("Video volume", String(format: "%.0f%%", state.volume * 100)),
            ("Video time", playbackTime(state.position)),
            ("Video duration", playbackTime(state.duration)),
            ("Video resolution", resolution.isEmpty ? "-" : resolution.joined(separator: " · ")),
            ("名称", snapshot?.work.title ?? current?.title ?? "-"),
            ("站源", source ?? "-"), ("网盘", pan ?? "-"),
            ("路径", current?.path ?? "-"), ("文件", current?.fileName ?? "-"),
        ]
    }

    public var playbackRate: Double { mediaState.rate }
    var hasTemporaryRate: Bool { heldRate != nil }

    public func beginTemporaryRate() -> UUID? {
        cancelTemporaryRate(); guard let identity = controlIdentity else { return nil }
        let token = UUID(); heldRate = (token, identity)
        media.setTemporaryRate(sessionID: identity.sessionID, rate: 2)
        return token
    }
    func updateTemporaryRate(_ token: UUID, rate: Double) {
        guard let heldRate, heldRate.token == token, controlIdentity == heldRate.identity else { return }
        media.setTemporaryRate(sessionID: heldRate.identity.sessionID, rate: rate)
    }
    public func endTemporaryRate(_ token: UUID) { guard heldRate?.token == token else { return }; cancelTemporaryRate() }
    public func cancelTemporaryRate() {
        guard let heldRate else { return }
        self.heldRate = nil
        defer { mediaStore.notifyChange() }
        guard media.isCurrent(sessionID: heldRate.identity.sessionID, occurrenceID: heldRate.identity.occurrenceID) else { return }
        media.setTemporaryRate(sessionID: heldRate.identity.sessionID, rate: nil)
    }

    public func skipChapter() { if let skipSegment { seek(to: skipSegment.end) } }
    func updateChapters(enabled: Bool? = nil) {
        let identity = controlIdentity
        let current = !closed && !runtimeClosed && identity?.sessionID == allocatedSessionID ? identity : nil
        chapterModel.update(sessionID: current?.sessionID, occurrenceID: current?.occurrenceID,
                            chapters: current == nil ? [] : mediaState.chapters,
                            enabled: enabled ?? playerPreferences.recognizesChapters)
    }
    public func startPictureInPicture() { if let sessionID = controlIdentity?.sessionID { media.startPictureInPicture(sessionID: sessionID) } }
    public func stopPictureInPicture() { if let sessionID = nativeMediaSessionID { media.stopPictureInPicture(sessionID: sessionID) } }
    public var hasSystemOwner: Bool { guard let resolution = liveResolution, !released else { return false }; return media.hasSystemOwner(sessionID: resolution.sessionID) }
    var hasActivePlaybackSession: Bool {
        allocatedSessionID != nil && !released && !runtimeClosed && (!closed || retained)
    }
    var nativeMediaSessionID: UUID? {
        liveResolution?.sessionID ?? committingResolution?.sessionID ?? mediaState.sessionID ?? allocatedSessionID
    }
    private var hasPlayableAudioTrack: Bool {
        mediaState.tracks.isEmpty || mediaState.tracks.contains { $0.kind == .audio }
    }

    private var canContinueAudioInBackground: Bool {
        playerPreferences.backgroundPlayback && desiredPlaying && !closed && playerExitTask == nil &&
            hasActivePlaybackSession &&
            ((nativeStatus != .ended && nativeStatus != .failed && hasPlayableAudioTrack &&
              liveResolution.map { media.isCurrent(sessionID: $0.sessionID, occurrenceID: $0.occurrenceID) } == true) ||
             playbackTask != nil || committingResolution != nil)
    }

    private var retainsPlaybackForSystem: Bool {
        isRestoringPictureInPictureUI || hasSystemOwner || (retained && !released && (liveResolution != nil || playbackTask != nil || committingResolution != nil))
    }

    public var preservesSystemPlaybackAcrossForeground: Bool {
        retainsPlaybackForSystem || isBackgroundAudioOnlyActive
    }

    func pictureInPictureDidStart() { isBackgroundAudioOnlyActive = false }

    public func applicationDidEnterBackground() async {
        pendingPausedSeekPosition = nil
        guard !retainsPlaybackForSystem, !isBackgroundAudioOnlyActive else { return }
        guard canContinueAudioInBackground else {
            await pauseForBackgroundTransition()
            return
        }
        isBackgroundAudioOnlyActive = true
        cancelTemporaryRate()
        clearPurePrewarm()
        onShortVideoTransitionReset?(false)
        media.setBackgroundAudioOnly(true, sessionID: nativeMediaSessionID)
        if playbackTask != nil || committingResolution != nil { beginBackgroundTransitionTask() }
        let prewarm = cancelShortVideoPrewarm()
        if reportsUserProgress { await reportProgressWithFeedback() }
        await drainWarmSlots(after: prewarm)
        if !isBackgroundAudioOnlyActive || !isApplicationInBackground { endBackgroundTransitionTask() }
    }

    private func pauseForBackgroundTransition() async {
        clearBackgroundAudioOnly()
        endBackgroundTransitionTask()
        pendingPausedSeekPosition = nil
        cancelPendingOpenAction()
        desiredPlaying = false
        onShortVideoTransitionReset?(false)
        suspended = true
        resumeSessionReadyWaiters()
        clearPurePrewarm()
        cancelTemporaryRate()
        let prewarm = cancelShortVideoPrewarm()
        cancelPlaybackAdmission()
        queuedCommands.removeAll { $0.mediaIntent }
        if let resolution = liveResolution,
           media.isCurrent(sessionID: resolution.sessionID, occurrenceID: resolution.occurrenceID) {
            backgroundPaused = true
            media.pauseForBackground(sessionID: resolution.sessionID)
            if let entityID = activeVideoCacheEntityID { await videoCache.pausePrefetch(entityID: entityID) }
        }
        if reportsUserProgress {
            do { try await flushProgress() }
            catch { if !FilmPlaybackError.isCancelled(error), !FilmPlaybackError.isStaleSession(error) { actionError = FilmPlaybackError.from(error) } }
        }
        await drainWarmSlots(after: prewarm)
    }

    public func applicationWillEnterForeground(healthCheck: Task<RuntimeSession.ForegroundHealthResult, Never>? = nil,
                                              proxyHealthCheck: Task<FilmVideoLoopbackProxy.ForegroundHealthResult, Never>? = nil) {
        shortVideoPrewarmFailureUntil = nil
        shortVideoPreloadCoordinator?.invalidateSettledDirections()
        endBackgroundTransitionTask()
        let diskCacheLoopback = isUsingDiskCacheLoopback
        if isBackgroundAudioOnlyActive && !diskCacheLoopback {
            isBackgroundAudioOnlyActive = false
            media.setBackgroundAudioOnly(false, sessionID: nativeMediaSessionID)
            mediaStore.notifyChange()
        }
        suspended = false
        if backgroundPaused, let resolution = liveResolution {
            media.resumeFromBackgroundSuspend(sessionID: resolution.sessionID)
            if runtimeClosed && usesNodeLoopbackStream { needsRecoveryOnResume = true }
            mediaStore.notifyChange()
        }
        foregroundCheck?.cancel()
        foregroundCheck = Task { [weak self] in
            defer {
                if let self {
                    if !Task.isCancelled { self.foregroundCheck = nil }
                    self.resumeSessionReadyWaiters()
                }
            }
            _ = await healthCheck?.value
            let proxyResult = await proxyHealthCheck?.value
            guard let self, !Task.isCancelled else { return }
            if diskCacheLoopback {
                let proxyHealthy = proxyResult == nil || proxyResult == .healthy || proxyResult == .notStarted
                if proxyHealthy {
                    if self.isBackgroundAudioOnlyActive {
                        self.isBackgroundAudioOnlyActive = false
                        self.media.setBackgroundAudioOnly(false, sessionID: self.nativeMediaSessionID)
                        self.mediaStore.notifyChange()
                    }
                    if let entityID = self.activeVideoCacheEntityID {
                        await self.videoCache.resumePrefetchIfNeeded(entityID: entityID)
                    }
                } else {
                    if self.isBackgroundAudioOnlyActive {
                        self.isBackgroundAudioOnlyActive = false
                        self.media.clearBackgroundAudioOnlyPolicy()
                        self.mediaStore.notifyChange()
                    }
                    self.needsRecoveryOnResume = true
                }
            }
            await self.synchronizeRuntimeConnection()
            guard !Task.isCancelled else { return }
            if diskCacheLoopback, proxyResult != nil, proxyResult != .healthy, proxyResult != .notStarted,
               self.desiredPlaying, self.playbackTask == nil {
                self.retryCommittedPlayback(position: self.mediaState.position, paused: false)
            }
            if !self.runtimeClosed, !self.suspended, !self.presentationOwners.isEmpty,
               self.observationTask == nil, self.snapshot != nil, !self.closed || self.retained,
               let id = self.allocatedSessionID {
                do {
                    self.accept(try FilmPlaybackSnapshot(value: await self.transport.call("session.snapshot", parameters: .object([
                        "sessionId": .string(id.uuidString.lowercased())
                    ]))))
                    self.observe()
                } catch {
                    if !FilmPlaybackError.isCancelled(error), !self.restoreMissingSession(error, id: id) {
                        self.observationError = FilmPlaybackError.from(error)
                    }
                }
            }
            if !Task.isCancelled {
                if let active = self.liveResolution { self.considerShortVideoPrewarm(self.mediaState, resolution: active) }
            }
        }
    }

    func ensureSessionReadyForRestore() async {
        if let foregroundCheck { await foregroundCheck.value }
        else { await synchronizeRuntimeConnection() }
    }

    private func releaseBackgroundPause() {
        if backgroundPaused, suspended, let resolution = liveResolution {
            media.resumeFromBackgroundSuspend(sessionID: resolution.sessionID)
        }
        backgroundPaused = false
        suspended = false
    }

    private func drainWarmSlots(after prewarm: Task<Void, Never>?) async {
        await prewarm?.value
        if drainingShortVideoPrewarmTask == prewarm { drainingShortVideoPrewarmTask = nil }
        guard shortVideoPrewarmTask == nil else { return }
        try? await shortVideoPreloadCoordinator?.releaseOutsideWindow(keeping: [])
    }

    #if os(iOS)
    private var isApplicationInBackground: Bool { UIApplication.shared.applicationState == .background }

    private func beginBackgroundTransitionTask() {
        let previous = backgroundTransitionTask
        backgroundTransitionTask = UIApplication.shared.beginBackgroundTask(withName: "meowfilm.film.background-transition") { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.playbackTask?.cancel()
                if self.nativeStatus == .playing, self.desiredPlaying, self.isBackgroundAudioOnlyActive {
                    self.endBackgroundTransitionTask()
                } else if let sessionID = self.nativeMediaSessionID {
                    self.finishBackgroundPlayback(sessionID: sessionID)
                } else {
                    self.clearBackgroundAudioOnly()
                    self.endBackgroundTransitionTask()
                }
            }
        }
        if previous != .invalid { UIApplication.shared.endBackgroundTask(previous) }
    }

    private func endBackgroundTransitionTask() {
        guard backgroundTransitionTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTransitionTask)
        backgroundTransitionTask = .invalid
    }
    #else
    private var isApplicationInBackground: Bool { false }
    private func beginBackgroundTransitionTask() {}
    private func endBackgroundTransitionTask() {}
    #endif

    #if os(iOS)
    public func setVideoScale(_ scale: FilmVideoScale) {
        if let sessionID = nativeMediaSessionID { media.setVideoScale(sessionID: sessionID, scale: scale) }
        Task { await preferencesStore.set(\.videoScale, scale) }
    }
    #endif
}

/// Projects normalized Node snapshots for UIKit without client-side JSON scraping or episode inference.
enum FilmPlaybackPresentation {
    static func detail(_ snapshot: FilmPlaybackSnapshot, original: FilmDetail) -> FilmDetail {
        let work = snapshot.work
        let entry = original.item
        var posterCandidates: [(url: URL, value: String)] = []
        func appendPoster(_ value: String, url: URL?) {
            guard let url, !posterCandidates.contains(where: { $0.url == url }) else { return }
            posterCandidates.append((url, value))
        }
        appendPoster(work.poster, url: artwork(.string(work.poster)))
        if let posterURL = entry.posterURL {
            appendPoster(entry.entry?.poster ?? posterURL.absoluteString, url: posterURL)
        }
        if let base = entry.entry {
            appendPoster(base.poster, url: artwork(.string(base.poster)))
        }
        for poster in entry.entry?.posters ?? [] {
            appendPoster(poster, url: artwork(.string(poster)))
        }
        for posterURL in entry.posterFallbackURLs {
            appendPoster(posterURL.absoluteString, url: posterURL)
        }
        let posterURL = posterCandidates.first?.url
        let posterValues = posterCandidates.map { $0.value }
        let poster = posterValues.first ?? ""
        let backdropURL = artwork(.string(work.backdrop)) ?? original.backdropURL
        let logoURL = artwork(.string(work.logo))
        let itemKind = work.kind.map { FilmItemKind(rawValue: $0.rawValue) ?? entry.kind } ?? entry.kind

        let updatedEntry: FilmEntry? = if let base = entry.entry {
            FilmEntry(
                targetId: work.targetID.isEmpty ? base.targetId : work.targetID,
                keyword: work.keyword.isEmpty ? base.keyword : work.keyword,
                title: work.title.isEmpty ? base.title : work.title,
                subtitle: work.subtitle.isEmpty ? base.subtitle : work.subtitle,
                poster: poster,
                posters: posterValues,
                backdrop: work.backdrop.isEmpty ? base.backdrop : work.backdrop,
                score: work.score.isEmpty ? base.score : work.score,
                textBadge: base.textBadge,
                siteLabel: base.siteLabel,
                kind: itemKind,
                year: Int(work.year) ?? base.year,
                season: base.season,
                episode: base.episode,
                seasonHint: base.seasonHint,
                tmdb: work.tmdb ?? base.tmdb,
                douban: work.douban ?? base.douban,
                siteEntry: base.siteEntry
            )
        } else if !work.targetID.isEmpty && !work.title.isEmpty {
            FilmEntry(
                targetId: work.targetID,
                keyword: work.keyword.isEmpty ? work.title : work.keyword,
                title: work.title,
                subtitle: work.subtitle,
                poster: poster,
                posters: posterValues,
                backdrop: work.backdrop,
                score: work.score,
                kind: itemKind,
                year: Int(work.year),
                tmdb: work.tmdb,
                douban: work.douban
            )
        } else {
            nil
        }

        // Movies carry the factual line (`year · countries · duration`) as `subtitle`
        // (rendered by the `metadata` label); the date line keeps only genres that are
        // not already part of that line so the same facts are never rendered twice.
        let movieLine = movieFacts(work)
        let item = FilmItem(
            sourceID: entry.sourceID,
            id: entry.id,
            title: work.title.isEmpty ? entry.title : work.title,
            kind: itemKind,
            posterURL: posterURL,
            posterFallbackURLs: posterCandidates.dropFirst().map { $0.url },
            largePosterURL: entry.largePosterURL ?? posterURL,
            score: work.score.isEmpty ? entry.score : work.score,
            subtitle: work.kind == .movie
                ? (movieLine.isEmpty ? entry.subtitle : movieLine)
                : (work.subtitle.isEmpty ? entry.subtitle : work.subtitle),
            entry: updatedEntry
        )

        let releaseDate: String?
        if work.kind == .movie {
            let factParts = Set(movieLine.split(separator: "·").map { $0.trimmingCharacters(in: .whitespaces) })
            let genres = work.genres.filter { !factParts.contains($0) }.joined(separator: " / ")
            releaseDate = genres.isEmpty ? nil : genres
        } else {
            let metaLine = [work.year, work.countries, work.duration, work.genres.joined(separator: " / ")]
                .filter { !$0.isEmpty }
                .joined(separator: " · ")
            releaseDate = metaLine.isEmpty ? original.releaseDate : metaLine
        }

        return FilmDetail(
            item: item,
            backdropURL: backdropURL,
            title: item.title,
            logoURL: logoURL,
            summary: work.summary,
            releaseDate: releaseDate,
            seasonCount: work.seasonCount,
            episodeCount: work.episodeCount,
            cast: work.cast,
            similarItems: work.relatedItems
        )
    }

    private static func movieFacts(_ work: FilmWorkSnapshot) -> String {
        if !work.subtitle.isEmpty { return work.subtitle }
        return [work.year, work.countries, work.duration].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    static func episode(from item: FilmDirectoryItem, mode: String, fallbackArtworkURL: URL?) -> FilmEpisode {
        let artworkURL = artwork(.string(item.still)) ?? fallbackArtworkURL
        return FilmEpisode(
            id: item.id,
            title: mode == "episodes" ? item.title : (item.fileName.isEmpty ? item.title : item.fileName),
            number: mode == "episodes" ? nil : item.episode,
            summary: item.summary,
            artworkURL: artworkURL,
            releaseDate: item.airDate.isEmpty ? nil : item.airDate,
            duration: item.duration.isEmpty ? nil : item.duration
        )
    }

    static func episodes(from items: [FilmDirectoryItem], mode: String, fallbackArtworkURL: URL?) -> [FilmEpisode] {
        guard mode == "movies" else {
            return items.map { episode(from: $0, mode: mode, fallbackArtworkURL: fallbackArtworkURL) }
        }
        var counts: [String: Int] = [:]
        return items.map { item in
            let base = movieCandidateTitle(item)
            let count = (counts[base] ?? 0) + 1
            counts[base] = count
            let title = count > 1 ? "\(base) \(count)" : base
            let artworkURL = artwork(.string(item.still)) ?? fallbackArtworkURL
            var seen: Set<String> = [title, base]
            let details = [item.fileName, item.summary]
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty && seen.insert($0).inserted }
            return FilmEpisode(
                id: item.id,
                title: title,
                number: nil,
                summary: details.joined(separator: " · "),
                artworkURL: artworkURL,
                releaseDate: item.airDate.isEmpty ? nil : item.airDate,
                duration: item.duration.isEmpty ? nil : item.duration
            )
        }
    }

    /// Movie candidates read as `${quality} - ${sourceLabel}`, matching the server's
    /// `buildTmdbMovieCandidateItems`; the work title is never used as a placeholder.
    private static func movieCandidateTitle(_ item: FilmDirectoryItem) -> String {
        let quality = item.quality.trimmingCharacters(in: .whitespacesAndNewlines)
        let sourceLabel = item.sourceLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        if !quality.isEmpty, !sourceLabel.isEmpty { return "\(quality) - \(sourceLabel)" }
        if !sourceLabel.isEmpty { return sourceLabel }
        if !quality.isEmpty { return quality }
        let title = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !title.isEmpty { return title }
        let fileName = item.fileName.trimmingCharacters(in: .whitespacesAndNewlines)
        return fileName.isEmpty ? item.numberLabel : fileName
    }

    static func artwork(_ value: RuntimeValue?) -> URL? {
        guard let text = value?.filmText, !text.isEmpty else { return nil }
        if let reference = RuntimeHTTPClient.metadataImageURL(text) { return reference }
        guard let url = URL(string: text), ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return nil }
        return url
    }
}

/// Navigates raw file paths inside a concrete site/pan directory.
struct FilmPlaybackDirectory {
    enum Entry: Equatable {
        case folder(String)
        case file(FilmDirectoryItem)
    }

    let files: [FilmDirectoryItem]

    func children(at path: [String]) -> [Entry] {
        var folders = Set<Data>(), entries: [Entry] = []
        for file in files {
            let components = file.path.split(whereSeparator: { $0 == "/" || $0 == "\\" }).map(String.init)
            let parents = components.isEmpty ? [] : Array(components.dropLast())
            guard parents.count >= path.count,
                  zip(parents, path).allSatisfy({ $0.utf8.elementsEqual($1.utf8) }) else { continue }
            if parents.count == path.count {
                entries.append(.file(file))
            } else {
                let name = parents[path.count]
                if folders.insert(Data(name.utf8)).inserted {
                    entries.append(.folder(name))
                }
            }
        }
        return entries
    }
}
