#if os(iOS)
import UIKit

@MainActor
final class PageReorderableMenuCell: UICollectionViewCell, PageThemeable {
    static let reuseIdentifier = "PageReorderableMenuCell"

    private let checkView = UIImageView()
    private let titleLabel = UILabel()
    private let subtitleLabel = UILabel()
    private let textStack = UIStackView()
    private let handleView = UIImageView()
    private let divider = UIView()
    private var currentTheme = PageTheme()
    private var isSelectedItem = false
    private var isReorderableItem = true

    override var isHighlighted: Bool {
        didSet {
            contentView.backgroundColor = isHighlighted ? currentTheme.popupRowHighlight : .clear
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        contentView.backgroundColor = .clear

        checkView.contentMode = .scaleAspectFit
        checkView.image = PageIcon.system(.checkmark, pointSize: 13)
        titleLabel.font = .systemFont(ofSize: 15, weight: .regular)
        titleLabel.lineBreakMode = .byTruncatingTail
        subtitleLabel.font = .systemFont(ofSize: 12, weight: .regular)
        subtitleLabel.lineBreakMode = .byTruncatingTail
        subtitleLabel.isHidden = true
        textStack.axis = .vertical
        textStack.spacing = 2
        textStack.addArrangedSubview(titleLabel)
        textStack.addArrangedSubview(subtitleLabel)

        handleView.image = PageIcon.image(.reorder, size: 18)
        handleView.contentMode = .center
        handleView.accessibilityLabel = "拖动排序"

        for view in [checkView, textStack, handleView, divider] as [UIView] {
            contentView.addSubview(view)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(item: PageReorderableMenuItem, isLast: Bool, theme: PageTheme) {
        isSelectedItem = item.isSelected
        isReorderableItem = item.isReorderable
        accessibilityIdentifier = item.accessibilityIdentifier ?? "page.popup.menu.item.\(item.id)"
        accessibilityLabel = item.subtitle.map { "\(item.title)，\($0)" } ?? item.title
        accessibilityTraits = item.isSelected ? [.button, .selected] : .button
        titleLabel.text = item.title
        if let subtitle = item.subtitle, !subtitle.isEmpty {
            subtitleLabel.text = subtitle
            subtitleLabel.isHidden = false
        } else {
            subtitleLabel.text = nil
            subtitleLabel.isHidden = true
        }
        checkView.isHidden = !item.isSelected
        handleView.isHidden = !item.isReorderable
        divider.isHidden = isLast
        applyTheme(theme)
        setNeedsLayout()
    }

    func setDividerHidden(_ hidden: Bool) {
        divider.isHidden = hidden
    }

    func setLifted(_ lifted: Bool) {
        contentView.backgroundColor = lifted ? currentTheme.popupRowHighlight : .clear
        layer.shadowOpacity = lifted ? 0.16 : 0
        layer.shadowRadius = lifted ? 10 : 0
        layer.shadowOffset = lifted ? CGSize(width: 0, height: 4) : .zero
    }

    func isReorderHandle(at point: CGPoint) -> Bool {
        guard isReorderableItem, !handleView.isHidden else { return false }
        return point.x >= bounds.width - 44
    }

    func applyTheme(_ theme: PageTheme) {
        currentTheme = theme
        checkView.tintColor = UIColor(theme.accent)
        titleLabel.textColor = UIColor(isSelectedItem ? theme.accent : theme.ink)
        subtitleLabel.textColor = UIColor(theme.muted)
        handleView.tintColor = UIColor(theme.muted)
        divider.backgroundColor = UIColor(theme.border)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let width = contentView.bounds.width
        let height = contentView.bounds.height
        checkView.frame = CGRect(x: 12, y: (height - 16) / 2, width: 16, height: 16)
        let trailingSpace: CGFloat = isReorderableItem ? 44 : 14
        let textX: CGFloat = 34
        let textWidth = max(0, width - textX - trailingSpace)
        let textHeight: CGFloat = subtitleLabel.isHidden ? 20 : 36
        textStack.frame = CGRect(x: textX, y: (height - textHeight) / 2, width: textWidth, height: textHeight)
        handleView.frame = CGRect(x: width - 44, y: 0, width: 44, height: height)
        divider.frame = CGRect(x: 14, y: height - 0.5, width: max(0, width - 28), height: 0.5)
    }
}

/// Public entry point for the reorderable collection popup menu.
@MainActor
public enum PageReorderablePopupMenu {
    @discardableResult
    public static func show(
        title: String? = nil,
        items: [PageReorderableMenuItem],
        from anchor: UIView,
        theme: PageTheme? = nil,
        maxHeight: CGFloat = 360,
        minWidth: CGFloat = 160,
        maxWidth: CGFloat = 280,
        onSelect: @escaping @MainActor (String) -> Void,
        onReorder: @escaping @MainActor ([String]) -> Void,
        onWillOpen: (@MainActor () -> Void)? = nil,
        onDidClose: (@MainActor () -> Void)? = nil
    ) -> PagePopupMenu? {
        PagePopupMenu.showReorderable(title: title, items: items, from: anchor, theme: theme,
            maxHeight: maxHeight, minWidth: minWidth, maxWidth: maxWidth,
            onSelect: onSelect, onReorder: onReorder, onWillOpen: onWillOpen, onDidClose: onDidClose)
    }
}
#endif
