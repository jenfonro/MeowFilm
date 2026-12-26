#if os(iOS)
import UIKit

@MainActor
public final class SettingsStatusBadge: UIView, PageThemeable {
    public enum Status: Equatable, Hashable, Sendable {
        case neutral, info, success, warning, danger
    }

    private let label = UILabel(), dot = UIView()
    private var status: Status

    public init(status: Status, text: String, theme: PageTheme) {
        self.status = status
        super.init(frame: .zero)
        label.text = text; label.numberOfLines = 1
        label.font = UIFontMetrics(forTextStyle: .caption2).scaledFont(for: .systemFont(ofSize: 11, weight: .regular))
        label.adjustsFontForContentSizeCategory = true
        dot.translatesAutoresizingMaskIntoConstraints = false
        dot.layer.cornerRadius = 3
        let stack = UIStackView(arrangedSubviews: [dot, label])
        stack.alignment = .center; stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false; addSubview(stack)
        let trailing = stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6)
        trailing.priority = .init(999)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            trailing,
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 3),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -3),
            dot.widthAnchor.constraint(equalToConstant: 6),
            dot.heightAnchor.constraint(equalToConstant: 6),
        ])
        label.setContentHuggingPriority(.required, for: .horizontal)
        setContentHuggingPriority(.required, for: .horizontal)
        label.setContentCompressionResistancePriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        setContentHuggingPriority(.defaultHigh, for: .vertical)
        isAccessibilityElement = true; accessibilityLabel = text
        applyTheme(theme)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    public func update(status: Status, text: String, theme: PageTheme) {
        self.status = status
        label.text = text
        accessibilityLabel = text
        label.invalidateIntrinsicContentSize()
        invalidateIntrinsicContentSize()
        applyTheme(theme)
    }

    public func applyTheme(_ theme: PageTheme) {
        let colors = theme.settings
        let ink: PageColor
        switch status {
        case .neutral: ink = colors.muted
        case .info: ink = colors.info
        case .success: ink = colors.success
        case .warning: ink = colors.warning
        case .danger: ink = colors.danger
        }
        label.textColor = UIColor(ink)
        dot.backgroundColor = UIColor(ink)
        backgroundColor = UIColor(colors.surface.mixed(with: ink, ratio: theme.dark ? 0.14 : 0.09))
        invalidateIntrinsicContentSize()
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        layer.cornerRadius = min(bounds.width, bounds.height) / 2
    }

    public override var intrinsicContentSize: CGSize {
        let labelSize = label.intrinsicContentSize
        return CGSize(
            width: 24 + ceil(max(0, labelSize.width)),
            height: 6 + max(6, ceil(max(0, labelSize.height)))
        )
    }

    public override func sizeThatFits(_ size: CGSize) -> CGSize {
        intrinsicContentSize
    }
}
#endif
