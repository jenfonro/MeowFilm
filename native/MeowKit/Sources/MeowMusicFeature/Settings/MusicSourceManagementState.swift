#if os(iOS)
import Combine
import Foundation
import MeowContracts
import MeowMusicNativeService
import MeowMusicPlatform
import MeowStorage
import MeowUI

@MainActor
final class MusicSourceManagementState: ObservableObject {
    @Published private(set) var official: [MusicAccountPlatform]
    @Published private(set) var scripts: [MusicScriptSourceItem] = []
    @Published private(set) var details: [String: MusicScriptSourceDetail] = [:]
    @Published private(set) var savingOfficial = false
    @Published private(set) var importing = false
    @Published private(set) var pending: [String: Bool] = [:]
    @Published private(set) var checking: Set<String> = []
    @Published private(set) var officialChecks: [MusicAccountPlatform: Bool] = [:]
    @Published var error: String?
    @Published var selected: Set<String> = []
    weak var noticeHost: (any PageNoticeHost)?
    let services: MusicNativeApplication
    let queue: MusicQueueController
    let accounts: MusicAccountAccessStore
    private(set) var isActive = false
    private var visiblePage: ObjectIdentifier?
    private var read: Task<Void, Never>?
    private var detailReads: [String: Task<Void, Never>] = [:]
    private var sourceWork: [String: Task<Void, Never>] = [:]
    private var importWork: Task<Void, Never>?
    private var loaded = false
    private var observedPreferencesRevision: Int?

    init(services: MusicNativeApplication, queue: MusicQueueController, accounts: MusicAccountAccessStore) {
        self.services = services
        self.queue = queue
        self.accounts = accounts
        official = queue.preferences.officialSources
    }

    func start() {
        isActive = true
        reconcileSettings()
    }
    func show(_ page: AnyObject) {
        visiblePage = ObjectIdentifier(page)
        reload(force: false)
    }
    func hide(_ page: AnyObject) {
        guard visiblePage == ObjectIdentifier(page) else { return }
        visiblePage = nil
        read = nil
        detailReads.removeAll()
    }
    func close() {
        isActive = false
        visiblePage = nil
        read = nil
        detailReads.removeAll()
    }
    func reconcileSettings() {
        let revision = queue.preferences.revision
        if observedPreferencesRevision != revision {
            observedPreferencesRevision = revision
            loaded = false
            if visible { reload(force: true) }
        }
        official = queue.preferences.officialSources
    }
    func officialEnabled(_ platform: MusicAccountPlatform) -> Bool { official.contains(platform) }
    func scriptEnabled(_ item: MusicScriptSourceItem) -> Bool { pending[item.id] ?? item.enabled }
    func isPending(_ id: String) -> Bool { sourceWork[id] != nil }
    func item(_ id: String) -> MusicScriptSourceItem? { scripts.first { $0.id == id } }
    private var visible: Bool { isActive && visiblePage != nil }
    private func current(_ access: [MusicAccountPlatform: MusicAccountSnapshot]) -> Bool {
        isActive && access == accounts.snapshots
    }

    func setOfficial(_ platform: MusicAccountPlatform, enabled: Bool) {
        guard visible, !savingOfficial, enabled != officialEnabled(platform) else { return }
        let values = MusicAccountPlatform.allCases.filter { $0 == platform ? enabled : official.contains($0) }
        let change = MusicSettingsChange(ifRevision: queue.preferences.revision, officialSources: values)
        savingOfficial = true
        Task { [self] in
            defer { savingOfficial = false }
            do {
                _ = try await services.preferences.updatePlaybackPreferences(change)
                try await queue.refresh()
                reconcileSettings()
            } catch { fail(error) }
        }
    }
    func setScript(_ id: String, enabled: Bool) {
        guard let item = item(id), item.enabled != enabled else { return }
        perform(id, enabled: enabled) { try await $0.setScriptSourceEnabled(id, enabled: enabled) }
    }
    func update(_ id: String, file: URL? = nil) {
        let access = accounts.snapshots
        perform(id, allowHidden: file != nil) { [self] service in
            if let file {
                let data = try await ImportedFileReader.read(file)
                guard current(access) else { throw MusicServiceError.staleAccess }
                return try await service.updateScriptSource(id, data: data, fileName: file.lastPathComponent)
            }
            return try await service.updateScriptSource(id)
        }
    }
    func rollback(_ id: String) { perform(id) { try await $0.rollbackScriptSource(id) } }
    func checkScript(_ id: String) {
        perform(id, check: true) { try await $0.checkScriptSource(id) }
    }
    private func perform(_ id: String, enabled: Bool? = nil, check: Bool = false, allowHidden: Bool = false,
                         _ operation: @escaping @MainActor (NativeMusicScriptService) async throws -> MusicScriptSourceItem?) {
        guard (visible || allowHidden && isActive), !isPending(id), let item = item(id) else { return }
        let access = accounts.snapshots
        pending[id] = enabled ?? item.enabled
        if check { checking.insert(id) }
        sourceWork[id] = Task { [self] in
            defer {
                sourceWork[id] = nil
                pending[id] = nil
                checking.remove(id)
            }
            do {
                let value = try await operation(services.scripts)
                if current(access) {
                    noticeHost?.clearNotice(key: "music.settings.sources")
                    if let value { replace(value) }
                    else {
                        scripts.removeAll { $0.id == id }
                        selected.remove(id)
                        details[id] = nil
                    }
                    if visible, value != nil { readDetail(id) }
                    if visible { reload(force: true) }
                }
            } catch { fail(error) }
            if !check { await services.resolver.sourceConfigurationChanged() }
            if visible { reload(force: true) }
        }
    }

    func importFiles(_ urls: [URL]) {
        beginImport { [self] access in
            var failure: Error?
            for url in urls {
                guard current(access) else { break }
                do {
                    let data = try await ImportedFileReader.read(url)
                    guard current(access) else { break }
                    let value = try await services.scripts.importScriptSource(data, fileName: url.lastPathComponent)
                    if current(access) { replace(value) }
                } catch { failure = failure ?? error }
            }
            if let failure { throw failure }
        }
    }
    func download(_ text: String) {
        guard let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            fail(MusicServiceError.insecureScriptURL)
            return
        }
        beginImport { [self] access in
            let value = try await services.scripts.downloadScriptSource(from: url)
            if current(access) { replace(value) }
        }
    }

    // MARK: - Awaitable modal submissions

    /// Awaitable counterparts of the fire-and-forget handlers above so
    /// `ManagementDialog.submit` keeps its inline accept-button spinner running
    /// until the operation settles and leaves the dialog open on error.
    func submitDownload(_ text: String) async throws -> Bool {
        guard isActive, importWork == nil else { throw MusicServiceError.busy }
        guard let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw MusicServiceError.insecureScriptURL
        }
        let access = accounts.snapshots
        importing = true
        defer { importing = false }
        let value: MusicScriptSourceItem
        do {
            value = try await services.scripts.downloadScriptSource(from: url)
        } catch {
            throw Self.submissionError(error)
        }
        if current(access) {
            noticeHost?.clearNotice(key: "music.settings.sources")
            replace(value)
        }
        await services.resolver.sourceConfigurationChanged()
        if visible { reload(force: true) }
        return true
    }

    func submitEdit(_ id: String, name: String, url: String?) async throws -> Bool {
        guard isActive, !isPending(id), item(id) != nil else { throw MusicServiceError.notFound }
        let access = accounts.snapshots
        let value: MusicScriptSourceItem
        do {
            value = try await services.scripts.editScriptSource(id, name: name, networkURL: url)
        } catch {
            throw Self.submissionError(error)
        }
        if current(access) {
            noticeHost?.clearNotice(key: "music.settings.sources")
            replace(value)
            if visible { readDetail(id) }
        }
        await services.resolver.sourceConfigurationChanged()
        if visible { reload(force: true) }
        return true
    }

    func submitRemove(_ ids: [String]) async throws -> Bool {
        guard isActive, !ids.isEmpty else { return false }
        for id in ids where isPending(id) { throw MusicServiceError.busy }
        let access = accounts.snapshots
        for id in ids {
            do {
                try await services.scripts.removeScriptSource(id)
            } catch {
                throw Self.submissionError(error)
            }
            if current(access) {
                noticeHost?.clearNotice(key: "music.settings.sources")
                scripts.removeAll { $0.id == id }
                selected.remove(id)
                details[id] = nil
            }
        }
        await services.resolver.sourceConfigurationChanged()
        if visible { reload(force: true) }
        return true
    }
    /// A cancelled submission is a silent dismissal for `ManagementDialog`, not an
    /// error message shown inside the still-open dialog.
    private static func submissionError(_ error: Error) -> Error {
        let failure = MusicServiceError.sanitized(error)
        return failure == .cancelled ? CancellationError() : failure
    }

    private func beginImport(_ operation: @escaping @MainActor ([MusicAccountPlatform: MusicAccountSnapshot]) async throws -> Void) {
        guard isActive, importWork == nil else { return }
        let access = accounts.snapshots
        importing = true
        importWork = Task { [self] in
            defer {
                importWork = nil
                importing = false
            }
            do { try await operation(access) }
            catch { fail(error) }
            await services.resolver.sourceConfigurationChanged()
            if visible { reload(force: true) }
        }
    }

    func reload(force: Bool = false) {
        guard visible, read == nil, (force || !loaded) else { return }
        let access = accounts.snapshots
        let expected = scripts
        var task: Task<Void, Never>?
        task = Task { [self] in
            defer { if read == task { read = nil } }
            do {
                let values = try await services.scripts.scriptSources()
                guard current(access), visible, read == task, scripts == expected else { return }
                let observed = Set(details.keys)
                for id in observed where values.first(where: { $0.id == id }) != item(id) { details[id] = nil }
                scripts = values
                loaded = true
                for id in observed where details[id] == nil { readDetail(id) }
            } catch {
                if current(access), read == task { fail(error) }
            }
        }
        read = task
    }
    func readDetail(_ id: String) {
        guard visible, let expected = item(id), detailReads[id] == nil else { return }
        let access = accounts.snapshots
        var task: Task<Void, Never>?
        task = Task { [self] in
            defer { if detailReads[id] == task { detailReads[id] = nil } }
            do {
                let value = try await services.scripts.scriptSourceDetail(id)
                guard current(access), visible, detailReads[id] == task, item(id) == expected else { return }
                details[id] = value
            } catch {
                if current(access), detailReads[id] == task { fail(error) }
            }
        }
        detailReads[id] = task
    }
    func checkOfficial(_ platform: MusicAccountPlatform) {
        let id = "official:" + platform.rawValue
        guard visible, !checking.contains(id) else { return }
        let access = accounts.snapshots
        checking.insert(id)
        Task { [self] in
            defer { checking.remove(id) }
            do {
                _ = try await services.accountSessions.acquireSession(platform: platform, authenticated: false)
                if current(access) { officialChecks[platform] = true }
            } catch {
                if current(access) { officialChecks[platform] = false }
                fail(error)
            }
        }
    }
    func checkSelected() {
        for id in selected {
            if id.hasPrefix("official:"), let platform = MusicAccountPlatform(rawValue: String(id.dropFirst(9))) {
                checkOfficial(platform)
            } else { checkScript(id) }
        }
    }
    private func replace(_ value: MusicScriptSourceItem) {
        details[value.id] = nil
        if let index = scripts.firstIndex(where: { $0.id == value.id }) { scripts[index] = value }
        else { scripts.append(value) }
    }
    private func fail(_ failure: Error) {
        if let failure = failure as? ImportedFileError, failure == .cancelled { return }
        let message: String
        if let imported = failure as? ImportedFileError {
            message = imported.localizedDescription
        } else {
            let failure = MusicServiceError.sanitized(failure)
            guard failure != .cancelled else { return }
            message = failure.localizedDescription
        }
        error = message
        if !visible {
            noticeHost?.enqueueNotice(.init(key: "music.settings.sources", text: message, persistent: true))
        }
    }
}
#endif
