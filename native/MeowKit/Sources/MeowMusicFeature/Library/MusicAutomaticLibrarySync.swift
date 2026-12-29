#if os(iOS) || os(macOS)
import Foundation
import MeowDebug
import MeowContracts
import MeowUI
import MeowMusicNativeService
import MeowMusicPlatform

/// Application-owned synchronization reacts to foreground and committed mutations.
@MainActor public final class MusicAutomaticLibrarySync {
    private let service: MusicLibrarySyncService
    private let refresh: @MainActor () async -> Void
    private var events: Task<Void, Never>?
    private var run: Task<Void, Never>?
    private var periodic: Task<Void, Never>?
    private var authorization: MusicQueueAuthorization?
    private var active = false
    private var pendingMutation = false // Scope is derived from the durable ledger by the service.

    public init(service: MusicLibrarySyncService, onLibraryChanged: @escaping @MainActor () async -> Void) {
        self.service = service; refresh = onLibraryChanged
    }
    public func setActive(_ shouldRun: Bool) {
        guard shouldRun != active else { return }
        events?.cancel(); events = nil
        if !shouldRun { active = false; periodic?.cancel(); periodic = nil; return }
        active = true
        periodic = Task { [weak self] in
            while !Task.isCancelled && self?.active == true {
                try? await Task.sleep(for: .seconds(300))
                guard !Task.isCancelled, let self, self.active else { break }
                self.start(.interval)
            }
        }
        let service = service
        events = Task { [weak self] in
            guard !Task.isCancelled, self?.active == true else { return }
            let stream = await service.automaticLibrarySyncEvents()
            guard !Task.isCancelled else { return }
            self?.start(.foreground)
            for await event in stream {
                guard !Task.isCancelled, let self, self.active else { return }
                switch event {
                case .localMutation:
                    if self.run != nil { self.pendingMutation = true }
                    else { self.start(.localMutation) }
                case .refreshed:
                    await self.refresh()
                }
            }
        }
    }
    public func close() async {
        active = false
        let activeEvents = events, activeTimer = periodic
        periodic?.cancel(); periodic = nil
        events?.cancel(); events = nil
        pendingMutation = false
        authorization?.revoke(); authorization = nil
        let activeRun = run
        run = nil
        activeRun?.cancel()
        await activeRun?.value
        await activeEvents?.value
        await activeTimer?.value
    }
    private func start(_ reason: MusicAutomaticLibrarySyncRequest.Reason) {
        guard active, run == nil else { return }
        let permission = MusicQueueAuthorization(), service = service
        authorization = permission
        if reason == .foreground { pendingMutation = false }
        run = Task { [weak self] in
            do {
                _ = try await service.synchronizeAutomaticLibrary(.init(reason: reason, authorization: permission))
            } catch {
                if !Task.isCancelled, MusicServiceError.sanitized(error) != .cancelled {
                    DebugRuntime.logError(.musicLibrary, sub: "autoSync", event: "round.failed", error: error)
                }
            }
            permission.revoke()
            guard let self, self.authorization === permission else { return }
            self.run = nil; self.authorization = nil
            guard !Task.isCancelled, self.active else { return }
            if self.pendingMutation { self.pendingMutation = false; self.start(.localMutation) }
        }
    }
}
#endif
