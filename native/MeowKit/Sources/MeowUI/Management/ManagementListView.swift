#if os(iOS)
import UIKit
import MeowDebug

@MainActor
public protocol DebugManagementPageConfigurable: DebugPageInspectable, DebugPageActionable where Self: ManagementPageViewController {
    var debugSettingsSpec: DebugSettingsPageSpec { get }
    var debugIsBusy: Bool { get }
    var debugErrorText: String? { get }
    func debugSettingsPayload(maxItems: Int) -> [String: DebugJSONValue]
    func debugHandleExtraAction(_ request: DebugActionRequest) async throws -> DebugJSONValue?
}

public extension DebugManagementPageConfigurable {
    var debugIsBusy: Bool { false }
    var debugErrorText: String? { nil }
    func debugSettingsPayload(maxItems: Int) -> [String: DebugJSONValue] {
        ["domain": .optional(debugSettingsSpec.domain), "section": .optional(debugSettingsSpec.section)]
    }
    func debugHandleExtraAction(_ request: DebugActionRequest) async throws -> DebugJSONValue? { nil }

    var debugPageStatus: DebugPageStatus {
        let spec = debugSettingsSpec
        return DebugPageStatus(target: spec.target, moduleId: spec.moduleId, route: spec.route,
                               title: pageTitle?.isEmpty == false ? pageTitle! : spec.fallbackTitle,
                               isBusy: debugIsBusy, isError: debugErrorText != nil, errorText: debugErrorText,
                               settingsDomain: spec.domain, settingsSection: spec.section)
    }

    func debugContent(maxItems: Int, includeRaw: Bool) -> DebugContentSnapshot {
        DebugContentSnapshot(target: debugSettingsSpec.target, kind: "settings", loading: debugIsBusy, error: debugErrorText,
                             rows: debugManagementRows(maxItems: maxItems), settings: .object(debugSettingsPayload(maxItems: maxItems)))
    }

    func debugPerformAction(_ request: DebugActionRequest) async throws -> DebugJSONValue {
        if let result = try await debugHandleExtraAction(request) { return result }
        if request.action == "list.item.invoke" { return try debugInvokeManagementRow(params: request.params) }
        throw DebugAPIError.invalidArgument("Unsupported action '\(request.action)' on \(type(of: self))")
    }
}

/// Shared base controller owning `ManagementListView` layout, theme propagation, and `--debug` row projection.
@MainActor
open class ManagementPageViewController: PageViewController {
    public let manager = ManagementListView()

    open override func viewDidLoad() {
        super.viewDidLoad()
        manager.interactiveBackOwner = self
        registerInteractiveBackExclusion(manager.search)
        view.addSubview(manager)
        manager.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            manager.topAnchor.constraint(equalTo: contentTopAnchor),
            manager.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            manager.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
            manager.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        manager.applyTheme(theme)
    }

    open override func applyTheme() {
        super.applyTheme()
        if isViewLoaded { manager.applyTheme(theme) }
    }

    public func setManagementActions(_ buttons: [UIButton]) {
        pageHeader.setTrailing(buttons)
    }

    public func debugManagementRows(maxItems: Int) -> [DebugContentRow] {
        manager.projectedRows.prefix(maxItems).enumerated().map { idx, row in
            var actions: [String] = []
            if row.showsToggle, row.controlsEnabled, row.toggleEnabled { actions.append("toggle") }
            if row.open != nil, row.controlsEnabled { actions.append("open") }
            else if row.edit != nil, row.controlsEnabled { actions.append("edit") }
            return DebugContentRow(
                index: idx,
                id: row.id,
                title: row.title,
                subtitle: row.detail.isEmpty ? nil : row.detail,
                state: row.showsToggle ? (row.enabled ? "on" : "off") : nil,
                actions: actions
            )
        }
    }

    public func debugInvokeManagementRow(params: [String: DebugJSONValue]) throws -> DebugJSONValue {
        let rows = manager.projectedRows
        let row: ManagementListView.Row
        if let id = params["id"]?.stringValue {
            guard let found = rows.first(where: { $0.id == id }) else {
                throw DebugAPIError.notFound("Management row not found: \(id)")
            }
            row = found
        } else if let idx = params["index"]?.intValue {
            guard rows.indices.contains(idx) else {
                throw DebugAPIError.invalidArgument("Row index \(idx) out of range (0..<\(rows.count))")
            }
            row = rows[idx]
        } else if let first = rows.first {
            row = first
        } else {
            throw DebugAPIError.invalidState("Management page has no rows")
        }
        guard row.controlsEnabled else {
            throw DebugAPIError.invalidState("Row '\(row.id)' is disabled")
        }
        let mode = (params["verb"] ?? params["action"])?.stringValue?.lowercased()
        switch mode {
        case "edit":
            guard let edit = row.edit else {
                throw DebugAPIError.invalidState("Row '\(row.id)' is not editable")
            }
            edit()
            return .object(["id": .string(row.id), "edited": .bool(true)])
        case "open":
            guard let open = row.open ?? row.edit else {
                throw DebugAPIError.invalidState("Row '\(row.id)' cannot be opened")
            }
            open()
            return .object(["id": .string(row.id), "invoked": .bool(true)])
        case "toggle":
            guard row.showsToggle, row.toggleEnabled else {
                throw DebugAPIError.invalidState("Row '\(row.id)' is not toggleable")
            }
            let next = !row.enabled
            row.toggle(next)
            return .object(["id": .string(row.id), "toggled": .bool(next)])
        case nil:
            if let open = row.open {
                open()
                return .object(["id": .string(row.id), "invoked": .bool(true)])
            }
            if let edit = row.edit {
                edit()
                return .object(["id": .string(row.id), "edited": .bool(true)])
            }
            if row.showsToggle && row.toggleEnabled {
                let next = !row.enabled
                row.toggle(next)
                return .object(["id": .string(row.id), "toggled": .bool(next)])
            }
            throw DebugAPIError.invalidState("Row '\(row.id)' is not actionable")
        default:
            throw DebugAPIError.invalidArgument("Unsupported management row verb '\(mode ?? "")'")
        }
    }
}

/// The list chrome shared by native settings managers, backed by `UITableViewDiffableDataSource`,
/// native `UISearchTextField`, and unified `SettingsSwitch`.
@MainActor
public final class ManagementListView: UIView, UITableViewDelegate, PageThemeable {
    weak var interactiveBackOwner: PageViewController?
    public struct Row {
        public let id: String, title: String, detail: String
        public let enabled: Bool, failed: Bool, controlsEnabled: Bool, toggleEnabled: Bool
        public let showsSelection: Bool, showsToggle: Bool
        public let selectionEnabled: Bool, canMove: Bool
        public let edit: (() -> Void)?, open: (() -> Void)?, toggle: (Bool) -> Void
        public let menu: PageMenu
        public struct StatusBadge: Equatable { public let status: SettingsStatusBadge.Status; public let text: String; public init(status: SettingsStatusBadge.Status, text: String) { self.status = status; self.text = text } }
        public let statusBadges: [StatusBadge]
        public init(id: String, title: String, detail: String = "", enabled: Bool, failed: Bool = false,
                    controlsEnabled: Bool = true, toggleEnabled: Bool = true,
                    showsSelection: Bool = true, showsToggle: Bool = true,
                    edit: (() -> Void)? = nil, open: (() -> Void)? = nil,
                    toggle: @escaping (Bool) -> Void, menu: PageMenu,
                    statusBadges: [StatusBadge] = [],
                    selectionEnabled: Bool = true, canMove: Bool = false,
                    move: ((Int, Int) -> Void)? = nil) {
            self.id = id; self.title = title; self.detail = detail; self.enabled = enabled
            self.failed = failed; self.controlsEnabled = controlsEnabled
            self.toggleEnabled = toggleEnabled; self.showsSelection = showsSelection
            self.showsToggle = showsToggle
            self.edit = edit; self.open = open; self.toggle = toggle; self.menu = menu
            self.statusBadges = statusBadges; self.selectionEnabled = selectionEnabled
            self.canMove = canMove; self.move = move
        }

        public let move: ((Int, Int) -> Void)?

        struct DisplaySignature: Equatable {
            let title: String
            let detail: String
            let enabled: Bool
            let failed: Bool
            let controlsEnabled: Bool
            let toggleEnabled: Bool
            let showsSelection: Bool
            let showsToggle: Bool
            let selectionEnabled: Bool
            let canMove: Bool
            let hasEdit: Bool
            let hasOpen: Bool
            let menuItems: [String]
            let statusBadges: [StatusBadge]
        }

        @MainActor var displaySignature: DisplaySignature {
            DisplaySignature(
                title: title,
                detail: detail,
                enabled: enabled,
                failed: failed,
                controlsEnabled: controlsEnabled,
                toggleEnabled: toggleEnabled,
                showsSelection: showsSelection,
                showsToggle: showsToggle,
                selectionEnabled: selectionEnabled,
                canMove: canMove,
                hasEdit: edit != nil,
                hasOpen: open != nil,
                menuItems: menu.signature,
                statusBadges: statusBadges
            )
        }
    }

    public let search = PageSearchCapsuleField(identifier: "management.search")
    public let tools = UIStackView()
    private var toolButtons: [UIButton] = []
    public let footerMore = UIButton(type: .system)
    public let deleteButton = UIButton(type: .system)
    public var onSearch: ((String) -> Void)?
    public var onDelete: (() -> Void)?
    public private(set) var selected: Set<String> = []
    public var onSelection: (() -> Void)?
    public var footerMoreNeedsSelection = true {
        didSet { updateCount() }
    }
    let table = UITableView(frame: .zero, style: .plain)
    private var dataSource: DataSource!
    private let toolbar = UIStackView()
    private let toolbarSpacer = UIView()
    private lazy var listTop = table.topAnchor.constraint(equalTo: toolbar.bottomAnchor, constant: 10)
    private let footer = UIStackView(), count = UIButton(type: .custom), inverse = UIButton(type: .system)
    private let batchActions = UIStackView()
    private lazy var footerHeight = footer.heightAnchor.constraint(equalToConstant: 52)
    private let empty = UILabel(), emptyContainer = UIView()
    private var projection = IndexedDiffableProjection<Int, String, Row>()
    fileprivate var projectedRows: [Row] { projection.items }
    private var total = 0
    private var currentTheme: PageTheme?
    private var resolvedTheme: PageTheme {
        currentTheme ?? PageTheme(dark: traitCollection.userInterfaceStyle == .dark)
    }

    private final class DataSource: UITableViewDiffableDataSource<Int, String> {
        weak var owner: ManagementListView?

        override func tableView(_ tableView: UITableView, canEditRowAt indexPath: IndexPath) -> Bool {
            owner?.tableView(tableView, canEditRowAt: indexPath) ?? false
        }

        override func tableView(_ tableView: UITableView, canMoveRowAt indexPath: IndexPath) -> Bool {
            owner?.tableView(tableView, canMoveRowAt: indexPath) ?? false
        }

        override func tableView(_ tableView: UITableView, moveRowAt sourceIndexPath: IndexPath,
                                to destinationIndexPath: IndexPath) {
            owner?.tableView(tableView, moveRowAt: sourceIndexPath, to: destinationIndexPath)
        }
    }

    public override init(frame: CGRect) {
        super.init(frame: frame)
        for child in [search, toolbarSpacer, tools] { toolbar.addArrangedSubview(child) }
        toolbarSpacer.isHidden = true
        toolbar.alignment = .center; toolbar.spacing = 8
        search.placeholder = "搜索"
        search.setContentHuggingPriority(.defaultLow, for: .horizontal)
        search.onTextChanged = { [weak self] text in self?.onSearch?(text) }
        tools.axis = .horizontal; tools.spacing = 8; tools.isHidden = true

        table.register(ManagementRowCell.self, forCellReuseIdentifier: ManagementRowCell.reuseIdentifier)
        table.delegate = self
        table.allowsSelectionDuringEditing = true
        table.separatorStyle = .singleLine
        table.layer.cornerRadius = 22
        table.clipsToBounds = true
        table.rowHeight = UITableView.automaticDimension
        table.estimatedRowHeight = 64
        table.keyboardDismissMode = .onDrag
        table.accessibilityIdentifier = "management.list"
        table.contentInsetAdjustmentBehavior = .never

        dataSource = DataSource(tableView: table) { [weak self] tableView, indexPath, rowID in
            guard let self,
                  let row = self.projection[rowID],
                  let cell = tableView.dequeueReusableCell(
                      withIdentifier: ManagementRowCell.reuseIdentifier, for: indexPath
                  ) as? ManagementRowCell else {
                return UITableViewCell()
            }
            if let owner = self.interactiveBackOwner { cell.registerInteractiveControls(on: owner) }
            self.configureCell(cell, row: row)
            return cell
        }
        dataSource.owner = self
        dataSource.defaultRowAnimation = .none

        empty.textAlignment = .center; empty.font = .systemFont(ofSize: 14); empty.numberOfLines = 0
        emptyContainer.addSubview(empty); empty.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            empty.leadingAnchor.constraint(equalTo: emptyContainer.leadingAnchor, constant: 24),
            empty.trailingAnchor.constraint(equalTo: emptyContainer.trailingAnchor, constant: -24),
            empty.centerYAnchor.constraint(equalTo: emptyContainer.centerYAnchor),
            empty.topAnchor.constraint(greaterThanOrEqualTo: emptyContainer.topAnchor, constant: 24),
            empty.bottomAnchor.constraint(lessThanOrEqualTo: emptyContainer.bottomAnchor, constant: -24),
        ])

        footer.axis = .horizontal; footer.alignment = .center; footer.spacing = 8
        footer.isLayoutMarginsRelativeArrangement = true; footer.layoutMargins = .init(top: 0, left: 12, bottom: 0, right: 10)
        footer.layer.cornerRadius = 26; footer.layer.shadowColor = UIColor.black.cgColor; footer.layer.shadowOpacity = 0.1; footer.layer.shadowRadius = 18; footer.layer.shadowOffset = .init(width: 0, height: 8)
        count.contentHorizontalAlignment = .leading
        count.titleLabel?.numberOfLines = 0
        count.setPreferredSymbolConfiguration(.init(pointSize: 20), forImageIn: .normal)
        count.addAction(UIAction { [weak self] _ in self?.selectAll() }, for: .touchUpInside)
        count.accessibilityIdentifier = "management.selectAll"
        inverse.setTitle("反选", for: .normal); inverse.titleLabel?.font = .systemFont(ofSize: 13)
        inverse.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            self.selected.formSymmetricDifference(self.selectableIDs)
            self.selectionChanged()
        }, for: .touchUpInside)
        inverse.accessibilityIdentifier = "management.invert"
        deleteButton.setTitle("删除", for: .normal); deleteButton.titleLabel?.font = .systemFont(ofSize: 13)
        deleteButton.addAction(UIAction { [weak self] _ in self?.onDelete?() }, for: .touchUpInside)
        deleteButton.accessibilityIdentifier = "management.delete"
        footerMore.setImage(PageIcon.image(.more, size: PageIconMetrics.Size.list), for: .normal); footerMore.accessibilityLabel = "批量更多操作"
        batchActions.axis = .horizontal; batchActions.alignment = .center; batchActions.spacing = 6
        for button in [inverse, deleteButton, footerMore] { batchActions.addArrangedSubview(button) }
        for child in [count, batchActions] { footer.addArrangedSubview(child) }
        for button in [inverse, deleteButton, footerMore] {
            var config = UIButton.Configuration.plain()
            config.cornerStyle = .capsule
            config.contentInsets = .init(top: 6, leading: 12, bottom: 6, trailing: 12)
            button.configuration = config
            button.heightAnchor.constraint(greaterThanOrEqualToConstant: 32).isActive = true
            button.configurationUpdateHandler = { [weak self] button in
                guard let self, var config = button.configuration else { return }
                let theme = self.resolvedTheme
                let settings = theme.settings
                let neutralFill = settings.surface.mixed(with: settings.ink, ratio: theme.dark ? 0.10 : 0.06)
                let fill = button === self.deleteButton && button.isEnabled
                    ? settings.surface.mixed(with: settings.danger, ratio: theme.dark ? 0.16 : 0.08)
                    : neutralFill
                config.background.backgroundColor = UIColor(fill)
                config.baseForegroundColor = UIColor(button.isEnabled
                    ? (button === self.deleteButton ? settings.danger : settings.ink)
                    : settings.muted)
                config.background.strokeColor = UIColor(settings.border).withAlphaComponent(theme.dark ? 0.45 : 0.35)
                config.background.strokeWidth = 0.5
                config.cornerStyle = .capsule
                config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
                    var outgoing = incoming
                    outgoing.font = UIFontMetrics.default.scaledFont(for: .systemFont(ofSize: 13), compatibleWith: button.traitCollection)
                    return outgoing
                }
                button.configuration = config
            }
        }
        footerMore.widthAnchor.constraint(equalTo: footerMore.heightAnchor).isActive = true
        count.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        count.setContentHuggingPriority(.defaultLow, for: .horizontal)
        batchActions.setContentHuggingPriority(.required, for: .horizontal)

        for child in [toolbar, table, footer] { addSubview(child); child.translatesAutoresizingMaskIntoConstraints = false }
        let listBottom = table.bottomAnchor.constraint(equalTo: safeAreaLayoutGuide.bottomAnchor, constant: -8)
        listBottom.priority = .defaultHigh
        NSLayoutConstraint.activate([
            toolbar.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 24),
            toolbar.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -24),
            toolbar.topAnchor.constraint(equalTo: topAnchor, constant: SettingsVisualMetrics.contentTopSpacing),
            listTop,
            table.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 24),
            table.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -24),
            listBottom,
            table.bottomAnchor.constraint(lessThanOrEqualTo: keyboardLayoutGuide.topAnchor, constant: -4),
            footer.leadingAnchor.constraint(equalTo: table.leadingAnchor, constant: 12),
            footer.trailingAnchor.constraint(equalTo: table.trailingAnchor, constant: -12),
            footer.bottomAnchor.constraint(equalTo: table.bottomAnchor, constant: -12),
            footerHeight,
        ])
        footer.isHidden = true
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (list: ManagementListView, _: UITraitCollection) in
            list.applyFonts()
        }
        applyFonts()
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    public override func layoutSubviews() {
        super.layoutSubviews()
        updateFooterLayout()
        if footer.bounds.height > 0 { footer.layer.cornerRadius = footer.axis == .horizontal ? footer.bounds.height / 2 : 22 }
    }

    public override func didMoveToWindow() {
        super.didMoveToWindow()
        applyFonts()
        updateFooterLayout()
    }

    private func updateFooterLayout() {
        if footer.isHidden {
            if abs(table.contentInset.bottom) > 0.5 {
                table.contentInset.bottom = 0
                table.verticalScrollIndicatorInsets.bottom = 0
            }
            return
        }
        let width = footer.bounds.width - footer.layoutMargins.left - footer.layoutMargins.right
        guard width > 0 else { return }
        let actions = batchActions.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize)
        let vertical = count.intrinsicContentSize.width + actions.width + footer.spacing > width
        footer.axis = vertical ? .vertical : .horizontal
        footer.alignment = vertical ? .fill : .center
        let countWidth = vertical ? width : max(1, width - actions.width - footer.spacing)
        let titleHeight = count.titleLabel?.sizeThatFits(.init(width: max(1, countWidth - 24),
                                                             height: .greatestFiniteMagnitude)).height ?? 0
        let countHeight = max(44, ceil(titleHeight) + 12)
        let requiredFooterHeight = vertical
            ? countHeight + max(32, actions.height) + footer.spacing + 12
            : max(52, countHeight + 8)
        footer.layer.cornerRadius = vertical ? 22 : requiredFooterHeight / 2
        if abs(footerHeight.constant - requiredFooterHeight) > 0.01 {
            footerHeight.constant = requiredFooterHeight
        }
        let bottomInset = requiredFooterHeight + 24
        if abs(table.contentInset.bottom - bottomInset) > 0.5 {
            table.contentInset.bottom = bottomInset
            table.verticalScrollIndicatorInsets.bottom = bottomInset
        }
    }

    private func applyFonts() {
        empty.font = UIFontMetrics.default.scaledFont(for: .systemFont(ofSize: 14), compatibleWith: traitCollection)
        empty.adjustsFontForContentSizeCategory = true
        for button in [count, inverse, deleteButton] {
            button.titleLabel?.font = UIFontMetrics.default.scaledFont(for: .systemFont(ofSize: 13), compatibleWith: traitCollection)
            button.titleLabel?.adjustsFontForContentSizeCategory = true
        }
        for button in [inverse, deleteButton, footerMore] { button.setNeedsUpdateConfiguration() }
        reconfigureVisibleRows()
        setNeedsLayout()
    }

    public func configureToolbar(showsSearch: Bool, buttons: [UIButton], accessories: [UIView] = []) {
        search.isHidden = !showsSearch
        for subview in tools.arrangedSubviews {
            tools.removeArrangedSubview(subview)
            subview.removeFromSuperview()
        }
        toolButtons = buttons
        buttons.forEach {
            $0.layer.borderWidth = SettingsVisualMetrics.cardBorderWidth
            $0.layer.borderColor = UIColor(resolvedTheme.settings.border).cgColor
            $0.backgroundColor = UIColor(resolvedTheme.settings.surface)
            $0.tintColor = UIColor(resolvedTheme.settings.ink)
            tools.addArrangedSubview($0)
        }
        accessories.forEach { tools.addArrangedSubview($0) }
        let hasTools = !buttons.isEmpty || !accessories.isEmpty
        tools.isHidden = !hasTools
        toolbarSpacer.isHidden = showsSearch || !hasTools
        toolbar.isHidden = !showsSearch && !hasTools
        listTop.constant = toolbar.isHidden ? 0 : 10
    }

    public func setSelection(_ selected: Set<String>) {
        guard self.selected != selected else { return }
        self.selected = selected
        updateCount()
        reconfigureVisibleRows()
    }

    public func setEditing(_ editing: Bool, animated: Bool) {
        table.setEditing(editing, animated: animated)
    }

    public func setRows(_ rows: [Row], total: Int, validIDs: Set<String>, emptyMessage: String) {
        let update = projection.update(section: 0, items: rows, id: \.id) {
            $0.displaySignature != $1.displaySignature
        }
        self.total = total
        selected.formIntersection(validIDs)
        empty.text = emptyMessage
        table.backgroundView = projection.items.isEmpty ? emptyContainer : nil
        dataSource.applyIfNeeded(update, animatingDifferences: false)
        let changedSet = Set(update.changedItemIDs)
        for indexPath in table.indexPathsForVisibleRows ?? [] {
            guard let rowID = dataSource.itemIdentifier(for: indexPath),
                  !changedSet.contains(rowID),
                  let row = projection[rowID],
                  let cell = table.cellForRow(at: indexPath) as? ManagementRowCell else { continue }
            cell.refreshHandlers(row)
        }
        updateCount()
    }

    public func applyTheme(_ theme: PageTheme) {
        currentTheme = theme
        let settings = theme.settings
        table.backgroundColor = UIColor(settings.surface); footer.backgroundColor = UIColor(settings.surface)
        table.layer.borderWidth = SettingsVisualMetrics.cardBorderWidth
        table.layer.borderColor = UIColor(settings.border).cgColor
        footer.layer.borderWidth = SettingsVisualMetrics.cardBorderWidth
        footer.layer.borderColor = UIColor(settings.border).cgColor
        table.separatorColor = UIColor(settings.separator)
        empty.textColor = UIColor(settings.muted)
        search.applyTheme(theme)
        tintColor = UIColor(settings.ink)
        count.setTitleColor(UIColor(settings.ink), for: .normal)
        for button in toolButtons {
            button.layer.borderWidth = SettingsVisualMetrics.cardBorderWidth
            button.layer.borderColor = UIColor(settings.border).cgColor
            button.backgroundColor = UIColor(settings.surface)
            button.tintColor = UIColor(settings.ink)
        }
        for button in [inverse, deleteButton, footerMore] { button.setNeedsUpdateConfiguration() }
        updateCount()
        updateFooterLayout()
        reconfigureVisibleRows()
    }

    private func configureCell(_ cell: ManagementRowCell, row: Row) {
        cell.configure(row, selected: selected.contains(row.id), theme: resolvedTheme) { [weak self] in
            guard let self else { return }
            if self.selected.contains(row.id) { self.selected.remove(row.id) }
            else { self.selected.insert(row.id) }
            self.selectionChanged()
        }
    }

    private func reconfigureVisibleRows() {
        for indexPath in table.indexPathsForVisibleRows ?? [] {
            guard let rowID = dataSource.itemIdentifier(for: indexPath),
                  let row = projection[rowID],
                  let cell = table.cellForRow(at: indexPath) as? ManagementRowCell else { continue }
            configureCell(cell, row: row)
        }
    }

    private var selectableIDs: Set<String> {
        Set(projection.items.filter { $0.selectionEnabled && $0.showsSelection }.map(\.id))
    }
    private func selectAll() {
        let ids = selectableIDs
        selected = !ids.isEmpty && ids.isSubset(of: selected) ? [] : ids
        selectionChanged()
    }
    private func selectionChanged() {
        updateCount()
        reconfigureVisibleRows()
        onSelection?()
    }
    private func updateCount() {
        let showsFooter = total > 0 || !selectableIDs.isEmpty
        footer.isHidden = !showsFooter
        let checked = !selectableIDs.isEmpty && selectableIDs.isSubset(of: selected)
        let settings = resolvedTheme.settings
        count.setImage(
            PageIcon.image(checked ? .selectionChecked : .selection, size: PageIconMetrics.Size.pageHeader)
                .withTintColor(UIColor(checked ? settings.accent : settings.muted), renderingMode: .alwaysOriginal),
            for: .normal
        )
        count.setTitle("  全选 (\(selected.count)/\(total))", for: .normal)
        deleteButton.isEnabled = !selected.isEmpty
        footerMore.isEnabled = !footerMoreNeedsSelection || !selected.isEmpty
        inverse.isEnabled = !selectableIDs.isEmpty
        setNeedsLayout()
    }

    public func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard let rowID = dataSource.itemIdentifier(for: indexPath),
              let row = projection[rowID] else { return }
        if row.controlsEnabled { row.open?() }
    }

    public func tableView(_ tableView: UITableView, canMoveRowAt indexPath: IndexPath) -> Bool {
        guard let rowID = dataSource.itemIdentifier(for: indexPath),
              let row = projection[rowID] else { return false }
        return row.canMove
    }

    public func tableView(_ tableView: UITableView, canEditRowAt indexPath: IndexPath) -> Bool {
        self.tableView(tableView, canMoveRowAt: indexPath)
    }

    public func tableView(_ tableView: UITableView, editingStyleForRowAt indexPath: IndexPath) -> UITableViewCell.EditingStyle { .none }
    public func tableView(_ tableView: UITableView, shouldIndentWhileEditingRowAt indexPath: IndexPath) -> Bool { false }

    public func tableView(_ tableView: UITableView, moveRowAt sourceIndexPath: IndexPath,
                          to destinationIndexPath: IndexPath) {
        var rows = projection.items
        guard sourceIndexPath.row != destinationIndexPath.row,
              rows.indices.contains(sourceIndexPath.row) else { return }
        let destination = min(max(0, destinationIndexPath.row), rows.count - 1)
        let moved = rows.remove(at: sourceIndexPath.row)
        rows.insert(moved, at: destination)
        let update = projection.update(section: 0, items: rows, id: \.id) {
            $0.displaySignature != $1.displaySignature
        }
        dataSource.applyIfNeeded(update, animatingDifferences: false)
        moved.move?(sourceIndexPath.row, destination)
    }

    public static func icon(_ name: String, label: String, action: (() -> Void)? = nil) -> UIButton {
        let button = UIButton(type: .system)
        let image: UIImage? = switch name {
        case "management.sort": PageIcon.image(.sort, size: PageIconMetrics.Size.list)
        case "management.group": PageIcon.image(.folder, size: PageIconMetrics.Size.list)
        case "management.more": PageIcon.image(.more, size: PageIconMetrics.Size.list)
        case "management.edit": PageIcon.image(.edit, size: PageIconMetrics.Size.list)
        default: nil
        }
        button.setImage(image, for: .normal); button.accessibilityLabel = label
        button.accessibilityIdentifier = name
        let buttonWidth = button.widthAnchor.constraint(equalToConstant: PageIconMetrics.compactHitTarget)
        buttonWidth.priority = .init(999)
        buttonWidth.isActive = true
        button.heightAnchor.constraint(equalToConstant: PageIconMetrics.compactHitTarget).isActive = true
        button.layer.cornerRadius = 18
        button.backgroundColor = .clear
        if let action { button.addAction(UIAction { _ in action() }, for: .touchUpInside) }
        return button
    }
}

@MainActor
private final class ManagementRowCell: UITableViewCell {
    static let reuseIdentifier = "management.row"
    private let select = UIButton(type: .system)
    private let title = UILabel()
    private let detail = UILabel()
    private var badges: [SettingsStatusBadge] = []
    private let badgeRow = UIStackView()
    private let toggleSwitch = SettingsSwitch()
    func registerInteractiveControls(on page: PageViewController) {
        page.registerInteractiveBackExclusion(toggleSwitch)
    }
    private let edit = ManagementListView.icon("management.edit", label: "编辑")
    private let more = ManagementListView.icon("management.more", label: "更多")
    private var row: ManagementListView.Row?
    private var selection: (() -> Void)?

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        selectionStyle = .none
        backgroundColor = .clear
        let selectWidth = select.widthAnchor.constraint(equalToConstant: 32)
        selectWidth.priority = .init(999)
        selectWidth.isActive = true
        select.heightAnchor.constraint(equalToConstant: 44).isActive = true
        title.font = .systemFont(ofSize: 14); title.numberOfLines = 2
        detail.font = .systemFont(ofSize: 11)
        detail.lineBreakMode = .byTruncatingTail
        detail.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        badgeRow.axis = .horizontal
        badgeRow.alignment = .center
        badgeRow.spacing = 6

        badgeRow.addArrangedSubview(detail)
        let badgeSpacer = UIView()
        badgeSpacer.setContentHuggingPriority(.init(1), for: .horizontal)
        badgeSpacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        badgeRow.addArrangedSubview(badgeSpacer)
        badgeRow.isHidden = true
        let labels = UIStackView(arrangedSubviews: [title, badgeRow])
        labels.axis = .vertical; labels.spacing = 3
        labels.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        select.addAction(UIAction { [weak self] _ in self?.selection?() }, for: .touchUpInside)
        toggleSwitch.setContentCompressionResistancePriority(.init(999), for: .horizontal)
        toggleSwitch.changed = { [weak self] isOn in self?.row?.toggle(isOn) }
        edit.backgroundColor = .clear; more.backgroundColor = .clear
        edit.addAction(UIAction { [weak self] _ in self?.row?.edit?() }, for: .touchUpInside)
        let line = UIStackView(arrangedSubviews: [select, labels, edit, more, toggleSwitch])
        line.alignment = .center; line.spacing = 4
        contentView.addSubview(line); line.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            line.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 10),
            line.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -10),
            line.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 7),
            line.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -7),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func prepareForReuse() {
        super.prepareForReuse()
        row = nil
        selection = nil
        badgeRow.isHidden = true
        more.setPageMenu(nil)
        showsReorderControl = false
        accessibilityIdentifier = nil
    }

    func refreshHandlers(_ row: ManagementListView.Row) {
        self.row = row
        more.setPageMenu(row.menu)
    }

    func configure(_ row: ManagementListView.Row, selected: Bool, theme: PageTheme, selection: @escaping () -> Void) {
        self.row = row; self.selection = selection
        accessibilityIdentifier = "management.row.\(row.id)"
        let settings = theme.settings
        selectionStyle = row.open == nil || !row.controlsEnabled ? .none : .default
        showsReorderControl = row.canMove
        tintColor = UIColor(settings.ink)
        toggleSwitch.applyTheme(theme)
        select.isHidden = !row.showsSelection
        select.isAccessibilityElement = row.showsSelection && row.selectionEnabled
        select.alpha = row.selectionEnabled && row.showsSelection ? 1 : 0
        select.isUserInteractionEnabled = row.selectionEnabled && row.showsSelection
        select.setImage(
            PageIcon.image(selected ? .selectionChecked : .selection, size: PageIconMetrics.Size.pageHeader)
                .withTintColor(UIColor(selected ? settings.accent : settings.muted), renderingMode: .alwaysOriginal),
            for: .normal
        )
        select.isEnabled = row.selectionEnabled && row.controlsEnabled
        select.accessibilityLabel = "选择 \(row.title)"; select.accessibilityValue = selected ? "已选择" : "未选择"
        select.accessibilityIdentifier = "management.select.\(row.id)"
        title.text = row.title; title.textColor = UIColor(settings.ink)
        detail.text = row.detail; detail.textColor = UIColor(row.failed ? settings.danger : settings.muted)
        detail.isHidden = row.detail.isEmpty
        title.font = UIFontMetrics.default.scaledFont(for: .systemFont(ofSize: 14), compatibleWith: traitCollection)
        detail.font = UIFontMetrics.default.scaledFont(for: .systemFont(ofSize: 11), compatibleWith: traitCollection)
        title.adjustsFontForContentSizeCategory = true; detail.adjustsFontForContentSizeCategory = true
        title.numberOfLines = traitCollection.preferredContentSizeCategory.isAccessibilityCategory ? 0 : 2
        detail.numberOfLines = traitCollection.preferredContentSizeCategory.isAccessibilityCategory ? 2 : 1
        while badges.count < row.statusBadges.count {
            let badge = SettingsStatusBadge(status: .neutral, text: "", theme: theme)
            badges.append(badge); badgeRow.insertArrangedSubview(badge, at: badges.count - 1)
        }
        for (index, badge) in badges.enumerated() {
            if row.statusBadges.indices.contains(index) {
                let item = row.statusBadges[index]; badge.update(status: item.status, text: item.text, theme: theme); badge.isHidden = false
            } else { badge.isHidden = true }
        }
        badgeRow.isHidden = row.statusBadges.isEmpty && row.detail.isEmpty
        toggleSwitch.isHidden = !row.showsToggle
        toggleSwitch.isOn = row.enabled
        toggleSwitch.isEnabled = row.controlsEnabled && row.toggleEnabled
        toggleSwitch.accessibilityLabel = "启用 \(row.title)"
        toggleSwitch.accessibilityIdentifier = "management.enabled.\(row.id)"
        edit.accessibilityLabel = "编辑 \(row.title)"; edit.accessibilityIdentifier = "management.edit.\(row.id)"
        edit.tintColor = UIColor(settings.accent); edit.isEnabled = row.controlsEnabled
        edit.isHidden = row.edit == nil
        more.accessibilityLabel = "\(row.title)更多操作"; more.accessibilityIdentifier = "management.more.\(row.id)"
        more.setPageMenu(row.menu); more.tintColor = UIColor(settings.accent); more.isEnabled = row.controlsEnabled
        more.isHidden = row.menu.isEmpty
    }
}
#endif
