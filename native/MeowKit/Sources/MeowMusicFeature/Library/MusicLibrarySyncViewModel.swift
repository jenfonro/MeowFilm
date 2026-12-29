#if os(iOS) || os(macOS)
import MeowMusicPlatform
import MeowMusicNativeService
import MeowContracts
import MeowUI
import Foundation
import Combine

@MainActor public final class MusicLibrarySyncViewModel: ObservableObject {
    @Published public private(set) var selections: [MusicLibrarySyncSelection] = []
    @Published public private(set) var state = MusicLibrarySyncState()
    @Published public private(set) var accounts: [MusicAccountStatus] = []
    @Published public private(set) var busy = false
    @Published public private(set) var savingPreferences = false
    @Published public private(set) var downloadingPlatform: MusicAccountPlatform?
    @Published public private(set) var isActive = false
    @Published public private(set) var error: String?
    @Published public private(set) var automaticRevision: Int?
    private let service: MusicLibrarySyncService
    private let accountService: MusicAccountSessionService?
    private let onLibraryChanged: @MainActor () async -> Void
    public var supportsAutomatic: Bool { true }
    private var synchronization: Task<Result<MusicLibrarySyncState, MusicServiceError>, Never>?
    private var loadTask: Task<Void, Never>?
    private var eventTask: Task<Void, Never>?

    public init(service: MusicLibrarySyncService, accounts: MusicAccountSessionService? = nil,
                onLibraryChanged: @escaping @MainActor () async -> Void = {}) {
        self.service = service; accountService = accounts
        self.onLibraryChanged = onLibraryChanged
    }
    public var canSync: Bool {
        isActive && !busy && !savingPreferences && synchronization == nil && selections.contains { !$0.kinds.isEmpty }
    }

    public func hasLocalContent(for kind: MusicLibrarySyncKind, platform: MusicAccountPlatform) async throws -> Bool {
        try await service.hasLocalContent(for: kind, platform: platform)
    }

    public func selection(_ platform: MusicAccountPlatform) -> MusicLibrarySyncSelection {
        selections.first { $0.platform == platform } ?? .init(platform: platform)
    }

    public func prepareOverwritePreview(platform: MusicAccountPlatform, kind: MusicLibrarySyncKind) async throws -> MusicSyncConfirmationPreview {
        try await service.prepareOverwritePreview(platform: platform, kind: kind)
    }

    public func loadConfirmationPreview() async throws -> MusicSyncConfirmationPreview {
        do {
            guard let preview = try await service.loadConfirmationPreview(),
                  preview.planDigest == state.confirmation?.token else { throw MusicServiceError.confirmationExpired }
            return preview
        } catch {
            await load()
            throw error
        }
    }

    public func approveOverwrite(_ preview: MusicSyncConfirmationPreview, ifRevision revision: Int) {
        save { [service] in
            try await service.approveAndEnableOverwrite(preview, ifRevision: revision)
        }
    }

    public func select(_ platform: MusicAccountPlatform, kind: MusicLibrarySyncKind, enabled: Bool) {
        guard let revision = automaticRevision else { return }
        var value = selection(platform)
        if kind == .favorites { value.favorites = enabled } else { value.playlists = enabled }
        var next = selections.filter { $0.platform != platform }
        if value.hasAnyEnabled { next.append(value) }
        let preferences = MusicAutomaticLibrarySyncPreferences(revision: revision, selections: next)
        save { [service] in
            let permission = MusicQueueAuthorization()
            defer { permission.revoke() }
            return try await service.saveAutomaticLibrarySync(preferences, requestID: UUID(), authorization: permission)
        }
    }

    private func save(_ submit: @escaping @MainActor () async throws -> MusicAutomaticLibrarySyncSaveResult) {
        guard isActive, !busy, !savingPreferences else { return }
        synchronization = nil
        savingPreferences = true; loadTask = nil; error = nil
        // The committed round belongs to the service even after the page disappears.
        Task { [self] in
            do {
                let receipt = try await submit()
                savingPreferences = false
                guard isActive else { return }
                synchronization = receipt.synchronization
                selections = receipt.preferences.selections
                automaticRevision = receipt.preferences.revision
                let result = await receipt.synchronization.value
                guard synchronization == receipt.synchronization else { return }
                synchronization = nil
                _ = try result.get()
                await finish()
            } catch {
                savingPreferences = false
                await finish(error)
            }
        }
    }

    public func activate() {
        guard !isActive else { return }
        loadTask = nil
        accounts = []; state = .init(); selections = []; error = nil; automaticRevision = nil
        isActive = true
        eventTask = Task { [weak self, service] in
            let events = await service.automaticLibrarySyncEvents()
            for await _ in events {
                guard let self, current() else { return }
                if !busy && !savingPreferences && synchronization == nil { await load() }
            }
        }
    }
    public func deactivate() {
        isActive = false; synchronization = nil
        eventTask?.cancel(); eventTask = nil
        loadTask = nil; accounts = []; state = .init(); selections = []; error = nil; automaticRevision = nil
    }
    private func current() -> Bool { isActive && !Task.isCancelled }
    public func load() async {
        guard isActive, !busy, !savingPreferences else { return }
        if let loadTask { await loadTask.value; return }
        var task: Task<Void, Never>?
        task = Task { await self.loadSnapshot(work: task) }
        loadTask = task
        defer { if loadTask == task { loadTask = nil } }
        await task?.value
    }
    private func loadSnapshot(work: Task<Void, Never>?) async {
        let own = automaticRevision, selected = selections
        do {
            let status = try await service.librarySyncState()
            guard current(), loadTask == work && automaticRevision == own && selections == selected && !busy else { return }
            let preferences = try await service.automaticLibrarySyncPreferences()
            guard current(), loadTask == work && automaticRevision == own && selections == selected && !busy else { return }
            let rows = try await accountService?.statuses() ?? []
            guard current(), loadTask == work && automaticRevision == own && selections == selected && !busy else { return }
            state = status; selections = preferences.selections
            automaticRevision = preferences.revision; accounts = rows; error = nil
        } catch {
            guard current(), loadTask == work && automaticRevision == own && selections == selected && !busy else { return }
            let value = MusicServiceError.sanitized(error)
            if value != .cancelled { self.error = value.errorDescription }
        }
    }
    public var needsDestructiveConfirmation: Bool {
        state.confirmation != nil
    }

    public func resetAccount(_ platform: MusicAccountPlatform) async {
        await perform { [service] in try await service.resetSyncAccount(platform: platform) }
    }

    public func synchronize() async {
        guard canSync else { return }
        let revision = automaticRevision
        await perform { [service] in
            let permission = MusicQueueAuthorization()
            defer { permission.revoke() }
            _ = try await service.synchronizeAutomaticLibrary(.init(reason: .manual,
                preferenceRevision: revision, authorization: permission))
        }
    }

    public func confirmSync(token: String) async {
        await perform { [service] in _ = try await service.confirmSync(token: token) }
    }

    @discardableResult public func downloadPlatformPlaylists(platform: MusicAccountPlatform) async -> Bool {
        guard isActive, !busy else { return false }
        downloadingPlatform = platform
        defer { downloadingPlatform = nil }
        return await perform { [service] in try await service.downloadPlatformPlaylists(platform: platform) }
    }

    @discardableResult private func perform(_ operation: @escaping @MainActor () async throws -> Void) async -> Bool {
        guard isActive, !busy else { return false }
        synchronization = nil; loadTask = nil; busy = true; error = nil
        return await Task { [self] in
            do {
                try await operation()
                await finish()
                return true
            } catch {
                await finish(error)
                return false
            }
        }.value
    }

    private func finish(_ failure: Error? = nil) async {
        busy = false
        // A failed overwrite can change both the selection and its revision.
        await load()
        guard isActive, !savingPreferences, !busy else { return }
        if let failure {
            let problem = MusicServiceError.sanitized(failure)
            if problem != .cancelled { error = problem.localizedDescription }
        } else if error == nil, state.phase == .blocked || state.phase == .partial, state.confirmation == nil {
            error = state.issues.map(\.title).joined(separator: "；")
        }
        await onLibraryChanged()
    }

    deinit { eventTask?.cancel() }
}
#endif
