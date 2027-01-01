#if os(iOS)
import UIKit
import Combine
import MeowUI
import Foundation

@MainActor
final class FilmRuleTestView: NSObject, UITextViewDelegate, PageThemeable {
    let input = SettingsTextView()
    let query = SettingsTextField()
    let inputSection: SettingsInputSection
    let querySection: SettingsInputSection
    var change: (() -> Void)?

    init(group: FilmRuleGroup) {
        inputSection = SettingsInputSection(title: "测试文本", input: input)
        querySection = SettingsInputSection(title: "查询词", input: query)
        super.init()
        input.accessibilityLabel = "测试文本"; input.accessibilityIdentifier = "film.rule.test.input"
        query.accessibilityLabel = "查询词"; query.accessibilityIdentifier = "film.rule.test.query"
        input.inputAppearance = .underline; query.inputAppearance = .underline
        input.font = .preferredFont(forTextStyle: .body)
        query.font = .preferredFont(forTextStyle: .body)
        input.adjustsFontForContentSizeCategory = true; query.adjustsFontForContentSizeCategory = true
        input.autocorrectionType = .no; query.autocorrectionType = .no
        input.autocapitalizationType = .none; query.autocapitalizationType = .none
        input.smartQuotesType = .no; query.smartQuotesType = .no
        input.smartDashesType = .no; query.smartDashesType = .no
        input.heightAnchor.constraint(greaterThanOrEqualToConstant: 160).isActive = true
        query.isHidden = group != .search; querySection.isHidden = query.isHidden
        input.delegate = self
        query.addAction(UIAction { [weak self] _ in self?.change?() }, for: .editingChanged)
    }
    func textViewDidChange(_ textView: UITextView) { change?() }
    func applyTheme(_ theme: PageTheme) {
        inputSection.applyTheme(theme); querySection.applyTheme(theme)
    }
}

@MainActor
private final class FilmRuleEditorCell: UITableViewCell {
    var editor: FilmRuleEditorView?
    var index: Int?
    override func prepareForReuse() {
        super.prepareForReuse()
        editor?.removeFromSuperview()
        editor = nil
        index = nil
    }
}

@MainActor
final class FilmRulePageViewController: PageViewController {
    let owner: FilmRulesDraft
    let group: FilmRuleGroup
    let testFields: FilmRuleTestView
    private struct Row: Equatable {
        let index: Int
        let rule: FilmMatchRule
    }
    private let cards = UITableView(frame: .zero, style: .plain)
    private var projection = IndexedDiffableProjection<Int, Int, Row>()
    private lazy var dataSource = UITableViewDiffableDataSource<Int, Int>(tableView: cards) { [weak self] table, path, index in
        guard let self, renderedRules.indices.contains(index),
              let cell = table.dequeueReusableCell(withIdentifier: "rule", for: path) as? FilmRuleEditorCell else { return nil }
        cell.editor?.removeFromSuperview()
        cell.backgroundColor = .clear; cell.selectionStyle = .none
        let editor = FilmRuleEditorView(rule: renderedRules[index], group: group, index: index, theme: theme)
        cell.index = index; cell.editor = editor
        cell.contentView.addSubview(editor)
        editor.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            editor.topAnchor.constraint(equalTo: cell.contentView.topAnchor, constant: 6),
            editor.bottomAnchor.constraint(equalTo: cell.contentView.bottomAnchor, constant: -6),
            editor.leadingAnchor.constraint(equalTo: cell.contentView.leadingAnchor, constant: 16),
            editor.trailingAnchor.constraint(equalTo: cell.contentView.trailingAnchor, constant: -16)
        ])
        editor.change = { [weak self, weak cell, weak editor] rule in
            guard let self, !owner.busy, !writing, let editor, cell?.editor === editor else { return }
            cancelTest(); owner.edit(group, index: index, rule: rule)
            renderedRules = owner.rules(group)
            _ = projection.update(section: 0, items: rows, id: \.index)
        }
        editor.delete = { [weak self, weak cell, weak editor] in
            guard let self, !owner.busy, !writing, let editor, cell?.editor === editor else { return }
            cancelTest(); owner.delete(group, index: index); render()
        }
        editor.setEnabled(owner.draft != nil && !owner.busy && !writing)
        editor.showResult(testing ? .init(text: "测试中") : results[index], theme: theme)
        return cell
    }
    private var rows: [Row] { renderedRules.enumerated().map { Row(index: $0.offset, rule: $0.element) } }
    private var results: [Int: FilmRuleCardResult] = [:]
    private var cells: [FilmRuleEditorCell] { cards.visibleCells.compactMap { $0 as? FilmRuleEditorCell } }
    private var editors: [FilmRuleEditorView] { cells.compactMap(\.editor) }
    private let actions = UIStackView()
    private let actionLine = SettingsDividerView()
    private let loading = UILabel()
    private var actionHeights: [NSLayoutConstraint] = []
    private(set) var writing = false
    private var writingButton: WritingButton?
    private(set) var testing = false
    private(set) var result: FilmRuleResult?
    private var renderedRules: [FilmMatchRule] = []
    private var testWork: Task<Void, Never>?
    private var pendingTest: (request: FilmRuleRequest, rules: [FilmMatchRule])?
    private lazy var saveButton = PageHeaderTextButton(title: "保存") { [weak self] in self?.save() }
    private lazy var inlineSaveButton: SettingsActionButton = {
        let button = SettingsActionButton(title: "保存", style: .primary, size: .compactCapsule, theme: theme) { [weak self] in
            self?.save()
        }
        button.accessibilityIdentifier = "film.rules.save.inline"
        button.heightAnchor.constraint(equalToConstant: 42).isActive = true
        return button
    }()
    private lazy var addButton = SettingsActionButton(title: "添加规则", image: PageIcon.image(.plus, size: 14), style: .plain, size: .inlinePlain) { [weak self] in
        guard let self, !owner.busy, !writing else { return }
        cancelTest(); owner.add(group); render()
    }
    private lazy var restoreButton = SettingsActionButton(title: "恢复默认", style: .plain, size: .inlinePlain) { [weak self] in
        self?.presentPageConfirmation(title: "恢复默认规则？", confirmTitle: "确认", destructive: true) { [weak self] in
            self?.restore()
        }
    }
    private lazy var testButton = SettingsActionButton(title: "测试", style: .plain, size: .inlinePlain) { [weak self] in
        guard let self else { return }
        if testing { cancelTest() } else { runTest() }
    }
    private enum WritingButton { case save, restore }

    init(owner: FilmRulesDraft, group: FilmRuleGroup, themeProvider: any PageThemeProviding) {
        self.owner = owner; self.group = group
        testFields = FilmRuleTestView(group: group)
        super.init(themeProvider: themeProvider); pageTitle = group.title
    }
    override func viewDidLoad() {
        super.viewDidLoad()
        view.accessibilityIdentifier = "film.rules.\(group.rawValue)"
        saveButton.accessibilityIdentifier = "film.rules.save"
        addButton.accessibilityIdentifier = "film.rules.\(group.rawValue).add"
        restoreButton.accessibilityIdentifier = "film.rules.restore"
        testButton.accessibilityIdentifier = "film.rules.test"
        actions.accessibilityIdentifier = "film.rules.actions"
        actions.isLayoutMarginsRelativeArrangement = true
        actions.layoutMargins = .init(top: 8, left: SettingsVisualMetrics.cardHorizontalInset,
                                      bottom: 8, right: SettingsVisualMetrics.cardHorizontalInset)
        cards.backgroundColor = .clear
        cards.keyboardDismissMode = .interactive
        cards.separatorStyle = .none
        cards.rowHeight = UITableView.automaticDimension
        cards.estimatedRowHeight = 240
        cards.register(FilmRuleEditorCell.self, forCellReuseIdentifier: "rule")
        loading.text = "加载中"; loading.font = .systemFont(ofSize: 15)
        loading.textAlignment = .center
        cards.backgroundView = loading
        let footer = UIView(frame: CGRect(x: 0, y: 0, width: 300, height: 60))
        footer.addSubview(inlineSaveButton)
        inlineSaveButton.translatesAutoresizingMaskIntoConstraints = false
        cards.tableFooterView = footer
        for section in [cards, actions] as [UIView] {
            view.addSubview(section); section.translatesAutoresizingMaskIntoConstraints = false
        }
        NSLayoutConstraint.activate([
            inlineSaveButton.leadingAnchor.constraint(equalTo: footer.leadingAnchor, constant: 16),
            inlineSaveButton.trailingAnchor.constraint(equalTo: footer.trailingAnchor, constant: -16),
            inlineSaveButton.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
            cards.topAnchor.constraint(equalTo: contentTopAnchor),
            cards.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            cards.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
            cards.bottomAnchor.constraint(equalTo: actions.topAnchor),
            actions.leadingAnchor.constraint(equalTo: cards.leadingAnchor),
            actions.trailingAnchor.constraint(equalTo: cards.trailingAnchor),
            actions.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor)
        ])
        testFields.change = { [weak self] in self?.cancelTest() }
        actions.axis = .horizontal; actions.spacing = 12; actions.distribution = .fillEqually
        for button in [addButton, restoreButton, testButton] {
            button.titleLabel?.numberOfLines = 0
            button.titleLabel?.lineBreakMode = .byCharWrapping
            button.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            actions.addArrangedSubview(button)
        }
        actions.addSubview(actionLine); actionLine.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            actionLine.topAnchor.constraint(equalTo: actions.topAnchor),
            actionLine.leadingAnchor.constraint(equalTo: actions.leadingAnchor),
            actionLine.trailingAnchor.constraint(equalTo: actions.trailingAnchor),
        ])
        actionHeights = [addButton, restoreButton, testButton].map {
            let height = $0.heightAnchor.constraint(greaterThanOrEqualToConstant: 44)
            height.isActive = true
            return height
        }
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) {
            (page: FilmRulePageViewController, _: UITraitCollection) in page.updateActionLayout()
        }
        observeDistinct(owner.$busy.eraseToAnyPublisher(), immediateOnMain: false, whenVisible: true) { [weak self] _ in self?.render() }
        observeDistinct(owner.$draft.eraseToAnyPublisher(), immediateOnMain: false, whenVisible: true) { [weak self] _ in self?.render() }
        let editing = NotificationCenter.default.publisher(for: UITextField.textDidBeginEditingNotification)
            .merge(with: NotificationCenter.default.publisher(for: UITextView.textDidBeginEditingNotification))
            .merge(with: NotificationCenter.default.publisher(for: UIResponder.keyboardDidChangeFrameNotification))
            .eraseToAnyPublisher()
        observe(editing, whenVisible: true) { [weak self] _ in self?.scrollFocusedField() }
        pageHeader.setTrailing([saveButton])
        updateActionLayout(); render(); applyTheme()
    }
    override func pageDidBecomeActive() {
        Task { [weak self, owner] in
            do { try await owner.load(); self?.render() }
            catch { if !PageViewController.isCancellationError(error) { self?.enqueueError(error.localizedDescription) } }
        }
    }
    override func pageDidBecomeVisible() { render(); startPendingTest() }
    override func pageApplicationDidBecomeActive() { startPendingTest() }
    override func pageDidFinishAppearing() { super.pageDidFinishAppearing(); startPendingTest() }
    override func applyTheme() {
        super.applyTheme()
        guard isViewLoaded else { return }
        for item in [testFields, actionLine, addButton, restoreButton, testButton, inlineSaveButton] as [any PageThemeable] {
            item.applyTheme(theme)
        }
        loading.textColor = .secondaryLabel
        for editor in editors { editor.applyTheme(theme) }
        actions.backgroundColor = UIColor(theme.settings.surface)
        updateControls()
    }
    func render() {
        guard isViewLoaded else { return }
        let rules = owner.rules(group)
        if renderedRules != rules {
            cancelTest()
            renderedRules = rules
            dataSource.applyIfNeeded(projection.update(section: 0, items: rows, id: \.index))
        }
        loading.isHidden = owner.draft != nil
        updateControls()
    }
    private func updateControls() {
        let hasDraft = owner.draft != nil
        saveButton.isHidden = !hasDraft
        inlineSaveButton.isHidden = !hasDraft
        actions.isHidden = !hasDraft
        let enabled = owner.draft != nil && !owner.busy && !writing
        let saving = writing && writingButton == .save
        for editor in editors { editor.setEnabled(enabled) }
        saveButton.isEnabled = owner.draft != nil && !owner.busy && !writing
        saveButton.isBusy = saving
        inlineSaveButton.isEnabled = saveButton.isEnabled
        inlineSaveButton.isBusy = saving
        restoreButton.isBusy = writing && writingButton == .restore
        addButton.isEnabled = enabled; restoreButton.isEnabled = enabled
        testButton.isEnabled = testing || enabled
        testButton.setButtonTitle(testing ? "取消" : "测试")
        testButton.accessibilityLabel = testing ? "取消测试" : "测试"
    }
    private func updateActionLayout() {
        let largeType = traitCollection.preferredContentSizeCategory.isAccessibilityCategory
        actions.axis = largeType ? .vertical : .horizontal
        actions.distribution = largeType ? .fillEqually : .fillProportionally
        for (button, height) in zip([addButton, restoreButton, testButton], actionHeights) {
            button.titleLabel?.adjustsFontForContentSizeCategory = true
            height.constant = max(44, (button.titleLabel?.font.lineHeight ?? 20) + 16)
        }
    }
    private func scrollFocusedField() {
        let fields: [UIView] = editors.flatMap { [$0.pattern as UIView] + [$0.replacement, $0.flags].compactMap { $0 } }
        guard let field = fields.first(where: \.isFirstResponder) else { return }
        cards.scrollRectToVisible(field.convert(field.bounds, to: cards).insetBy(dx: 0, dy: -12), animated: true)
    }
    func save() {
        guard isPageActive, !owner.busy, !writing else { return }
        cancelTest()
        view.endEditing(true); writing = true; writingButton = .save; render()
        Task { [weak self, owner, group] in
            do {
                try await owner.save(group)
                guard let self else { return }
                writing = false; writingButton = nil; render()
                if isPageVisible { enqueueNotice(title: "已保存") }
            } catch {
                guard let self else { return }
                writing = false; writingButton = nil; render()
                if isPageActive { if !PageViewController.isCancellationError(error) { enqueueError(error.localizedDescription) } }
            }
        }
    }

    func debugSave() async throws {
        guard isPageActive, !owner.busy, !writing else { return }
        cancelTest()
        view.endEditing(true); writing = true; writingButton = .save; render()
        defer { writing = false; writingButton = nil; render() }
        try await owner.save(group)
    }

    func debugAddRule(pattern: String, replace: String, flags: String) async throws {
        guard isPageActive, !owner.busy, !writing else { return }
        if owner.draft == nil { try await owner.load() }
        cancelTest(); owner.add(group)
        let idx = max(0, owner.rules(group).count - 1)
        owner.edit(group, index: idx, rule: FilmMatchRule(pattern: pattern, replace: replace, flags: flags))
        render()
        try await debugSave()
    }

    func debugRestoreDefaults() async throws {
        guard isPageActive, !owner.busy, !writing else { return }
        if owner.draft == nil { try await owner.load() }
        cancelTest()
        view.endEditing(true); writing = true; writingButton = .restore; render()
        defer { writing = false; writingButton = nil; render() }
        try await owner.restore(group)
    }

    private var testRequest: FilmRuleRequest {
        .init(section: group.section, text: testFields.input.text ?? "",
              query: group == .search ? testFields.query.text : nil)
    }
    func runTest() {
        guard canPresentPageAlert, owner.draft != nil, !owner.busy, !writing else { return }
        cancelTest()
        let dialog = ManagementDialog(title: "测试", action: "测试", themeProvider: themeProvider)
        dialog.addBodyView(testFields.inputSection)
        if group == .search { dialog.addBodyView(testFields.querySection) }
        var submitted: (request: FilmRuleRequest, rules: [FilmMatchRule])?
        dialog.submit = { [weak self] in
            guard let self, isPageActive, owner.draft != nil, !owner.busy, !writing else { return false }
            submitted = (testRequest, owner.rules(group))
            return true
        }
        dialog.accepted = { [weak self] in
            guard let self, let value = submitted else { return }
            submitted = nil
            guard self.isPageActive else { return }
            self.pendingTest = value
            self.startPendingTest()
        }
        presentPageModal(dialog)
    }
    private func startPendingTest() {
        guard let value = pendingTest, testWork == nil, isPageActive, isPageVisible, canPresentPageAlert else { return }
        pendingTest = nil
        guard owner.draft != nil, !owner.busy, !writing, testRequest == value.request, owner.rules(group) == value.rules else { cancelTest(); return }
        let request = value.request, rules = value.rules
        testing = true
        for editor in editors { editor.showResult(.init(text: "测试中"), theme: theme) }
        updateControls()
        testWork = Task { [weak self, service = owner.service, group] in
            defer {
                self?.testWork = nil
                self?.startPendingTest()
            }
            do {
                let value = try await service.process(request, group: group, rules: rules)
                guard let self, self.isPageActive, self.isPageVisible, self.testing,
                      self.testRequest == request, self.owner.rules(group) == rules else { return }
                let results = try FilmRuleCardResult.values(value, group: group, count: rules.count)
                self.result = value; self.testing = false
                self.results = Dictionary(uniqueKeysWithValues: results.enumerated().map { ($0.offset, $0.element) })
                for cell in self.cells {
                    if let index = cell.index { cell.editor?.showResult(self.results[index], theme: self.theme) }
                }
                self.updateControls(); self.scrollFocusedField()
            } catch {
                guard let self, self.testing, self.testRequest == request, self.owner.rules(group) == rules else { return }
                self.cancelTest()
                if !PageViewController.isCancellationError(error) { self.enqueueError(error.localizedDescription) }
            }
        }
    }
    func cancelTest() {
        pendingTest = nil
        testing = false; result = nil; results.removeAll()
        for editor in editors { editor.showResult(nil, theme: theme) }
        if isViewLoaded { updateControls() }
    }

    private func restore() {
        guard isPageActive, !owner.busy, !writing else { return }
        cancelTest()
        view.endEditing(true); writing = true; writingButton = .restore; render()
        runPageTask(
            key: "restore",
            onFinally: { [weak self] in
                guard let self else { return }
                self.writing = false
                self.writingButton = nil
                self.render()
            }
        ) { [owner, group] in
            try await owner.restore(group)
        }
    }
    override func pageDidBecomeHidden() { cancelTest() }
    override func pageDidBecomeInactive() { cancelTest(); writing = false; writingButton = nil; if isViewLoaded { updateControls() } }
}
#endif

#if os(iOS)

/// Projects the Node preview onto the submitted rule order, without executing rules.
struct FilmRuleCardResult: Equatable {
    let text: String
    var failed = false

    static func values(_ result: FilmRuleResult, group: FilmRuleGroup,
                       count: Int) throws -> [FilmRuleCardResult] {
        guard result.section == group.section else { throw FilmRuleServiceError.invalidResponse }
        if group.isClean {
            guard result.previews.count == count else { throw FilmRuleServiceError.invalidResponse }
            return result.previews.enumerated().map { index, preview in
                .init(text: preview.isEmpty ? "空结果" : preview,
                      failed: result.errors.contains { $0.group == group.rawValue && $0.ruleIndex == index + 1 })
            }
        }
        if let matched = result.matchedRuleIndex {
            guard result.matched, matched > 0, matched <= count else {
                throw FilmRuleServiceError.invalidResponse
            }
        } else if result.matched {
            throw FilmRuleServiceError.invalidResponse
        }
        return (0..<count).map { index in
            let position = index + 1
            if result.inputText.isEmpty || result.matchedRuleIndex.map({ position > $0 }) == true {
                return .init(text: "未执行")
            }
            if let error = result.errors.first(where: { $0.group == group.rawValue && $0.ruleIndex == position }) {
                return .init(text: error.text, failed: true)
            }
            guard result.matchedRuleIndex == position else { return .init(text: "未命中") }
            if group == .season {
                if let s = result.season, s > 0 {
                    return .init(text: "提取季度：第\(s)季")
                }
                return .init(text: "季度解析失败", failed: true)
            }
            if let rewritten = result.rewrittenText {
                return rewritten.isEmpty ? .init(text: "空结果（改写失败）", failed: true)
                    : .init(text: rewritten)
            }
            let output = result.processedText.isEmpty ? "空结果" : result.processedText
            return .init(text: output + "（无改写）")
        }
    }
}
#endif

#if os(iOS)

/// One rule's fields stay together inside the page, including at accessibility sizes.
@MainActor
final class FilmRuleEditorView: UIStackView, PageThemeable {
    private(set) var pattern: SettingsTextView!
    private(set) var replacement: SettingsTextField?
    private(set) var flags: SettingsTextField?
    private(set) var deleteButton: SettingsActionButton!
    let resultLabel = UILabel()
    private let title = UILabel()
    private let titleRow = UIStackView()
    private let matchingFields = UIStackView()
    private let background = SettingsRowBackgroundView(first: true, last: true)
    private var inputSections: [SettingsInputSection] = []
    private var flagsWidth: NSLayoutConstraint?
    private var deleteHeight: NSLayoutConstraint?
    private var cardResult: FilmRuleCardResult?
    var change: ((FilmMatchRule) -> Void)?
    var delete: (() -> Void)?

    init(rule: FilmMatchRule, group: FilmRuleGroup, index: Int, theme: PageTheme) {
        let id = "film.rules.\(group.rawValue).\(index)"
        super.init(frame: .zero)
        accessibilityIdentifier = id
        axis = .vertical; spacing = 12
        isLayoutMarginsRelativeArrangement = true
        layoutMargins = .init(top: 12, left: 20, bottom: 16, right: 20)
        insertSubview(background, at: 0)
        background.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            background.topAnchor.constraint(equalTo: topAnchor),
            background.bottomAnchor.constraint(equalTo: bottomAnchor),
            background.leadingAnchor.constraint(equalTo: leadingAnchor),
            background.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
        title.text = "规则 \(index + 1)"
        for label in [title, resultLabel] {
            label.font = .preferredFont(forTextStyle: .subheadline)
            label.adjustsFontForContentSizeCategory = true
            label.numberOfLines = 0
            label.setContentCompressionResistancePriority(.required, for: .vertical)
        }
        title.setContentCompressionResistancePriority(.required, for: .horizontal)
        resultLabel.lineBreakMode = .byCharWrapping
        resultLabel.accessibilityIdentifier = id + ".result"
        resultLabel.isHidden = true
        titleRow.axis = .horizontal; titleRow.alignment = .firstBaseline; titleRow.spacing = 12
        titleRow.addArrangedSubview(title); titleRow.addArrangedSubview(resultLabel)
        let remove = SettingsActionButton(title: "删除", style: .plainDestructive, size: .inlinePlain, theme: theme) { [weak self] in
            self?.delete?()
        }
        deleteButton = remove
        remove.titleLabel?.adjustsFontForContentSizeCategory = true
        remove.accessibilityLabel = "删除规则 \(index + 1)"
        remove.accessibilityIdentifier = id + ".delete"
        deleteHeight = remove.heightAnchor.constraint(greaterThanOrEqualToConstant: 44)
        deleteHeight?.isActive = true
        let heading = UIView()
        heading.addSubview(titleRow); titleRow.translatesAutoresizingMaskIntoConstraints = false
        heading.addSubview(remove); remove.translatesAutoresizingMaskIntoConstraints = false
        // Pin the delete hit region; only the title's first line follows its baseline.
        let contentBottom = heading.bottomAnchor.constraint(equalTo: titleRow.bottomAnchor)
        contentBottom.priority = .defaultLow
        NSLayoutConstraint.activate([
            remove.topAnchor.constraint(equalTo: heading.topAnchor),
            remove.trailingAnchor.constraint(equalTo: heading.trailingAnchor),
            titleRow.leadingAnchor.constraint(equalTo: heading.leadingAnchor),
            titleRow.trailingAnchor.constraint(equalTo: remove.leadingAnchor, constant: -12),
            title.firstBaselineAnchor.constraint(equalTo: remove.firstBaselineAnchor),
            heading.bottomAnchor.constraint(greaterThanOrEqualTo: titleRow.bottomAnchor),
            heading.bottomAnchor.constraint(greaterThanOrEqualTo: remove.bottomAnchor),
            contentBottom,
        ])
        addArrangedSubview(heading)

        let patternView = SettingsTextView()
        patternView.configureMinimumRows(4, minimumHeight: max(92, 4 * 19.5 + 18))
        patternView.text = rule.pattern
        patternView.inputAppearance = .underline
        patternView.autocorrectionType = .no
        patternView.autocapitalizationType = .none
        patternView.smartQuotesType = .no
        patternView.smartDashesType = .no
        patternView.adjustsFontForContentSizeCategory = true
        patternView.backgroundColor = .clear
        patternView.textContainer.lineFragmentPadding = 0
        patternView.accessibilityIdentifier = id + ".pattern"
        patternView.accessibilityLabel = "pattern"
        patternView.onTextChanged = { [weak self] _ in self?.changed() }
        pattern = patternView
        let patternSection = makeInputSection(title: "pattern", input: patternView)
        addArrangedSubview(patternSection)

        if !group.isClean {
            let replaceField = makeTextField(value: rule.replace, title: "replace", id: id + ".replace")
            let flagsField = makeTextField(value: rule.flags, title: "flags", id: id + ".flags")
            replacement = replaceField
            flags = flagsField
            let replaceSection = makeInputSection(title: "replace", input: replaceField)
            let flagsSection = makeInputSection(title: "flags", input: flagsField)
            matchingFields.axis = .horizontal; matchingFields.alignment = .fill; matchingFields.spacing = 12
            matchingFields.addArrangedSubview(replaceSection); matchingFields.addArrangedSubview(flagsSection)
            flagsWidth = flagsSection.widthAnchor.constraint(equalToConstant: 76)
            addArrangedSubview(matchingFields)
        }
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) {
            (editor: FilmRuleEditorView, _: UITraitCollection) in editor.updateFieldLayout()
        }
        updateFieldLayout(); applyTheme(theme)
    }
    required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func didMoveToWindow() { super.didMoveToWindow(); updateFieldLayout() }

    private func makeTextField(value: String, title: String, id: String) -> SettingsTextField {
        let field = SettingsTextField()
        field.text = value
        field.inputAppearance = .underline
        field.autocorrectionType = .no
        field.autocapitalizationType = .none
        field.smartQuotesType = .no
        field.smartDashesType = .no
        field.adjustsFontForContentSizeCategory = true
        field.setContentCompressionResistancePriority(.required, for: .vertical)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.accessibilityIdentifier = id
        field.accessibilityLabel = title
        field.addAction(UIAction { [weak self] _ in self?.changed() }, for: .editingChanged)
        return field
    }

    private func makeInputSection(title: String, input: UIView) -> SettingsInputSection {
        let section = SettingsInputSection(title: title, input: input)
        section.spacing = 8
        section.isLayoutMarginsRelativeArrangement = true
        section.layoutMargins = .zero
        inputSections.append(section)
        return section
    }

    private func updateFieldLayout() {
        let vertical = traitCollection.preferredContentSizeCategory.isAccessibilityCategory
        titleRow.axis = vertical ? .vertical : .horizontal
        titleRow.alignment = vertical ? .fill : .firstBaseline
        matchingFields.axis = vertical ? .vertical : .horizontal
        flagsWidth?.isActive = !vertical
        for label in [title, resultLabel] {
            label.font = .preferredFont(forTextStyle: .subheadline, compatibleWith: traitCollection)
        }
        deleteButton.titleLabel?.adjustsFontForContentSizeCategory = true
        deleteHeight?.constant = max(44, (deleteButton.titleLabel?.font.lineHeight ?? 20) + 12)
        let captionFont = UIFontMetrics.default.scaledFont(for: .systemFont(ofSize: 13), compatibleWith: traitCollection)
        for section in inputSections {
            section.titleLabel.font = captionFont
        }
        pattern.font = .preferredFont(forTextStyle: .body, compatibleWith: traitCollection)
        replacement?.font = .preferredFont(forTextStyle: .body, compatibleWith: traitCollection)
        flags?.font = .preferredFont(forTextStyle: .body, compatibleWith: traitCollection)
    }
    func applyTheme(_ theme: PageTheme) {
        background.applyTheme(theme)
        title.textColor = UIColor(theme.settings.ink)
        deleteButton.applyTheme(theme)
        for section in inputSections {
            section.applyTheme(theme)
        }
        resultLabel.textColor = UIColor(cardResult?.failed == true ? theme.settings.danger : theme.settings.ink)
    }
    func showResult(_ value: FilmRuleCardResult?, theme: PageTheme) {
        cardResult = value
        resultLabel.text = value.map { "测试结果：\($0.text)" }
        resultLabel.accessibilityLabel = resultLabel.text
        resultLabel.isHidden = value == nil
        resultLabel.textColor = UIColor(value?.failed == true ? theme.settings.danger : theme.settings.ink)
    }
    private func changed() {
        change?(.init(pattern: pattern.text, replace: replacement?.text ?? "", flags: flags?.text ?? ""))
    }
    func setEnabled(_ enabled: Bool) {
        if pattern.isEditable != enabled { pattern.isEditable = enabled }
        if replacement?.isEnabled != enabled { replacement?.isEnabled = enabled }
        if flags?.isEnabled != enabled { flags?.isEnabled = enabled }
        deleteButton.isEnabled = enabled
    }
}
#endif
