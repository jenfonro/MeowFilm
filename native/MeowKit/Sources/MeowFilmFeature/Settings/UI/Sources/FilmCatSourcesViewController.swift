#if os(iOS)
import UIKit
import MeowDebug
import MeowUI

@MainActor
final class FilmCatSourcesViewController: FilmSourceManagementController {
    private var selected = Set<String>()
    private var query = ""
    private lazy var addButton = PageHeaderButton(image: PageIcon.image(.plus, size: 20),
        accessibilityLabel: "导入猫源", pageMenu: PageMenu(items: [
            PageMenuItem(title: "本地导入") { [weak self] in self?.importSource(local: true) },
            PageMenuItem(title: "网络导入") { [weak self] in self?.importSource(local: false) },
        ]))

    override func viewDidLoad() {
        pageTitle = "猫源"
        view.accessibilityIdentifier = "film.cats"
        addButton.accessibilityIdentifier = "film.cats.add"
        manager.accessibilityIdentifier = "film.cats.managementList"
        manager.search.placeholder = "搜索猫源"
        manager.onSearch = { [weak self] in self?.query = $0; self?.render() }
        manager.onSelection = { [weak self] in
            guard let self else { return }
            selected = manager.selected
            updateFooterMenu()
        }
        manager.onDelete = { [weak self] in self?.removeSelected() }
        manager.configureToolbar(showsSearch: true, buttons: [])
        super.viewDidLoad()
        pageHeader.setTrailing([addButton])
    }

    @discardableResult
    func openConfigWeb(for cat: FilmCatSource) -> Bool {
        guard isPageActive, isPageVisible, !busy else { return false }
        return FilmCatConfigWebViewController.present(from: self, cat: cat, themeProvider: themeProvider)
    }

    override func render() {
        guard isViewLoaded else { return }
        let cats = snapshot?.cats ?? []
        selected.formIntersection(cats.map { rowID($0.installationId) })
        let normalizedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let visible = normalizedQuery.isEmpty ? cats : cats.filter {
            [$0.name, $0.installationId].contains { $0.localizedCaseInsensitiveContains(normalizedQuery) }
        }
        let rows: [ManagementListView.Row] = visible.map { cat -> ManagementListView.Row in
            let id = rowID(cat.installationId)
            let badge = Self.badge(for: cat)
            return ManagementListView.Row(id: id, title: cat.name,
                detail: Self.detail(for: cat),
                enabled: cat.enabled, failed: badge.status == .danger,
                controlsEnabled: !busy,
                edit: { [weak self] in self?.edit(cat) },
                open: { [weak self] in
                    guard let self, isPageActive, isPageVisible else { return }
                    navigationController?.pushViewController(FilmCatDetailController(service: service, initialSnapshot: snapshot,
                        installationId: cat.installationId, themeProvider: themeProvider), animated: true)
                }, toggle: { [weak self] enabled in
                    guard let self, !busy else { return }
                    perform({ [service] in _ = try await service.enableCat(cat.installationId, enabled: enabled) })
                }, menu: PageMenu(items: [
                    PageMenuItem(title: "更新") { [weak self] in self?.update([cat]) },
                    PageMenuItem(title: "配置", isEnabled: cat.canConfigure) { [weak self] in
                        self?.openConfigWeb(for: cat)
                    },
                    PageMenuItem(title: "重启", isEnabled: cat.canRestart) { [weak self] in
                        guard let self else { return }
                        perform({ [service] in _ = try await service.restartCat(cat.installationId) }, success: "已重启")
                    },
                ]),
                statusBadges: [.init(status: badge.status, text: badge.text)])
        }
        manager.setRows(rows, total: cats.count,
                        validIDs: Set(cats.map { rowID($0.installationId) }),
                        emptyMessage: snapshot == nil ? "加载中" :
                            (cats.isEmpty ? "暂无猫源" : "没有匹配的猫源"))
        manager.setSelection(selected)
        addButton.isEnabled = !busy
        addButton.tintColor = UIColor(theme.ink)
        updateFooterMenu()
        presentRuntimeError()
    }

    private static func badge(for cat: FilmCatSource) -> (status: SettingsStatusBadge.Status, text: String) {
        if cat.state == "failed" || cat.state == "error" { return filmSourceStatusBadge(cat.state) }
        if cat.updateState == "failed" || cat.updateState == "error" { return filmSourceStatusBadge(cat.updateState) }
        switch cat.state {
        case "ready", "starting", "stopped", "disabled": return filmSourceStatusBadge(cat.state)
        default: return filmSourceStatusBadge(cat.updateState)
        }
    }
    /// The badge carries the primary state; the detail line shows only the other dimension.
    private static func detail(for cat: FilmCatSource) -> String {
        let modified = filmSourceDate(cat.modifiedAt)
        switch cat.state {
        case "ready", "starting", "stopped", "disabled":
            return "更新：\(filmSourceState(cat.updateState)) · \(modified)"
        default:
            return "运行：\(filmSourceState(cat.state)) · \(modified)"
        }
    }

    private func presentRuntimeError() {
        let runtimeError = snapshot?.runtimeError
        let message = (runtimeError?.isEmpty == false) ? FilmSourceError.localizedMessage(for: runtimeError!) : nil
        syncErrorSource("runtime", message: message, token: runtimeError)
    }

    override func applyTheme() {
        super.applyTheme()
        if isViewLoaded { addButton.tintColor = UIColor(theme.ink) }
    }

    func importSource(local: Bool) {
        guard isPageActive, isPageVisible, !busy else { return }
        if local {
            navigationController?.pushViewController(
                FilmCatEditorController(service: service, mode: .importLocal, themeProvider: themeProvider),
                animated: true
            )
            return
        }
        let editor = FilmCatEditorController(service: service, mode: .importNetwork, themeProvider: themeProvider)
        editor.onSaved = { [weak self, weak editor] in
            guard let self else { return }
            if self.navigationController?.topViewController === editor { self.navigationController?.popViewController(animated: true) }
        }
        navigationController?.pushViewController(editor, animated: true)
    }

    private func edit(_ cat: FilmCatSource) {
        guard isPageActive, isPageVisible, !busy else { return }
        navigationController?.pushViewController(FilmCatEditorController(service: service, mode: .edit(cat),
            themeProvider: themeProvider), animated: true)
    }

    private func remove(_ cats: [FilmCatSource]) {
        guard !cats.isEmpty else { return }
        presentPageConfirmation(
            title: "删除选中的 \(cats.count) 个猫源？",
            message: "关联视频源也将删除。",
            confirmTitle: "确认",
            destructive: true,
            onConfirm: { [weak self] in
                guard let self else { return }
                deleteBatch(cats, isPresent: { cat, snapshot in
                    snapshot.cats.contains { $0.installationId == cat.installationId }
                }) { [service] in try await service.deleteCat($0.installationId) }
            }
        )
    }

    func batch(_ action: Int) {
        let cats = (snapshot?.cats ?? []).filter { selected.contains(rowID($0.installationId)) }
        if action == 4 {
            remove(cats)
        } else if action == 2 {
            update(cats)
        } else if action == 3 {
            let restartable = cats.filter(\.canRestart)
            var index = 0
            runBatch { [weak self, service] in
                while index < restartable.count {
                    try Task.checkCancellation()
                    guard self?.isPageActive == true, self?.isPageVisible == true else { return }
                    let id = restartable[index].installationId
                    _ = try await Task { try await service.restartCat(id) }.value
                    index += 1
                }
            }
        } else {
            var index = 0
            let enabled = action == 0
            runBatch { [weak self, service] in
                while index < cats.count {
                    try Task.checkCancellation()
                    guard self?.isPageActive == true, self?.isPageVisible == true else { return }
                    let id = cats[index].installationId
                    _ = try await Task { try await service.enableCat(id, enabled: enabled) }.value
                    index += 1
                }
            }
        }
    }

    private func rowID(_ id: String) -> String { "film.cat.\(id)" }

    private func removeSelected() {
        guard !busy else { return }
        remove((snapshot?.cats ?? []).filter { selected.contains(rowID($0.installationId)) })
    }

    private func updateFooterMenu() {
        let values = (snapshot?.cats ?? []).filter { selected.contains(rowID($0.installationId)) }
        manager.deleteButton.isEnabled = !busy && !values.isEmpty
        manager.footerMore.isEnabled = !busy && !values.isEmpty
        manager.footerMore.setPageMenu(PageMenu(items: [
            PageMenuItem(title: "启用所选", isEnabled: !values.isEmpty && !busy) { [weak self] in self?.batch(0) },
            PageMenuItem(title: "停用所选", isEnabled: !values.isEmpty && !busy) { [weak self] in self?.batch(1) },
            PageMenuItem(title: "更新所选", isEnabled: !values.isEmpty && !busy) { [weak self] in self?.batch(2) },
            PageMenuItem(title: "重启所选", isEnabled: !values.isEmpty && !busy) { [weak self] in self?.batch(3) },
        ]))
    }

    private func update(_ cats: [FilmCatSource]) {
        guard let first = cats.first else { return }
        if first.sourceType == "local" {
            let editor = FilmCatEditorController(service: service, mode: .updateLocal(first), themeProvider: themeProvider)
            editor.onSaved = { [weak self, weak editor] in
                guard let self, let editor, editor.isPageActive,
                      editor.isPageVisible, navigationController?.topViewController === editor else { return }
                navigationController?.popViewController(animated: false)
                update(Array(cats.dropFirst()))
            }
            navigationController?.pushViewController(editor, animated: true)
        } else {
            runBatch(
                completed: { [weak self] in
                    guard let self, navigationController?.topViewController === self else { return }
                    update(Array(cats.dropFirst()))
                }
            ) { [service] in
                _ = try await Task { try await service.updateCat(first.installationId, source: nil) }.value
            }
        }
    }
}

@MainActor
final class FilmCatDetailController: FilmSourcePageController {
    let installationId: String
    init(service: FilmSourceService, initialSnapshot: FilmSourceSnapshot?, installationId: String, themeProvider: any PageThemeProviding) {
        self.installationId = installationId; super.init(service: service, initialSnapshot: initialSnapshot, themeProvider: themeProvider)
        pageTitle = "猫源"
    }
    override func render() {
        guard isViewLoaded else { return }
        guard let cat = snapshot?.cats.first(where: { $0.installationId == installationId }) else {
            applySections([SettingsListSection(id: "state", rows: sourceStateRows(empty: true))])
            return
        }
        pageTitle = cat.name
        var sections: [SettingsListSection] = [
            SettingsListSection(id: "info", rows: [
                SettingsListRow(id: "film.cat.type", title: "类型", detail: cat.sourceType == "local" ? "本地" : "网络"),
                SettingsListRow(id: "film.cat.state", title: "状态", detail: filmSourceState(cat.state)),
                SettingsListRow(id: "film.cat.modified", title: "修改时间", detail: filmSourceDate(cat.modifiedAt)),
                SettingsListRow(id: "film.cat.updateState", title: "更新状态", detail: filmSourceState(cat.updateState)),
                SettingsListRow(
                    id: "film.cat.enabled",
                    title: "启用",
                    accessory: busy && busyRowID == "film.cat.enabled"
                        ? .loading(accessibilityLabel: "处理中")
                        : .toggle(isOn: cat.enabled, enabled: !busy, onChange: { [weak self] enabled in
                            guard let self else { return }
                            perform({ [service] in _ = try await service.enableCat(cat.installationId, enabled: enabled) },
                                    busyRowID: "film.cat.enabled")
                        }),
                    enabled: !busy
                ),
            ]),
            SettingsListSection(id: "actions", title: "操作", rows: [
                SettingsListRow(id: "film.cat.edit", title: "编辑", enabled: !busy, action: { [weak self] in self?.editor(.edit(cat)) }),
                SettingsListRow(id: "film.cat.update", title: "更新",
                    accessory: busyAccessory("film.cat.update"),
                    enabled: !busy, action: { [weak self] in
                        guard let self else { return }
                        if cat.sourceType == "local" { editor(.updateLocal(cat)) }
                        else { perform({ [service] in _ = try await service.updateCat(cat.installationId, source: nil) }, success: "更新完成", busyRowID: "film.cat.update") }
                    }),
                SettingsListRow(id: "film.cat.configure", title: "配置", enabled: !busy && cat.canConfigure, action: { [weak self] in guard let self else { return }; _ = FilmCatConfigWebViewController.present(from: self, cat: cat, themeProvider: themeProvider) }),
                SettingsListRow(id: "film.cat.restart", title: "重启",
                    accessory: busyAccessory("film.cat.restart"),
                    enabled: !busy && cat.canRestart, action: { [weak self] in
                        guard let self else { return }
                        perform({ [service] in _ = try await service.restartCat(cat.installationId) }, success: "已重启", busyRowID: "film.cat.restart")
                    }),
            ]),
        ]
        if let rawError = cat.error ?? cat.updateError, !rawError.isEmpty {
            let localized = FilmSourceError.localizedMessage(for: rawError)
            sections.append(SettingsListSection(id: "error", rows: [
                SettingsListRow(id: "film.cat.error", title: "查看错误", action: { [weak self] in
                    self?.enqueueNotice(title: "错误", message: localized)
                }),
            ]))
        }
        applySections(sections)
    }
    private func busyAccessory(_ rowID: String) -> SettingsListRow.Accessory {
        busy && busyRowID == rowID ? .loading(accessibilityLabel: "处理中") : .none
    }
    private func editor(_ mode: FilmCatEditorController.Mode) {
        guard let navigationController, navigationController.topViewController === self else { return }
        let editor = FilmCatEditorController(service: service, mode: mode, themeProvider: themeProvider)
        navigationController.setViewControllers(Array(navigationController.viewControllers.dropLast()) + [editor], animated: true)
    }
}
#endif
