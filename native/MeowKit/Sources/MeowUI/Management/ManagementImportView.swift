#if os(iOS)
import UIKit

/// Reusable import preview list backed by `UITableViewDiffableDataSource` and reusable cells.
@MainActor
public final class ManagementImportView: UIView, UITableViewDelegate, PageThemeable {
    public struct Item {
        public let title: String, detail: String, status: String
        public init(title: String, detail: String, status: String) {
            self.title = title
            self.detail = detail
            self.status = status
        }
    }

    public private(set) var selected: Set<Int>
    private let items: [Item]
    private let table = UITableView(frame: .zero, style: .plain)
    private var dataSource: UITableViewDiffableDataSource<Int, Int>!
    private let allButton = UIButton(type: .custom)
    private let countLabel = UILabel()
    private let divider = SettingsDividerView()
    private let header = UIStackView()
    private var currentTheme: PageTheme?
    private var resolvedTheme: PageTheme {
        currentTheme ?? PageTheme(dark: traitCollection.userInterfaceStyle == .dark)
    }

    public init(items: [Item], selected: Set<Int>? = nil) {
        self.items = items
        self.selected = selected ?? Set(items.indices)
        super.init(frame: .zero)

        var allConfig = UIButton.Configuration.plain()
        allConfig.title = "全选"
        allConfig.image = PageIcon.image(.selection, size: 20)
        allConfig.imagePadding = 8
        allConfig.contentInsets = .init(top: 0, leading: 12, bottom: 0, trailing: 12)
        allButton.configuration = allConfig
        allButton.contentHorizontalAlignment = .leading
        allButton.heightAnchor.constraint(equalToConstant: 36).isActive = true
        allButton.layer.cornerRadius = 18
        allButton.layer.borderWidth = SettingsVisualMetrics.cardBorderWidth
        allButton.titleLabel?.numberOfLines = 0
        allButton.titleLabel?.adjustsFontForContentSizeCategory = true
        allButton.setContentCompressionResistancePriority(.required, for: .vertical)
        allButton.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            self.selected = self.selected.count == self.items.count ? [] : Set(self.items.indices)
            self.updateHeaderAndVisibleRows()
        }, for: .touchUpInside)

        countLabel.adjustsFontForContentSizeCategory = true
        countLabel.setContentHuggingPriority(.required, for: .horizontal)
        header.alignment = .center
        header.spacing = 8
        header.addArrangedSubview(allButton)
        header.addArrangedSubview(countLabel)

        table.register(ManagementImportItemCell.self, forCellReuseIdentifier: ManagementImportItemCell.reuseIdentifier)
        table.delegate = self
        table.backgroundColor = .clear
        table.separatorInset = .zero
        table.rowHeight = UITableView.automaticDimension
        table.estimatedRowHeight = 56
        table.heightAnchor.constraint(equalToConstant: min(320, max(120, CGFloat(items.count) * 58))).isActive = true

        dataSource = UITableViewDiffableDataSource<Int, Int>(tableView: table) { [weak self] tableView, indexPath, index in
            let cell = tableView.dequeueReusableCell(
                withIdentifier: ManagementImportItemCell.reuseIdentifier, for: indexPath
            ) as! ManagementImportItemCell
            self?.configureCell(cell, at: index)
            return cell
        }
        dataSource.defaultRowAnimation = .none

        let stack = UIStackView(arrangedSubviews: [header, divider, table])
        stack.axis = .vertical
        stack.spacing = 8
        addSubview(stack)
        stack.pinEdges(to: self)

        var builder = DiffableSnapshotBuilder<Int, Int>()
        builder.appendSection(0, items: Array(items.indices))
        dataSource.apply(builder.build(), animatingDifferences: false)

        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (preview: ManagementImportView, _: UITraitCollection) in
            preview.applyTypography()
        }
        applyTypography()
        applyTheme(resolvedTheme)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func applyTypography() {
        let titleFont = UIFontMetrics(forTextStyle: .subheadline)
            .scaledFont(for: .systemFont(ofSize: 14, weight: .regular), compatibleWith: traitCollection)
        allButton.configuration?.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var attrs = incoming
            attrs.font = titleFont
            return attrs
        }
        countLabel.font = .preferredFont(forTextStyle: .footnote, compatibleWith: traitCollection)
        updateHeaderAxis()
        reconfigureVisibleRows()
        setNeedsLayout()
    }

    public override func didMoveToWindow() {
        super.didMoveToWindow()
        updateHeaderAxis()
    }

    private func updateHeaderAxis() {
        let vertical = traitCollection.preferredContentSizeCategory.isAccessibilityCategory
        let axis: NSLayoutConstraint.Axis = vertical ? .vertical : .horizontal
        if header.axis != axis {
            header.axis = axis
            header.alignment = vertical ? .fill : .center
        }
    }

    public func applyTheme(_ theme: PageTheme) {
        currentTheme = theme
        let settings = theme.settings
        tintColor = UIColor(settings.accent)
        allButton.configuration?.baseForegroundColor = UIColor(settings.ink)
        allButton.layer.borderColor = UIColor(settings.border).cgColor
        countLabel.textColor = UIColor(settings.muted)
        divider.applyTheme(theme)
        table.separatorColor = UIColor(settings.separator)
        updateHeaderAndVisibleRows()
    }

    private func updateHeaderAndVisibleRows() {
        let checked = selected.count == items.count && !items.isEmpty
        let settings = resolvedTheme.settings
        allButton.configuration?.image = PageIcon.image(checked ? .selectionChecked : .selection, size: 20)
            .withTintColor(UIColor(checked ? settings.accent : settings.muted), renderingMode: .alwaysOriginal)
        countLabel.text = "\(selected.count)/\(items.count)"
        reconfigureVisibleRows()
    }

    private func reconfigureVisibleRows() {
        for indexPath in table.indexPathsForVisibleRows ?? [] {
            guard indexPath.row < items.count,
                  let cell = table.cellForRow(at: indexPath) as? ManagementImportItemCell else { continue }
            configureCell(cell, at: indexPath.row)
        }
    }

    private func configureCell(_ cell: ManagementImportItemCell, at index: Int) {
        let item = items[index]
        let status: SettingsStatusBadge.Status = (item.status == "已存在" || item.status == "已有") ? .warning : .success
        cell.configure(
            title: item.title,
            detail: item.detail,
            status: status,
            statusText: item.status,
            selected: selected.contains(index),
            theme: resolvedTheme
        )
    }

    private func toggle(_ index: Int) {
        guard items.indices.contains(index) else { return }
        if selected.contains(index) { selected.remove(index) }
        else { selected.insert(index) }
        updateHeaderAndVisibleRows()
    }

    public func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: false)
        guard let index = dataSource.itemIdentifier(for: indexPath) else { return }
        toggle(index)
    }
}

@MainActor
private final class ManagementImportItemCell: UITableViewCell {
    static let reuseIdentifier = "meow.management.importCell"
    private let check = UIImageView()
    private let titleLabel = UILabel()
    private let detailLabel = UILabel()
    private let badge = SettingsStatusBadge(status: .neutral, text: "", theme: PageTheme())
    private let detailRow = UIStackView()
    private let textStack = UIStackView()

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        backgroundColor = .clear
        selectionStyle = .none
        check.contentMode = .center
        check.setContentHuggingPriority(.required, for: .horizontal)
        check.setContentCompressionResistancePriority(.required, for: .horizontal)
        titleLabel.numberOfLines = 2
        titleLabel.lineBreakMode = .byTruncatingTail
        detailLabel.numberOfLines = 0
        detailRow.axis = .horizontal
        detailRow.alignment = .center
        detailRow.spacing = 6
        detailRow.addArrangedSubview(badge)
        detailRow.addArrangedSubview(detailLabel)
        textStack.axis = .vertical
        textStack.spacing = 4
        textStack.addArrangedSubview(titleLabel)
        textStack.addArrangedSubview(detailRow)
        let line = UIStackView(arrangedSubviews: [check, textStack])
        line.axis = .horizontal
        line.alignment = .center
        line.spacing = 10
        line.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(line)
        NSLayoutConstraint.activate([
            check.widthAnchor.constraint(equalToConstant: 20),
            check.heightAnchor.constraint(equalToConstant: 20),
            line.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            line.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -8),
            line.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 7),
            line.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -7),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(
        title: String,
        detail: String,
        status: SettingsStatusBadge.Status,
        statusText: String,
        selected: Bool,
        theme: PageTheme
    ) {
        let settings = theme.settings
        titleLabel.text = title
        titleLabel.font = UIFontMetrics(forTextStyle: .subheadline)
            .scaledFont(for: .systemFont(ofSize: 15, weight: .regular), compatibleWith: traitCollection)
        titleLabel.textColor = UIColor(settings.ink)
        detailLabel.text = detail
        detailLabel.isHidden = detail.isEmpty
        detailLabel.font = UIFontMetrics(forTextStyle: .caption1)
            .scaledFont(for: .systemFont(ofSize: 12, weight: .regular), compatibleWith: traitCollection)
        detailLabel.textColor = UIColor(settings.muted)
        badge.update(status: status, text: statusText, theme: theme)
        detailRow.isHidden = detail.isEmpty && statusText.isEmpty
        check.image = PageIcon.image(selected ? .selectionChecked : .selection, size: 20)
            .withTintColor(UIColor(selected ? settings.accent : settings.muted), renderingMode: .alwaysOriginal)
        accessibilityValue = selected ? "已选择" : "未选择"
    }
}
#endif
