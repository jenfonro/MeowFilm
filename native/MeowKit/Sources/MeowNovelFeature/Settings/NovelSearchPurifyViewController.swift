#if os(iOS)
import UIKit
import MeowUI

@MainActor
final class NovelSearchPurifyViewController: NovelManagementPage {
    private let automatic = CompactSettingsSwitch()
    private let label = UILabel()
    private let automaticBar = UIView()

    override func viewDidLoad() {
        super.viewDidLoad()
        pageTitle = "搜索净化"
        view.accessibilityIdentifier = "novel.clean"
        label.text = "首次打开失败自动换源"
        label.font = .systemFont(ofSize: 14)
        label.setContentHuggingPriority(.init(1), for: .horizontal)
        automaticBar.layer.cornerRadius = 21
        automaticBar.layer.cornerCurve = .continuous
        automaticBar.clipsToBounds = true
        automaticBar.translatesAutoresizingMaskIntoConstraints = false
        automaticBar.heightAnchor.constraint(equalToConstant: 42).isActive = true
        automaticBar.widthAnchor.constraint(greaterThanOrEqualToConstant: 190).isActive = true
        automaticBar.addSubview(label)
        automaticBar.addSubview(automatic)
        label.translatesAutoresizingMaskIntoConstraints = false
        automatic.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: automaticBar.leadingAnchor, constant: 14),
            label.centerYAnchor.constraint(equalTo: automaticBar.centerYAnchor),
            automatic.trailingAnchor.constraint(equalTo: automaticBar.trailingAnchor, constant: -8),
            automatic.centerYAnchor.constraint(equalTo: automaticBar.centerYAnchor)
        ])
        automatic.accessibilityLabel = label.text
        automatic.accessibilityIdentifier = "novel.clean.autoSwitchSource"
        automatic.changed = { [weak self] value in
            guard let self else { return }
            perform { [feature] in
                var preferences = feature.preferences
                preferences.autoSwitchSource = value
                try await feature.savePreferences(preferences)
            }
        }
        manager.configureToolbar(showsSearch: false, buttons: [], accessories: [automaticBar])
        manager.footerMore.isHidden = true
        manager.onDelete = { [weak self] in
            guard let self else { return }
            remove(manager.selected)
        }
        setManagementActions([PageHeaderTextButton(title: "新建") { [weak self] in self?.edit(nil) }])
        applyTheme()
        render()
    }

    override func applyTheme() {
        super.applyTheme()
        label.textColor = UIColor(theme.settings.ink)
        automatic.applyTheme(theme)
        automaticBar.backgroundColor = UIColor(theme.settings.surface)
    }

    override func render() {
        automatic.isOn = feature.preferences.autoSwitchSource
        let rules = feature.searchPurifyRules
        manager.setRows(rules.map { rule in
            .init(id: rule.id, title: rule.name.isEmpty ? rule.pattern : rule.name,
                  detail: rule.pattern + " → " + rule.replacement, enabled: rule.isEnabled,
                  edit: { [weak self] in self?.edit(rule) }, toggle: { [weak self] enabled in
                guard let self else { return }
                perform { [feature] in
                    var next = feature.searchPurifyRules
                    if let index = next.firstIndex(where: { $0.id == rule.id }) {
                        next[index].isEnabled = enabled
                        try await feature.saveSearchPurifyRules(next)
                    }
                }
            }, menu: PageMenu(items: [
                action("删除", destructive: true) { [weak self] in self?.remove([rule.id]) }
            ]))
        }, total: rules.count, validIDs: Set(rules.map(\.id)), emptyMessage: "暂无搜索净化规则")
    }

    private func remove(_ ids: Set<String>) {
        confirmDelete(ids.count) { [feature] in
            try await feature.saveSearchPurifyRules(feature.searchPurifyRules.filter { !ids.contains($0.id) })
        }
    }

    private func edit(_ rule: NovelSearchPurifyRule?) {
        let dialog = ManagementDialog(title: rule == nil ? "新建搜索净化" : "编辑搜索净化", action: "保存", themeProvider: themeProvider)
        func input(_ title: String, _ value: String?) -> UITextField {
            let field = ManagementDialog.input(placeholder: title)
            field.text = value
            dialog.addInput(field, title: title)
            return field
        }
        let name = input("名称", rule?.name)
        let pattern = input("匹配规则", rule?.pattern)
        let replacement = input("替换为", rule?.replacement)
        let regex = ManagementFormView.check("使用正则表达式", value: rule?.isRegex ?? true) { _ in }
        (regex as? any PageThemeable)?.applyTheme(theme)
        dialog.bodyStack.addArrangedSubview(regex)
        dialog.submit = { [feature] in
            var next = feature.searchPurifyRules
            var value = rule ?? NovelSearchPurifyRule()
            value.name = name.text ?? ""
            value.pattern = pattern.text ?? ""
            guard !value.pattern.isEmpty else { throw NovelError.invalidInput("匹配规则不能为空") }
            value.replacement = replacement.text ?? ""
            value.isRegex = regex.isSelected
            if let index = next.firstIndex(where: { $0.id == value.id }) { next[index] = value }
            else { value.order = (next.map(\.order).max() ?? -1) + 1; next.append(value) }
            try await feature.saveSearchPurifyRules(next)
            return true
        }
        presentPageModal(dialog)
    }
}
#endif
