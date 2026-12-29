#if os(iOS)
import UIKit
import Combine
import MeowStorage
import MeowUI

@MainActor
class NovelManagementPage: ManagementPageViewController {
    let feature: NovelFeature
    let tempRoot: URL
    private var webOwner = UUID()
    init(feature: NovelFeature, tempRoot: URL, themeProvider: any PageThemeProviding) { self.feature = feature; self.tempRoot = tempRoot; super.init(themeProvider: themeProvider) }
    override func pageDidBecomeVisible() { feature.web.setActive(true, owner: webOwner, installationIDs: Set(feature.sources.map(\.id))) }
    override func pageDidBecomeHidden() { guard !isCoveredByOwnedNovelWeb(feature) else { return }; feature.web.setActive(false, owner: webOwner); webOwner = UUID() }
    override func viewDidLoad() {
        super.viewDidLoad()
        observeDistinct(feature.$sources.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }
        observeDistinct(feature.$local.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }
    }
    func render() {}
    func perform(_ operation: @escaping @MainActor () async throws -> Void) {
        guard !hasActivePageTask(key: "action"), isPageActive else { return }
        let owner = webOwner
        runPageTask(key: "action", onFinally: { [weak self] in
            self?.render()
        }) {
            try await NovelWebBroker.$currentOwner.withValue(owner, operation: operation)
        }
    }
    func action(_ title: String, destructive: Bool = false, selected: Bool = false, body: @escaping @MainActor () -> Void) -> PageMenuItem {
        PageMenuItem(title: title, isSelected: selected, isDestructive: destructive, action: body)
    }
    func confirmDelete(_ count: Int, operation: @escaping @MainActor () async throws -> Void) {
        guard count > 0 else { return }
        let dialog = ManagementDialog(title: "删除所选 \(count) 项？", action: "删除", themeProvider: themeProvider)
        dialog.submit = { try await operation(); return true }; presentPageModal(dialog)
    }
    func addressDialog(label: String, placeholder: String, load: @escaping (String) async throws -> Void, completed: @escaping () -> Void) {
        let dialog = ManagementDialog(title: "网络导入", themeProvider: themeProvider)
        let input = ManagementDialog.input(placeholder: placeholder); input.keyboardType = .URL
        input.autocorrectionType = .no; input.autocapitalizationType = .none; input.accessibilityIdentifier = "management.import.url"
        dialog.addInput(input, title: label)
        dialog.submit = { let url = (input.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines); guard !url.isEmpty else { throw NovelError.invalidRule(["请输入\(placeholder)"]) }; try await load(url); return true }
        dialog.accepted = completed; presentPageModal(dialog)
    }
    func groupsPage(groups: @escaping () -> [String], create: @escaping (String) async throws -> Void, change: @escaping (String, String?) async throws -> Void) {
        let page = NovelGroupsPage(groups: groups, canCreate: !manager.selected.isEmpty, themeProvider: themeProvider, create: create, change: change)
        navigationController?.pushViewController(page, animated: true)
    }
}

#endif
