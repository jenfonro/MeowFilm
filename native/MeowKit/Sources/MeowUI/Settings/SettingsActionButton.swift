#if os(iOS)
import UIKit

/// Pure UIKit rounded primary / destructive / secondary action button for settings and dialogs.
@MainActor
public final class SettingsActionButton: UIButton, PageThemeable {
    public enum Style: Sendable {
        case primary
        case destructive
        case secondary
    }

    public let buttonStyle: Style
    private var currentTheme: PageTheme

    public init(
        title: String,
        style: Style = .primary,
        theme: PageTheme,
        action: @escaping @MainActor () -> Void
    ) {
        self.buttonStyle = style
        self.currentTheme = theme
        super.init(frame: .zero)
        var config = UIButton.Configuration.filled()
        config.title = title
        config.titleLineBreakMode = .byTruncatingTail
        config.cornerStyle = .fixed
        config.background.cornerRadius = 14
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { [weak self] incoming in
            var attrs = incoming
            let base = UIFont.preferredFont(forTextStyle: .body, compatibleWith: self?.traitCollection)
            attrs.font = UIFont.systemFont(ofSize: base.pointSize, weight: .regular)
            return attrs
        }
        configuration = config
        configurationUpdateHandler = { [weak self] button in
            self?.refreshConfiguration(button)
        }
        heightAnchor.constraint(greaterThanOrEqualToConstant: SettingsVisualMetrics.rowMinHeight).isActive = true
        addAction(UIAction { _ in action() }, for: .touchUpInside)
        setNeedsUpdateConfiguration()
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    public func applyTheme(_ theme: PageTheme) {
        currentTheme = theme
        setNeedsUpdateConfiguration()
    }

    private func refreshConfiguration(_ button: UIButton) {
        guard var config = button.configuration else { return }
        let s = currentTheme.settings
        switch buttonStyle {
        case .primary:
            config.baseBackgroundColor = UIColor(s.accent)
            config.baseForegroundColor = UIColor(s.onAccent)
            config.background.strokeWidth = 0
        case .destructive:
            config.baseBackgroundColor = UIColor(s.danger)
            config.baseForegroundColor = .white
            config.background.strokeWidth = 0
        case .secondary:
            config.baseBackgroundColor = UIColor(s.surface)
            config.baseForegroundColor = UIColor(s.ink)
            config.background.strokeWidth = SettingsVisualMetrics.cardBorderWidth
            config.background.strokeColor = UIColor(s.border)
        }
        config.showsActivityIndicator = !button.isEnabled && button.tag == 1
        button.alpha = button.isEnabled ? 1 : 0.6
        button.configuration = config
    }
}
#endif
