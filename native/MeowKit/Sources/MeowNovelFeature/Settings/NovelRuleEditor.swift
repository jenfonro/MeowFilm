#if os(iOS)
import UIKit
import UniformTypeIdentifiers
import CoreImage
import MeowUI

@MainActor
final class NovelRuleEditor: SettingsFormViewController {
    private var rule: NovelRule
    private let feature: NovelFeature
    private var timeout: String
    private var savedRule: NovelRule
    private var savedTimeout: String
    private var saveButton: PageHeaderButton?
    init(rule: NovelRule, feature: NovelFeature, themeProvider: any PageThemeProviding) { self.rule = rule; savedRule = rule; self.feature = feature; timeout = String(rule.timeoutMillisecond); savedTimeout = String(rule.timeoutMillisecond); super.init(themeProvider: themeProvider); pageTitle = "替换规则编辑" }
    override func requestsBackConfirmationForNavigationPop() -> Bool { rule != savedRule || timeout != savedTimeout }
    override func requestBackConfirmationForNavigationPop() {
        presentPageConfirmation(title: "放弃未保存的修改？", confirmTitle: "放弃", cancelTitle: "继续编辑", destructive: true) { [weak self] in self?.navigationController?.popViewController(animated: true) }
    }
    override func viewDidLoad() {
        super.viewDidLoad(); view.accessibilityIdentifier = "novel.rule.editor"
        let save = PageHeaderButton(image: UIImage(systemName: "square.and.arrow.down")!, accessibilityLabel: "保存") { [weak self] in self?.save() }; save.accessibilityIdentifier = "novel.rule.save"
        saveButton = save
        pageHeader.setTrailing([save, PageHeaderButton(image: UIImage(systemName: "ellipsis")!, accessibilityLabel: "更多", pageMenu: PageMenu(items: [PageMenuItem(title: "复制规则") { [weak self] in self?.copy() }, PageMenuItem(title: "粘贴规则") { [weak self] in self?.paste() }]))])
        render()
    }
    override func applyTheme() { super.applyTheme(); if isViewLoaded { form.applyTheme(theme) } }
    private func text(_ label: String, _ key: WritableKeyPath<NovelRule, String>, rows: Int = 1, id: String) { form.text(label, value: rule[keyPath: key], rows: rows, id: "novel.rule.field." + id) { [weak self] in self?.rule[keyPath: key] = $0 } }
    private func render() {
        form.clear()
        text("替换规则名称（name）", \.name, id: "name"); text("分组（group）", \.group, id: "group")
        text("替换规则（pattern）", \.pattern, rows: 5, id: "pattern")
        form.addSection(ManagementFormView.check("使用正则表达式", value: rule.isRegex, round: true) { [weak self] in self?.rule.isRegex = $0 })
        text("替换为（replacement）", \.replacement, rows: 4, id: "replacement")
        form.addCheckRow([
            ManagementFormView.check("作用于标题", value: rule.scopeTitle, round: true) { [weak self] in self?.rule.scopeTitle = $0 },
            ManagementFormView.check("作用于正文", value: rule.scopeContent, round: true) { [weak self] in self?.rule.scopeContent = $0 },
        ])
        text("替换范围（scope）", \.scope, id: "scope"); text("排除范围（excludeScope）", \.excludeScope, id: "excludeScope")
        form.text("超时毫秒数（timeoutMillisecond）", value: timeout, id: "novel.rule.field.timeoutMillisecond") { [weak self] in self?.timeout = $0 }
        form.applyTheme(theme)
    }
    private func payload() throws -> NovelRule {
        guard !rule.pattern.isEmpty else { throw NovelError.invalidInput("替换规则不能为空") }
        guard let timeout = Int(timeout.trimmingCharacters(in: .whitespacesAndNewlines)), timeout > 0 else { throw NovelError.invalidInput("超时毫秒数无效") }
        var next = rule; next.timeoutMillisecond = timeout
        next.name = next.name.trimmingCharacters(in: .whitespacesAndNewlines); next.group = next.group.trimmingCharacters(in: .whitespacesAndNewlines)
        next.scope = next.scope.trimmingCharacters(in: .whitespacesAndNewlines); next.excludeScope = next.excludeScope.trimmingCharacters(in: .whitespacesAndNewlines)
        return next
    }
    private func save() {
        guard !hasActivePageTask(key: "save") else { return }; view.endEditing(true)
        do {
            let rule = try payload()
            saveButton?.isEnabled = false; saveButton?.isBusy = true
            runPageTask(key: "save", onFinally: { [weak self] in
                self?.saveButton?.isEnabled = true
                self?.saveButton?.isBusy = false
            }) { [weak self] in
                guard let self else { return }
                var next = feature.local.rules
                if let index = next.firstIndex(where: { $0.id == rule.id }) { next[index] = rule } else { next.append(rule) }
                try await feature.saveRules(next)
                self.savedRule = rule; self.savedTimeout = String(rule.timeoutMillisecond)
                navigationController?.popViewController(animated: true)
            }
        } catch { enqueueError(error.localizedDescription) }
    }
    private func copy() { do { UIPasteboard.general.string = try String(decoding: JSONEncoder().encode(payload()), as: UTF8.self) } catch { enqueueError(error.localizedDescription) } }
    private func paste() {
        do {
            guard var next = try NovelRuleImport.parse(UIPasteboard.general.string ?? "").first else { throw NovelError.invalidResponse }
            next.id = rule.id; next.order = rule.order; next.isEnabled = rule.isEnabled; rule = next; timeout = String(next.timeoutMillisecond); render()
        }
        catch { enqueueError("剪贴板内容格式不对") }
    }
}
#endif
