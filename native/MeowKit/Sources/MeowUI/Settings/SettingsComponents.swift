#if os(iOS)
import UIKit

/// Explicit hairline divider inside settings forms and cards.
@MainActor
public final class SettingsDividerView: UIView, PageThemeable {
    public init(axis: NSLayoutConstraint.Axis = .horizontal, theme: PageTheme? = nil) {
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true
        switch axis {
        case .horizontal:
            heightAnchor.constraint(equalToConstant: SettingsVisualMetrics.separatorHeight).isActive = true
        case .vertical:
            widthAnchor.constraint(equalToConstant: SettingsVisualMetrics.separatorHeight).isActive = true
        @unknown default:
            heightAnchor.constraint(equalToConstant: SettingsVisualMetrics.separatorHeight).isActive = true
        }
        if let theme { applyTheme(theme) }
        else { backgroundColor = .separator }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    public func applyTheme(_ theme: PageTheme) {
        backgroundColor = UIColor(theme.settings.separator)
    }
}

/// Reusable section header for `SettingsTableView`.
@MainActor
public final class SettingsSectionHeaderView: UITableViewHeaderFooterView, PageThemeable {
    public static let reuseIdentifier = "meow.settings.sectionHeader"
    private let label = UILabel()
    private let stack = UIStackView()

    public override init(reuseIdentifier: String?) {
        super.init(reuseIdentifier: reuseIdentifier)
        backgroundConfiguration = .clear()
        label.font = .preferredFont(forTextStyle: .subheadline)
        label.adjustsFontForContentSizeCategory = true
        label.numberOfLines = 0
        stack.axis = .vertical
        stack.isLayoutMarginsRelativeArrangement = true
        stack.addArrangedSubview(label)
        contentView.addSubview(stack)
        stack.pinEdges(to: contentView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    public func configure(title: String, firstSection: Bool, theme: PageTheme) {
        label.text = title
        label.font = .preferredFont(forTextStyle: .subheadline, compatibleWith: traitCollection)
        let top: CGFloat = firstSection ? SettingsVisualMetrics.contentTopSpacing : 8
        let horizontal = SettingsVisualMetrics.rowHorizontalPadding
        stack.directionalLayoutMargins = NSDirectionalEdgeInsets(
            top: top, leading: horizontal, bottom: 8, trailing: horizontal
        )
        applyTheme(theme)
    }

    public func applyTheme(_ theme: PageTheme) {
        label.textColor = UIColor(theme.settings.muted)
    }
}

/// Segmented control conforming to `PageThemeable` with guaranteed Regular font weight.
@MainActor
public final class SettingsSegmentedControl: UISegmentedControl, PageThemeable {
    public enum Style {
        case settings
        case accentPill
        case header
    }

    public var style: Style = .settings

    public override func layoutSubviews() {
        super.layoutSubviews()
        if style == .accentPill {
            layer.cornerRadius = min(bounds.width, bounds.height) / 2
            clipsToBounds = true
        }
    }

    public func applyTheme(_ theme: PageTheme) {
        switch style {
        case .settings:
            let colors = theme.settings
            layer.borderWidth = 0
            backgroundColor = UIColor(colors.input)
            selectedSegmentTintColor = UIColor(colors.surface)
            let attributes: [NSAttributedString.Key: Any] = [
                .foregroundColor: UIColor(colors.ink),
                .font: UIFont.preferredFont(forTextStyle: .subheadline, compatibleWith: traitCollection),
            ]
            setTitleTextAttributes(attributes, for: .normal)
            setTitleTextAttributes(attributes, for: .selected)
        case .accentPill:
            let colors = theme.settings
            let font = UIFont.preferredFont(forTextStyle: .body, compatibleWith: traitCollection)
            backgroundColor = UIColor(colors.surface)
            selectedSegmentTintColor = UIColor(colors.accent)
            layer.borderColor = UIColor(colors.border).cgColor
            layer.borderWidth = 1
            setTitleTextAttributes([.font: font, .foregroundColor: UIColor(colors.ink)], for: .normal)
            setTitleTextAttributes([.font: font, .foregroundColor: UIColor(colors.onAccent)], for: .selected)
        case .header:
            let font = UIFont.systemFont(ofSize: 13, weight: .regular)
            layer.borderWidth = 0
            backgroundColor = UIColor(theme.control)
            selectedSegmentTintColor = UIColor(theme.surface)
            setTitleTextAttributes([.font: font, .foregroundColor: UIColor(theme.muted)], for: .normal)
            setTitleTextAttributes([.font: font, .foregroundColor: UIColor(theme.ink)], for: .selected)
            setTitleTextAttributes([.font: font, .foregroundColor: UIColor(theme.muted).withAlphaComponent(0.5)], for: .disabled)
        }
    }
}

/// Pure UIKit capsule segment control with zero system segmented track tint.
@MainActor
public final class SettingsCapsuleSegmentView: UIControl, PageThemeable {
    public private(set) var items: [String]
    public var selectedSegmentIndex: Int = 0 {
        didSet {
            guard oldValue != selectedSegmentIndex else { return }
            updateAppearance()
        }
    }
    private let stack = UIStackView()
    private var buttons: [UIButton] = []
    private var currentTheme = PageTheme()

    public init(items: [String], theme: PageTheme? = nil) {
        self.items = items
        super.init(frame: .zero)
        layer.borderWidth = SettingsVisualMetrics.cardBorderWidth
        layer.cornerCurve = .continuous
        clipsToBounds = true
        stack.axis = .horizontal
        stack.distribution = .fillEqually
        stack.spacing = 0
        stack.isLayoutMarginsRelativeArrangement = true
        stack.layoutMargins = .init(top: 0, left: 0, bottom: 0, right: 0)
        addSubview(stack)
        stack.pinEdges(to: self)
        heightAnchor.constraint(equalToConstant: SettingsVisualMetrics.rowHeight).isActive = true
        rebuildButtons()
        if let theme { currentTheme = theme }
        applyTheme(currentTheme)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func rebuildButtons() {
        for button in buttons { button.removeFromSuperview() }
        buttons = items.enumerated().map { index, title in
            let button = UIButton(type: .custom)
            button.setTitle(title, for: .normal)
            button.titleLabel?.font = .systemFont(ofSize: PageTypography.size15, weight: .regular)
            button.titleLabel?.adjustsFontForContentSizeCategory = true
            button.accessibilityIdentifier = "segment.\(index)"
            button.addAction(UIAction { [weak self] _ in
                guard let self, self.selectedSegmentIndex != index else { return }
                self.selectedSegmentIndex = index
                self.sendActions(for: .valueChanged)
            }, for: .touchUpInside)
            stack.addArrangedSubview(button)
            return button
        }
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        layer.cornerRadius = bounds.height / 2
        for button in buttons { button.layer.cornerRadius = max(0, (bounds.height - 4) / 2) }
    }

    public func applyTheme(_ theme: PageTheme) {
        currentTheme = theme
        updateAppearance()
    }

    private func updateAppearance() {
        let settings = currentTheme.settings
        backgroundColor = UIColor(settings.surface)
        layer.borderColor = UIColor(settings.border).cgColor
        for (index, button) in buttons.enumerated() {
            let selected = index == selectedSegmentIndex
            button.backgroundColor = selected ? UIColor(settings.accent) : .clear
            button.setTitleColor(UIColor(selected ? settings.onAccent : settings.ink), for: .normal)
            button.accessibilityTraits = selected ? [.button, .selected] : .button
        }
    }
}
#endif
