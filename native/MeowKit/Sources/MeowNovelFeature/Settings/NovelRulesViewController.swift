#if os(iOS)
import UIKit
import UniformTypeIdentifiers
import CoreImage
import MeowUI

@MainActor
final class NovelRulesViewController: NovelManagementPage {
    private var query = "", group: String?, noGroup = false
    private let groupButton = ManagementListView.icon("management.group", label: "分组")
    private let moreButton = ManagementListView.icon("management.more", label: "更多")
    private var groups: [String] { Array(Set(feature.local.rules.flatMap { NovelGroups.split($0.group) })).sorted() }
    private var visible: [NovelRule] {
        let keyword = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return feature.local.rules.enumerated().filter { _, rule in
            (!noGroup || rule.group.isEmpty) && (group == nil || NovelGroups.split(rule.group).contains(group!)) &&
            (keyword.isEmpty || [rule.name, rule.group, rule.pattern, rule.replacement, rule.scope].contains { $0.localizedCaseInsensitiveContains(keyword) })
        }.sorted { $0.element.order == $1.element.order ? $0.element.name.localizedStandardCompare($1.element.name) == .orderedAscending : $0.element.order < $1.element.order }.map(\.element)
    }
    override init(feature: NovelFeature, tempRoot: URL, themeProvider: any PageThemeProviding) { super.init(feature: feature, tempRoot: tempRoot, themeProvider: themeProvider); pageTitle = "替换净化" }
    override func viewDidLoad() {
        super.viewDidLoad(); view.accessibilityIdentifier = "novel.rules"; manager.search.placeholder = "搜索替换规则"
        manager.onSearch = { [weak self] in self?.query = $0; self?.render() }
        let buttons = [groupButton, moreButton]
        manager.configureToolbar(showsSearch: true, buttons: buttons)
        let add = PageHeaderButton(image: PageIcon.image(.plus, size: PageIconMetrics.Size.pageHeader), accessibilityLabel: "添加替换规则", pageMenu: PageMenu(items: [
            action("新建替换") { [weak self] in var rule = NovelRule(); rule.isRegex = true; self?.edit(rule) },
            action("本地导入") { [weak self] in self?.fileImport(qr: false) },
            action("网络导入") { [weak self] in self?.networkImport() },
            action("二维码导入") { [weak self] in self?.fileImport(qr: true) }
        ]))
        add.accessibilityIdentifier = "novel.rules.add"
        setManagementActions([add])
        manager.onSelection = { [weak self] in self?.menus() }
        manager.onDelete = { [weak self] in guard let self else { return }; remove(feature.local.rules.filter { self.manager.selected.contains($0.id) }) }
        render()
    }
    override func render() {
        manager.setRows(visible.map { rule in .init(id: rule.id, title: rule.name.isEmpty ? rule.pattern : rule.name, detail: rule.group,
            enabled: rule.isEnabled, edit: { [weak self] in self?.edit(rule) }, toggle: { [weak self] enabled in
                guard let self else { return }; var next = rule; next.isEnabled = enabled; save(next)
            }, menu: PageMenu(items: [action("置顶") { [weak self] in self?.move(rule, top: true) }, action("置底") { [weak self] in self?.move(rule, top: false) }, action("删除", destructive: true) { [weak self] in self?.remove([rule]) }])) }, total: feature.local.rules.count, validIDs: Set(feature.local.rules.map(\.id)), emptyMessage: feature.local.rules.isEmpty ? "暂无替换规则" : "没有匹配的替换规则")
        menus()
    }
    private func menus() {
        groupButton.setPageMenu(PageMenu(items: [action("分组管理") { [weak self] in self?.manageGroups() }, action("全部分组", selected: group == nil && !noGroup) { [weak self] in self?.group = nil; self?.noGroup = false; self?.render() }, action("无分组", selected: noGroup) { [weak self] in self?.group = nil; self?.noGroup = true; self?.render() }] + groups.map { name in action(name, selected: group == name) { [weak self] in self?.group = name; self?.noGroup = false; self?.render() } }))
        moreButton.setPageMenu(PageMenu(items: [action("导出替换规则") { [weak self] in guard let self else { return }; perform { [weak self] in
            guard let self else { return }
            let data = Data(try NovelRuleImport.encode(feature.local.rules).utf8)
            _ = try presentExportDocumentPicker(fileName: "replace-rules.json", data: data, tempRootURL: tempRoot)
        } }]))
        manager.footerMore.setPageMenu(PageMenu(items: [action("导出选中规则") { [weak self] in guard let self else { return }; perform { [weak self] in
            guard let self else { return }
            let data = Data(try NovelRuleImport.encode(feature.local.rules.filter { self.manager.selected.contains($0.id) }).utf8)
            _ = try presentExportDocumentPicker(fileName: "replace-rules.json", data: data, tempRootURL: tempRoot)
        } }]))
    }
    private func save(_ rule: NovelRule) {
        perform { [feature] in var next = feature.local.rules; if let index = next.firstIndex(where: { $0.id == rule.id }) { next[index] = rule } else { next.append(rule) }; try await feature.saveRules(next) }
    }
    private func edit(_ rule: NovelRule) { navigationController?.pushViewController(NovelRuleEditor(rule: rule, feature: feature, themeProvider: themeProvider), animated: true) }
    private func move(_ rule: NovelRule, top: Bool) {
        var rules = feature.local.rules.enumerated().sorted { $0.element.order == $1.element.order ? $0.offset < $1.offset : $0.element.order < $1.element.order }.map(\.element).filter { $0.id != rule.id }
        if top { rules.insert(rule, at: 0) } else { rules.append(rule) }
        for index in rules.indices { rules[index].order = index }
        let next = rules; perform { [feature] in try await feature.saveRules(next) }
    }
    private func remove(_ rules: [NovelRule]) {
        let ids = Set(rules.map(\.id))
        confirmDelete(ids.count) { [feature] in try await feature.saveRules(feature.local.rules.filter { !ids.contains($0.id) }) }
    }
    private func fileImport(qr: Bool) {
        presentImportDocumentPicker(contentTypes: qr ? [.image] : [.json, .plainText]) { [weak self] urls in
            guard let self, let url = urls.first else { return }
            perform { [weak self] in
                guard let self else { return }
                let parsed = try await Task.detached(priority: .userInitiated) {
                    let access = url.startAccessingSecurityScopedResource()
                    defer { if access { url.stopAccessingSecurityScopedResource() } }
                    let data = try Data(contentsOf: url)
                    try Task.checkCancellation()
                    let text: String
                    if qr { text = try Self.readRuleQr(data) }
                    else {
                        guard let value = String(data: data, encoding: .utf8) else {
                            throw NovelError.invalidRule(["替换规则文件不是 UTF-8"])
                        }
                        text = value
                    }
                    return try Self.parse(text)
                }.value
                try Task.checkCancellation()
                showPreview(parsed.rules, failures: parsed.failures)
            }
        }
    }
    nonisolated static func readRuleQr(_ data: Data) throws -> String {
        guard let image = CIImage(data: data), let detector = CIDetector(ofType: CIDetectorTypeQRCode, context: nil, options: [CIDetectorAccuracy: CIDetectorAccuracyHigh]), let value = (detector.features(in: image).first as? CIQRCodeFeature)?.messageString else { throw NovelError.invalidRule(["未识别到二维码内容"]) }
        return value
    }
    private func networkImport() {
        var preview: (rules: [NovelRule], failures: [String]) = ([], [])
        addressDialog(label: "替换规则地址", placeholder: "网络替换规则地址", load: { text in
            guard let url = URL(string: text), ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host != nil else { throw NovelError.invalidRule(["网络地址无效"]) }
            let config = URLSessionConfiguration.ephemeral; config.httpCookieStorage = nil
            let session = URLSession(configuration: config)
            defer { session.finishTasksAndInvalidate() }
            let (data, response) = try await session.data(from: url)
            guard let response = response as? HTTPURLResponse, (200..<300).contains(response.statusCode), let text = String(data: data, encoding: .utf8) else { throw NovelError.invalidResponse }
            preview = try await Task.detached(priority: .userInitiated) { try Self.parse(text) }.value
        }, completed: { [weak self] in self?.showPreview(preview.rules, failures: preview.failures) })
    }
    nonisolated private static func parse(_ text: String) throws -> (rules: [NovelRule], failures: [String]) {
        var rules: [NovelRule] = [], failures: [String] = []
        for (index, entry) in try NovelRuleImport.entries(text).enumerated() {
            try Task.checkCancellation()
            do { rules.append(try NovelRuleImport.decode(entry)) }
            catch { try Task.checkCancellation(); failures.append("规则 \(index + 1) 无效") }
        }
        return (rules, failures)
    }
    private func showPreview(_ rules: [NovelRule], failures: [String] = []) {
        let current = Dictionary(feature.local.rules.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        let statuses = rules.map { NovelRuleImport.status($0, existing: current[$0.id]) }
        let selection = ManagementImportView(items: rules.enumerated().map { index, rule in .init(title: rule.name.isEmpty ? rule.pattern : rule.name, detail: rule.group, status: statuses[index]) }, selected: Set(rules.indices.filter { statuses[$0] != "已有" }))
        let dialog = ManagementDialog(title: "导入替换规则", action: "确定导入", themeProvider: themeProvider); dialog.addBodyView(selection)
        if !failures.isEmpty { let label = UILabel(); label.text = failures.joined(separator: "\n"); label.numberOfLines = 0; label.font = UIFontMetrics.default.scaledFont(for: .systemFont(ofSize: 12)); label.adjustsFontForContentSizeCategory = true; dialog.addBodyView(label); dialog.registerDangerLabel(label) }
        dialog.submit = { [feature] in
            guard !selection.selected.isEmpty else { throw NovelError.invalidRule(["请选择要导入的替换规则"]) }
            var next = feature.local.rules
            for (index, rule) in rules.enumerated() where selection.selected.contains(index) { if let at = next.firstIndex(where: { $0.id == rule.id }) { next[at] = rule } else { next.append(rule) } }
            try await feature.saveRules(next); return true
        }; presentPageModal(dialog)
    }
    private func manageGroups() {
        let ids = manager.selected
        groupsPage(groups: { [feature] in Array(Set(feature.local.rules.flatMap { NovelGroups.split($0.group) })).sorted() }, create: { [feature] name in
            var next = feature.local.rules; for index in next.indices where ids.contains(next[index].id) { next[index].group = NovelGroups.replacing(next[index].group, old: "", new: name) }
            try await feature.saveRules(next)
        }, change: { [feature] old, name in
            var next = feature.local.rules; for index in next.indices where NovelGroups.split(next[index].group).contains(old) { next[index].group = NovelGroups.replacing(next[index].group, old: old, new: name) }
            try await feature.saveRules(next)
        })
    }
}

#endif
