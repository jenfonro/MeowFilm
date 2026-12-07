#if os(iOS) || os(macOS)
import MeowMusicPlatform
import MeowMusicNativeService
import MeowContracts
import MeowUI
import Foundation
import Combine

@MainActor public final class MusicLibrarySyncViewModel: ObservableObject {
    public struct ContentState: Equatable {
        public var selections: [MusicLibrarySyncSelection] = []
        public var state: MusicLibrarySyncState = MusicLibrarySyncState()
        public var accounts: [MusicAccountStatus] = []
        public static func == (lhs: Self, rhs: Self) -> Bool {
            (lhs.selections == rhs.selections) &&
            (lhs.state.selections == rhs.state.selections && lhs.state.phase == rhs.state.phase && lhs.state.pending == rhs.state.pending && lhs.state.unresolvedFences == rhs.state.unresolvedFences && lhs.state.issues == rhs.state.issues) &&
            (lhs.accounts == rhs.accounts)
        }
    }
    @Published public private(set) var contentState = ContentState()
    public struct ActivityState: Equatable {
        public var busy: Bool = false
        public var isActive: Bool = false
        public static func == (lhs: Self, rhs: Self) -> Bool {
            (lhs.busy == rhs.busy) &&
            (lhs.isActive == rhs.isActive)
        }
    }
    @Published public private(set) var activityState = ActivityState()
    public struct FeedbackState: Equatable {
        public var error: String? = nil
        public static func == (lhs: Self, rhs: Self) -> Bool {
            (lhs.error == rhs.error)
        }
    }
    @Published public private(set) var feedbackState = FeedbackState()
    public struct SelectionState: Equatable {
        public var automaticRevision: Int? = nil
        public static func == (lhs: Self, rhs: Self) -> Bool {
            (lhs.automaticRevision == rhs.automaticRevision)
        }
    }
    @Published public private(set) var selectionState = SelectionState()

    public private(set) var selections: [MusicLibrarySyncSelection] {
        get { contentState.selections }
        set { contentState.selections = newValue }
    }
    public private(set) var state: MusicLibrarySyncState {
        get { contentState.state }
        set { contentState.state = newValue }
    }
    public private(set) var accounts: [MusicAccountStatus] {
        get { contentState.accounts }
        set { contentState.accounts = newValue }
    }
    public private(set) var busy: Bool {
        get { activityState.busy }
        set { activityState.busy = newValue }
    }
    public private(set) var isActive: Bool {
        get { activityState.isActive }
        set { activityState.isActive = newValue }
    }
    public private(set) var error: String? {
        get { feedbackState.error }
        set { feedbackState.error = newValue }
    }
    private let service: MusicCollectionService
    private let accountService: MusicAccountSessionService?
    private let onLibraryChanged: @MainActor () async -> Void
    public var supportsAutomatic: Bool { true }
    public private(set) var automaticRevision: Int? {
        get { selectionState.automaticRevision }
        set { selectionState.automaticRevision = newValue }
    }
    private var writeAuthorization: MusicQueueAuthorization?
    private var completionTask: Task<Void, Never>?
    private var syncID: UUID?
    private var syncTask: Task<MusicLibrarySyncState, Error>?
    private var settingsTask: Task<MusicAutomaticLibrarySyncSaveResult, Error>?
    private var loadTask: Task<Void, Never>?
    private var resetTask: Task<MusicLibrarySyncState, Error>?

    public init(service: MusicCollectionService, accounts: MusicAccountSessionService? = nil,
                onLibraryChanged: @escaping @MainActor () async -> Void = {}) {
        self.service = service; accountService = accounts
        self.onLibraryChanged = onLibraryChanged
    }
    public var canSync: Bool {
        isActive && !busy && settingsTask == nil && completionTask == nil &&
            selections.contains { !$0.kinds.isEmpty }
    }
    public func selection(_ platform: MusicAccountPlatform) -> MusicLibrarySyncSelection {
        selections.first { $0.platform == platform } ?? .init(platform: platform)
    }
    public func select(_ platform: MusicAccountPlatform, favorites: Bool? = nil, playlists: Bool? = nil) {
        guard isActive, !busy, settingsTask == nil,
              let revision = automaticRevision else { return }
        loadTask = nil // The settings revision owns the explicit choice.
        var value = selection(platform)
        if let favorites { value.favorites = favorites }
        if let playlists { value.playlists = playlists }
        selections.removeAll { $0.platform == platform }; selections.append(value)
        let own = automaticRevision, id = UUID(), permission = MusicQueueAuthorization(), service = service
        let preferences = MusicAutomaticLibrarySyncPreferences(revision: revision, selections: selections)
        completionTask?.cancel(); completionTask = nil
        busy = true; error = nil
        let task = Task {
            do { return try await service.saveAutomaticLibrarySync(preferences, requestID: id, authorization: permission) }
            catch { permission.revoke(); throw error }
        }
        settingsTask = task
        Task { [weak self] in
            let result = await task.result
            guard let self, settingsTask == task else { return }
            settingsTask = nil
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
            busy = false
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
            case .success(let value): state = value; error = nil
            case .failure(let failure): error = failure.localizedDescription
            }
            await onLibraryChanged()
        }
        completionTask = work
    }
    public func activate() {
        guard !isActive else { return }
        cancel(); loadTask = nil
        accounts = []; state = .init(); selections = []; error = nil; automaticRevision = nil
        isActive = true
    }
    public func deactivate() {
        isActive = false; loadTask = nil
        cancel(); accounts = []; state = .init(); selections = []; error = nil; automaticRevision = nil
    }
    public func cancel() {
        loadTask = nil; resetTask = nil
        writeAuthorization?.revoke(); writeAuthorization = nil
        completionTask?.cancel(); completionTask = nil
        syncTask?.cancel(); syncTask = nil; busy = false
        if let id = syncID {
            let service = service
            Task { await service.cancelLibrarySync(id: id) }
        }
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
            self.error = MusicServiceError.sanitized(error).errorDescription
        }
    }
    public var needsDestructiveConfirmation: Bool {
        state.phase == .blocked && state.issues.contains { $0.code == "emptyRemote" || $0.code == "bulkRemoteDelete" }
    }
    public func resetAccount(_ platform: MusicAccountPlatform) async {
        guard isActive, !busy, settingsTask == nil else { return }
        let task = Task { try await service.resetSyncAccount(for: platform) }
        resetTask = task; loadTask = nil; busy = true; error = nil
        defer { if resetTask == task { resetTask = nil; busy = false } }
        do {
            let next = try await task.value
            guard current(), resetTask == task else { return }
            state = next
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
            let result = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
            guard current(), syncID == id else { return }
            state = result
            await onLibraryChanged()
        } catch {
            guard current(), syncID == id else { return }
            self.error = MusicServiceError.sanitized(error).errorDescription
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
            let result = try await withTaskCancellationHandler { try await task.value } onCancel: {
                permission.revoke(); task.cancel()
            }
            guard current(), syncID == id else { return }
            state = result
        } catch {
            guard current(), syncID == id else { return }
            failure = MusicServiceError.sanitized(error).errorDescription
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
        }
    }
    deinit { writeAuthorization?.revoke(); syncTask?.cancel(); completionTask?.cancel() }
}
#endif
