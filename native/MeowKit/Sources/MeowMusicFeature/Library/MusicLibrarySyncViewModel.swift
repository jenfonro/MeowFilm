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
    private var writeAuthorization: MusicQueueAuthorization?
    private var completionTask: Task<Void, Never>?
    private var syncID: UUID?
    private var syncTask: Task<MusicLibrarySyncState, Error>?
    private var settingsTask: Task<MusicAutomaticLibrarySyncSaveResult, Error>?
    private var loadTask: Task<Void, Never>?
    private var resetTask: Task<Void, Error>?
    private var eventTask: Task<Void, Never>?

    public init(service: MusicLibrarySyncService, accounts: MusicAccountSessionService? = nil,
                onLibraryChanged: @escaping @MainActor () async -> Void = {}) {
        self.service = service; accountService = accounts
        self.onLibraryChanged = onLibraryChanged
    }
    public var canSync: Bool {
        isActive && !busy && !savingPreferences && settingsTask == nil && completionTask == nil &&
            selections.contains { !$0.kinds.isEmpty }
    }
    public func serviceHasLocalContent(kind: MusicLibrarySyncKind) async throws -> Bool {
        try await service.hasLocalContent(for: kind)
    }
    public func selection(_ platform: MusicAccountPlatform) -> MusicLibrarySyncSelection {
        selections.first { $0.platform == platform } ?? .init(platform: platform)
    }
    public func select(_ platform: MusicAccountPlatform, favorites: Bool? = nil, playlists: Bool? = nil,
                       overwriteFavorites: Bool? = nil, overwritePlaylists: Bool? = nil) {
        guard isActive, !savingPreferences, settingsTask == nil,
              let revision = automaticRevision else { return }
        loadTask = nil // The settings revision owns the explicit choice.
        var value = selection(platform)
        if let favorites { value.favorites = favorites }
        if let playlists { value.playlists = playlists }
        if let overwriteFavorites { value.overwriteFavorites = overwriteFavorites }
        if let overwritePlaylists { value.overwritePlaylists = overwritePlaylists }
        if value.favorites == false { value.overwriteFavorites = false }
        if value.playlists == false { value.overwritePlaylists = false }
        selections.removeAll { $0.platform == platform }
        if !value.kinds.isEmpty { selections.append(value) }
        let own = automaticRevision, id = UUID(), permission = MusicQueueAuthorization(), service = service
        let preferences = MusicAutomaticLibrarySyncPreferences(revision: revision, selections: selections)
        completionTask?.cancel(); completionTask = nil
        savingPreferences = true; error = nil
        let task = Task {
            do { return try await service.saveAutomaticLibrarySync(preferences, requestID: id, authorization: permission) }
            catch { permission.revoke(); throw error }
        }
        settingsTask = task
        Task { [weak self] in
            let result = await task.result
            guard let self, settingsTask == task else { return }
            settingsTask = nil
            savingPreferences = false
            guard current() else {
                if isActive {
                    await load()
                    if case .success(let receipt) = result,
                       automaticRevision == receipt.preferences.revision {
                        observeSettingsSynchronization(receipt, own: automaticRevision)
                    }
                }
                return
            }
            switch result {
            case .success(let receipt):
                selections = receipt.preferences.selections
                automaticRevision = receipt.preferences.revision
                error = nil
                observeSettingsSynchronization(receipt, own: own)
            case .failure(let failure):
                let problem = failure as? MusicServiceError ?? MusicServiceError.sanitized(failure)
                error = problem.localizedDescription
                await load()
                if current() { error = problem.localizedDescription }
            }
        }
    }
    private func observeSettingsSynchronization(_ receipt: MusicAutomaticLibrarySyncSaveResult, own: Int?) {
        completionTask?.cancel()
        var work: Task<Void, Never>?
        work = Task { [weak self] in
            let result = await receipt.synchronization.value
            guard let self, current(), completionTask == work, automaticRevision == receipt.preferences.revision else { return }
            completionTask = nil
            switch result {
            case .success(let value):
                state = value
                error = nil
                if let latest = try? await service.automaticLibrarySyncPreferences(),
                   current(),
                   automaticRevision == latest.revision {
                    selections = latest.selections
                }
            case .failure(let failure): error = failure.localizedDescription
            }
            await onLibraryChanged()
        }
        completionTask = work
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
                if !busy && settingsTask == nil && completionTask == nil { await load() }
            }
        }
    }
    public func deactivate() {
        isActive = false; loadTask = nil
        eventTask?.cancel(); eventTask = nil
        loadTask = nil; accounts = []; state = .init(); selections = []; error = nil; automaticRevision = nil
    }
    public func cancel() {
        loadTask = nil; resetTask = nil
        writeAuthorization = nil
        completionTask = nil
        syncTask = nil; busy = false
        syncID = nil
    }
    private func current() -> Bool { isActive && !Task.isCancelled }
    public func load() async {
        guard isActive, !busy else { return }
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
        state.phase == .blocked && state.issues.contains { $0.code == "emptyRemote" || $0.code == "bulkRemoteDelete" }
    }
    public func resetAccount(_ platform: MusicAccountPlatform) async {
        guard isActive, !busy, settingsTask == nil else { return }
        let task = Task { try await service.resetSyncAccount(platform: platform) }
        resetTask = task; loadTask = nil; busy = true; error = nil
        defer { if resetTask == task { resetTask = nil; busy = false } }
        do {
            try await task.value
            guard current(), resetTask == task else { return }
            state = try await service.librarySyncState()
            let preferences = try await service.automaticLibrarySyncPreferences()
            guard current(), resetTask == task else { return }
            selections = preferences.selections
            automaticRevision = preferences.revision
            error = nil
            await onLibraryChanged()
        } catch {
            guard current(), resetTask == task else { return }
            self.error = MusicServiceError.sanitized(error).errorDescription
        }
    }
    public func synchronize(confirmDestructive: Bool = false) async {
        guard canSync else { return }
        let own = automaticRevision, id = UUID(), service = service
        let request = MusicLibrarySyncRequest(
            id: id,
            selections: selections.filter { !$0.kinds.isEmpty },
            confirmDestructive: confirmDestructive
        )
        loadTask = nil; syncID = id; busy = true; error = nil
        if !confirmDestructive {
            let permission = MusicQueueAuthorization()
            writeAuthorization = permission
            let automaticRequest = MusicAutomaticLibrarySyncRequest(id: id, reason: .manual,
                preferenceRevision: automaticRevision, authorization: permission)
            let task = Task { try await service.synchronizeAutomaticLibrary(automaticRequest) }
            syncTask = task
            await finishAutomatic(task, own: own, id: id, permission: permission)
            return
        }
        let task = Task { try await service.synchronizeLibrary(request) }; syncTask = task
        defer { if syncID == id { syncID = nil; syncTask = nil; busy = false } }
        do {
            let result = try await task.value
            guard current(), syncID == id else { return }
            state = result
            if let latest = try? await service.automaticLibrarySyncPreferences(),
               current(),
               automaticRevision == latest.revision {
                selections = latest.selections
            }
            await onLibraryChanged()
        } catch {
            guard current(), syncID == id else { return }
            self.error = MusicServiceError.sanitized(error).errorDescription
            if !Task.isCancelled, current() {
                do {
                    let refreshed = try await service.librarySyncState()
                    if current() { state = refreshed }
                } catch {
                    let refreshError = MusicServiceError.sanitized(error)
                    if current(), refreshError != .cancelled {
                        self.error = self.error ?? refreshError.errorDescription
                    }
                }
            }
        }
    }
    @discardableResult public func downloadLibrary(platform: MusicAccountPlatform) async -> Bool {
        guard isActive, !busy else { return false }
        busy = true; downloadingPlatform = platform; error = nil
        defer { busy = false; downloadingPlatform = nil }
        do {
            try await service.downloadPlatformPlaylists(platform: platform)
            state = try await service.librarySyncState()
            await onLibraryChanged()
            return true
        } catch {
            let value = MusicServiceError.sanitized(error)
            if value != .cancelled { self.error = value.localizedDescription }
            return false
        }
    }
    private func finishAutomatic(_ task: Task<MusicLibrarySyncState, Error>, own: Int?, id: UUID,
                                 permission: MusicQueueAuthorization) async {
        defer {
            permission.revoke()
            if syncID == id {
                syncID = nil; syncTask = nil; completionTask = nil; writeAuthorization = nil; busy = false
            }
        }
        var failure: String?
        do {
            let result = try await task.value
            guard current(), syncID == id else { return }
            state = result
        } catch {
            guard current(), syncID == id else { return }
            let value = MusicServiceError.sanitized(error)
            if value != .cancelled { failure = value.errorDescription }
        }
        guard current(), syncID == id else { return }
        // Settings can be durable even when the following network round fails.
        // Read actual preferences; never visually roll back a saved OFF switch.
        do {
            let preferences = try await service.automaticLibrarySyncPreferences()
            let status = try await service.librarySyncState()
            guard current(), syncID == id else { return }
            selections = preferences.selections; automaticRevision = preferences.revision
            state = status; error = failure
            await onLibraryChanged()
        } catch {
            guard current(), syncID == id else { return }
            self.error = failure ?? MusicServiceError.sanitized(error).errorDescription
            if !Task.isCancelled, current() {
                do {
                    let refreshed = try await service.librarySyncState()
                    if current() { state = refreshed }
                } catch {
                    let refreshError = MusicServiceError.sanitized(error)
                    if current(), refreshError != .cancelled {
                        self.error = self.error ?? refreshError.errorDescription
                    }
                }
            }
        }
    }
    deinit { eventTask?.cancel() }
}
#endif
