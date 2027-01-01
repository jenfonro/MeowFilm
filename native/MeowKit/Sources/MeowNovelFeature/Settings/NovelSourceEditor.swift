#if os(iOS)
import UIKit
import MeowUI

@MainActor
final class NovelSourceEditor: SettingsFormViewController {
    private let feature: NovelFeature
    private var source: NovelSource?
    private var draft: NovelSourceDraft
    private let tempRoot: URL
    private let controls = UIStackView(), controlsScroll = UIScrollView(), divider = UIView()
    private lazy var tabs = PageUnderlineTabsView(fontSize: 14, indicatorTone: .accent, indicatorBottomInset: 0, defaultSpacing: 28, allowsHorizontalScrolling: true, contentInsetX: 16) { [weak self] index in
        guard let self, activeTab != index else { return }
        view.endEditing(true); activeTab = index; render()
    }
    private let panel = UIView()
    private let typeLabel = UILabel(), typeButton = UIButton(type: .system)
    private var optionChecks: [UIButton] = []
    private lazy var saveButton = PageHeaderTextButton(title: "保存") { [weak self] in self?.save() }
    private var formSaveButton: UIButton?
    private var activeTab = 0
    init(source: NovelSource?, protocol: NovelSourceProtocol, definition: String?, feature: NovelFeature, tempRoot: URL, themeProvider: any PageThemeProviding) throws {
        self.source = source; self.feature = feature; self.tempRoot = tempRoot; draft = try NovelSourceDraft(protocol: `protocol`, definition: definition)
        super.init(themeProvider: themeProvider); pageTitle = "编辑\(`protocol`.title)"
    }
    override var formHeader: UIView? { panel }
    override var mergesHeaderIntoFormCard: Bool { true }
    override func requestsBackConfirmationForNavigationPop() -> Bool { draft.hasChanges }
    override func shouldBeginInteractiveBack(at point: CGPoint, in view: UIView) -> Bool {
        point.x <= 28 || super.shouldBeginInteractiveBack(at: point, in: view)
    }
    override func requestBackConfirmationForNavigationPop() {
        presentPageConfirmation(title: "放弃未保存的修改？", confirmTitle: "放弃", cancelTitle: "继续编辑", destructive: true) { [weak self] in self?.navigationController?.popViewController(animated: true) }
    }
    override func viewDidLoad() {
        super.viewDidLoad(); view.accessibilityIdentifier = "novel.source.editor"
        saveButton.accessibilityIdentifier = "novel.source.save"
        let more = PageHeaderButton(image: PageIcon.image(.more, size: 18), accessibilityLabel: "更多", pageMenu: PageMenu(items: [
            PageMenuItem(title: "复制书源") { [weak self] in self?.copy() }, PageMenuItem(title: "导出书源") { [weak self] in self?.export() }]))
        pageHeader.setTrailing([saveButton, more])
        controls.alignment = .center; controls.spacing = 10; controls.distribution = .fill
        typeLabel.text = "类型"; typeLabel.adjustsFontForContentSizeCategory = true; controls.addArrangedSubview(typeLabel)
        let names = ["文本", "音频", "图片", "文件"]
        let current: Int
        do { current = Int(try draft.text(.init(path: "bookSourceType", label: ""))) ?? 0 }
        catch { enqueueError(error.localizedDescription); return }
        var style = UIButton.Configuration.plain(); style.title = names.indices.contains(current) ? names[current] : "文本"; style.image = PageIcon.image(.down, size: 12)
        style.imagePlacement = .trailing; style.imagePadding = 4
        style.background.strokeWidth = 0.5; style.cornerStyle = .capsule
        style.contentInsets = .init(top: 5, leading: 7, bottom: 5, trailing: 7)
        typeButton.configuration = style; typeButton.titleLabel?.adjustsFontForContentSizeCategory = true; typeButton.accessibilityLabel = "内容类型"
        for item in [typeLabel, typeButton] {
            item.setContentCompressionResistancePriority(.required, for: .horizontal)
            item.setContentCompressionResistancePriority(.required, for: .vertical)
        }
        typeButton.setPageMenu { [weak self] in
            guard let self else { return nil }
            let selected: Int
            do { selected = Int(try draft.text(.init(path: "bookSourceType", label: ""))) ?? 0 }
            catch { enqueueError(error.localizedDescription); return nil }
            return PageMenu(items: names.enumerated().map { index, title in
                PageMenuItem(title: title, id: "type.\(index)", isSelected: selected == index) { [weak self] in
                    do { try self?.draft.set(.init(path: "bookSourceType", label: "内容类型", kind: .number), String(index)) }
                    catch { self?.enqueueError(error.localizedDescription) }
                    self?.typeButton.configuration?.title = title
                }
            })
        }
        controls.addArrangedSubview(typeButton)
        for (key, label) in [("enabled", "启用"), ("enabledExplore", "发现"), ("enabledSearch", "搜索"), ("enabledCookieJar", "CookieJar")] {
            let checked: Bool
            do { checked = try draft.bool(key) } catch { enqueueError(error.localizedDescription); return }
            let check = ManagementFormView.check(label, value: checked) { [weak self] value in
                do { try self?.draft.setBool(key, value) } catch { self?.enqueueError(error.localizedDescription) }
            }
            check.setContentHuggingPriority(.required, for: .horizontal)
            check.setContentCompressionResistancePriority(.required, for: .horizontal)
            optionChecks.append(check)
            controls.addArrangedSubview(check)
        }
        controlsScroll.showsHorizontalScrollIndicator = false; controlsScroll.showsVerticalScrollIndicator = false
        controlsScroll.alwaysBounceHorizontal = false; controlsScroll.contentInsetAdjustmentBehavior = .never
        controlsScroll.addSubview(controls); controls.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([controls.leadingAnchor.constraint(equalTo: controlsScroll.contentLayoutGuide.leadingAnchor, constant: 12), controls.trailingAnchor.constraint(equalTo: controlsScroll.contentLayoutGuide.trailingAnchor, constant: -12), controls.topAnchor.constraint(equalTo: controlsScroll.contentLayoutGuide.topAnchor), controls.bottomAnchor.constraint(equalTo: controlsScroll.contentLayoutGuide.bottomAnchor), controls.heightAnchor.constraint(equalTo: controlsScroll.frameLayoutGuide.heightAnchor)])
        registerInteractiveBackExclusion(tabs); registerInteractiveBackExclusion(controlsScroll)
        tabs.usesSettingsPalette = true
        let titles: [String]
        do { titles = draft.tabs.map(\.title) + ((try draft.extensionFields).isEmpty ? [] : ["扩展字段"]) }
        catch { enqueueError(error.localizedDescription); return }
        tabs.titles = titles
        tabs.itemAccessibilityIdentifiers = titles.indices.map { "novel.source.tab.\($0)" }
        for child in [controlsScroll, divider, tabs] {
            panel.addSubview(child); child.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                child.leadingAnchor.constraint(equalTo: panel.leadingAnchor),
                child.trailingAnchor.constraint(equalTo: panel.trailingAnchor)
            ])
        }
        NSLayoutConstraint.activate([
            controls.topAnchor.constraint(equalTo: panel.topAnchor),
            controlsScroll.heightAnchor.constraint(equalToConstant: 46),
            divider.topAnchor.constraint(equalTo: controlsScroll.bottomAnchor),
            divider.heightAnchor.constraint(equalToConstant: 0.5),
            tabs.topAnchor.constraint(equalTo: divider.bottomAnchor),
            tabs.heightAnchor.constraint(equalToConstant: 42),
            tabs.bottomAnchor.constraint(equalTo: panel.bottomAnchor)
        ])
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (editor: NovelSourceEditor, _: UITraitCollection) in editor.updateFonts() }
        updateFonts(); render(); applyTheme()
    }
    override func viewIsAppearing(_ animated: Bool) {
        super.viewIsAppearing(animated); updateFonts()
    }
    private func updateFonts() {
        let font = UIFontMetrics.default.scaledFont(for: .systemFont(ofSize: 13), compatibleWith: traitCollection)
        typeLabel.font = font
        typeButton.configuration?.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
            var attributes = attributes; attributes.font = font; return attributes
        }
    }
    override func applyTheme() {
        super.applyTheme()
        guard isViewLoaded else { return }
        let settings = theme.settings
        panel.backgroundColor = .clear; typeLabel.textColor = UIColor(settings.muted)
        typeButton.configuration?.baseForegroundColor = UIColor(settings.ink)
        typeButton.configuration?.background.backgroundColor = UIColor(settings.input)
        for check in optionChecks { (check as? any PageThemeable)?.applyTheme(theme) }
        divider.backgroundColor = UIColor(settings.border)
        typeButton.configuration?.background.strokeColor = UIColor(settings.border)
        tabs.applyTheme(theme)
        form.applyTheme(theme)
    }
    private func render() {
        form.clear()
        tabs.setPosition(CGFloat(activeTab))
        do {
            let fields = activeTab < draft.tabs.count ? draft.tabs[activeTab].fields : (try draft.extensionFields)
            for field in fields {
                if field.kind == .bool {
                    let button = ManagementFormView.check(field.label, value: try draft.text(field) == "true") { [weak self] value in
                        self?.edit(field, text: value ? "true" : "false")
                    }
                    form.addSection(button)
                } else {
                    form.text(field.label, value: try draft.text(field), rows: field.rows, id: "novel.source.field.\(field.path)",
                              isRequiredTitle: ["bookSourceUrl", "bookSourceName"].contains(field.path)) { [weak self] value in
                        self?.edit(field, text: value)
                    }
                }
            }
            let button = addPrimaryCapsuleButton(title: "保存") { [weak self] in self?.save() }
            button.accessibilityIdentifier = "novel.source.form.save"
            formSaveButton = button
        } catch { enqueueError(error.localizedDescription) }
        form.setContentOffset(.zero, animated: false)
        form.applyTheme(theme)
    }
    private func edit(_ field: NovelSourceField, text: String) {
        do { try draft.set(field, text) }
        catch { enqueueError(error.localizedDescription) }
    }
    private func save() {
        guard !hasActivePageTask(key: "save") else { return }; view.endEditing(true)
        do {
            let definition = try draft.definition(); saveButton.isEnabled = false; saveButton.isBusy = true
            formSaveButton?.isEnabled = false
            runPageTask(key: "save", onFinally: { [weak self] in
                self?.saveButton.isEnabled = true
                self?.saveButton.isBusy = false
                self?.formSaveButton?.isEnabled = true
            }) { [weak self] in
                guard let self else { return }
                if let source { self.source = try await feature.sourcesConfig.save(source, definition: definition) }
                else {
                    let receipt = try await feature.sourcesConfig.importSources(text: definition)
                    guard receipt.failures.isEmpty, let item = receipt.sources.first else { throw NovelError.importFailures(receipt.failures.map { $0.code }) }
                    source = item
                }
                try await feature.refreshSources(); source = feature.sources.first { $0.id == self.source?.id }; try self.draft.markSaved(definition: definition)
                enqueueNotice(title: "书源已保存")
            }
        } catch { enqueueError(error.localizedDescription) }
    }
    private func copy() { do { UIPasteboard.general.string = try draft.definition() } catch { enqueueError(error.localizedDescription) } }
    private func export() {
        do {
            try presentNovelExport(draft.definition(), name: "book-source.json", tempRoot: tempRoot)
        } catch { enqueueError(error.localizedDescription) }
    }
}
#endif
