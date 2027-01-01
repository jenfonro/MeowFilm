#if os(iOS)
import UIKit
import UniformTypeIdentifiers
import MeowUI
import MeowRuntime
import MeowDebug

@MainActor
final class NovelSourcesViewController: NovelManagementPage {
    private var loadedSources = false
    private var detecting = Set<String>()
    private var stopDetection = false
    private var query = "", sort = 0, reverse = false, group: String?, family: String?, status = 0
    private let sortButton = ManagementListView.icon("management.sort", label: "排序")
    private let groupButton = ManagementListView.icon("management.group", label: "分组与协议")
    private let moreButton = ManagementListView.icon("management.more", label: "更多")
    private var groups: [String] { Array(Set(feature.sources.flatMap { NovelGroups.split($0.group) })).sorted { $0.localizedStandardCompare($1) == .orderedAscending } }
    private var visible: [NovelSource] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        var result = feature.sources.filter { source in
            (family == nil || family == source.protocol) && (group == nil || NovelGroups.split(source.group).contains(group!)) &&
            (status == 0 || status == 1 && source.enabled || status == 2 && !source.enabled || status == 3 && source.enabledExplore || status == 4 && !source.enabledExplore || status == 5 && source.enabledSearch || status == 6 && !source.enabledSearch) &&
            (query.isEmpty || [source.name, source.sourceUrl, source.group].contains { $0.localizedCaseInsensitiveContains(query) })
        }
        result.sort { a, b in
            switch sort {
            case 1: if (a.weight ?? 0) != (b.weight ?? 0) { return (a.weight ?? 0) > (b.weight ?? 0) }
            case 3: if a.sourceUrl != b.sourceUrl { return a.sourceUrl.localizedStandardCompare(b.sourceUrl) == .orderedAscending }
            case 4: if (a.lastUpdateTime ?? 0) != (b.lastUpdateTime ?? 0) { return (a.lastUpdateTime ?? 0) > (b.lastUpdateTime ?? 0) }
            case 5: if (a.respondTime ?? 180000) != (b.respondTime ?? 180000) { return (a.respondTime ?? 180000) < (b.respondTime ?? 180000) }
            case 6: if a.enabled != b.enabled { return a.enabled }
            default: break
            }
            if sort == 0, a.order != b.order { return a.order < b.order }
            let name = a.name.localizedStandardCompare(b.name)
            return name == .orderedSame ? a.id < b.id : name == .orderedAscending
        }
        return reverse ? result.reversed() : result
    }
    override init(feature: NovelFeature, tempRoot: URL, themeProvider: any PageThemeProviding) { super.init(feature: feature, tempRoot: tempRoot, themeProvider: themeProvider); pageTitle = "书源管理" }
    override func viewDidLoad() {
        super.viewDidLoad(); view.accessibilityIdentifier = "novel.sources"
        manager.search.placeholder = "搜索书源"; manager.onSearch = { [weak self] in self?.query = $0; self?.render() }
        let buttons = [sortButton, groupButton, moreButton]
        manager.configureToolbar(showsSearch: true, buttons: buttons)
        let add = PageHeaderButton(image: PageIcon.image(.plus, size: PageIconMetrics.Size.pageHeader), accessibilityLabel: "添加书源", pageMenu: PageMenu(items: [
            PageMenuItem(title: "新建书源", submenu: PageMenu(title: "新建书源", items: NovelSourceProtocol.allCases.map { value in action(value.title) { [weak self] in self?.newSource(value) } })),
            action("本地导入") { [weak self] in self?.fileImport() },
            action("网络导入") { [weak self] in self?.networkImport() },
            action("粘贴导入") { [weak self] in guard let self else { return }; perform { [weak self] in guard let self else { return }; showPreview(try await feature.sourcesConfig.previewImport(text: UIPasteboard.general.string ?? "")) } }
        ]))
        add.accessibilityIdentifier = "novel.sources.add"
        setManagementActions([add])
        manager.onSelection = { [weak self] in self?.menus() }
        manager.onDelete = { [weak self] in guard let self else { return }; remove(feature.sources.filter { self.manager.selected.contains($0.id) }) }
        render()
    }
    override func pageDidBecomeVisible() {
        super.pageDidBecomeVisible()
        guard !loadedSources else { return }
        perform { [weak self, feature] in
            try await feature.refreshSources()
            self?.loadedSources = true
        }
    }
    override func render() {
        manager.setRows(visible.map { source -> ManagementListView.Row in
            let badge: (status: SettingsStatusBadge.Status, text: String)
            if source.errorCode == "CORRUPT_STORAGE" { badge = (.danger, "书源数据损坏") }
            else if stopDetection && detecting.contains(source.id) { badge = (.warning, "正在停止") }
            else if detecting.contains(source.id) { badge = (.info, "检测中") }
            else if let result = source.detection?.result {
                switch result {
                case "valid": badge = (.success, "通过")
                case "explore_error": badge = (.warning, "发现异常")
                case "search_error": badge = (.warning, "搜索异常")
                case "invalid": badge = (.danger, "失效")
                default: badge = (.neutral, "未检测")
                }
            } else { badge = (.neutral, "未检测") }
            let open = { [weak self] in
                guard let self else { return }
                navigationController?.pushViewController(NovelSourceDetailController(feature: feature, source: source, tempRoot: tempRoot, themeProvider: themeProvider), animated: true)
            }
            return .init(id: source.id, title: source.name,
                detail: [NovelSourceProtocol(rawValue: source.protocol)?.title ?? source.protocol, source.group]
                    .filter { !$0.isEmpty }.joined(separator: " · "),
                enabled: source.enabled, failed: source.errorCode != nil,
                edit: { [weak self] in self?.edit(source) }, open: open,
                toggle: { [weak self] value in self?.update(source, ["enabled": .bool(value)]) },
                menu: rowMenu(source), statusBadges: [.init(status: badge.status, text: badge.text)])
        },
            total: feature.sources.count, validIDs: Set(feature.sources.map(\.id)), emptyMessage: feature.sources.isEmpty ? "暂无书源" : "没有匹配的书源")
        menus()
    }
    private func menus() {
        let names = ["手动", "智能", "名称", "地址", "更新时间", "响应时间", "启用"]
        sortButton.setPageMenu(PageMenu(items: [action("反序", selected: reverse) { [weak self] in self?.reverse.toggle(); self?.render() }] + names.enumerated().map { index, title in action(title, selected: sort == index) { [weak self] in self?.sort = index; self?.render() } }))
        let protocols = PageMenuItem(title: "书源协议", submenu: PageMenu(title: "书源协议", items: [action("全部协议", selected: family == nil) { [weak self] in self?.family = nil; self?.render() }] + NovelSourceProtocol.allCases.map { value in action(value.title, selected: family == value.rawValue) { [weak self] in self?.family = value.rawValue; self?.render() } }))
        groupButton.setPageMenu(PageMenu(items: [action("分组管理") { [weak self] in self?.manageGroups() }, protocols,
            action("全部分组", selected: group == nil && status == 0) { [weak self] in self?.group = nil; self?.status = 0; self?.render() }] + ["已启用", "已禁用", "已启用发现", "已禁用发现", "已启用搜索", "已禁用搜索"].enumerated().map { index, title in action(title, selected: status == index + 1) { [weak self] in self?.status = index + 1; self?.group = nil; self?.render() } } + groups.map { name in action(name, selected: group == name) { [weak self] in self?.group = name; self?.status = 0; self?.render() } }))
        moreButton.setPageMenu(PageMenu(items: [action("导出书源") { [weak self] in self?.export(self?.feature.sources ?? []) }]))
        manager.footerMore.setPageMenu(PageMenu(items: [action(detecting.isEmpty ? "检测所选" : (stopDetection ? "停止中" : "取消检测")) { [weak self] in
            guard let self else { return }; if !self.detecting.isEmpty { self.stopDetection = true; self.render() } else { self.detect(self.feature.sources.filter { self.manager.selected.contains($0.id) && $0.errorCode != "CORRUPT_STORAGE" }) }
        }, action("导出选中书源") { [weak self] in guard let self else { return }; export(feature.sources.filter { self.manager.selected.contains($0.id) }) }, action("启用所选") { [weak self] in self?.batchEnabled(true) }, action("禁用所选") { [weak self] in self?.batchEnabled(false) }]))
    }
    private func rowMenu(_ source: NovelSource) -> PageMenu {
        var items = [action("置顶") { [weak self] in self?.move(source, top: true) }, action("置底") { [weak self] in self?.move(source, top: false) }]
        if source.hasExplore == true { items.append(action(source.enabledExplore ? "禁用发现" : "启用发现") { [weak self] in self?.update(source, ["enabledExplore": .bool(!source.enabledExplore)]) }) }
        if source.hasSearch == true && source.enabled { items.append(action(source.enabledSearch ? "禁用搜索" : "启用搜索") { [weak self] in self?.update(source, ["enabledSearch": .bool(!source.enabledSearch)]) }) }
        if source.errorCode != "CORRUPT_STORAGE" { items.append(action(detecting.contains(source.id) ? (stopDetection ? "停止中" : "取消检测") : "检测") { [weak self] in
            guard let self else { return }; if self.detecting.contains(source.id) { self.stopDetection = true; self.render() } else { self.detect([source]) }
        }) }
        if source.enabled && source.actions.contains("login") { items.append(action("登录") { [weak self] in self?.perform { [weak self] in _ = try await self?.feature.sourcesClient.invoke(source, action: "login") } }) }
        items += [action("导出") { [weak self] in self?.export([source]) }, action("删除", destructive: true) { [weak self] in self?.remove([source]) }]
        return PageMenu(items: items)
    }
    private func detect(_ sources: [NovelSource]) {
        let selected = sources.filter { $0.errorCode != "CORRUPT_STORAGE" && !detecting.contains($0.id) }
        guard !selected.isEmpty, !hasActivePageTask(key: "action") else { return }
        stopDetection = false; detecting = Set(selected.map(\.id)); render()
        runPageTask(key: "detect", onFinally: { [weak self] in
            guard let self else { return }
            self.detecting.removeAll(); self.stopDetection = false; self.render()
        }) { [weak self, feature] in
            guard let self else { return }
            defer { self.detecting.removeAll(); self.stopDetection = false; self.render() }
            var iterator = selected.makeIterator()
            await withTaskGroup(of: (NovelSource, Result<NovelSourceDetection, Error>).self) { group in
                for _ in 0..<min(4, selected.count) {
                    guard let source = iterator.next() else { break }
                    group.addTask { do { return (source, .success(try await self.runProbe(feature, source))) } catch { return (source, .failure(error)) } }
                }
                while let (source, result) = await group.next() {
                    if self.stopDetection { break }
                    if case .failure(let error) = result, !(error is CancellationError) { DebugRuntime.logError(.storage, sub: "novel.sources", event: "probe.failed", error: error) }
                    self.detecting.remove(source.id); self.render()
                    if !self.stopDetection, let next = iterator.next() {
                        group.addTask { do { return (next, .success(try await self.runProbe(feature, next))) } catch { return (next, .failure(error)) } }
                    }
                }
            }
        }
    }
    override func pageDidBecomeHidden() { super.pageDidBecomeHidden(); stopDetection = true }
    override func pageDidBecomeInactive() { super.pageDidBecomeInactive(); stopDetection = true }
    private func runProbe(_ feature: NovelFeature, _ source: NovelSource) async throws -> NovelSourceDetection {
        let probeOwnerID = UUID()
        feature.web.setActive(true, owner: probeOwnerID, installationIDs: [source.id], allowInteractive: false)
        defer { feature.web.setActive(false, owner: probeOwnerID) }
        return try await NovelWebBroker.$currentOwner.withValue(probeOwnerID) { try await feature.probeSource(source) }
    }

    private static func mutate(_ feature: NovelFeature, _ operation: @escaping @MainActor () async throws -> Void) async throws {
        do { try await operation() }
        catch {
            do { try await feature.refreshSources() }
            catch { DebugRuntime.logError(.storage, sub: "novel.sources", event: "refresh.failed", error: error) }
            throw error
        }
        try await feature.refreshSources()
    }
    private func update(_ source: NovelSource, _ patch: RuntimeObject) { perform { [feature] in try await Self.mutate(feature) { try await feature.sourcesConfig.update(source, patch: patch) } } }
    private func move(_ source: NovelSource, top: Bool) {
        let ordered = feature.sources.sorted { $0.order < $1.order }.filter { $0.id != source.id }
        let next = top ? [source] + ordered : ordered + [source]
        guard let edge = top ? feature.sources.map(\.order).min() : feature.sources.map(\.order).max() else { return }
        perform { [feature] in
            try await Self.mutate(feature) {
                let order = edge + (top ? -1 : 1)
                if order.isFinite, order > -1e308, order < 1e308, order != edge {
                    try await feature.sourcesConfig.update(source, patch: ["order": .number(order)])
                } else {
                    try await feature.sourcesConfig.updateBatch(next.enumerated().map { ($0.element, ["order": .number(Double($0.offset))]) })
                }
            }
        }
    }
    private func batchEnabled(_ enabled: Bool) {
        let selected = feature.sources.filter { self.manager.selected.contains($0.id) }
        perform { [feature] in try await Self.mutate(feature) { try await feature.sourcesConfig.updateBatch(selected.map { ($0, ["enabled": .bool(enabled)]) }) } }
    }
    private func remove(_ sources: [NovelSource]) {
        confirmDelete(sources.count) { [feature, weak self] in
            defer { self?.render() }
            try await Self.mutate(feature) { try await feature.sourcesConfig.removeBatch(sources) }
        }
    }
    private func export(_ sources: [NovelSource]) { perform { [weak self] in
        guard let self else { return }
        let data = Data(try await feature.sourcesConfig.export(sources).utf8)
        _ = presentExportDocumentPicker(fileName: "book-sources.json", data: data, tempRootURL: tempRoot)
    } }
    private func newSource(_ protocol: NovelSourceProtocol) { do { let page = try NovelSourceEditor(source: nil, protocol: `protocol`, definition: nil, feature: feature, tempRoot: tempRoot, themeProvider: themeProvider); navigationController?.pushViewController(page, animated: true) } catch { enqueueError(error.localizedDescription) } }
    private func edit(_ source: NovelSource) {
        perform { [weak self] in
            guard let self, let family = NovelSourceProtocol(rawValue: source.protocol) else { return }
            let current = try await feature.sourcesConfig.definition(source); try Task.checkCancellation()
            let page = try NovelSourceEditor(source: current.source, protocol: family, definition: current.definition, feature: feature, tempRoot: tempRoot, themeProvider: themeProvider)
            navigationController?.pushViewController(page, animated: true)
        }
    }
    private func fileImport() {
        presentImportDocumentPicker(contentTypes: [.json, .plainText, .html]) { [weak self] urls in
            guard let self, let url = urls.first else { return }
            perform { [weak self] in
                guard let self else { return }
                let text = try await Task.detached(priority: .userInitiated) {
                    let access = url.startAccessingSecurityScopedResource()
                    defer { if access { url.stopAccessingSecurityScopedResource() } }
                    return try String(contentsOf: url, encoding: .utf8)
                }.value
                try Task.checkCancellation()
                showPreview(try await feature.sourcesConfig.previewImport(text: text, fileName: url.lastPathComponent))
            }
        }
    }
    private func networkImport() {
        var preview: NovelSourceImportPreview?
        let dialog = ManagementDialog(title: "网络导入", themeProvider: themeProvider)
        let input = ManagementDialog.multilineInput(placeholder: "书源地址", minimumRows: 5)
        input.accessibilityIdentifier = "management.import.urls"
        dialog.addInput(input, title: "书源地址")
        dialog.submit = { [feature] in
            let urls = input.text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            guard !urls.isEmpty else { throw NovelError.invalidRule(["请输入网络书源地址"]) }
            preview = try await feature.sourcesConfig.previewImport(urls: urls)
            return true
        }
        dialog.accepted = { [weak self] in if let preview { self?.showPreview(preview) } }
        presentPageModal(dialog)
    }
    private func showPreview(_ preview: NovelSourceImportPreview) {
        let dialog = ManagementDialog(title: "导入书源", action: "确定导入", themeProvider: themeProvider)
        let selection = ManagementImportView(items: preview.items.map { .init(title: $0.name, detail: [NovelSourceProtocol(rawValue: $0.protocol)?.title ?? $0.protocol, $0.group].filter { !$0.isEmpty }.joined(separator: " · "), status: $0.exists ? "已存在" : "新增") })
        dialog.addBodyView(selection)
        if !preview.failures.isEmpty { let label = UILabel(); label.text = preview.failures.map { "条目 \($0.index + 1) · \($0.code)" }.joined(separator: "\n"); label.numberOfLines = 0; label.font = UIFontMetrics.default.scaledFont(for: .systemFont(ofSize: 12)); label.adjustsFontForContentSizeCategory = true; dialog.addBodyView(label); dialog.registerDangerLabel(label) }
        var failures: [String] = []
        dialog.submit = { [feature] in
            guard !selection.selected.isEmpty else { throw NovelError.invalidRule(["请选择要导入的书源"]) }
            let selectedItems = preview.items.enumerated().filter { selection.selected.contains($0.offset) }.map(\.element)
            let receipt = try await feature.sourcesConfig.importPreviewItems(selectedItems)
            try await feature.refreshSources(); failures = receipt.failures.map { "\($0.name) · \($0.code)" }; return true
        }
        dialog.accepted = { [weak self] in if !failures.isEmpty { self?.enqueueError(failures.joined(separator: "\n")) } }
        presentPageModal(dialog)
    }
    private func manageGroups() {
        let selected = manager.selected
        groupsPage(groups: { [feature] in
            Array(Set(feature.sources.flatMap { NovelGroups.split($0.group) })).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        }, create: { [feature] name in
            try await Self.mutate(feature) { try await feature.sourcesConfig.updateBatch(feature.sources.filter { selected.contains($0.id) }.map { ($0, ["group": .string(NovelGroups.replacing($0.group, old: "", new: name))]) }) }
        }, change: { [feature] old, next in
            try await Self.mutate(feature) { try await feature.sourcesConfig.updateBatch(feature.sources.filter { NovelGroups.split($0.group).contains(old) }.map { ($0, ["group": .string(NovelGroups.replacing($0.group, old: old, new: next))]) }) }
        })
    }
}
#endif
