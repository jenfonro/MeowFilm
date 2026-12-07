#if os(iOS) || os(macOS)
import MeowMusicPlatform
import MeowMusicNativeService
import MeowContracts
#if os(iOS)
import MeowUI
#endif
import Foundation
import Combine
import MeowStorage

@MainActor
final class MusicSourceManagementState: ObservableObject {
    public struct ContentState: Equatable {
        public var official: [MusicAccountPlatform] = MusicAccountPlatform.allCases
        public var scripts: [MusicScriptSourceItem] = []
        public var details: [String: MusicScriptSourceDetail] = [:]
        public static func == (lhs: Self, rhs: Self) -> Bool {
            (lhs.official == rhs.official) &&
            (lhs.scripts == rhs.scripts) &&
            (lhs.details.keys == rhs.details.keys && lhs.details.allSatisfy { key, value in guard let other = rhs.details[key] else { return false }; return value.item == other.item && value.networkURL == other.networkURL && value.rollbackAvailable == other.rollbackAvailable })
        }
    }
    @Published private(set) var contentState = ContentState()
    public struct ActivityState: Equatable {
        public var savingOfficial: Bool = false
        public var importing: Bool = false
        public var pending: [String: Bool] = [:]
        public var checking: Set<String> = Set<String>()
        public var officialChecks: [MusicAccountPlatform: Bool] = [:]
        public static func == (lhs: Self, rhs: Self) -> Bool {
            (lhs.savingOfficial == rhs.savingOfficial) &&
            (lhs.importing == rhs.importing) &&
            (lhs.pending == rhs.pending) &&
            (lhs.checking == rhs.checking) &&
            (lhs.officialChecks == rhs.officialChecks)
        }
    }
    @Published private(set) var activityState = ActivityState()
    public struct FeedbackState: Equatable {
        public var error: String? = nil
        public static func == (lhs: Self, rhs: Self) -> Bool {
            (lhs.error == rhs.error)
        }
    }
    @Published private(set) var feedbackState = FeedbackState()
    public struct SelectionState: Equatable {
        public var selected: Set<String> = Set<String>()
        public static func == (lhs: Self, rhs: Self) -> Bool {
            (lhs.selected == rhs.selected)
        }
    }
    @Published private(set) var selectionState = SelectionState()

    private(set) var official: [MusicAccountPlatform] {
        get { contentState.official }
        set { contentState.official = newValue }
    }
    private(set) var scripts: [MusicScriptSourceItem] {
        get { contentState.scripts }
        set { contentState.scripts = newValue }
    }
    private(set) var savingOfficial: Bool {
        get { activityState.savingOfficial }
        set { activityState.savingOfficial = newValue }
    }
    private(set) var importing: Bool {
        get { activityState.importing }
        set { activityState.importing = newValue }
    }
    private(set) var pending: [String: Bool] {
        get { activityState.pending }
        set { activityState.pending = newValue }
    }
    var error: String? {
        get { feedbackState.error }
        set { feedbackState.error = newValue }
    }
    var selected: Set<String> {
        get { selectionState.selected }
        set { selectionState.selected = newValue }
    }
    private(set) var checking: Set<String> {
        get { activityState.checking }
        set { activityState.checking = newValue }
    }
    private(set) var officialChecks: [MusicAccountPlatform: Bool] {
        get { activityState.officialChecks }
        set { activityState.officialChecks = newValue }
    }
    private(set) var details: [String: MusicScriptSourceDetail] {
        get { contentState.details }
        set { contentState.details = newValue }
    }
    #if os(iOS)
    weak var noticeHost: (any PageNoticeHost)?
    #endif
    let model: MusicViewModel
    var managesScripts: Bool { model.scriptSources != nil }
    var isActive: Bool { active && !model.isClosed }
    private var active = false
    private var visible = false
    private var visiblePage: ObjectIdentifier?
    private var officialWork: Task<Void, Never>?
    private var work: [UUID: Task<Void, Never>] = [:]
    private var sourceWork: [String: UUID] = [:]
    private var importWork: UUID?
    private var sourceReadTask: Task<Void, Never>?
    private var detailReads: [String: MusicScriptSourceItem] = [:]

    init(model: MusicViewModel) {
        self.model = model
        official = model.state.officialSources
    }

    func start() {
        let wasActive = active
        active = true
        visible = true
        reconcileSettings()
        if !wasActive, !model.isClosed {
            reload()
        } else if model.isClosed {
            invalidateAccess()
            scripts = []
        }
    }

    func show(_ page: AnyObject) {
        let id = ObjectIdentifier(page)
        guard !visible || visiblePage != id else { return }
        let returning = !visible || visiblePage != nil
        if returning { cancelPageWork() }
        visiblePage = id
        visible = true
        if returning {
            importing = importWork != nil
            savingOfficial = officialWork != nil
            reload()
        }
    }

    func hide(_ page: AnyObject) {
        guard visiblePage == ObjectIdentifier(page) else { return }
        visible = false
        cancelPageWork()
    }

    func close() {
        active = false; visible = false; visiblePage = nil; error = nil
        invalidateAccess()
    }

    func reconcileAccess() {
        guard active, model.isClosed else { return }
        invalidateAccess()
        error = nil; scripts = []
        reconcileSettings()
    }

    func reconcileSettings() {
        let next = model.state.officialSources
        if official != next { official = next }
    }

    func officialEnabled(_ platform: MusicAccountPlatform) -> Bool { official.contains(platform) }

    func setOfficial(_ platform: MusicAccountPlatform, enabled: Bool) {
        guard admitted, officialWork == nil, enabled != officialEnabled(platform) else { return }
        let values = MusicAccountPlatform.allCases.filter {
            $0 == platform ? enabled : official.contains($0)
        }
        let change = MusicSettingsChange(ifRevision: model.state.settingsRevision, officialSources: values)
        let access = model.accountSnapshots, page = visiblePage
        savingOfficial = true
        officialWork = Task { [self] in
            defer {
                officialWork = nil
                if admitted { savingOfficial = false; reconcileSettings() }
            }
            guard canSubmit(access, page: page) else { return }
            guard let service = model.queueService else { return }
            do {
                _ = try await service.updateSettings(change)
                #if os(iOS)
                noticeHost?.clearNotice(key: "music.settings.sources")
                #endif
                await model.load()
            } catch { fail(error) }
        }
    }

    func scriptEnabled(_ item: MusicScriptSourceItem) -> Bool { pending[item.id] ?? item.enabled }
    func isPending(_ id: String) -> Bool { sourceWork[id] != nil }
    func item(_ id: String) -> MusicScriptSourceItem? { scripts.first { $0.id == id } }

    func setScript(_ id: String, enabled: Bool) {
        guard admitted, let service = model.scriptSources, !isPending(id),
              let current = item(id), current.enabled != enabled else { return }
        pending[id] = enabled
        let access = model.accountSnapshots, page = visiblePage
        run(configurationWrite: true, sourceID: id) { [weak self] in
            do {
                let value = try await service.setScriptSourceEnabled(id, enabled: enabled)
                guard let self else { return }
                #if os(iOS)
                self.noticeHost?.clearNotice(key: "music.settings.sources")
                #endif
                self.pending[id] = nil
                guard self.canSubmit(access, page: page) else { return }
                self.replace(value)
            } catch {
                guard let self else { return }
                self.pending[id] = nil
                self.fail(error); if self.admitted { self.reload() }
            }
        }
    }

    func remove(_ id: String) {
        guard admitted, let service = model.scriptSources, !isPending(id), item(id) != nil else { return }
        pending[id] = false
        let access = model.accountSnapshots, page = visiblePage
        run(configurationWrite: true, sourceID: id) { [weak self] in
            do {
                try await service.removeScriptSource(id)
                guard let self else { return }
                #if os(iOS)
                self.noticeHost?.clearNotice(key: "music.settings.sources")
                #endif
                guard self.canSubmit(access, page: page) else { return }
                self.pending[id] = nil
                self.scripts.removeAll { $0.id == id }
                self.selected.remove(id); self.details[id] = nil; self.detailReads[id] = nil
            } catch {
                guard let self else { return }
                self.pending[id] = nil
                self.fail(error); if self.admitted { self.reload() }
            }
        }
    }

    func importFiles(_ urls: [URL]) {
        guard isActive, let service = model.scriptSources, importWork == nil, !urls.isEmpty else { return }
        let access = model.accountSnapshots, page = visiblePage
        importing = true
        run(configurationWrite: true, importing: true) { [weak self] in
            var failure: Error?
            for url in urls {
                guard self?.isActive == true, self?.model.accountSnapshots == access else { break }
                do {
                    let data = try await ImportedFileReader.read(url)
                    guard self?.isActive == true, self?.model.accountSnapshots == access else { break }
                    let value = try await service.importScriptSource(data, fileName: url.lastPathComponent)
                    guard let self else { return }
                    #if os(iOS)
                    self.noticeHost?.clearNotice(key: "music.settings.sources")
                    #endif
                    if self.canSubmit(access, page: page) { self.replace(value) }
                } catch {
                    failure = failure ?? error
                    if MusicServiceError.sanitized(error) == .cancelled { break }
                }
            }
            guard let self else { return }
            self.importing = false
            if let failure { self.fail(failure); if self.admitted { self.reload() } }
        }
    }

    func download(_ text: String) {
        guard admitted, let service = model.scriptSources, importWork == nil else { return }
        guard let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)), url.scheme != nil else {
            fail(MusicServiceError.insecureScriptURL); return
        }
        let access = model.accountSnapshots, page = visiblePage
        importing = true
        run(configurationWrite: true, importing: true) { [weak self] in
            do {
                let value = try await service.downloadScriptSource(from: url)
                guard let self else { return }
                #if os(iOS)
                self.noticeHost?.clearNotice(key: "music.settings.sources")
                #endif
                self.importing = false
                if self.canSubmit(access, page: page) { self.replace(value) }
            } catch {
                guard let self else { return }
                self.importing = false
                self.fail(error); if self.admitted { self.reload() }
            }
        }
    }

    func reload() {
        guard admitted, let service = model.scriptSources else { return }
        guard sourceReadTask == nil else { return }
        let access = model.accountSnapshots, expected = scripts
        var task: Task<Void, Never>?
        task = Task { [weak self] in
            defer { if self?.sourceReadTask == task { self?.sourceReadTask = nil } }
            do {
                let values = try await service.scriptSources()
                guard let self, self.currentRead(access), self.sourceReadTask == task, self.scripts == expected else { return }
                let previous = Dictionary(self.scripts.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
                let next = Dictionary(values.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
                let observed = Set(self.details.keys).union(self.detailReads.keys)
                let changed = observed.filter { previous[$0] != next[$0] }
                for sourceID in changed {
                    self.detailReads[sourceID] = nil
                    self.details[sourceID] = nil
                }
                self.scripts = values
                for sourceID in changed where next[sourceID] != nil { self.readDetail(sourceID) }
            } catch {
                guard let self, self.currentRead(access), self.sourceReadTask == task, self.scripts == expected else { return }
                self.fail(error)
            }
        }
        sourceReadTask = task
    }

    func select(_ id: String) {
        if !selected.insert(id).inserted { selected.remove(id) }
    }
    func checkSelected() {
        for id in selected {
            if let platform = MusicAccountPlatform(rawValue: String(id.dropFirst("official:".count))), id.hasPrefix("official:") {
                checkOfficial(platform)
            } else { checkScript(id) }
        }
    }
    func removeSelected() { for id in selected where item(id) != nil { remove(id) } }
    func checkOfficial(_ platform: MusicAccountPlatform) {
        let id = "official:" + platform.rawValue
        guard admitted, !checking.contains(id), let service = model.sourceResolutionService else { return }
        checking.insert(id)
        let access = model.accountSnapshots
        run { [weak self] in
            do {
                try await service.checkOfficialSource(platform)
                guard let self, self.currentRead(access) else { return }
                self.officialChecks[platform] = true; self.checking.remove(id)
            } catch {
                guard let self, self.currentRead(access) else { return }
                self.officialChecks[platform] = false; self.checking.remove(id); self.fail(error)
            }
        }
    }
    func readDetail(_ id: String) {
        guard admitted, let service = model.scriptSources, item(id) != nil else { return }
        guard let expected = item(id), detailReads[id] == nil else { return }
        let access = model.accountSnapshots
        detailReads[id] = expected
        run { [weak self] in
            defer { if self?.detailReads[id] == expected { self?.detailReads[id] = nil } }
            do {
                let value = try await service.scriptSourceDetail(id)
                guard let self, self.currentRead(access), self.detailReads[id] == expected && self.item(id) == expected,
                      self.item(id) != nil else { return }
                self.details[id] = value
            } catch {
                guard let self, self.currentRead(access), self.detailReads[id] == expected && self.item(id) == expected,
                      self.item(id) != nil else { return }
                self.fail(error)
            }
        }
    }
    func checkScript(_ id: String) {
        perform(id, checking: true) { try await $0.checkScriptSource(id) }
    }
    func edit(_ id: String, name: String, url: String?) {
        perform(id) { try await $0.editScriptSource(id, name: name, networkURL: url) }
    }
    func update(_ id: String, file: URL? = nil) {
        perform(id, allowHidden: file != nil) { service in
            if let file {
                let data = try await ImportedFileReader.read(file)
                return try await service.updateScriptSource(id, data: data, fileName: file.lastPathComponent)
            }
            return try await service.updateScriptSource(id)
        }
    }
    func rollback(_ id: String) {
        perform(id) { try await $0.rollbackScriptSource(id) }
    }
    private func perform(_ id: String, checking check: Bool = false, allowHidden: Bool = false,
                         operation: @escaping @MainActor (NativeMusicScriptService) async throws -> MusicScriptSourceItem) {
        guard (admitted || allowHidden && isActive), let service = model.scriptSources, let item = item(id), !isPending(id) else { return }
        pending[id] = item.enabled
        if check { checking.insert(id) }
        let access = model.accountSnapshots, page = visiblePage
        run(configurationWrite: !check, sourceID: id) { [weak self] in
            do {
                let value = try await operation(service)
                guard let self else { return }
                #if os(iOS)
                if !check { self.noticeHost?.clearNotice(key: "music.settings.sources") }
                #endif
                guard self.canSubmit(access, page: page) else { return }
                self.pending[id] = nil; self.checking.remove(id); self.replace(value); self.readDetail(id)
            } catch {
                guard let self else { return }
                self.pending[id] = nil; self.checking.remove(id); self.fail(error); if self.admitted { self.reload() }
            }
        }
    }

    private var admitted: Bool { visible && isActive }
    private func currentRead(_ access: [MusicAccountPlatform: MusicAccountSnapshot]) -> Bool { !Task.isCancelled && visible && isActive && access == model.accountSnapshots }
    private func canSubmit(_ access: [MusicAccountPlatform: MusicAccountSnapshot], page: ObjectIdentifier?) -> Bool { currentRead(access) && visiblePage == page }

    private func replace(_ value: MusicScriptSourceItem) {
        detailReads[value.id] = nil
        if let index = scripts.firstIndex(where: { $0.id == value.id }) { scripts[index] = value }
        else { scripts.append(value) }
    }

    private func fail(_ error: Error) {
        if !admitted {
            #if os(iOS)
            noticeHost?.enqueueNotice(PageNoticeItem(key: "music.settings.sources", text: MusicServiceError.sanitized(error).localizedDescription, persistent: true))
            #endif
        }
        if let error = error as? ImportedFileError {
            if error != .cancelled { self.error = error.localizedDescription }
            return
        }
        let failure = MusicServiceError.sanitized(error)
        if failure != .cancelled { self.error = failure.localizedDescription }
    }

    private func run(configurationWrite: Bool = false, sourceID: String? = nil, importing: Bool = false,
                     _ body: @escaping @MainActor () async -> Void) {
        let id = UUID(), owner = model
        let access = model.accountSnapshots, page = visiblePage
        if let sourceID { sourceWork[sourceID] = id }
        if importing { importWork = id }
        work[id] = Task { [self] in
            defer {
                work[id] = nil
                if let sourceID, sourceWork[sourceID] == id {
                    sourceWork[sourceID] = nil; pending[sourceID] = nil
                }
                if importWork == id { importWork = nil; self.importing = false }
            }
            guard configurationWrite ? isActive : canSubmit(access, page: page) else { return }
            await body()
            if configurationWrite {
                await owner.sourceResolutionService?.sourceConfigurationChanged()
            }
        }
    }

    private func cancelPageWork() {
        sourceReadTask = nil; detailReads = [:]
        checking = []
    }

    private func invalidateAccess() {
        cancelPageWork()
    }


}
#endif
