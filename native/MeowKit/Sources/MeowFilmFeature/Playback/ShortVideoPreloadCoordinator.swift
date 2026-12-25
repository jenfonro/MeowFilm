import Foundation
import MeowPlayback

/// Stage A injection boundary. Stage B supplies a provider backed by the runtime's
/// non-destructive neighbour pre-resolution operation; this module makes no RPC.
public protocol NeighborPreResolveProvider: Sendable {
    func resolveNeighbor(offset: Int, from occurrenceID: String) async throws -> FilmPlayResolution?
}

@MainActor
public final class ShortVideoPreloadCoordinator {
    public let cache: ShortVideoEpisodeCache
    public var neighborProvider: (any NeighborPreResolveProvider)?
    private let media: FilmPlaybackMedia
    private var warmSlots: [String: PlaybackVideoLease.WarmSlot] = [:]
    private var neighborIDs: [Int: String] = [:]

    public init(cache: ShortVideoEpisodeCache, media: FilmPlaybackMedia,
                neighborProvider: (any NeighborPreResolveProvider)? = nil) {
        self.cache = cache; self.media = media; self.neighborProvider = neighborProvider
    }

    public func prewarm(_ resolution: FilmPlayResolution, title: String, model: FilmPlaybackModel,
                        receive: @escaping @MainActor (FilmMediaEvent) -> Void) async throws -> PlaybackVideoLease.WarmSlot {
        let payload: FilmPlayPayload
        if let cached = cache.payload(for: resolution.occurrenceID) { payload = cached }
        else {
            payload = try FilmPlayPayload(value: resolution.play, occurrenceID: resolution.occurrenceID,
                title: title, position: resolution.resumePosition, paused: true)
            cache.insert(payload, for: resolution.occurrenceID)
        }
        guard let input = payload.inputs.first else { throw FilmPlaybackError(code: "MEDIA_UNAVAILABLE") }
        let slot = try await media.prewarmSlot(input: input, sessionID: resolution.sessionID,
                                               occurrenceID: resolution.occurrenceID, model: model, receive: receive)
        warmSlots[resolution.occurrenceID] = slot
        return slot
    }

    public func prewarmNeighbors(from resolution: FilmPlayResolution, title: String, model: FilmPlaybackModel,
                                 receive: @escaping @MainActor (FilmMediaEvent) -> Void) async {
        guard let provider = neighborProvider else { return }
        for offset in [-1, 1] {
            guard !Task.isCancelled else { return }
            do {
                guard let neighbor = try await provider.resolveNeighbor(offset: offset, from: resolution.occurrenceID),
                      neighbor.sessionID == resolution.sessionID else { continue }
                neighborIDs[offset] = neighbor.occurrenceID
                if warmSlots[neighbor.occurrenceID] == nil {
                    _ = try await prewarm(neighbor, title: title, model: model, receive: receive)
                    while warmSlots.count > 2, let staleID = warmSlots.keys.first,
                          let stale = warmSlots.removeValue(forKey: staleID) {
                        try? await media.releaseWarmSlot(stale)
                    }
                }
            } catch {
                if !FilmPlaybackError.isCancelled(error) { continue }
            }
        }
    }

    public func hasWarmSlot(_ occurrenceID: String) -> Bool { warmSlots[occurrenceID] != nil }

    public func warmSlot(offset: Int) -> PlaybackVideoLease.WarmSlot? {
        guard let occurrenceID = neighborIDs[offset] else { return nil }
        return warmSlots[occurrenceID]
    }

    public func promote(_ occurrenceID: String, paused: Bool) async throws -> Bool {
        guard let slot = warmSlots.removeValue(forKey: occurrenceID) else { return false }
        do {
            _ = try await media.promoteWarmSlot(slot, paused: paused)
            return true
        } catch {
            try? await media.releaseWarmSlot(slot)
            throw error
        }
    }

    public func retainCurrent(for occurrenceID: String, offset: Int) {
        guard warmSlots[occurrenceID] == nil, let slot = media.suspendActiveToWarmSlot() else { return }
        warmSlots[occurrenceID] = slot
        neighborIDs[offset] = occurrenceID
    }

    public func releaseOutsideWindow(keeping occurrenceIDs: Set<String>) async throws {
        let stale = warmSlots.filter { !occurrenceIDs.contains($0.key) }
        for (id, slot) in stale {
            try await media.releaseWarmSlot(slot)
            warmSlots.removeValue(forKey: id)
        }
    }

    public func close() async throws {
        for slot in warmSlots.values { try await media.releaseWarmSlot(slot) }
        warmSlots.removeAll()
        try cache.close()
    }
}
