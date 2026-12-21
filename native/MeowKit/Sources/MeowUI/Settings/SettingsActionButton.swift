#if os(iOS)
import UIKit

public extension PageTheme { static var light: PageTheme { PageTheme(dark: false) } }

@MainActor
public final class SettingsActionButton: UIButton, PageThemeable {
    public enum Style: Sendable { case primary, destructive, secondary, tintedPrimary, tintedDestructive, plain, plainDestructive }
    public enum Size: Sendable, Equatable { case regular, dialog, compactCapsule, inlinePlain }
    public var buttonStyle: Style { didSet { setNeedsUpdateConfiguration() } }
    public var isBusy = false { didSet { if oldValue != isBusy { setNeedsUpdateConfiguration() } } }
    private let size: Size
    private var storedTitle: String
    private var storedImage: UIImage?
    private var currentTheme: PageTheme
    private let busySpinner = UIActivityIndicatorView(style: .medium)

    public init(title: String, image: UIImage? = nil, style: Style = .primary, size: Size = .regular,
                theme: PageTheme = .light, action: @escaping @MainActor () -> Void = {}) {
        buttonStyle = style; self.size = size; storedTitle = title; storedImage = image; currentTheme = theme
        super.init(frame: .zero)
        var config = size == .inlinePlain ? UIButton.Configuration.plain() : UIButton.Configuration.filled()
        config.title = title; config.image = image
        config.imagePadding = size == .inlinePlain ? 4 : 8
        switch size {
        case .regular: config.cornerStyle = .fixed; config.background.cornerRadius = 14; config.contentInsets = .zero; heightAnchor.constraint(greaterThanOrEqualToConstant: SettingsVisualMetrics.rowHeight).isActive = true
        case .dialog: config.cornerStyle = .fixed; config.background.cornerRadius = 10; config.contentInsets = .init(top: 9, leading: 16, bottom: 9, trailing: 16); heightAnchor.constraint(greaterThanOrEqualToConstant: 40).isActive = true
        case .compactCapsule: config.cornerStyle = .capsule; config.contentInsets = .init(top: 6, leading: 12, bottom: 6, trailing: 12); config.titleLineBreakMode = .byWordWrapping; heightAnchor.constraint(greaterThanOrEqualToConstant: 30).isActive = true
        case .inlinePlain: config.background.strokeWidth = 0; config.contentInsets = .zero; heightAnchor.constraint(greaterThanOrEqualToConstant: 36).isActive = true
        }
        let textStyle: UIFont.TextStyle = size == .regular ? .body : .subheadline
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { [weak self] attrs in
            var value = attrs; value.font = UIFont.systemFont(ofSize: UIFont.preferredFont(forTextStyle: textStyle, compatibleWith: self?.traitCollection).pointSize, weight: .regular); return value
        }
        configuration = config
        configurationUpdateHandler = { [weak self] button in self?.refresh(button) }
        busySpinner.hidesWhenStopped = true; busySpinner.isUserInteractionEnabled = false; busySpinner.translatesAutoresizingMaskIntoConstraints = false; addSubview(busySpinner)
        NSLayoutConstraint.activate([busySpinner.centerXAnchor.constraint(equalTo: centerXAnchor), busySpinner.centerYAnchor.constraint(equalTo: centerYAnchor)])
        addAction(UIAction { _ in action() }, for: .touchUpInside)
    }
    @available(*, unavailable) public required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    public func setButtonTitle(_ title: String) { storedTitle = title; setNeedsUpdateConfiguration() }
    public func setButtonImage(_ image: UIImage?) { storedImage = image; setNeedsUpdateConfiguration() }
    public func applyTheme(_ theme: PageTheme) { currentTheme = theme; setNeedsUpdateConfiguration() }
    private func refresh(_ button: UIButton) {
        guard var c = button.configuration else { return }; let t = currentTheme.settings
        let resolvedForeground: UIColor
        switch buttonStyle {
        case .primary:
            c.baseBackgroundColor = UIColor(t.accent); resolvedForeground = UIColor(t.onAccent); c.background.strokeWidth = 0
        case .destructive:
            c.baseBackgroundColor = UIColor(t.danger); resolvedForeground = .white; c.background.strokeWidth = 0
        case .secondary:
            c.baseBackgroundColor = UIColor(t.surface); resolvedForeground = UIColor(t.ink)
            c.background.strokeColor = UIColor(t.border); c.background.strokeWidth = SettingsVisualMetrics.cardBorderWidth
        case .tintedPrimary:
            c.baseBackgroundColor = UIColor(t.accent).withAlphaComponent(0.12); resolvedForeground = UIColor(t.accent); c.background.strokeWidth = 0
        case .tintedDestructive:
            c.baseBackgroundColor = UIColor(t.danger).withAlphaComponent(0.12); resolvedForeground = UIColor(t.danger); c.background.strokeWidth = 0
        case .plain:
            c.baseBackgroundColor = .clear; resolvedForeground = UIColor(t.accent); c.background.strokeWidth = 0
        case .plainDestructive:
            c.baseBackgroundColor = .clear; resolvedForeground = UIColor(t.danger); c.background.strokeWidth = 0
        }
        c.title = storedTitle; c.image = storedImage
        if isBusy {
            c.baseForegroundColor = .clear
            c.imageColorTransformer = UIConfigurationColorTransformer { _ in .clear }
            busySpinner.color = resolvedForeground
            busySpinner.startAnimating()
        } else {
            c.baseForegroundColor = resolvedForeground
            c.imageColorTransformer = nil
            busySpinner.stopAnimating()
        }
        button.configuration = c; isUserInteractionEnabled = isEnabled && !isBusy; alpha = isEnabled ? 1 : 0.6
    }
}
#endif
