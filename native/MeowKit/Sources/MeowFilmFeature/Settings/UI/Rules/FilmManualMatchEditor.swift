#if os(iOS)
import UIKit
import MeowRuntime
import MeowDebug
import MeowUI

@MainActor
final class FilmManualMatchEditor: SettingsFormViewController {
    override var usesFormCardSurface: Bool { false }
    private let owner: FilmPlaybackSettingsModel
    private let original: FilmManualMatch?
    private let images: ArtworkImages?
    private let id: String
    private var kind: String
    private var selectedTargetTitle: String
    private var selectedTarget: FilmTargetMeta?
    private var target: SettingsTextField!, name: SettingsTextField!, sourceKey: SettingsTextField!, detailID: SettingsTextField!, share: SettingsTextField!, password: SettingsTextField!, season: SettingsTextField!
    private var kindButton: UIButton!, targetMenuButton: UIButton!, sourceMenuButton: UIButton!, detailTypeButton: UIButton!, providerButton: UIButton!
    private var saveButton: SettingsActionButton!
    private var removeButton: SettingsActionButton?
    private var numericDetailID: Bool
    private var provider: FilmPanProvider?
    private var enabled: Bool
    private var autoDisable: Bool
    private var task: Task<Void, Never>?

    init(owner: FilmPlaybackSettingsModel, item: FilmManualMatch?, prefilledTarget: FilmTargetMeta? = nil, images: ArtworkImages? = nil, themeProvider: any PageThemeProviding) {
        self.owner = owner; original = item; self.images = images
        id = item?.id ?? UUID().uuidString.lowercased(); kind = item?.kind ?? "site"
        selectedTarget = prefilledTarget
        selectedTargetTitle = prefilledTarget?.title ?? item?.value["title"]?.filmText ?? ""
        enabled = item?.enabled ?? true; autoDisable = item?.autoDisable ?? true
        numericDetailID = item?.value["detailId"]?.filmNumber != nil
        provider = item?.value["provider"]?.filmText.flatMap(FilmPanProvider.init(rawValue:))
        super.init(themeProvider: themeProvider)
        pageTitle = item == nil ? "添加人工匹配" : "编辑人工匹配"
    }

    override func viewDidLoad() {
        super.viewDidLoad(); view.accessibilityIdentifier = "film.manual.editor"
        targetMenuButton = addCapsuleMenuField(label: "影片目标", value: selectedTargetTitle.isEmpty ? "选择影片" : selectedTargetTitle) {}
        targetMenuButton.accessibilityIdentifier = "film.manual.chooseTarget"
        targetMenuButton.setPageMenu { [weak self] in
            guard let self else { return nil }
            return PageMenu(title: "影片", items: [PageMenuItem(title: self.selectedTargetTitle.isEmpty ? "选择影片" : self.selectedTargetTitle) { [weak self] in self?.openTargetSearch() }])
        }
        target = addCapsuleTextField(label: "影片目标", text: selectedTarget?.targetID ?? original?.targetID ?? "") { _ in }
        target.isUserInteractionEnabled = false
        target.superview?.isHidden = true
        name = addCapsuleTextField(label: "名称", text: original?.name ?? selectedTargetTitle) { _ in }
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
            return PageMenu(title: "站点", items: self.owner.libraryMeta.availableSources.map { source in
                PageMenuItem(title: source.name, isSelected: self.sourceKey.text == source.sourceKey) { [weak self] in
                    guard let self else { return }
                    self.sourceKey.text = source.sourceKey
                    self.setMenuTitle(self.sourceMenuButton, source.name)
                    self.openSiteSearch(source)
                }
            })
        }
        sourceKey = addCapsuleTextField(label: "来源身份", text: original?.value["sourceKey"]?.filmText ?? "") { _ in }
        if let key = original?.value["sourceKey"]?.filmText { setMenuTitle(sourceMenuButton, owner.displaySourceName(for: key)) }
        sourceKey.superview?.isHidden = true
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
        share = addCapsuleTextField(label: "分享地址", text: original?.value["share"]?.filmObject?["url"]?.filmText ?? "") { [weak self] value in
            guard let self, let parsed = FilmShareLinkParser.parse(value) else { return }
            self.provider = parsed.provider
            self.share.text = parsed.canonicalURL
            self.password.text = parsed.password
            self.render()
        }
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

    override func pageDidBecomeVisible() {
        super.pageDidBecomeVisible()
        runPageTask(key: "film.manual.sources") { [weak self, owner] in
            try await owner.loadLibrary(area: .manual, force: true)
            self?.render()
        }
    }

    private var kindTitle: String { kind == "site" ? "站点" : "分享" }
    private var detailTypeTitle: String { numericDetailID ? "数字" : "文本" }
    private func render() {
        guard isViewLoaded else { return }
        let isShare = kind == "share"
        sourceMenuButton.superview?.isHidden = isShare
        sourceKey.superview?.isHidden = true
        detailID.superview?.isHidden = isShare
        detailTypeButton.superview?.isHidden = isShare
        providerButton.superview?.isHidden = !isShare
        share.superview?.isHidden = !isShare
        password.superview?.isHidden = !isShare
        setMenuTitle(kindButton, kindTitle)
        let currentSourceKey = sourceKey.text?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let sourceKey = currentSourceKey, !sourceKey.isEmpty { setMenuTitle(sourceMenuButton, owner.displaySourceName(for: sourceKey)) }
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
    private func openTargetSearch() {
        navigationController?.pushViewController(FilmTargetSearchSheet(owner: owner, images: images, onSelect: { [weak self] target in
            guard let self else { return }
            selectedTarget = target
            selectedTargetTitle = target.title
            self.target.text = target.targetID
            name.text = target.title
            setMenuTitle(targetMenuButton, target.title)
        }, themeProvider: themeProvider), animated: true)
    }

    private func openSiteSearch(_ source: FilmAvailableSourceItem, query: String? = nil) {
        navigationController?.pushViewController(FilmSiteSearchSheet(owner: owner, source: source, query: query ?? selectedTargetTitle, images: images, onSelect: { [weak self] result in
            guard let self else { return }
            sourceKey.text = result.sourceKey
            detailID.text = result.detailID.display
            numericDetailID = { if case .number = result.detailID { true } else { false } }()
            name.text = result.title
            render()
        }, themeProvider: themeProvider), animated: true)
    }

    private func item() throws -> FilmManualMatch {
        var built = try FilmManualMatchDraft(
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
        built.value["title"] = .string(selectedTargetTitle.isEmpty ? name.text ?? "" : selectedTargetTitle)
        return built
    }


    var debugKind: String { kind }
    var debugTargetTitle: String { selectedTargetTitle }
    var debugSourceName: String { owner.displaySourceName(for: sourceKey.text ?? "") }
    var debugHasTarget: Bool { !(target.text ?? "").isEmpty }
    func debugSave() { save() }
    func debugChooseTarget(_ id: String, title: String? = nil) {
        let meta = owner.libraryMeta.targets[id] ?? FilmTargetMeta(targetID: id, title: title ?? id.replacingOccurrences(of: "work:", with: ""), poster: "", kind: nil, year: nil, tmdbKind: nil, tmdbID: nil)
        selectedTarget = meta; selectedTargetTitle = meta.title; target.text = meta.targetID; name.text = meta.title
        setMenuTitle(targetMenuButton, meta.title)
    }
    func debugSearchTMDB(_ query: String) async throws -> [DebugJSONValue] {
        try await owner.searchTMDBTargets(query: query).map { .object(["targetId": .string($0.targetID), "title": .string($0.title), "kind": .string($0.kind), "tmdbId": .int($0.tmdbID)]) }
    }
    func debugSearchSite(sourceKey: String, query: String) async throws -> [DebugJSONValue] {
        try await owner.searchSiteDetails(sourceKey: sourceKey, query: query).items.map {
            .object(["detailId": .string($0.detailID.display), "title": .string($0.title), "remark": .string($0.remark), "poster": .string($0.poster)])
        }
    }
    func debugSet(_ field: String, _ value: String) {
        switch field {
        case "kind": kind = value
        case "name": name.text = value
        case "detailId": detailID.text = value
        case "shareUrl":
            share.text = value
            if let parsed = FilmShareLinkParser.parse(value) { provider = parsed.provider; share.text = parsed.canonicalURL; password.text = parsed.password }
        case "sourceKey": sourceKey.text = value
        case "provider": provider = FilmPanProvider(rawValue: value)
        case "sharePassword": password.text = value
        case "season": season.text = value
        default: return
        }
        render()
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
