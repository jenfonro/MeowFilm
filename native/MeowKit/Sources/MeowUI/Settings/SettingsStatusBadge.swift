#if os(iOS)
import UIKit

@MainActor
public final class SettingsStatusBadge: UIView, PageThemeable {
    public enum Status: Equatable, Hashable, Sendable {
        case neutral, info, success, warning, danger
    }

    private let label = UILabel(), dot = UIView()
    private var status: Status
    private var theme: PageTheme

    public init(status: Status, text: String, theme: PageTheme) {
        self.status = status; self.theme = theme
        super.init(frame: .zero)
        label.text = text; label.numberOfLines = 0
        label.adjustsFontForContentSizeCategory = true
        dot.translatesAutoresizingMaskIntoConstraints = false
        dot.layer.cornerRadius = 3
        let stack = UIStackView(arrangedSubviews: [dot, label])
        stack.alignment = .center; stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false; addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),
            dot.widthAnchor.constraint(equalToConstant: 6),
            dot.heightAnchor.constraint(equalToConstant: 6),
        ])
        setContentHuggingPriority(.defaultHigh, for: .vertical)
        isAccessibilityElement = true; accessibilityLabel = text
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (badge: SettingsStatusBadge, _: UITraitCollection) in
            badge.applyTheme(badge.theme)
        }
        applyTheme(theme)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    public func update(status: Status, text: String, theme: PageTheme) {
        self.status = status
        label.text = text
        accessibilityLabel = text
        applyTheme(theme)
    }

    public func applyTheme(_ theme: PageTheme) {
        self.theme = theme
        let colors = theme.settings
        let ink: PageColor
        switch status {
        case .neutral: ink = colors.muted
        case .info: ink = colors.info
        case .success: ink = colors.success
        case .warning: ink = colors.warning
        case .danger: ink = colors.danger
        }
        label.font = UIFontMetrics(forTextStyle: .caption1).scaledFont(for: .systemFont(ofSize: 12),
            compatibleWith: traitCollection)
        label.textColor = UIColor(ink)
        dot.backgroundColor = UIColor(ink)
        backgroundColor = UIColor(colors.surface.mixed(with: ink, ratio: theme.dark ? 0.14 : 0.09))
        invalidateIntrinsicContentSize()
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        layer.cornerRadius = min(bounds.width, bounds.height) / 2
    }
}
#endif
