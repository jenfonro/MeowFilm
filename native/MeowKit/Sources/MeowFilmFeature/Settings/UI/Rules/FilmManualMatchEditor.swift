#if os(iOS)
import UIKit
import MeowRuntime
import MeowUI

@MainActor
final class FilmManualMatchEditor: SettingsListViewController {
    private let owner: FilmPlaybackSettingsModel
    private let original: FilmManualMatch?
    private let id: String
    private var kind: String
    private lazy var target = filmTextField("影片身份", id: "film.manual.target", value: original?.targetID ?? "")
    private lazy var name = filmTextField("名称", id: "film.manual.name", value: original?.name ?? "")
    private lazy var sourceKey = filmTextField("来源身份", id: "film.manual.source",
        value: original?.value["sourceKey"]?.filmText ?? "")
    private lazy var detailID = filmTextField("站点详情 ID", id: "film.manual.detail",
        value: original?.value["detailId"]?.filmScalar ?? "")
    private lazy var share = filmTextField("分享地址", id: "film.manual.share",
        value: original?.value["share"]?.filmObject?["url"]?.filmText ?? "")
    private lazy var password = filmTextField("提取码", id: "film.manual.password",
        value: original?.value["share"]?.filmObject?["password"]?.filmText ?? "")
    private lazy var season = filmTextField("季线索", id: "film.manual.season",
        value: original?.value["seasonHint"]?.filmScalar ?? "")
    private lazy var saveButton = PageHeaderTextButton(title: "保存") { [weak self] in self?.save() }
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
        super.viewDidLoad()
        view.accessibilityIdentifier = "film.manual.editor"
        table.accessibilityIdentifier = "film.manual.form"
        pageHeader.setTrailing([saveButton])
        share.keyboardType = .URL; season.keyboardType = .numberPad
        update()
    }
    private func update() {
        guard isViewLoaded else { return }
        let editable = task == nil
        saveButton.isEnabled = editable
        func input(_ title: String, _ field: SettingsTextField) -> SettingsListSection {
            field.isEnabled = editable
            return SettingsListSection(id: field.accessibilityIdentifier!, title: title,
                rows: [SettingsListRow(id: field.accessibilityIdentifier! + ".row", embeddedContent: field)])
        }
        func action(_ id: String, _ title: String, _ detail: String? = nil, _ perform: @escaping () -> Void) -> SettingsListRow {
            SettingsListRow(id: id, title: title, detail: detail, enabled: editable, action: perform)
        }
        var sections = [SettingsListSection(id: "kind", rows: [action("film.manual.kind", "类型", kind == "site" ? "站点" : "分享") { [weak self] in self?.chooseKind() }]),
            input("影片身份", target), input("名称", name)]
        if owner.playbackSnapshot?() != nil || owner.library?.history.isEmpty == false {
            sections.append(SettingsListSection(id: "target-choice", rows: [action("film.manual.choose-target", "选择影片") { [weak self] in self?.chooseTarget() }]))
        }
        if kind == "site" {
            sections.append(input("来源身份", sourceKey))
            if owner.playbackSnapshot?()?.sourceMenu.options.contains(where: { $0.kind == "site" }) == true {
                sections.append(SettingsListSection(id: "source-choice", rows: [action("film.manual.choose-source", "选择站点详情") { [weak self] in self?.chooseSource() }]))
            }
            sections.append(input("站点详情 ID", detailID))
            sections.append(SettingsListSection(id: "detail-type", rows: [action("film.manual.detail-type", "详情 ID 类型", numericDetailID ? "数字" : "文本") { [weak self] in self?.chooseDetailType() }]))
        } else {
            sections.append(SettingsListSection(id: "provider", rows: [action("film.manual.provider", "网盘", provider?.title ?? "未选择") { [weak self] in self?.chooseProvider() }]))
            sections += [input("分享地址", share), input("提取码", password)]
        }
        sections.append(input("季线索", season))
        sections.append(SettingsListSection(id: "options", rows: [
            SettingsListRow(id: "film.manual.enabled", title: "启用", accessory: .toggle(isOn: enabled, enabled: editable) { [weak self] in self?.enabled = $0 }, enabled: editable),
            SettingsListRow(id: "film.manual.auto-disable", title: "连续失败自动停用", accessory: .toggle(isOn: autoDisable, enabled: editable) { [weak self] in self?.autoDisable = $0 }, enabled: editable),
        ]))
        if let original {
            sections.append(SettingsListSection(id: "existing", rows: [
                SettingsListRow(id: "film.manual.failures", title: "失败次数", detail: String(original.failureCount)),
                action("film.manual.remove", "删除") { [weak self] in self?.remove() },
            ]))
        }
        applySections(sections)
    }

    private func chooseKind() {
        choose("类型", choices: [("站点", { [weak self] in self?.kind = "site"; self?.update() }),
                                  ("分享", { [weak self] in self?.kind = "share"; self?.update() })])
    }
    private func chooseProvider() {
        choose("网盘", choices: FilmPanProvider.allCases.map { provider in
            (provider.title, { [weak self] in self?.provider = provider; self?.update() })
        })
    }
    private func chooseTarget() {
        var choices: [(String, () -> Void)] = []
        var identities = Set<Data>()
        if let snapshot = owner.playbackSnapshot?() {
            identities.insert(Data(snapshot.targetID.utf8))
            choices.append((snapshot.work.title, { [weak self] in
                self?.target.text = snapshot.targetID
                self?.name.text = snapshot.work.title
            }))
        }
        for item in owner.library?.history ?? [] where identities.insert(Data(item.targetID.utf8)).inserted {
            choices.append((item.title, { [weak self] in
                self?.target.text = item.targetID
                self?.name.text = item.title
            }))
        }
        choose("影片", choices: choices)
    }
    private func siteChoices() throws -> [(title: String, sourceKey: String, detailID: String, isNumeric: Bool)] {
        guard let snapshot = owner.playbackSnapshot?() else { return [] }
        return try snapshot.sourceMenu.options.filter { $0.kind == "site" }.map { row in
            let decoded = try RuntimeJSON.decode(Data(row.id.utf8))
            guard let tuple = decoded.filmArray, tuple.count == 2,
                  let sourceKey = tuple[0].filmText, !sourceKey.isEmpty,
                  let detailScalar = tuple[1].filmScalar, !detailScalar.isEmpty else { throw FilmPlaybackError.invalidResponse }
            return (row.displayTitle, sourceKey, detailScalar, tuple[1].filmNumber != nil)
        }
    }
    private func chooseSource() {
        do {
            choose("站点详情", choices: try siteChoices().map { choice in
            (choice.title, { [weak self] in
                self?.sourceKey.text = choice.sourceKey
                self?.detailID.text = choice.detailID
                self?.numericDetailID = choice.isNumeric
                self?.update()
            })
            })
        } catch { enqueueError(error.localizedDescription) }
    }
    private func chooseDetailType() {
        choose("详情 ID 类型", choices: [
            ("文本", { [weak self] in self?.numericDetailID = false; self?.update() }),
            ("数字", { [weak self] in self?.numericDetailID = true; self?.update() }),
        ])
    }
    private func choose(_ title: String, choices: [(String, () -> Void)]) {
        guard canPresentPageAlert, !choices.isEmpty else { return }
        presentPageActionSheet(
            title: title,
            sourceView: view,
            actions: choices.map { name, action in PageAlertAction(title: name, handler: action) }
        )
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
            performMutation(retry: { [weak self] in self?.save() }) {
                try await owner.saveManual(value)
            }
        } catch { enqueueError(error.localizedDescription) }
    }

    private func remove() {
        guard canPresentPageAlert else { return }
        presentPageConfirmation(title: "删除人工匹配", message: original?.name, confirmTitle: "确认", destructive: true) { [weak self] in
            guard let self, task == nil else { return }
            let owner = self.owner, id = self.id
            self.performMutation(retry: { [weak self] in self?.remove() }) {
                try await owner.removeManual(id: id)
            }
        }
    }

    private func performMutation(retry: @escaping @MainActor () -> Void,
                                 operation: @escaping @MainActor () async throws -> Void) {
        task = Task { [weak self] in
            defer { self?.task = nil; self?.update() }
            do {
                try await operation()
                if let self, self.isPageActive, self.navigationController?.topViewController === self {
                    self.navigationController?.popViewController(animated: true)
                }
            } catch {
                self?.enqueueError(error.localizedDescription, retry: retry)
            }
        }
        update()
    }
}
#endif
