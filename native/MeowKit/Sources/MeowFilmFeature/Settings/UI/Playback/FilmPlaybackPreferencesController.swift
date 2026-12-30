#if os(iOS)
import UIKit
import Combine
import MeowUI

/// Pure UIKit film playback preferences (`preferences`, `siteClean`, `autoPrepare`) built directly
/// on `SettingsListViewController` with native table reordering.
@MainActor
class FilmPlaybackPreferencesController: SettingsListViewController {
    enum Area { case preferences, siteClean, autoPrepare }
    private let owner: FilmPlaybackSettingsModel
    let area: Area
    private var saving: Task<Void, Never>?
    private let keywords = SettingsTextField()
    private var saveButton: PageHeaderTextButton?

    override var avoidsKeyboard: Bool { true }
    override var allowsRowReordering: Bool { area == .preferences }

    init(owner: FilmPlaybackSettingsModel, area: Area, themeProvider: any PageThemeProviding) {
        self.owner = owner; self.area = area
        super.init(themeProvider: themeProvider)
        switch area {
        case .preferences: pageTitle = "偏好设置"
        case .siteClean: pageTitle = "站点净化设置"
        case .autoPrepare: pageTitle = "自动准备"
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        keywords.inputAppearance = .capsule
        table.accessibilityIdentifier = "film.preferences.list"
        if area != .siteClean {
            let button = PageHeaderTextButton(title: "保存") { [weak self] in self?.save() }
            saveButton = button
            pageHeader.setTrailing([button])
        }
        keywords.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            let values = (keywords.text ?? "").split(whereSeparator: { $0 == "," || $0 == "，" })
                .map { FilmPlaybackSettingsModel.trimInput(String($0)) }.filter { !$0.isEmpty }
            owner.edit { if self.area == .siteClean { $0.siteCleanKeywords = values } else { $0.keywords = values } }
        }, for: .editingChanged)
        keywords.addAction(UIAction { [weak self] _ in self?.update() }, for: .editingDidEnd)
        let changes = Publishers.Merge(
            owner.$draft.dropFirst().map { _ -> Void in }.eraseToAnyPublisher(),
            owner.$preferencesBusy.removeDuplicates().dropFirst().map { _ -> Void in }.eraseToAnyPublisher()
        ).eraseToAnyPublisher()
        observe(changes, whenVisible: true) { [weak self] in
            guard let self else { return }
            if !self.keywords.isFirstResponder { self.update() }
        }
        update()
    }

    override func pageDidBecomeActive() {
        load()
    }

    private func load() {
        guard owner.draft == nil else { update(); return }
        runPageTask(key: "load") { [weak self, owner] in
            try await owner.loadPreferences()
            self?.update()
        }
    }

    private func update() {
        guard isViewLoaded else { return }
        guard let draft = owner.draft else {
            saveButton?.isHidden = true
            applySections([SettingsListSection(id: "state", rows: [
                SettingsListRow(id: "film.preferences.state", title: owner.preferencesBusy ? "加载中" : "暂无设置", enabled: false),
            ])])
            return
        }
        saveButton?.isHidden = false
        saveButton?.isEnabled = !owner.preferencesBusy && saving == nil
        saveButton?.isBusy = saving != nil
        let keywordValue = (area == .siteClean ? draft.siteCleanKeywords : draft.keywords).joined(separator: ",")
        if !keywords.isFirstResponder, keywords.text != keywordValue {
            keywords.text = keywordValue
        }
        keywords.isEnabled = !owner.preferencesBusy

        switch area {
        case .preferences:
            applySections([
                SettingsListSection(
                    id: "dimensions",
                    title: "优先片源规则",
                    rows: draft.ruleOrder.map { item in
                        SettingsListRow(
                            id: "film.preferences.dimension.\(item.rawValue)",
                            title: item.title,
                            enabled: !owner.preferencesBusy,
                            canMove: !owner.preferencesBusy
                        )
                    }
                ),
                SettingsListSection(
                    id: "pans",
                    title: "网盘匹配规则",
                    rows: draft.panOrder.map { item in
                        SettingsListRow(
                            id: "film.preferences.pan.\(item.rawValue)",
                            title: item.title,
                            enabled: !owner.preferencesBusy,
                            canMove: !owner.preferencesBusy
                        )
                    }
                ),
                SettingsListSection(
                    id: "keywords",
                    title: "关键字匹配规则",
                    rows: [
                        SettingsListRow(
                            id: "film.preferences.keywords.row",
                            embeddedContent: keywords,
                            enabled: !owner.preferencesBusy
                        ),
                    ]
                ),
            ])
        case .siteClean:
            applySections([
                SettingsListSection(
                    id: "keywords",
                    title: "关键字匹配规则",
                    rows: [
                        SettingsListRow(
                            id: "film.preferences.keywords.row",
                            embeddedContent: keywords,
                            enabled: !owner.preferencesBusy
                        ),
                        restoreRow("恢复默认关键词", group: .siteClean),
                    ]
                ),
            ])
        case .autoPrepare:
            applySections([
                SettingsListSection(
                    id: "autoPrepare",
                    rows: [
                        SettingsListRow(
                            id: "film.preferences.auto-prepare",
                            title: "进入播放页自动准备",
                            accessory: .toggle(isOn: draft.iosAutoPrepare, enabled: !owner.preferencesBusy) { [weak owner] value in
                                owner?.edit { $0.iosAutoPrepare = value }
                            },
                            enabled: !owner.preferencesBusy
                        ),
                        restoreRow("恢复默认", group: .autoPrepare),
                    ]
                ),
            ])
        }
    }

    override func didMoveRow(from sourceIndexPath: IndexPath, to destinationIndexPath: IndexPath) {
        guard area == .preferences, sourceIndexPath.section == destinationIndexPath.section,
              let draft = owner.draft else { return }
        if sourceIndexPath.section == 0 {
            var order = draft.ruleOrder
            guard order.indices.contains(sourceIndexPath.row), order.indices.contains(destinationIndexPath.row) else { return }
            let moved = order.remove(at: sourceIndexPath.row)
            order.insert(moved, at: destinationIndexPath.row)
            owner.edit { $0.ruleOrder = order }
        } else if sourceIndexPath.section == 1 {
            var order = draft.panOrder
            guard order.indices.contains(sourceIndexPath.row), order.indices.contains(destinationIndexPath.row) else { return }
            let moved = order.remove(at: sourceIndexPath.row)
            order.insert(moved, at: destinationIndexPath.row)
            owner.edit { $0.panOrder = order }
        }
    }

    private func restoreRow(_ title: String, group: FilmPlaybackSettingsModel.Group) -> SettingsListRow {
        SettingsListRow(
            id: "film.preferences.restore.\(group)",
            title: title,
            enabled: !owner.preferencesBusy,
            action: { [weak self] in
                self?.view.endEditing(true)
                self?.owner.restoreDraft(group)
            }
        )
    }

    private func save() {
        guard saving == nil else { return }
        view.endEditing(true)
        let owner = self.owner
        saving = Task { [weak self] in
            defer { self?.saving = nil }
            do {
                try await owner.savePreferences()
                self?.enqueueNotice(title: "已保存")
            } catch is CancellationError {
            } catch {
                guard !FilmPlaybackError.isCancelled(error) else { return }
                self?.enqueueError(error.localizedDescription)
            }
        }
    }
}

/// Dedicated site-clean form route; keeping it separate prevents the preferences
/// list from carrying site-clean-only state or actions.
@MainActor
final class FilmSiteCleanSettingsViewController: SettingsFormViewController {
    override var usesFormCardSurface: Bool { false }
    private let owner: FilmPlaybackSettingsModel
    private var keywords: SettingsTextField!
    private var saving: Task<Void, Never>?
    private var inputSection: UIView?
    private var restoreButton: UIButton?
    private var saveButton: SettingsActionButton?
    private let loadingLabel = UILabel()
    private var loadFailed = false
    init(owner: FilmPlaybackSettingsModel, themeProvider: any PageThemeProviding) { self.owner = owner; super.init(themeProvider: themeProvider); pageTitle = "站点净化设置" }
    override func viewDidLoad() {
        super.viewDidLoad()
        keywords = addCapsuleTextField(label: "关键字匹配规则") { [weak self] value in self?.owner.edit { $0.siteCleanKeywords = value.split(whereSeparator: { $0 == "," || $0 == "，" }).map { FilmPlaybackSettingsModel.trimInput(String($0)) }.filter { !$0.isEmpty } } }
        inputSection = keywords.superview
        restoreButton = addCapsuleActionRow(title: "恢复默认关键词") { [weak self] in self?.owner.restoreDraft(.siteClean); self?.render() }
        saveButton = addPrimaryCapsuleButton(title: "保存") { [weak self] in self?.save() }
        loadingLabel.text = "加载中"
        loadingLabel.font = .preferredFont(forTextStyle: .body)
        loadingLabel.textAlignment = .center
        loadingLabel.isHidden = true
        registerMutedLabel(loadingLabel)
        form.addSection(loadingLabel)
        let changes = Publishers.Merge(
            owner.$draft.dropFirst().map { _ -> Void in }.eraseToAnyPublisher(),
            owner.$preferencesBusy.removeDuplicates().dropFirst().map { _ -> Void in }.eraseToAnyPublisher()
        ).eraseToAnyPublisher()
        observe(changes, whenVisible: true) { [weak self] in self?.render() }
        render()
    }
    override func pageDidBecomeActive() {
        guard owner.draft == nil else { render(); return }
        loadFailed = false
        render()
        runPageTask(key: "load", onFinally: { [weak self] in self?.render() }) { [weak self] in
            guard let self else { return }
            do { try await owner.loadPreferences(); loadFailed = false }
            catch { loadFailed = true; throw error }
        }
    }
    private func render() {
        guard isViewLoaded else { return }
        let loaded = owner.draft != nil
        inputSection?.isHidden = !loaded
        restoreButton?.isHidden = !loaded
        saveButton?.isHidden = !loaded
        saveButton?.superview?.isHidden = !loaded
        loadingLabel.text = owner.preferencesBusy ? "加载中" : (loadFailed ? "加载失败" : "暂无设置")
        loadingLabel.isHidden = loaded
        if let d = owner.draft, !keywords.isFirstResponder { keywords.text = d.siteCleanKeywords.joined(separator: ",") }
        keywords.isEnabled = loaded && !owner.preferencesBusy
        saveButton?.isEnabled = loaded && !owner.preferencesBusy && saving == nil
        saveButton?.isBusy = saving != nil
    }
    private func save() {
        guard saving == nil else { return }
        view.endEditing(true)
        saving = Task { [weak self] in
            guard let self else { return }
            defer { saving = nil; render() }
            do { try await owner.savePreferences(); enqueueNotice(title: "已保存") }
            catch is CancellationError {}
            catch { enqueueError(error.localizedDescription) }
        }
        render()
    }
}
#endif
