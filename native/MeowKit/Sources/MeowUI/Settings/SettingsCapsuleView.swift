#if os(iOS)
import UIKit

/// Pure UIKit capsule input container keeping paired inputs (e.g., region + phone, code + send) together.
@MainActor
public final class SettingsCapsuleView: UIStackView, PageThemeable {
    public var stack: UIStackView { self }

    public init(theme: PageTheme) {
        super.init(frame: .zero)
        layer.borderWidth = SettingsVisualMetrics.cardBorderWidth
        clipsToBounds = true
        axis = .horizontal
        alignment = .center
        spacing = 0
        heightAnchor.constraint(greaterThanOrEqualToConstant: SettingsVisualMetrics.rowMinHeight).isActive = true
        applyTheme(theme)
    }

    @available(*, unavailable)
    public required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    public override func layoutSubviews() {
        super.layoutSubviews()
        layer.cornerRadius = bounds.height / 2
    }

    public func applyTheme(_ theme: PageTheme) {
        backgroundColor = UIColor(theme.settings.input)
        layer.borderColor = UIColor(theme.settings.inputBorder).cgColor
    }
}
#endif
