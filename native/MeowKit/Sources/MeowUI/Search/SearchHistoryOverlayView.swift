// SPDX-License-Identifier: GPL-3.0-only
#if os(iOS)
import UIKit

/// Device-local history presentation; the host supplies and owns the entries.
@MainActor
public final class SearchHistoryOverlayView: UIView, PageThemeable, UITableViewDelegate {
    private static let headerHeight: CGFloat = 38
    private static let dividerHeight: CGFloat = 0.5
    private static let rowHeight: CGFloat = 42
    private static let bottomPadding: CGFloat = 6
    private static let fixedHeight = headerHeight + dividerHeight + bottomPadding

    public var onDismiss: (() -> Void)?
    public var onSelect: ((String) -> Void)?
    public var onRemove: ((String) -> Void)?
    public var onClear: (() -> Void)?
    public private(set) var isPresented = false

    private let backdrop = UIControl()
    private let cardShadow = UIView()
    private let card = UIView()
    private let titleLabel = UILabel()
    private let clearButton = UIButton(type: .system)
    private let divider = UIView()
    private let table = UITableView(frame: .zero, style: .plain)
    private lazy var cardHeightConstraint = cardShadow.heightAnchor.constraint(equalToConstant: Self.fixedHeight)
    private var theme = PageTheme()
    private var projection = IndexedDiffableProjection<Int, String, String>()
    private lazy var dataSource = UITableViewDiffableDataSource<Int, String>(tableView: table) { [weak self] table, path, id in
        guard let self, let text = self.projection[id] else { return nil }
        let cell = table.dequeueReusableCell(withIdentifier: SearchHistoryOverlayRowCell.reuseIdentifier, for: path) as! SearchHistoryOverlayRowCell
        cell.configure(text: text, id: id) { [weak self] in self?.onRemove?(text) }
        cell.applyTheme(self.theme)
        return cell
    }

    public init() {
        super.init(frame: .zero)
        alpha = 0
        isHidden = true
        isUserInteractionEnabled = false

        backdrop.isAccessibilityElement = true
        backdrop.accessibilityIdentifier = "search.history.backdrop"
        backdrop.accessibilityLabel = "关闭搜索历史"
        backdrop.accessibilityTraits = .button
        backdrop.addTarget(self, action: #selector(dismiss), for: .touchUpInside)
        cardShadow.layer.shadowColor = UIColor.black.cgColor
        cardShadow.layer.shadowRadius = 18
        cardShadow.layer.shadowOffset = CGSize(width: 0, height: 8)
        card.accessibilityIdentifier = "search.history.card"
        card.layer.borderWidth = 0.5
        card.layer.cornerRadius = PageCornerRadius.row
        card.layer.cornerCurve = .continuous
        card.clipsToBounds = true

        titleLabel.text = "搜索历史"
        titleLabel.font = .systemFont(ofSize: PageTypography.size13, weight: .regular)
        titleLabel.accessibilityIdentifier = "search.history.title"
        clearButton.setTitle("清空", for: .normal)
        clearButton.titleLabel?.font = .systemFont(ofSize: PageTypography.size13, weight: .regular)
        clearButton.accessibilityIdentifier = "search.history.clear"
        clearButton.accessibilityLabel = "清空搜索历史"
        clearButton.addTarget(self, action: #selector(clear), for: .touchUpInside)

        table.backgroundColor = .clear
        table.separatorStyle = .none
        table.keyboardDismissMode = .none
        table.contentInsetAdjustmentBehavior = .never
        table.rowHeight = Self.rowHeight
        table.showsVerticalScrollIndicator = true
        table.alwaysBounceVertical = false
        table.accessibilityIdentifier = "search.history.list"
        table.delegate = self
        table.register(SearchHistoryOverlayRowCell.self, forCellReuseIdentifier: SearchHistoryOverlayRowCell.reuseIdentifier)

        addSubview(backdrop)
        backdrop.pinEdges(to: self)
        addSubview(cardShadow)
        cardShadow.translatesAutoresizingMaskIntoConstraints = false
        cardShadow.addSubview(card)
        card.pinEdges(to: cardShadow)
        for child in [titleLabel, clearButton, divider, table] {
            card.addSubview(child)
            child.translatesAutoresizingMaskIntoConstraints = false
        }
        cardHeightConstraint.priority = .defaultHigh
        NSLayoutConstraint.activate([
            cardShadow.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            cardShadow.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor, constant: 12),
            cardShadow.trailingAnchor.constraint(equalTo: safeAreaLayoutGuide.trailingAnchor, constant: -12),
            cardShadow.bottomAnchor.constraint(lessThanOrEqualTo: keyboardLayoutGuide.topAnchor, constant: -48),
            cardHeightConstraint,
            titleLabel.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 12),
            titleLabel.centerYAnchor.constraint(equalTo: clearButton.centerYAnchor),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: clearButton.leadingAnchor),
            clearButton.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -12),
            clearButton.topAnchor.constraint(equalTo: card.topAnchor),
            clearButton.heightAnchor.constraint(equalToConstant: Self.headerHeight),
            divider.topAnchor.constraint(equalTo: clearButton.bottomAnchor),
            divider.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            divider.heightAnchor.constraint(equalToConstant: Self.dividerHeight),
            table.topAnchor.constraint(equalTo: divider.bottomAnchor),
            table.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            table.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            table.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -Self.bottomPadding),
        ])
        applyTheme(theme)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    public override func layoutSubviews() {
        super.layoutSubviews()
        cardShadow.layer.shadowPath = UIBezierPath(roundedRect: cardShadow.bounds, cornerRadius: PageCornerRadius.row).cgPath
    }

    public func applyTheme(_ theme: PageTheme) {
        self.theme = theme
        backdrop.backgroundColor = UIColor.black.withAlphaComponent(theme.dark ? 0.24 : 0.10)
        cardShadow.layer.shadowOpacity = theme.dark ? 0.45 : 0.16
        card.backgroundColor = UIColor(theme.surface)
        card.layer.borderColor = UIColor(theme.border).cgColor
        titleLabel.textColor = UIColor(theme.muted)
        clearButton.setTitleColor(UIColor(theme.muted), for: .normal)
        divider.backgroundColor = UIColor(theme.border)
        for case let cell as SearchHistoryOverlayRowCell in table.visibleCells { cell.applyTheme(theme) }
    }

    public func setItems(_ items: [String]) {
        let update = projection.update(section: 0, items: items) { Data($0.utf8).base64EncodedString() }
        dataSource.applyIfNeeded(update, animatingDifferences: false)
        cardHeightConstraint.constant = Self.fixedHeight + CGFloat(min(items.count, 6)) * Self.rowHeight
    }

    public func setPresented(_ presented: Bool, animated: Bool) {
        let animate = animated && !UIAccessibility.isReduceMotionEnabled
        if animate, isPresented == presented { return }
        isPresented = presented
        isUserInteractionEnabled = presented
        accessibilityElementsHidden = !presented
        layer.removeAllAnimations()
        backdrop.layer.removeAllAnimations()
        cardShadow.layer.removeAllAnimations()
        let targetAlpha: CGFloat = presented ? 1 : 0
        guard animate else {
            alpha = targetAlpha
            isHidden = !presented
            return
        }
        isHidden = false
        UIView.animate(withDuration: presented ? 0.16 : 0.12, delay: 0,
                       options: [presented ? .curveEaseOut : .curveEaseIn, .allowUserInteraction]) {
            self.alpha = targetAlpha
        } completion: { [weak self] finished in
            if finished, let self, !self.isPresented { self.isHidden = true }
        }
    }

    public override func accessibilityPerformEscape() -> Bool {
        onDismiss?()
        return true
    }

    public func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: false)
        guard let id = dataSource.itemIdentifier(for: indexPath), let text = projection[id] else { return }
        onSelect?(text)
    }

    @objc private func dismiss() { onDismiss?() }
    @objc private func clear() { onClear?() }
}

@MainActor
private final class SearchHistoryOverlayRowCell: UITableViewCell, PageThemeable {
    static let reuseIdentifier = "SearchHistoryOverlayRowCell"
    private let keywordLabel = UILabel()
    private let removeButton = UIButton(type: .custom)
    private var onRemove: (() -> Void)?

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        backgroundColor = .clear
        keywordLabel.font = .systemFont(ofSize: PageTypography.size14, weight: .regular)
        keywordLabel.numberOfLines = 1
        keywordLabel.lineBreakMode = .byTruncatingTail
        removeButton.setImage(PageIcon.image(.close, size: 12), for: .normal)
        removeButton.addTarget(self, action: #selector(remove), for: .touchUpInside)
        contentView.addSubview(keywordLabel)
        contentView.addSubview(removeButton)
        keywordLabel.translatesAutoresizingMaskIntoConstraints = false
        removeButton.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            keywordLabel.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 12),
            keywordLabel.trailingAnchor.constraint(equalTo: removeButton.leadingAnchor),
            keywordLabel.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            removeButton.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            removeButton.topAnchor.constraint(equalTo: contentView.topAnchor),
            removeButton.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            removeButton.widthAnchor.constraint(equalToConstant: 40),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(text: String, id: String, onRemove: @escaping () -> Void) {
        keywordLabel.text = text
        removeButton.accessibilityIdentifier = "search.history.remove.\(id)"
        removeButton.accessibilityLabel = "删除搜索历史 \(text)"
        self.onRemove = onRemove
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        keywordLabel.text = nil
        removeButton.accessibilityIdentifier = nil
        removeButton.accessibilityLabel = nil
        onRemove = nil
    }

    func applyTheme(_ theme: PageTheme) {
        keywordLabel.textColor = UIColor(theme.ink)
        removeButton.tintColor = UIColor(theme.muted)
    }

    @objc private func remove() { onRemove?() }
}
#endif
