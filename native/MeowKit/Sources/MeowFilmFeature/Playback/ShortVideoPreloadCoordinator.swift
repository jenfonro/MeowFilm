import Foundation
import MeowPlayback
import MeowRuntime

/// Bounded parsed payload reuse for adjacent short-video episodes.
@MainActor
public final class FilmPlayPayloadCache {
    private struct Entry { let payload: FilmPlayPayload; var access: UInt64 }
    private var episodes: [String: Entry] = [:]
    private var clock: UInt64 = 0

    public init(sessionID: UUID) {}

    public func payload(for occurrenceID: String) -> FilmPlayPayload? {
        guard var entry = episodes[occurrenceID] else { return nil }
        clock &+= 1; entry.access = clock; episodes[occurrenceID] = entry
        return entry.payload
    }

    public func insert(_ payload: FilmPlayPayload, for occurrenceID: String) {
        clock &+= 1
        episodes[occurrenceID] = Entry(payload: payload, access: clock)
        while episodes.count > 24, let oldest = episodes.min(by: { $0.value.access < $1.value.access }) {
            episodes.removeValue(forKey: oldest.key)
        }
    }

    public func invalidate(occurrenceID: String) { episodes.removeValue(forKey: occurrenceID) }
    public func close() throws { episodes.removeAll() }
}

public protocol NeighborPreResolveProvider: Sendable {
    func prefetchNeighbor(sessionID: UUID, direction: Int) async throws -> FilmPrefetchedNeighbor?
}

public struct FilmShortVideoNeighborProvider: NeighborPreResolveProvider {
    private let transport: FilmPlaybackTransport

    public init(transport: FilmPlaybackTransport) {
        self.transport = transport
    }

    public func prefetchNeighbor(sessionID: UUID, direction: Int) async throws -> FilmPrefetchedNeighbor? {
        let value = try await transport.call("play.prefetch", parameters: .object([
            "sessionId": .string(sessionID.uuidString.lowercased()),
            "direction": .number(Double(direction)),
        ]))
        return try FilmPrefetchedNeighbor.decode(from: value)
    }
}

@MainActor
public final class ShortVideoPreloadCoordinator {
    public let cache: FilmPlayPayloadCache
    public var neighborProvider: (any NeighborPreResolveProvider)?
    private let media: FilmPlaybackMedia
    private var warmSlots: [String: PlaybackVideoLease.WarmSlot] = [:]
    private var neighborIDs: [Int: String] = [:]
    private var localWarmDirections: [Int: String] = [:]
    private var localWarmCandidates: [Int: (entity: FilmVideoDiskCache.Entity, binding: EpisodeCacheBinding, input: FilmPreparedVideoInput)] = [:]
    private var settledDirections: Set<Int> = []
    private var anchorOccurrenceID: String?
    public private(set) var lastSwipeDirection = 0
    public private(set) var lastPrewarmFailed = false
    public var residentWarmSlotCount: Int { warmSlots.count }
    public var warmSlotOffsets: [Int] { neighborIDs.keys.sorted() }
    public func isAnchored(to occurrenceID: String) -> Bool { anchorOccurrenceID == occurrenceID }
    public func noteSwipe(direction: Int) { lastSwipeDirection = direction }

    public func invalidateNeighborsForTransition() {
        anchorOccurrenceID = nil
        neighborIDs.removeAll()
        localWarmDirections.removeAll()
        localWarmCandidates.removeAll()
        settledDirections.removeAll()
    }

    public func hasPendingPrewarmWork(for anchorOccurrenceID: String, canNext: Bool, canPrevious: Bool) -> Bool {
        let activeDirections: [Int] = (canNext ? [1] : []) + (canPrevious ? [-1] : [])
        guard !activeDirections.isEmpty else { return false }
        if self.anchorOccurrenceID != anchorOccurrenceID {
            return true
        }
        for direction in activeDirections {
            if let existingID = neighborIDs[direction], existingID != anchorOccurrenceID, warmSlots[existingID] != nil {
                continue
            }
            if !settledDirections.contains(direction) {
                return true
            }
        }
        return false
    }

    public func invalidateSettledDirection(_ direction: Int) {
        settledDirections.remove(direction)
    }

    public func invalidateSettledDirections() {
        settledDirections.removeAll()
    }

    private func isNetworkFailure(_ error: Error) -> Bool {
        if error is URLError { return true }
        let code = FilmPlaybackError.from(error).code
        return code.hasPrefix("HTTP_") || code.contains("NETWORK") || code.contains("TIMEOUT") ||
            code.contains("CONNECTION_FAILED") || code == "CONNECTION_LOST" ||
            code == "UPSTREAM_UNAVAILABLE" || code == "MEDIA_HTTP_DEADLINE" ||
            code == "MEDIA_HTTP_THROTTLED" || code == "MEDIA_HTTP_TRUNCATED" ||
            code == "MEDIA_READ_TRUNCATED"
    }

    public init(cache: FilmPlayPayloadCache, media: FilmPlaybackMedia,
                neighborProvider: (any NeighborPreResolveProvider)? = nil) {
        self.cache = cache; self.media = media; self.neighborProvider = neighborProvider
    }

    public func prewarm(_ neighbor: FilmPrefetchedNeighbor, fallbackTitle: String, direction: Int,
                        model: FilmPlaybackModel, onSlotReady: @MainActor () -> Void = {}) async throws -> PlaybackVideoLease.WarmSlot {
        let neighborOrder = FilmPlaybackModel.shortVideoEpisodeOrder(
            globalEpisode: neighbor.globalEpisode,
            season: neighbor.season,
            episode: neighbor.episode,
            fallbackIndex: model.shortVideoNeighborEpisodeOrder(direction: direction).map { $0 - 1 }
        )
        let savedPosition = model.savedShortVideoPosition(sessionID: neighbor.sessionID, direction: nil, episodeOrder: neighborOrder)
        let targetPosition = savedPosition ?? neighbor.resumePosition
        let payload: FilmPlayPayload
        if savedPosition == nil, let cached = cache.payload(for: neighbor.occurrenceID) { payload = cached }
        else {
            payload = try FilmPlayPayload(
                value: neighbor.play,
                occurrenceID: neighbor.occurrenceID,
                title: neighbor.sourceInfo["title"]?.filmText ?? fallbackTitle,
                position: targetPosition,
                paused: true
            )
            cache.insert(payload, for: neighbor.occurrenceID)
        }
        await pruneOutsideNeighbors(reservingForDirection: direction)
        var lastError: Error = FilmPlaybackError(code: "MEDIA_UNAVAILABLE")
        var lastNetworkError: Error?
        let inputs = try await model.prepareShortVideoPreloadInputs(payload, neighbor: neighbor)
        for item in inputs {
            try Task.checkCancellation()
            let input = item.prepared
            do {
                let slot = try await media.prewarmSlot(
                    input: input,
                    sessionID: neighbor.sessionID,
                    occurrenceID: neighbor.occurrenceID,
                    direction: direction,
                    model: model,
                    receive: { _ in }
                )
                warmSlots[neighbor.occurrenceID] = slot
                onSlotReady()
                if let cacheTarget = item.cacheTarget,
                   cacheTarget.entity.totalBytes <= 200 * 1024 * 1024,
                   !model.videoCache.isFullyCached(entityID: cacheTarget.entity.id) {
                    try Task.checkCancellation()
                    do {
                        try await model.videoCache.prefetchBounded(
                            cacheTarget.entity,
                            url: cacheTarget.sourceURL,
                            headers: cacheTarget.sourceHeaders,
                            maxBlocks: FilmVideoDiskCache.shortVideoPrewarmBlocks
                        )
                    } catch {
                        if FilmPlaybackError.isCancelled(error) || Task.isCancelled { throw error }
                    }
                }
                return slot
            } catch {
                if FilmPlaybackError.isCancelled(error) { throw error }
                if isNetworkFailure(error) { lastNetworkError = error }
                lastError = error
            }
        }
        throw lastNetworkError ?? lastError
    }

    public func prewarmNeighbors(
        from resolution: FilmPlayResolution,
        fallbackTitle: String,
        model: FilmPlaybackModel,
        isCurrentAnchor: @MainActor () -> Bool,
        onSlotReady: @MainActor () -> Void
    ) async {
        lastPrewarmFailed = false
        if anchorOccurrenceID != resolution.occurrenceID {
            neighborIDs.removeAll()
            settledDirections.removeAll()
            anchorOccurrenceID = resolution.occurrenceID
        }
        await pruneOutsideNeighbors()
        let directions = lastSwipeDirection < 0 ? [-1, 1] : [1, -1]
        for direction in directions {
            guard !Task.isCancelled, isCurrentAnchor() else { return }
            let canNext = model.snapshot?.player.canNext ?? resolution.snapshot.player.canNext
            let canPrevious = model.snapshot?.player.canPrevious ?? resolution.snapshot.player.canPrevious
            if direction == 1 && !canNext {
                neighborIDs.removeValue(forKey: 1)
                settledDirections.insert(1)
                continue
            }
            if direction == -1 && !canPrevious {
                neighborIDs.removeValue(forKey: -1)
                settledDirections.insert(-1)
                continue
            }
            if let existingID = neighborIDs[direction], existingID != resolution.occurrenceID, warmSlots[existingID] != nil {
                settledDirections.insert(direction)
                continue
            }
            if settledDirections.contains(direction) {
                continue
            }
            do {
                if let local = try await model.findFullyCachedShortVideoNeighbor(direction: direction) {
                    guard !Task.isCancelled, isCurrentAnchor() else { return }
                    let localOccurrenceID = "local-cache:\(local.entity.id)"
                    var localReady = warmSlots[localOccurrenceID] != nil
                    if !localReady {
                        await pruneOutsideNeighbors(reservingForDirection: direction)
                        guard !Task.isCancelled, isCurrentAnchor() else { return }
                        do {
                            let slot = try await media.prewarmSlot(input: local.input, sessionID: resolution.sessionID,
                                occurrenceID: localOccurrenceID, direction: direction, model: model, receive: { _ in })
                            if Task.isCancelled || !isCurrentAnchor() {
                                try? await media.releaseWarmSlot(slot)
                                return
                            }
                            warmSlots[localOccurrenceID] = slot
                            localReady = true
                        } catch {
                            if FilmPlaybackError.isCancelled(error) || Task.isCancelled || !isCurrentAnchor() { return }
                        }
                    }
                    if localReady {
                        neighborIDs[direction] = localOccurrenceID
                        localWarmDirections[direction] = localOccurrenceID
                        localWarmCandidates[direction] = local
                        settledDirections.insert(direction)
                        onSlotReady()
                        continue
                    }
                }
                guard let provider = neighborProvider else { return }
                guard let neighbor = try await provider.prefetchNeighbor(sessionID: resolution.sessionID, direction: direction) else {
                    guard !Task.isCancelled, isCurrentAnchor() else { return }
                    neighborIDs.removeValue(forKey: direction)
                    settledDirections.insert(direction)
                    continue
                }
                guard !Task.isCancelled, isCurrentAnchor() else { return }
                guard neighbor.sessionID == resolution.sessionID else { continue }
                if warmSlots[neighbor.occurrenceID] == nil {
                    neighborIDs[direction] = neighbor.occurrenceID
                    let slot = try await prewarm(neighbor, fallbackTitle: fallbackTitle, direction: direction, model: model,
                        onSlotReady: onSlotReady)
                    if Task.isCancelled || !isCurrentAnchor() {
                        warmSlots.removeValue(forKey: neighbor.occurrenceID)
                        neighborIDs.removeValue(forKey: direction)
                        try? await media.releaseWarmSlot(slot)
                        return
                    }
                }
                neighborIDs[direction] = neighbor.occurrenceID
                settledDirections.insert(direction)
                await pruneOutsideNeighbors()
            } catch {
                if FilmPlaybackError.isCancelled(error) || Task.isCancelled || !isCurrentAnchor() { return }
                if let currentID = neighborIDs[direction], warmSlots[currentID] == nil {
                    neighborIDs.removeValue(forKey: direction)
                }
                if isNetworkFailure(error) {
                    lastPrewarmFailed = true
                } else {
                    settledDirections.insert(direction)
                }
            }
        }
        guard !Task.isCancelled, isCurrentAnchor() else { return }
        await pruneOutsideNeighbors()
    }

    public func hasWarmSlot(_ occurrenceID: String) -> Bool { warmSlots[occurrenceID] != nil }

    public func warmSlot(offset: Int) -> PlaybackVideoLease.WarmSlot? {
        guard let occurrenceID = neighborIDs[offset] else { return nil }
        return warmSlots[occurrenceID]
    }

    func localWarmCandidate(offset: Int) -> (entity: FilmVideoDiskCache.Entity, binding: EpisodeCacheBinding, input: FilmPreparedVideoInput)? {
        localWarmCandidates[offset]
    }

    public func hasLocalWarmSlot(offset: Int) -> Bool {
        guard let id = localWarmDirections[offset] else { return false }
        return warmSlots[id] != nil
    }

    public func promote(
        _ occurrenceID: String,
        direction: Int? = nil,
        paused: Bool,
        previousOffset: Int,
        receive: @escaping @MainActor (FilmMediaEvent) -> Void
    ) async throws -> Bool {
        let slotOccurrenceID: String
        if warmSlots[occurrenceID] != nil { slotOccurrenceID = occurrenceID }
        else if let direction, let localID = localWarmDirections[direction], warmSlots[localID] != nil {
            slotOccurrenceID = localID
            try media.rebindWarmSlot(warmSlots[localID]!, occurrenceID: occurrenceID)
        } else { return false }
        guard let slot = warmSlots.removeValue(forKey: slotOccurrenceID) else { return false }
        let removedDirections = neighborIDs.compactMap { $0.value == slotOccurrenceID ? $0.key : nil }
        for dir in removedDirections { settledDirections.remove(dir) }
        if let direction { settledDirections.remove(direction) }
        localWarmDirections = localWarmDirections.filter { $0.value != slotOccurrenceID }
        if let direction { localWarmCandidates.removeValue(forKey: direction) }
        neighborIDs = neighborIDs.filter { $0.value != slotOccurrenceID }
        do {
            let outcome = try await media.promoteWarmSlot(slot, paused: paused, receive: receive)
            if outcome.promoted {
                rebindAnchorOccurrenceID(from: slotOccurrenceID, to: occurrenceID)
                anchorOccurrenceID = occurrenceID
                neighborIDs.removeAll()
                localWarmDirections.removeAll()
                localWarmCandidates.removeAll()
                settledDirections.removeAll()
                if let retained = outcome.retainedPrevious {
                    if let replaced = warmSlots.updateValue(retained.slot, forKey: retained.occurrenceID) {
                        try? await media.releaseWarmSlot(replaced)
                    }
                    neighborIDs[previousOffset] = retained.occurrenceID
                    settledDirections.insert(previousOffset)
                }
                await pruneOutsideNeighbors()
            } else { try? await media.releaseWarmSlot(slot) }
            return outcome.promoted
        } catch {
            try? await media.releaseWarmSlot(slot)
            throw error
        }
    }

    public func rebindAnchorOccurrenceID(from oldOccurrenceID: String, to occurrenceID: String) {
        if anchorOccurrenceID == oldOccurrenceID { anchorOccurrenceID = occurrenceID }
        if let slot = warmSlots.removeValue(forKey: oldOccurrenceID) { warmSlots[occurrenceID] = slot }
        neighborIDs = neighborIDs.mapValues { $0 == oldOccurrenceID ? occurrenceID : $0 }
        localWarmDirections = localWarmDirections.mapValues { $0 == oldOccurrenceID ? occurrenceID : $0 }
    }

    public func releaseOutsideWindow(keeping occurrenceIDs: Set<String>) async throws {
        let stale = warmSlots.filter { !occurrenceIDs.contains($0.key) }
        for id in stale.keys { warmSlots.removeValue(forKey: id) }
        let removedDirections = neighborIDs.compactMap { !occurrenceIDs.contains($0.value) ? $0.key : nil }
        neighborIDs = neighborIDs.filter { occurrenceIDs.contains($0.value) }
        localWarmDirections = localWarmDirections.filter { occurrenceIDs.contains($0.value) }
        localWarmCandidates = localWarmCandidates.filter { localWarmDirections[$0.key] != nil }
        if occurrenceIDs.isEmpty {
            settledDirections.removeAll()
        } else {
            for dir in removedDirections { settledDirections.remove(dir) }
        }
        var failure: Error?
        for slot in stale.values {
            do { try await media.releaseWarmSlot(slot) }
            catch { if failure == nil { failure = error } }
        }
        if let failure { throw failure }
    }

    private func pruneOutsideNeighbors(reservingForDirection direction: Int? = nil) async {
        let keep = Set(neighborIDs.filter { $0.key != direction }.values)
        var staleIDs = warmSlots.keys.filter { !keep.contains($0) }
        let maxKeep = direction == nil ? 2 : 1
        while warmSlots.count - staleIDs.count > maxKeep,
              let extra = warmSlots.keys.first(where: { !staleIDs.contains($0) }) {
            staleIDs.append(extra)
        }
        for id in staleIDs {
            if let slot = warmSlots.removeValue(forKey: id) {
                try? await media.releaseWarmSlot(slot)
            }
        }
        let evictedDirections = neighborIDs.compactMap { warmSlots[$0.value] == nil ? $0.key : nil }
        neighborIDs = neighborIDs.filter { warmSlots[$0.value] != nil }
        localWarmDirections = localWarmDirections.filter { warmSlots[$0.value] != nil }
        localWarmCandidates = localWarmCandidates.filter { localWarmDirections[$0.key] != nil }
        for dir in evictedDirections { settledDirections.remove(dir) }
    }

    public func close() async throws {
        do { try await releaseOutsideWindow(keeping: []) }
        catch {
            try? cache.close()
            throw error
        }
        try cache.close()
    }
}
