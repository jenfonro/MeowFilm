#if os(iOS)
import UIKit
import Combine
import MeowStorage
import MeowUI

@MainActor
final class NovelGroupsPage: SettingsListViewController {
    private let groups: () -> [String]
    private let canCreate: Bool
    private let create: (String) async throws -> Void
    private let change: (String, String?) async throws -> Void
    init(groups: @escaping () -> [String], canCreate: Bool, themeProvider: any PageThemeProviding, create: @escaping (String) async throws -> Void, change: @escaping (String, String?) async throws -> Void) {
        self.groups = groups; self.canCreate = canCreate; self.create = create; self.change = change
        super.init(themeProvider: themeProvider); pageTitle = "分组管理"
    }
    override func viewDidLoad() {
        super.viewDidLoad()
        let add = PageHeaderTextButton(title: "新增") { [weak self] in self?.edit(nil) }; add.isEnabled = canCreate; add.accessibilityLabel = "为所选项目新增分组"
        pageHeader.setTrailing([add]); render()
    }
    private func render() {
        let rows = groups().map { group in
            SettingsListRow(id: "novel.group.\(group)", title: group, accessory: .disclosure) { [weak self] in
                guard let self else { return }
                presentPageActionSheet(
                    title: group,
                    sourceView: view,
                    actions: [
                        PageAlertAction(title: "编辑", style: .default) { [weak self] in self?.edit(group) },
                        PageAlertAction(title: "删除分组", style: .destructive) { [weak self] in
                            guard let self else { return }
                            let dialog = ManagementDialog(title: "删除分组“\(group)”？", action: "删除", themeProvider: themeProvider)
                            dialog.submit = { [weak self] in guard let self else { return false }; defer { render() }; try await change(group, nil); return true }
                            presentPageModal(dialog)
                        },
                    ]
                )
            }
        }
        applySections([SettingsListSection(id: "main", rows: rows)])
    }
    private func edit(_ old: String?) {
        let dialog = ManagementDialog(title: old == nil ? "新增分组" : "编辑分组", action: "保存", themeProvider: themeProvider)
        let input = ManagementDialog.input(placeholder: "分组名称"); input.text = old
        dialog.addInput(input, title: "分组名称")
        dialog.submit = { [weak self] in
            guard let self else { return false }; let name = (input.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard NovelGroups.split(name).count == 1 else { throw NovelError.invalidRule(["请填写单个分组名称"]) }
            defer { render() }; try await (old == nil ? create(name) : change(old!, name)); return true
        }; presentPageModal(dialog)
    }
}

#endif
