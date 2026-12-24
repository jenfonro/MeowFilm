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
        table.estimatedRowHeight = 54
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
            ) { [weak self] in
                self?.openAccount(row)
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

    public func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: false)
        guard let id = dataSource.itemIdentifier(for: indexPath), case .account(let row, _) = projection[id] else { return }
        openAccount(row)
    }

    @discardableResult
    func openAccount(_ row: PanAccountRow) -> Bool {
        guard canPresentPageAlert, !row.busy,
              let login = model.openLogin(row.id, manual: row.isConfigured) else { return false }
        let card = PanLoginViewController(model: login, accounts: model, themeProvider: themeProvider) { [weak self] in
            self?.closeLogin()
        }
        loginCard = card
        guard presentPageModal(card) else {
            loginCard = nil
            model.closeLogin()
            return false
        }
        return true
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
    private let platformIcon = UIImageView(image: UIImage(systemName: "externaldrive", withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .regular)))
    private let platformTitle = UILabel()
    private let platformStack: UIStackView
    private let statusBadge = SettingsStatusBadge(status: .neutral, text: "", theme: PageTheme())
    private var onAction: (@MainActor () -> Void)?
    private lazy var actionButton = SettingsActionButton(title: "", size: .compactCapsule) { [weak self] in
        self?.onAction?()
    }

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
        columns.columns[2].alignment = .trailing
        columns.columns[2].addArrangedSubview(actionButton)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func prepareForReuse() {
        super.prepareForReuse()
        onAction = nil
        accessibilityIdentifier = nil
    }

    func configureHeader(theme: PageTheme, first: Bool, last: Bool, accessibilityLayout: Bool) {
        background.update(theme: theme, first: first, last: last, selected: false, settings: true)
        accessibilityIdentifier = "pan.accounts.header"
        columns.setAccessibilityLayout(accessibilityLayout)
        columns.columns[1].alignment = .fill
        onAction = nil

        let headerFont = UIFont.preferredFont(forTextStyle: .subheadline, compatibleWith: traitCollection)
        let mutedColor = UIColor(theme.settings.muted)
        for label in headerLabels {
            label.font = headerFont
            label.textColor = mutedColor
            label.isHidden = false
        }
        platformStack.isHidden = true
        statusBadge.isHidden = true
        actionButton.isHidden = true
        actionButton.accessibilityIdentifier = nil
    }

    func configureAccount(
        row: PanAccountRow,
        theme: PageTheme,
        first: Bool,
        last: Bool,
        accessibilityLayout: Bool,
        onAction: @escaping @MainActor () -> Void
    ) {
        background.update(theme: theme, first: first, last: last, selected: false, settings: true)
        accessibilityIdentifier = "pan.accounts.row.\(row.id.rawValue)"
        columns.setAccessibilityLayout(accessibilityLayout)
        self.onAction = onAction

        for label in headerLabels { label.isHidden = true }

        let font = UIFont.preferredFont(forTextStyle: .body, compatibleWith: traitCollection)
        platformIcon.tintColor = UIColor(theme.settings.accent)
        platformTitle.text = row.id.title
        platformTitle.font = font
        platformTitle.textColor = UIColor(theme.settings.ink)
        platformStack.isHidden = false

        columns.columns[1].alignment = accessibilityLayout ? .fill : .leading
        row.updateStatusBadge(statusBadge, theme: theme)
        statusBadge.isHidden = false

        let title = row.isConfigured ? "管理" : "登录"
        actionButton.buttonStyle = row.isConfigured ? .secondary : .primary
        actionButton.setButtonTitle(title)
        actionButton.applyTheme(theme)
        actionButton.accessibilityLabel = title
        actionButton.accessibilityIdentifier = "pan.accounts.\(row.id.rawValue).\(row.isConfigured ? "manage" : "login")"
        actionButton.isEnabled = !row.busy && row.account?.status != nil
        actionButton.isHidden = false
    }
}

extension PanAccountRow {
    var isConfigured: Bool { account?.configured == true }

    @MainActor
    func updateStatusBadge(_ badge: SettingsStatusBadge, theme: PageTheme) {
        let status: SettingsStatusBadge.Status
        if isVerifying || isRefreshing {
            status = .info
        } else {
            switch account?.status {
            case .signedIn: status = .success
            case .expired: status = .danger
            case .unverified: status = .warning
            case .signedOut: status = .neutral
            case nil: status = account?.errorCode == .corruptStorage ? .danger : .neutral
            }
        }
        badge.update(status: status, text: isVerifying || isRefreshing ? "验证中" : statusTitle, theme: theme)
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
