#if os(iOS)
import Combine
import MeowContracts
import MeowMusicNativeService
import MeowMusicPlatform
import MeowUI
import UIKit
import UniformTypeIdentifiers

@MainActor
final class MusicSourceManagementViewController: ManagementPageViewController {
    let state: MusicSourceManagementState
    let appearance: MusicAppearancePreferencesStore
    private var observation: AnyCancellable?
    private var searchQuery = ""
    private var allRows: [ManagementListView.Row] = []
    private var updatingID: String?

    init(services: MusicNativeApplication, queue: MusicQueueController, accounts: MusicAccountAccessStore,
         appearance: MusicAppearancePreferencesStore, themeProvider: any PageThemeProviding) {
        state = MusicSourceManagementState(services: services, queue: queue, accounts: accounts)
        self.appearance = appearance
        super.init(themeProvider: themeProvider)
        pageTitle = "音源管理"
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.accessibilityIdentifier = "music.sources.page"
        manager.search.placeholder = "搜索音源"
        manager.footerMoreNeedsSelection = true
        manager.onSearch = { [weak self] in
            self?.searchQuery = $0
            self?.applyFilteredRows()
        }
        manager.onSelection = { [weak self] in
            guard let self else { return }
            state.selected = manager.selected
        }
        manager.onDelete = { [weak self] in self?.confirmRemoveSelected() }
        let add = PageHeaderButton(image: PageIcon.image(.plus, size: PageIconMetrics.Size.pageHeader), accessibilityLabel: "添加音源", pageMenu: PageMenu(items: [
            PageMenuItem(title: "本地导入", icon: PageIcon.system(.doc, pointSize: 16)) { [weak self] in self?.openFiles() },
            PageMenuItem(title: "网络导入", icon: PageIcon.system(.link, pointSize: 16)) { [weak self] in self?.openURL() }
        ]))
        add.accessibilityIdentifier = "music.sources.add"
        setManagementActions([add])
        observeDistinct(state.queue.$preferences.eraseToAnyPublisher()) { [weak state] _ in state?.reconcileSettings() }
        observation = Publishers.MergeMany([
            state.$official.map { _ -> Void in }.eraseToAnyPublisher(), state.$scripts.map { _ -> Void in }.eraseToAnyPublisher(),
            state.$details.map { _ -> Void in }.eraseToAnyPublisher(), state.$savingOfficial.map { _ -> Void in }.eraseToAnyPublisher(),
            state.$importing.map { _ -> Void in }.eraseToAnyPublisher(), state.$pending.map { _ -> Void in }.eraseToAnyPublisher(),
            state.$checking.map { _ -> Void in }.eraseToAnyPublisher(), state.$officialChecks.map { _ -> Void in }.eraseToAnyPublisher(),
            state.$error.map { _ -> Void in }.eraseToAnyPublisher(), state.$selected.map { _ -> Void in }.eraseToAnyPublisher()
        ]).receive(on: RunLoop.main).sink { [weak self] in
            guard let self, isPageVisible else { return }
            render()
        }
        render()
    }
    override func pageDidBecomeActive() { state.start() }
    override func pageDidBecomeInactive() { state.close() }
    override func pageDidBecomeVisible() {
        super.pageDidBecomeVisible()
        state.noticeHost = noticeHost
        state.show(self)
        render()
    }
    override func pageDidBecomeHidden() { state.hide(self) }

    func render() {
        let officialRows: [ManagementListView.Row] = MusicAccountPlatform.allCases.map { platform -> ManagementListView.Row in
            let id = "official:" + platform.rawValue
            let checking = state.checking.contains(id)
            let badge = Self.healthBadge(state.officialChecks[platform].map { $0 ? "ok" : "failed" }, checking: checking)
            return ManagementListView.Row(id: id, title: platform.title,
                detail: "内置",
                enabled: state.officialEnabled(platform),
                failed: badge.status == .danger,
                controlsEnabled: state.isActive, toggleEnabled: !state.savingOfficial,
                toggle: { [weak state] in state?.setOfficial(platform, enabled: $0) },
                menu: PageMenu(items: [PageMenuItem(title: "检测") { [weak state] in state?.checkOfficial(platform) }]),
                statusBadges: [.init(status: badge.status, text: badge.text)])
        }
        allRows = officialRows + state.scripts.map { item -> ManagementListView.Row in
            let checking = state.checking.contains(item.id)
            let badge = Self.scriptStatusBadge(item, checking: checking)
            return ManagementListView.Row(id: item.id, title: item.name,
                detail: MusicScriptSourceDetailViewController.status(item.state),
                enabled: state.scriptEnabled(item), failed: badge.status == .danger,
                controlsEnabled: state.isActive && !state.isPending(item.id),
                edit: { [weak self] in self?.edit(item.id) },
                open: { [weak self] in self?.openScript(item.id) },
                toggle: { [weak state] in state?.setScript(item.id, enabled: $0) },
                menu: PageMenu(items: [
                    PageMenuItem(title: "检测", isEnabled: !state.isPending(item.id)) { [weak state] in state?.checkScript(item.id) },
                    PageMenuItem(title: "更新", isEnabled: !state.isPending(item.id)) { [weak self] in self?.update(item.id) }
                ]),
                statusBadges: [.init(status: badge.status, text: badge.text)])
        }
        applyFilteredRows()
        if let error = state.error {
            state.error = nil
            enqueueError(error)
        }
    }
    func applyFilteredRows() {
        let term = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let rows = allRows.filter { term.isEmpty || $0.title.lowercased().contains(term) || $0.detail.lowercased().contains(term) }
        manager.setRows(rows, total: allRows.count, validIDs: Set(allRows.map(\.id)),
            emptyMessage: state.importing ? "正在导入音源" : "没有匹配的音源")
        manager.setSelection(state.selected.intersection(Set(allRows.map(\.id))))
        let selected = state.scripts.filter { state.selected.contains($0.id) }
        manager.deleteButton.isEnabled = state.isActive && !selected.isEmpty && !selected.contains { state.isPending($0.id) }
        manager.footerMore.isEnabled = state.isActive && !state.selected.isEmpty
        manager.footerMore.setPageMenu(PageMenu(items: [PageMenuItem(title: "检测") { [weak state] in state?.checkSelected() }]))
    }
    func openFiles(updating id: String? = nil) {
        guard isPageActive, !state.importing else { return }
        updatingID = id
        presentImportDocumentPicker(contentTypes: [.javaScript], allowsMultiple: id == nil,
            onPick: { [weak self] urls in
                guard let self else { return }
                if let id = self.updatingID, let file = urls.first { self.state.update(id, file: file) }
                else { self.state.importFiles(urls) }
                self.updatingID = nil
            }, onCancel: { [weak self] in self?.updatingID = nil })
    }
    func openURL() {
        let dialog = ManagementDialog.makeAddressImport(themeProvider: themeProvider) { [weak state] address in
            guard let state else { return false }
            return try await state.submitDownload(address)
        }
        presentPageModal(dialog)
    }
    func update(_ id: String) {
        guard let item = state.item(id) else { return }
        if case .file = item.origin { openFiles(updating: id) }
        else { state.update(id) }
    }
    func edit(_ id: String) {
        runPageTask { [self] in
            let detail = try await state.services.scripts.scriptSourceDetail(id)
            guard isPageVisible else { return }
            let dialog = ManagementDialog(title: "编辑音源", action: "保存", themeProvider: themeProvider)
            let name = ManagementDialog.input(placeholder: "名称")
            name.text = detail.item.name
            name.accessibilityIdentifier = "music.sources.edit.name"
            dialog.addInput(name, title: "名称")
            let address = detail.networkURL.map { url in
                let input = ManagementDialog.input(placeholder: "网络地址")
                input.text = url
                input.accessibilityIdentifier = "music.sources.edit.url"
                input.keyboardType = .URL
                dialog.addInput(input, title: "网络地址")
                return input
            }
            dialog.submit = { [weak state] in
                guard let state else { return false }
                return try await state.submitEdit(id, name: name.text ?? "", url: address?.text)
            }
            presentPageModal(dialog)
        }
    }
    func confirmRemoveSelected() {
        let items = state.scripts.filter { state.selected.contains($0.id) }
        guard !items.isEmpty, !items.contains(where: { state.isPending($0.id) }) else { return }
        let dialog = ManagementDialog(title: "删除所选 \(items.count) 个音源？", action: "删除", themeProvider: themeProvider)
        let preview = ManagementImportView(items: items.map { .init(title: $0.name, detail: $0.version, status: "删除") })
        dialog.addBodyView(preview)
        dialog.registerThemeable(preview)
        dialog.submit = { [weak state] in
            guard let state else { return false }
            let ids = preview.selected.sorted().compactMap { index in
                items.indices.contains(index) ? items[index].id : nil
            }
            return try await state.submitRemove(ids)
        }
        presentPageModal(dialog)
    }
    func openScript(_ id: String) {
        navigationController?.pushViewController(MusicScriptSourceDetailViewController(state: state, id: id,
            appearance: appearance, themeProvider: themeProvider), animated: true)
    }
    static func healthName(_ summary: String?) -> String {
        switch summary {
        case "ok", "normal": "正常"
        case "partial": "部分可用"
        case "abnormal", "failed": "异常"
        case "unsupported": "不支持"
        default: "未检测"
        }
    }
    static func healthBadge(_ summary: String?, checking: Bool = false) -> (status: SettingsStatusBadge.Status, text: String) {
        if checking { return (.info, "检测中") }
        switch summary {
        case "ok", "normal": return (.success, "正常")
        case "partial": return (.warning, "部分可用")
        case "abnormal", "failed": return (.danger, "异常")
        case "unsupported": return (.neutral, "不支持")
        default: return (.neutral, "未检测")
        }
    }
    static func scriptStatusBadge(_ item: MusicScriptSourceItem, checking: Bool) -> (status: SettingsStatusBadge.Status, text: String) {
        if checking { return (.info, "检测中") }
        switch item.state {
        case .failed: return (.danger, "异常")
        case .starting: return (.info, "启动中")
        case .disabled: return (.neutral, "已停用")
        default: break
        }
        if item.check?.summary == "partial" { return (.warning, "部分可用") }
        if item.check?.summary == "abnormal" { return (.danger, "异常") }
        return healthBadge(item.check?.summary)
    }
}

@MainActor
final class MusicScriptSourceDetailViewController: SettingsListViewController {
    let state: MusicSourceManagementState
    let id: String
    private var observation: AnyCancellable?

    init(state: MusicSourceManagementState, id: String, appearance: MusicAppearancePreferencesStore,
         themeProvider: any PageThemeProviding) {
        self.state = state
        self.id = id
        super.init(themeProvider: themeProvider)
        pageTitle = state.item(id)?.name
    }
    override func viewDidLoad() {
        super.viewDidLoad()
        observation = Publishers.MergeMany([
            state.$scripts.map { _ -> Void in }.eraseToAnyPublisher(), state.$details.map { _ -> Void in }.eraseToAnyPublisher(),
            state.$pending.map { _ -> Void in }.eraseToAnyPublisher(), state.$checking.map { _ -> Void in }.eraseToAnyPublisher(),
            state.$error.map { _ -> Void in }.eraseToAnyPublisher()
        ]).receive(on: RunLoop.main).sink { [weak self] in
            guard let self, isPageVisible else { return }
            render()
        }
    }
    override func pageDidBecomeInactive() { state.hide(self) }
    override func pageDidBecomeVisible() {
        super.pageDidBecomeVisible()
        state.noticeHost = noticeHost
        state.show(self)
        state.readDetail(id)
        render()
    }
    override func pageDidBecomeHidden() { state.hide(self) }
    func render() {
        guard let item = state.item(id) else {
            navigationController?.popViewController(animated: true)
            return
        }
        pageTitle = item.name
        let origin: String = if case .network(let host) = item.origin { host } else { "本地文件" }
        let info: [(String, String, String)] = [
            ("version", "版本", item.version), ("author", "作者", item.author), ("summary", "简介", item.summary),
            ("homepage", "主页", item.homepage), ("origin", "来源", origin),
            ("platforms", "支持平台", item.platforms.map(\.title).joined(separator: "、")),
            ("health", "状态", MusicSourceManagementViewController.healthName(item.check?.summary)),
            ("state", "运行状态", Self.status(item.state)), ("url", "网络地址", state.details[id]?.networkURL ?? ""),
            ("checkedAt", "检测时间", item.check?.checkedAt.formatted() ?? "")
        ]
        var sections = [
            SettingsListSection(id: "info", rows: info.filter { !$0.2.isEmpty }.map {
                    SettingsListRow(id: "music.sources.detail." + $0.0, title: $0.1, detail: $0.2,
                        accessory: $0.0 == "state" ? .statusBadge(Self.statusBadge(item.state).status, Self.statusBadge(item.state).text) : .none)
            }),
            SettingsListSection(id: "checks", title: "平台检测", rows: MusicPlatformID.allCases.filter {
                item.platforms.contains($0) || item.check?.platforms[$0.rawValue] != nil
            }.map {
                SettingsListRow(id: "music.sources.detail.check." + $0.rawValue, title: $0.title,
                    detail: MusicSourceManagementViewController.healthName(item.check?.platforms[$0.rawValue]))
            })
        ]
        if state.details[id]?.rollbackAvailable == true {
            sections.append(SettingsListSection(id: "rollback", rows: [
                SettingsListRow(id: "music.sources.script.rollback", title: "回退更新", enabled: !state.isPending(id),
                    action: { [weak state, id] in state?.rollback(id) })
            ]))
        }
        applySections(sections)
        if let error = state.error {
            state.error = nil
            enqueueError(error)
        }
    }
    static func status(_ value: MusicScriptSourceItem.State) -> String {
        switch value {
        case .disabled: "已停用"
        case .idle: "已启用"
        case .starting: "启动中"
        case .ready: "运行中"
        case .failed: "加载失败"
        }
    }
    static func statusBadge(_ value: MusicScriptSourceItem.State) -> (status: SettingsStatusBadge.Status, text: String) {
        switch value {
        case .failed: return (.danger, "加载失败")
        case .starting: return (.info, "启动中")
        case .disabled: return (.neutral, "已停用")
        case .idle: return (.neutral, "已启用")
        case .ready: return (.success, "运行中")
        }
    }
}
#endif
