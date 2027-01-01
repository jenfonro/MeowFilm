#if os(iOS)
import UIKit
import PhotosUI
import MeowUI

@MainActor
public final class NovelSettingsViewController: SettingsListViewController {
    public let feature: NovelFeature
    let tempRoot: URL
    public init(feature: NovelFeature, tempRoot: URL, themeProvider: any PageThemeProviding) { self.feature = feature; self.tempRoot = tempRoot; super.init(themeProvider: themeProvider); pageTitle = "小说设置" }
    public override func viewDidLoad() {
        super.viewDidLoad(); view.accessibilityIdentifier = "novel.settings"
        applySettingsRows()
        observeDistinct(feature.$local.map(\.preferences).eraseToAnyPublisher()) { [weak self] _ in self?.applySettingsRows() }
    }

    private func applySettingsRows() {
        let rows = ["书源管理", "替换净化", "搜索净化"].enumerated().map { index, title in
            SettingsListRow(id: ["sources", "rules", "clean"][index], title: title, accessory: .disclosure) { [weak self] in
                guard let self else { return }
                let page: UIViewController
                switch index {
                case 0: page = NovelSourcesViewController(feature: feature, tempRoot: tempRoot, themeProvider: themeProvider)
                case 1: page = NovelRulesViewController(feature: feature, tempRoot: tempRoot, themeProvider: themeProvider)
                default: page = NovelSearchPurifyViewController(feature: feature, tempRoot: tempRoot, themeProvider: themeProvider)
                }
                navigationController?.pushViewController(page, animated: true)
            }
        }
        applySections([SettingsListSection(id: "main", rows: rows + [
            SettingsListRow(id: "search-concurrency", title: "搜索并发",
                            accessory: .value(String(feature.preferences.searchConcurrency), disclosure: true)) { [weak self] in
                self?.editSearchConcurrency()
            },
            SettingsListRow(id: "auto-switch-source", title: "自动换源",
                            accessory: .toggle(isOn: feature.preferences.autoSwitchSource) { [weak self] enabled in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    var preferences = feature.preferences
                    preferences.autoSwitchSource = enabled
                    do { try await feature.savePreferences(preferences) } catch { enqueueError(error.localizedDescription) }
                }
            }),
            SettingsListRow(id: "auto-switch-concurrency", title: "自动换源并发",
                            accessory: .value(String(feature.preferences.autoSwitchConcurrency), disclosure: true), enabled: feature.preferences.autoSwitchSource) { [weak self] in
                self?.editAutoSwitchConcurrency()
            }
        ])])
    }

    private func editAutoSwitchConcurrency() {
        let input = ManagementDialog.input(placeholder: "自动换源并发")
        input.keyboardType = .numberPad
        input.text = String(feature.preferences.autoSwitchConcurrency)
        let dialog = ManagementDialog(title: "自动换源并发", action: "保存", themeProvider: themeProvider)
        dialog.addInput(input, title: "自动换源并发")
        dialog.submit = { [feature, weak input] in
            guard let raw = input?.text, let value = Int(raw), value > 0 else { throw NovelError.invalidInput("自动换源并发必须为正整数") }
            var preferences = feature.preferences
            preferences.autoSwitchConcurrency = value
            try await feature.savePreferences(preferences)
            return true
        }
        dialog.accepted = { [weak self] in self?.applySettingsRows() }
        presentPageModal(dialog)
    }

    private func editSearchConcurrency() {
        let input = ManagementDialog.input(placeholder: "搜索并发")
        input.keyboardType = .numberPad
        input.text = String(feature.preferences.searchConcurrency)
        let dialog = ManagementDialog(title: "搜索并发", action: "保存", themeProvider: themeProvider)
        dialog.addInput(input, title: "搜索并发")
        dialog.submit = { [feature, weak input] in
            guard let raw = input?.text, let value = Int(raw), value > 0 else {
                throw NovelError.invalidInput("搜索并发必须为正整数")
            }
            var preferences = feature.preferences
            preferences.searchConcurrency = value
            try await feature.savePreferences(preferences)
            return true
        }
        dialog.accepted = { [weak self] in self?.applySettingsRows() }
        presentPageModal(dialog)
    }
}
#endif
