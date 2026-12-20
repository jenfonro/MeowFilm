#if os(iOS)
import UIKit
import MeowUI

@MainActor
public final class PanAccountsViewController: PageViewController, UITableViewDelegate {
    private enum RowID: Hashable, Sendable {
        case header
        case account(PanProviderID)
    }

    private enum RowItem: Equatable {
        case header(last: Bool)
        case account(PanAccountRow, last: Bool)

        var id: RowID {
            switch self {
            case .header: return .header
            case .account(let row, _): return .account(row.id)
            }
        }
    }

    let model: PanAccountsModel
    let table = SettingsTableView()
    private var projection = IndexedDiffableProjection<Int, RowID, RowItem>()
    private var dataSource: UITableViewDiffableDataSource<Int, RowID>!
    private weak var loginCard: PanLoginViewController?

    public init(model: PanAccountsModel, themeProvider: any PageThemeProviding) {
        self.model = model
        super.init(themeProvider: themeProvider)
        pageTitle = "网盘账号"
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        view.accessibilityIdentifier = "pan.accounts"
        table.accessibilityIdentifier = "pan.accounts.table"
        table.delegate = self
        table.rowHeight = UITableView.automaticDimension
        table.estimatedRowHeight = 110
        table.register(PanAccountTableCell.self, forCellReuseIdentifier: PanAccountTableCell.reuseIdentifier)
        table.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(table)
        NSLayoutConstraint.activate([
            table.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            table.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
            table.topAnchor.constraint(equalTo: contentTopAnchor),
            table.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor),
        ])

        dataSource = UITableViewDiffableDataSource<Int, RowID>(tableView: table) { [weak self] tableView, indexPath, rowID in
            let cell = tableView.dequeueReusableCell(
                withIdentifier: PanAccountTableCell.reuseIdentifier, for: indexPath
            ) as! PanAccountTableCell
            self?.configure(cell: cell, rowID: rowID, rowIndex: indexPath.row)
            return cell
        }
        dataSource.defaultRowAnimation = .none

        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) {
            (page: PanAccountsViewController, _: UITraitCollection) in page.reconfigureVisibleCells()
        }
        observeDistinct(model.$rows.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }
        observeDistinct(model.$notice.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.showNotice() }
        render()
    }

    public override func pageDidBecomeVisible() { model.start(); showNotice() }
    public override func pageDidBecomeInactive() { closeLogin() }
    public override func applyTheme() {
        super.applyTheme()
        reconfigureVisibleCells()
    }

    private func render() {
        guard isViewLoaded, dataSource != nil else { return }
        let rows = model.rows
        var items: [RowItem] = [.header(last: rows.isEmpty)]
        items.reserveCapacity(rows.count + 1)
        for (index, row) in rows.enumerated() {
            items.append(.account(row, last: index == rows.count - 1))
        }
        let update = projection.update(section: 0, items: items, id: { $0.id })
        dataSource.applyIfNeeded(update, animatingDifferences: false)
        showNotice()
    }

    private func reconfigureVisibleCells() {
        guard isViewLoaded, dataSource != nil else { return }
        for indexPath in table.indexPathsForVisibleRows ?? [] {
            guard let rowID = dataSource.itemIdentifier(for: indexPath),
                  let cell = table.cellForRow(at: indexPath) as? PanAccountTableCell else { continue }
            configure(cell: cell, rowID: rowID, rowIndex: indexPath.row)
        }
    }

    private func configure(cell: PanAccountTableCell, rowID: RowID, rowIndex: Int) {
        guard let item = projection[rowID] else { return }
        let first = rowIndex == 0
        let accessibilityLayout = traitCollection.preferredContentSizeCategory.isAccessibilityCategory
        switch item {
        case .header(let last):
            cell.configureHeader(theme: theme, first: first, last: last, accessibilityLayout: accessibilityLayout)
        case .account(let row, let last):
            cell.configureAccount(
                row: row,
                theme: theme,
                first: first,
                last: last,
                accessibilityLayout: accessibilityLayout
            ) { [weak self] action in
                self?.perform(action, provider: row.id)
            }
        }
    }

    private func showNotice() {
        syncErrorSource(
            "pan.notice",
            message: model.notice?.message,
            token: model.notice.map { AnyHashable($0.id) }
        )
    }

    public func tableView(_ tableView: UITableView, heightForHeaderInSection section: Int) -> CGFloat {
        table.heightForHeader(in: section)
    }

    public func tableView(_ tableView: UITableView, viewForHeaderInSection section: Int) -> UIView? {
        table.viewForHeader(in: section, title: nil, theme: theme)
    }

    func perform(_ action: PanAccountAction, provider: PanProviderID) {
        switch action {
        case .refresh: model.refresh(provider)
        case .logout:
            presentPageConfirmation(title: "退出登录？", confirmTitle: "退出", destructive: true) { [weak self] in
                self?.model.logout(provider)
            }
        case .login, .replaceCredentials:
            guard canPresentPageAlert, let login = model.openLogin(provider, manual: action == .replaceCredentials) else { return }
            let card = PanLoginViewController(model: login, themeProvider: themeProvider) { [weak self] in self?.closeLogin() }
            loginCard = card
            if !presentPageModal(card) {
                loginCard = nil
                model.closeLogin()
            }
        }
    }

    private func closeLogin() {
        model.closeLogin()
        guard let card = loginCard else { return }
        loginCard = nil
        if card.presentingViewController != nil { dismissPageModal(card) }
    }
}

@MainActor
private final class PanAccountTableCell: UITableViewCell {
    static let reuseIdentifier = "pan.account.cell"

    private let background = SettingsRowBackgroundView(selected: false)
    private let columns = PanAccountColumns()
    private let headerLabels: [UILabel]
    private let platformIcon = UIImageView(image: UIImage(systemName: "externaldrive"))
    private let platformTitle = UILabel()
    private let platformStack: UIStackView
    private let statusBadge = SettingsStatusBadge(status: .neutral, text: "", theme: PageTheme())
    private var actionButtons: [PanAccountActionButton] = []
    private var boundActions: [PanAccountAction] = []
    private var onAction: (@MainActor (PanAccountAction) -> Void)?

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        headerLabels = ["平台", "状态", "操作"].enumerated().map { index, text in
            let label = UILabel()
            label.text = text
            label.numberOfLines = 0
            label.lineBreakMode = .byWordWrapping
            label.adjustsFontForContentSizeCategory = true
            if index == 2 { label.textAlignment = .center }
            label.isHidden = true
            return label
        }
        platformStack = UIStackView(arrangedSubviews: [platformIcon, platformTitle])
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        selectionStyle = .none
        backgroundColor = .clear
        backgroundView = background

        columns.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(columns)
        NSLayoutConstraint.activate([
            columns.leadingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.leadingAnchor),
            columns.trailingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.trailingAnchor),
            columns.topAnchor.constraint(equalTo: contentView.layoutMarginsGuide.topAnchor),
            columns.bottomAnchor.constraint(equalTo: contentView.layoutMarginsGuide.bottomAnchor),
        ])

        for (column, label) in zip(columns.columns, headerLabels) {
            column.addArrangedSubview(label)
        }

        platformIcon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 16, weight: .regular)
        platformIcon.setContentHuggingPriority(.required, for: .horizontal)
        platformIcon.setContentCompressionResistancePriority(.required, for: .horizontal)
        platformTitle.numberOfLines = 0
        platformTitle.lineBreakMode = .byWordWrapping
        platformTitle.adjustsFontForContentSizeCategory = true
        platformStack.alignment = .center
        platformStack.spacing = 8
        platformStack.accessibilityIdentifier = "pan.accounts.platform"
        platformStack.isHidden = true
        columns.columns[0].addArrangedSubview(platformStack)

        statusBadge.accessibilityIdentifier = "pan.accounts.status"
        statusBadge.isHidden = true
        columns.columns[1].addArrangedSubview(statusBadge)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func prepareForReuse() {
        super.prepareForReuse()
        for button in actionButtons { button.setBusy(false, color: .clear) }
        onAction = nil
        boundActions.removeAll()
        accessibilityIdentifier = nil
    }

    private func invokeAction(at index: Int) {
        guard boundActions.indices.contains(index) else { return }
        onAction?(boundActions[index])
    }

    private func ensureActionButtons(count: Int) {
        while actionButtons.count < count {
            let index = actionButtons.count
            let button = PanAccountActionButton(frame: .zero)
            button.addAction(UIAction { [weak self] _ in
                self?.invokeAction(at: index)
            }, for: .touchUpInside)
            button.contentHorizontalAlignment = .center
            button.isHidden = true
            columns.columns[2].addArrangedSubview(button)
            actionButtons.append(button)
        }
    }

    func configureHeader(theme: PageTheme, first: Bool, last: Bool, accessibilityLayout: Bool) {
        background.update(theme: theme, first: first, last: last, selected: false, settings: true)
        accessibilityIdentifier = "pan.accounts.header"
        columns.setAccessibilityLayout(accessibilityLayout)
        columns.columns[1].alignment = .fill
        onAction = nil
        boundActions.removeAll()

        let headerFont = UIFont.preferredFont(forTextStyle: .subheadline, compatibleWith: traitCollection)
        let mutedColor = UIColor(theme.settings.muted)
        for label in headerLabels {
            label.font = headerFont
            label.textColor = mutedColor
            label.isHidden = false
        }
        platformStack.isHidden = true
        statusBadge.isHidden = true
        for button in actionButtons {
            button.isHidden = true
            button.accessibilityIdentifier = nil
            button.setBusy(false, color: .clear)
        }
    }

    func configureAccount(
        row: PanAccountRow,
        theme: PageTheme,
        first: Bool,
        last: Bool,
        accessibilityLayout: Bool,
        onAction: @escaping @MainActor (PanAccountAction) -> Void
    ) {
        background.update(theme: theme, first: first, last: last, selected: false, settings: true)
        accessibilityIdentifier = "pan.accounts.row.\(row.id.rawValue)"
        columns.setAccessibilityLayout(accessibilityLayout)
        self.onAction = onAction
        boundActions = row.actions

        for label in headerLabels { label.isHidden = true }

        let font = UIFont.preferredFont(forTextStyle: .body, compatibleWith: traitCollection)
        platformIcon.tintColor = UIColor(theme.settings.accent)
        platformTitle.text = row.id.title
        platformTitle.font = font
        platformTitle.textColor = UIColor(theme.settings.ink)
        platformStack.isHidden = false

        let status: SettingsStatusBadge.Status
        let statusText: String
        if row.isVerifying {
            status = .info
            statusText = "验证中"
        } else {
            statusText = row.statusTitle
            switch row.account?.status {
            case .signedIn: status = .success
            case .expired: status = .danger
            case .unverified: status = .warning
            case .signedOut: status = .neutral
            case nil: status = row.account?.errorCode == .corruptStorage ? .danger : .neutral
            }
        }
        columns.columns[1].alignment = accessibilityLayout ? .fill : .leading
        statusBadge.update(status: status, text: statusText, theme: theme)
        statusBadge.isHidden = false

        ensureActionButtons(count: row.actions.count)
        for (index, button) in actionButtons.enumerated() {
            guard row.actions.indices.contains(index) else {
                button.isHidden = true
                button.accessibilityIdentifier = nil
                button.setBusy(false, color: .clear)
                continue
            }
            let action = row.actions[index]
            let labelText: String, suffix: String
            switch action {
            case .login: labelText = row.account?.status == .expired ? "重新登录" : "登录"; suffix = "login"
            case .replaceCredentials: labelText = "编辑"; suffix = "replaceCredentials"
            case .refresh: labelText = "刷新"; suffix = "refresh"
            case .logout: labelText = "退出登录"; suffix = "logout"
            }
            let colors = actionColors(action, theme: theme)
            let spinning = (action == .refresh && row.isRefreshing) || (action == .logout && row.isLoggingOut)
            var configuration = button.configuration ?? UIButton.Configuration.filled()
            configuration.cornerStyle = .capsule
            configuration.title = labelText
            configuration.baseBackgroundColor = colors.background
            configuration.baseForegroundColor = spinning ? .clear : colors.foreground
            configuration.background.strokeWidth = colors.border == nil ? 0 : SettingsVisualMetrics.cardBorderWidth
            configuration.background.strokeColor = colors.border
            configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer {
                var attributes = $0
                attributes.font = font
                return attributes
            }
            configuration.titleAlignment = .center
            configuration.titleLineBreakMode = .byWordWrapping
            configuration.contentInsets = .init(top: 6, leading: 12, bottom: 6, trailing: 12)
            button.configuration = configuration
            button.titleLabel?.numberOfLines = 0
            button.titleLabel?.textAlignment = .center
            button.titleLabel?.adjustsFontForContentSizeCategory = true
            button.accessibilityLabel = labelText
            button.accessibilityIdentifier = "pan.accounts.\(row.id.rawValue).\(suffix)"
            button.setBusy(spinning, color: colors.foreground)
            button.isEnabled = !row.busy
            button.isHidden = false
        }
    }

    private func actionColors(
        _ action: PanAccountAction,
        theme: PageTheme
    ) -> (background: UIColor, foreground: UIColor, border: UIColor?) {
        let settings = theme.settings
        switch action {
        case .login:
            return (UIColor(settings.accent), UIColor(settings.onAccent), nil)
        case .replaceCredentials:
            return (UIColor(settings.surface), UIColor(settings.ink), UIColor(settings.border))
        case .refresh:
            return (UIColor(settings.surface.mixed(with: settings.accent, ratio: theme.dark ? 0.20 : 0.12)),
                    UIColor(settings.accent), nil)
        case .logout:
            return (UIColor(settings.surface.mixed(with: settings.danger, ratio: theme.dark ? 0.16 : 0.10)),
                    UIColor(settings.danger), nil)
        }
    }
}

/// Capsule action button whose inline spinner replaces only its own title while
/// the capsule keeps its column width.
@MainActor
private final class PanAccountActionButton: UIButton {
    private let spinner = UIActivityIndicatorView(style: .medium)

    override init(frame: CGRect) {
        super.init(frame: frame)
        spinner.hidesWhenStopped = true
        spinner.isUserInteractionEnabled = false
        spinner.translatesAutoresizingMaskIntoConstraints = false
        addSubview(spinner)
        NSLayoutConstraint.activate([
            spinner.centerXAnchor.constraint(equalTo: centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: centerYAnchor),
            heightAnchor.constraint(greaterThanOrEqualToConstant: 30),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setBusy(_ busy: Bool, color: UIColor) {
        spinner.color = color
        if busy {
            if !spinner.isAnimating { spinner.startAnimating() }
        } else {
            spinner.stopAnimating()
        }
    }
}

/// Stable columns at ordinary sizes; accessibility sizes use full-width content
/// areas so platform names and operations do not wrap one character at a time.
@MainActor
final class PanAccountColumns: UIStackView {
    let columns = (0..<3).map { _ in UIStackView() }
    private var widthConstraints: [NSLayoutConstraint] = []
    private var isAccessibilityLayout: Bool?

    init(accessibilityLayout: Bool = false) {
        super.init(frame: .zero)
        spacing = 8
        accessibilityIdentifier = "pan.accounts.columns"
        for column in columns {
            column.axis = .vertical
            column.spacing = 0
            addArrangedSubview(column)
        }
        widthConstraints = [
            columns[0].widthAnchor.constraint(equalTo: widthAnchor, multiplier: 0.38),
            columns[1].widthAnchor.constraint(equalTo: widthAnchor, multiplier: 0.30),
        ]
        setAccessibilityLayout(accessibilityLayout)
    }

    func setAccessibilityLayout(_ accessibilityLayout: Bool) {
        guard isAccessibilityLayout != accessibilityLayout else { return }
        isAccessibilityLayout = accessibilityLayout
        axis = accessibilityLayout ? .vertical : .horizontal
        alignment = accessibilityLayout ? .fill : .center
        if accessibilityLayout {
            NSLayoutConstraint.deactivate(widthConstraints)
        } else {
            NSLayoutConstraint.activate(widthConstraints)
        }
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}
#endif
