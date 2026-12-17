// SPDX-License-Identifier: GPL-3.0-only
#if os(iOS)
import Combine
import Foundation
import MeowMusicNativeService
import MeowMusicPlatform

@MainActor
public final class MusicAccountAccessStore: ObservableObject {
    @Published public private(set) var snapshots: [MusicAccountPlatform: MusicAccountSnapshot] = [:]
    @Published public private(set) var displaySnapshots: [MusicAccountPlatform: MusicAccountSnapshot] = [:]
    @Published public private(set) var lastError: String?
    private let sessions: MusicAccountSessionService
    private let invalidateSearch: @MainActor () async -> Void
    private let library: MusicLibraryController
    private let queue: MusicQueueController
    private var observation: Task<Void, Never>?
    private var displayObservation: Task<Void, Never>?
    private var closed = false

    init(sessions: MusicAccountSessionService, library: MusicLibraryController, queue: MusicQueueController,
         invalidateSearch: @escaping @MainActor () async -> Void) {
        self.sessions = sessions
        self.library = library
        self.queue = queue
        self.invalidateSearch = invalidateSearch
    }

    public func load() async throws {
        guard observation == nil, !closed else { return }
        let changes = await sessions.accountChanges()
        let profileChanges = await sessions.profileDetailsChanges()
        for platform in MusicAccountPlatform.allCases {
            let snapshot = try await sessions.snapshot(platform: platform)
            snapshots[platform] = snapshot
            displaySnapshots[platform] = snapshot
        }
        displayObservation = Task { [weak self] in
            for await change in profileChanges {
                guard let self, !self.closed, !Task.isCancelled else { return }
                self.displaySnapshots[change.platform] = change
            }
        }
        observation = Task { [weak self] in
            for await change in changes {
                guard let self, !self.closed, !Task.isCancelled else { return }
                self.snapshots[change.current.platform] = change.current
                self.displaySnapshots[change.current.platform] = change.current
                await self.invalidateSearch()
                await self.library.accountChanged()
                await self.queue.accountChanged(change)
            }
        }
    }

    func check(_ expected: [MusicAccountPlatform: MusicAccountSnapshot]) throws {
        guard !closed else { throw MusicServiceError.closed }
        guard snapshots == expected else { throw MusicServiceError.staleAccess }
    }

    public func close() {
        closed = true
        observation?.cancel()
        displayObservation?.cancel()
        observation = nil
        displayObservation = nil
        snapshots = [:]
        displaySnapshots = [:]
    }
}
#endif
