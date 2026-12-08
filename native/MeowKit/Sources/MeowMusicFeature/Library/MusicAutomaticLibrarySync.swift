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
    private var draining: Task<Void, Never>?
    private var authorization: MusicQueueAuthorization?
    private var active = false
    private var pendingMutation = false

    public init(service: MusicLibrarySyncService, onLibraryChanged: @escaping @MainActor () async -> Void) {
        self.service = service; refresh = onLibraryChanged
    }
    public func setActive(_ shouldRun: Bool) {
        guard shouldRun != active else { return }
        stop()
        guard shouldRun else { return }
        active = true
        let service = service, previous = draining
        events = Task { [weak self] in
            await previous?.value
            guard !Task.isCancelled, self?.active == true else { return }
            self?.draining = nil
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
    public func stop() {
        active = false; pendingMutation = false
        authorization?.revoke(); authorization = nil
        events?.cancel(); events = nil
        if let run { run.cancel(); draining = run }
        run = nil
    }
    private func start(_ reason: MusicAutomaticLibrarySyncRequest.Reason) {
        guard active, run == nil else { return }
        let permission = MusicQueueAuthorization(), service = service
        authorization = permission
        run = Task { [weak self] in
            do {
                _ = try await service.synchronizeAutomaticLibrary(.init(reason: reason, authorization: permission))
            } catch {
                if !Task.isCancelled, MusicServiceError.sanitized(error) != .cancelled {
                    DebugRuntime.logError(.musicLibrary, sub: "autoSync", event: "round.failed", error: error)
                }
            }
            defer { permission.revoke() }
            guard !Task.isCancelled, let self, self.active, self.authorization === permission else { return }
            self.run = nil; self.authorization = nil
            if self.pendingMutation { self.pendingMutation = false; self.start(.localMutation) }
        }
    }
    isolated deinit { authorization?.revoke(); events?.cancel(); run?.cancel(); draining?.cancel() }
}
#endif
