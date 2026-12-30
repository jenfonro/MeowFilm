import Foundation
import MeowPlayback
import MeowRuntime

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
    public let cache: ShortVideoEpisodeCache
    public var neighborProvider: (any NeighborPreResolveProvider)?
    private let media: FilmPlaybackMedia
    private var warmSlots: [String: PlaybackVideoLease.WarmSlot] = [:]
    private var neighborIDs: [Int: String] = [:]
    private var anchorOccurrenceID: String?

    public init(cache: ShortVideoEpisodeCache, media: FilmPlaybackMedia,
                neighborProvider: (any NeighborPreResolveProvider)? = nil) {
        self.cache = cache; self.media = media; self.neighborProvider = neighborProvider
    }

    public func prewarm(_ neighbor: FilmPrefetchedNeighbor, fallbackTitle: String, direction: Int,
                        model: FilmPlaybackModel) async throws -> PlaybackVideoLease.WarmSlot {
        let payload: FilmPlayPayload
        if let cached = cache.payload(for: neighbor.occurrenceID) { payload = cached }
        else {
            payload = try FilmPlayPayload(
                value: neighbor.play,
                occurrenceID: neighbor.occurrenceID,
                title: neighbor.sourceInfo["title"]?.filmText ?? fallbackTitle,
                position: neighbor.resumePosition,
                paused: true
            )
            cache.insert(payload, for: neighbor.occurrenceID)
        }
        var lastError: Error = FilmPlaybackError(code: "MEDIA_UNAVAILABLE")
        for rawInput in payload.inputs {
            try Task.checkCancellation()
            let input = try cache.cachedInput(for: rawInput)
            Task { try? await cache.cacheDirectMediaBytes(for: rawInput) }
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
                return slot
            } catch {
                if FilmPlaybackError.isCancelled(error) { throw error }
                lastError = error
            }
        }
        throw lastError
    }

    public func prewarmNeighbors(
        from resolution: FilmPlayResolution,
        fallbackTitle: String,
        model: FilmPlaybackModel,
        isCurrentAnchor: @MainActor () -> Bool,
        onSlotReady: @MainActor () -> Void
    ) async {
        if anchorOccurrenceID != resolution.occurrenceID {
            neighborIDs.removeAll()
            anchorOccurrenceID = resolution.occurrenceID
        }
        await pruneOutsideNeighbors()
        guard let provider = neighborProvider else { return }
        for direction in [1, -1] {
            guard !Task.isCancelled, isCurrentAnchor() else { return }
            if direction == 1 && !resolution.snapshot.player.canNext {
                neighborIDs.removeValue(forKey: 1)
                continue
            }
            if direction == -1 && !resolution.snapshot.player.canPrevious {
                neighborIDs.removeValue(forKey: -1)
                continue
            }
            if let existingID = neighborIDs[direction], existingID != resolution.occurrenceID, warmSlots[existingID] != nil {
                continue
            }
            do {
                guard let neighbor = try await provider.prefetchNeighbor(sessionID: resolution.sessionID, direction: direction) else {
                    guard !Task.isCancelled, isCurrentAnchor() else { return }
                    neighborIDs.removeValue(forKey: direction)
                    continue
                }
                guard !Task.isCancelled, isCurrentAnchor() else { return }
                guard neighbor.sessionID == resolution.sessionID else { continue }
                if warmSlots[neighbor.occurrenceID] == nil {
                    let slot = try await prewarm(neighbor, fallbackTitle: fallbackTitle, direction: direction, model: model)
                    if Task.isCancelled || !isCurrentAnchor() {
                        warmSlots.removeValue(forKey: neighbor.occurrenceID)
                        try? await media.releaseWarmSlot(slot)
                        return
                    }
                }
                neighborIDs[direction] = neighbor.occurrenceID
                await pruneOutsideNeighbors()
                onSlotReady()
            } catch {
                if FilmPlaybackError.isCancelled(error) { return }
            }
        }
        await pruneOutsideNeighbors()
    }

    public func hasWarmSlot(_ occurrenceID: String) -> Bool { warmSlots[occurrenceID] != nil }

    public func warmSlot(offset: Int) -> PlaybackVideoLease.WarmSlot? {
        guard let occurrenceID = neighborIDs[offset] else { return nil }
        return warmSlots[occurrenceID]
    }

    public func promote(
        _ occurrenceID: String,
        paused: Bool,
        previousOffset: Int,
        receive: @escaping @MainActor (FilmMediaEvent) -> Void
    ) async throws -> Bool {
        guard let slot = warmSlots.removeValue(forKey: occurrenceID) else { return false }
        neighborIDs = neighborIDs.filter { $0.value != occurrenceID }
        do {
            let outcome = try await media.promoteWarmSlot(slot, paused: paused, receive: receive)
            if outcome.promoted {
                anchorOccurrenceID = occurrenceID
                neighborIDs.removeAll()
                if let retained = outcome.retainedPrevious {
                    if let replaced = warmSlots.updateValue(retained.slot, forKey: retained.occurrenceID) {
                        try? await media.releaseWarmSlot(replaced)
                    }
                    neighborIDs[previousOffset] = retained.occurrenceID
                }
                await pruneOutsideNeighbors()
            } else {
                try? await media.releaseWarmSlot(slot)
            }
            return outcome.promoted
        } catch {
            try? await media.releaseWarmSlot(slot)
            throw error
        }
    }

    public func releaseOutsideWindow(keeping occurrenceIDs: Set<String>) async throws {
        let stale = warmSlots.filter { !occurrenceIDs.contains($0.key) }
        for id in stale.keys { warmSlots.removeValue(forKey: id) }
        neighborIDs = neighborIDs.filter { occurrenceIDs.contains($0.value) }
        var failure: Error?
        for slot in stale.values {
            do { try await media.releaseWarmSlot(slot) }
            catch { if failure == nil { failure = error } }
        }
        if let failure { throw failure }
    }

    private func pruneOutsideNeighbors() async {
        let keep = Set(neighborIDs.values)
        var staleIDs = warmSlots.keys.filter { !keep.contains($0) }
        while warmSlots.count - staleIDs.count > 2,
              let extra = warmSlots.keys.first(where: { !staleIDs.contains($0) }) {
            staleIDs.append(extra)
        }
        for id in staleIDs {
            if let slot = warmSlots.removeValue(forKey: id) {
                try? await media.releaseWarmSlot(slot)
            }
        }
        neighborIDs = neighborIDs.filter { warmSlots[$0.value] != nil }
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
