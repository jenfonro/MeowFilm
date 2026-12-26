#if os(iOS)
import UIKit
import MeowRuntime
import MeowUI

@MainActor
final class FilmManualMatchEditor: SettingsFormViewController {
    override var usesFormCardSurface: Bool { false }
    private let owner: FilmPlaybackSettingsModel
    private let original: FilmManualMatch?
    private let id: String
    private var kind: String
    private var target: SettingsTextField!, name: SettingsTextField!, sourceKey: SettingsTextField!, detailID: SettingsTextField!, share: SettingsTextField!, password: SettingsTextField!, season: SettingsTextField!
    private var kindButton: UIButton!, targetMenuButton: UIButton!, sourceMenuButton: UIButton!, detailTypeButton: UIButton!, providerButton: UIButton!
    private var saveButton: SettingsActionButton!
    private var removeButton: SettingsActionButton?
    private var numericDetailID: Bool
    private var provider: FilmPanProvider?
    private var enabled: Bool
    private var autoDisable: Bool
    private var task: Task<Void, Never>?

    init(owner: FilmPlaybackSettingsModel, item: FilmManualMatch?, themeProvider: any PageThemeProviding) {
        self.owner = owner; original = item
        id = item?.id ?? UUID().uuidString.lowercased(); kind = item?.kind ?? "site"
        enabled = item?.enabled ?? true; autoDisable = item?.autoDisable ?? true
        numericDetailID = item?.value["detailId"]?.filmNumber != nil
        provider = item?.value["provider"]?.filmText.flatMap(FilmPanProvider.init(rawValue:))
        super.init(themeProvider: themeProvider)
        pageTitle = item == nil ? "添加人工匹配" : "编辑人工匹配"
    }

    override func viewDidLoad() {
        super.viewDidLoad(); view.accessibilityIdentifier = "film.manual.editor"
        targetMenuButton = addCapsuleMenuField(label: "从历史记录选择", value: "选择影片") {}
        targetMenuButton.accessibilityIdentifier = "film.manual.chooseTarget"
        targetMenuButton.setPageMenu { [weak self] in
            guard let self else { return nil }
            let choices = self.targetChoices()
            guard !choices.isEmpty else { return nil }
            return PageMenu(title: "影片", items: choices.map { choice in
                PageMenuItem(title: choice.title, isSelected: self.target.text == choice.targetID) { [weak self] in
                    guard let self else { return }
                    self.target.text = choice.targetID
                    self.name.text = choice.title
                    self.setMenuTitle(self.targetMenuButton, choice.title)
                }
            })
        }
        target = addCapsuleTextField(label: "影片身份", text: original?.targetID ?? "") { _ in }
        name = addCapsuleTextField(label: "名称", text: original?.name ?? "") { _ in }
        kindButton = addCapsuleMenuField(label: "类型", value: kindTitle) {}
        kindButton.accessibilityIdentifier = "film.manual.kind"
        kindButton.setPageMenu { [weak self] in
            guard let self else { return nil }
            return PageMenu(title: "类型", items: [
                PageMenuItem(title: "站点", isSelected: self.kind == "site") { [weak self] in
                    guard let self else { return }
                    self.kind = "site"
                    self.render()
                },
                PageMenuItem(title: "分享", isSelected: self.kind == "share") { [weak self] in
                    guard let self else { return }
                    self.kind = "share"
                    self.render()
                },
            ])
        }
        sourceMenuButton = addCapsuleMenuField(label: "站点选片", value: "选择站点详情") {}
        sourceMenuButton.accessibilityIdentifier = "film.manual.chooseSource"
        sourceMenuButton.setPageMenu { [weak self] in
            guard let self else { return nil }
            do {
                let choices = try self.siteChoices()
                guard !choices.isEmpty else { return nil }
                return PageMenu(title: "站点详情", items: choices.map { choice in
                    PageMenuItem(
                        title: choice.title,
                        isSelected: self.sourceKey.text == choice.sourceKey && self.detailID.text == choice.detailID
                    ) { [weak self] in
                        guard let self else { return }
                        self.sourceKey.text = choice.sourceKey
                        self.detailID.text = choice.detailID
                        self.numericDetailID = choice.isNumeric
                        self.setMenuTitle(self.sourceMenuButton, choice.title)
                        self.render()
                    }
                })
            } catch {
                self.enqueueError(error.localizedDescription)
                return nil
            }
        }
        sourceKey = addCapsuleTextField(label: "来源身份", text: original?.value["sourceKey"]?.filmText ?? "") { _ in }
        detailID = addCapsuleTextField(label: "站点详情 ID", text: original?.value["detailId"]?.filmScalar ?? "") { _ in }
        detailTypeButton = addCapsuleMenuField(label: "详情 ID 类型", value: detailTypeTitle) {}
        detailTypeButton.accessibilityIdentifier = "film.manual.detailType"
        detailTypeButton.setPageMenu { [weak self] in
            guard let self else { return nil }
            return PageMenu(title: "详情 ID 类型", items: [
                PageMenuItem(title: "文本", isSelected: !self.numericDetailID) { [weak self] in
                    guard let self else { return }
                    self.numericDetailID = false
                    self.render()
                },
                PageMenuItem(title: "数字", isSelected: self.numericDetailID) { [weak self] in
                    guard let self else { return }
                    self.numericDetailID = true
                    self.render()
                },
            ])
        }
        providerButton = addCapsuleMenuField(label: "网盘", value: provider?.title ?? "未选择") {}
        providerButton.accessibilityIdentifier = "film.manual.provider"
        providerButton.setPageMenu { [weak self] in
            guard let self else { return nil }
            return PageMenu(title: "网盘", items: FilmPanProvider.allCases.map { option in
                PageMenuItem(title: option.title, isSelected: self.provider == option) { [weak self] in
                    guard let self else { return }
                    self.provider = option
                    self.render()
                }
            })
        }
        share = addCapsuleTextField(label: "分享地址", text: original?.value["share"]?.filmObject?["url"]?.filmText ?? "") { _ in }
        password = addCapsuleTextField(label: "提取码", text: original?.value["share"]?.filmObject?["password"]?.filmText ?? "") { _ in }
        season = addCapsuleTextField(label: "季线索", text: original?.value["seasonHint"]?.filmScalar ?? "") { _ in }
        share.keyboardType = .URL; season.keyboardType = .numberPad
        addCapsuleToggleRow(label: "启用", isOn: enabled) { [weak self] in self?.enabled = $0 }
        addCapsuleToggleRow(label: "连续失败自动停用", isOn: autoDisable) { [weak self] in self?.autoDisable = $0 }
        saveButton = addPrimaryCapsuleButton(title: "保存", action: { [weak self] in self?.save() })
        if original != nil {
            let button = SettingsActionButton(title: "删除", style: .tintedDestructive, size: .compactCapsule, theme: theme) { [weak self] in
                self?.remove()
            }
            button.accessibilityIdentifier = "film.manual.remove"
            button.heightAnchor.constraint(equalToConstant: 42).isActive = true
            form.addSection(button)
            registerThemeable(button)
            removeButton = button
        }
        render()
    }
    private var kindTitle: String { kind == "site" ? "站点" : "分享" }
    private var detailTypeTitle: String { numericDetailID ? "数字" : "文本" }
    private func render() {
        guard isViewLoaded else { return }
        let isShare = kind == "share"
        sourceMenuButton.superview?.isHidden = isShare
        sourceKey.superview?.isHidden = isShare
        detailID.superview?.isHidden = isShare
        detailTypeButton.superview?.isHidden = isShare
        providerButton.superview?.isHidden = !isShare
        share.superview?.isHidden = !isShare
        password.superview?.isHidden = !isShare
        setMenuTitle(kindButton, kindTitle)
        setMenuTitle(detailTypeButton, detailTypeTitle)
        setMenuTitle(providerButton, provider?.title ?? "未选择")
    }
    private func setMenuTitle(_ button: UIButton, _ title: String) {
        var config = button.configuration
        config?.title = title
        config?.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attrs in
            var value = attrs
            value.font = .systemFont(ofSize: 15, weight: .regular)
            return value
        }
        button.configuration = config
    }
    private func targetChoices() -> [(title: String, targetID: String)] {
        var choices: [(title: String, targetID: String)] = []
        var identities = Set<Data>()
        if let snapshot = owner.playbackSnapshot?() {
            identities.insert(Data(snapshot.targetID.utf8))
            choices.append((snapshot.work.title, snapshot.targetID))
        }
        for item in owner.library?.historyTargets ?? [] where identities.insert(Data(item.targetID.utf8)).inserted {
            choices.append((item.title, item.targetID))
        }
        return choices
    }
    private func siteChoices() throws -> [(title: String, sourceKey: String, detailID: String, isNumeric: Bool)] {
        guard let snapshot = owner.playbackSnapshot?() else { return [] }
        return try snapshot.sourceMenu.options.filter { $0.kind == "site" }.map { row in
            guard let sourceKey = row.sourceKey, !sourceKey.isEmpty, let detailID = row.detailID else {
                throw FilmPlaybackError.invalidResponse
            }
            let isNumeric: Bool
            if case .number = detailID { isNumeric = true } else { isNumeric = false }
            return (row.displayTitle, sourceKey, detailID.display, isNumeric)
        }
    }

    private func item() throws -> FilmManualMatch {
        try FilmManualMatchDraft(
            id: id,
            kind: kind,
            targetID: target.text ?? "",
            name: name.text ?? "",
            sourceKey: sourceKey.text ?? "",
            detailID: detailID.text ?? "",
            numericDetailID: numericDetailID,
            provider: provider,
            shareURL: share.text ?? "",
            sharePassword: password.text ?? "",
            seasonText: season.text ?? "",
            enabled: enabled,
            autoDisable: autoDisable
        ).build(from: original)
    }

    private func save() {
        guard task == nil else { return }
        view.endEditing(true)
        do {
            let value = try item()
            let owner = self.owner
            performMutation {
                try await owner.saveManual(value)
            }
        } catch { enqueueError(error.localizedDescription) }
    }

    private func remove() {
        guard canPresentPageAlert else { return }
        presentPageConfirmation(title: "删除人工匹配", message: original?.name, confirmTitle: "确认", destructive: true) { [weak self] in
            guard let self, task == nil else { return }
            let owner = self.owner, id = self.id
            self.performMutation {
                try await owner.removeManual(id: id)
            }
        }
    }

    private func performMutation(operation: @escaping @MainActor () async throws -> Void) {
        saveButton.isBusy = true
        saveButton.isEnabled = false
        removeButton?.isEnabled = false
        task = Task { [weak self] in
            defer {
                if let self {
                    self.task = nil
                    self.saveButton.isBusy = false
                    self.saveButton.isEnabled = true
                    self.removeButton?.isEnabled = true
                    self.view.setNeedsLayout()
                }
            }
            do {
                try await operation()
                if let self, self.isPageActive, self.navigationController?.topViewController === self {
                    self.navigationController?.popViewController(animated: true)
                }
            } catch {
                self?.enqueueError(error.localizedDescription)
            }
        }
    }
}
#endif
