// SPDX-License-Identifier: GPL-3.0-only
#if os(iOS)
import UIKit

/// Resting capsule search field shared by management lists and collection headers.
@MainActor
public final class PageSearchCapsuleField: UIView, PageThemeable {
    public let field = UITextField()
    public var placeholder: String? {
        get { field.placeholder }
        set {
            field.placeholder = newValue
            updatePlaceholder()
        }
    }
    public var text: String? {
        get { field.text }
        set { field.text = newValue }
    }
    public var onTextChanged: ((String) -> Void)?
    public var usesSettingsPalette = true {
        didSet { applyTheme(currentTheme) }
    }
    public var onFocusChanged: (() -> Void)?

    private let icon = UIImageView(image: PageIcon.image(.search, size: 16))
    private var currentTheme = PageTheme()
    private var focusObservers: [NSObjectProtocol] = []

    public init(placeholder: String = "搜索", identifier: String? = nil) {
        super.init(frame: .zero)
        accessibilityIdentifier = identifier
        layer.borderWidth = SettingsVisualMetrics.cardBorderWidth
        layer.cornerCurve = .continuous
        clipsToBounds = true
        icon.contentMode = .center
        icon.setContentHuggingPriority(.required, for: .horizontal)
        icon.setContentCompressionResistancePriority(.required, for: .horizontal)
        field.placeholder = placeholder
        field.borderStyle = .none
        field.clearButtonMode = .whileEditing
        field.returnKeyType = .search
        field.autocorrectionType = .no
        field.autocapitalizationType = .none
        field.font = .systemFont(ofSize: PageTypography.size14, weight: .regular)
        field.adjustsFontForContentSizeCategory = true
        field.backgroundColor = .clear
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.addAction(UIAction { [weak self] _ in
            self?.onTextChanged?(self?.field.text ?? "")
        }, for: .editingChanged)
        icon.translatesAutoresizingMaskIntoConstraints = false
        field.translatesAutoresizingMaskIntoConstraints = false
        addSubview(icon)
        addSubview(field)
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 16),
            icon.heightAnchor.constraint(equalToConstant: 16),
            field.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 8),
            field.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            field.topAnchor.constraint(equalTo: topAnchor),
            field.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        heightAnchor.constraint(equalToConstant: PageLayoutMetrics.searchControl).isActive = true
        let center = NotificationCenter.default
        focusObservers = [
            center.addObserver(forName: UITextField.textDidBeginEditingNotification, object: field, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.focusChanged() }
            },
            center.addObserver(forName: UITextField.textDidEndEditingNotification, object: field, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.focusChanged() }
            },
        ]
        applyTheme(currentTheme)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        for observer in focusObservers { NotificationCenter.default.removeObserver(observer) }
    }

    private func focusChanged() {
        updateAppearance()
        onFocusChanged?()
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        layer.cornerRadius = bounds.height / 2
    }

    public func applyTheme(_ theme: PageTheme) {
        currentTheme = theme
        updateAppearance()
        updatePlaceholder()
    }

    private func updateAppearance() {
        let settings = currentTheme.settings
        backgroundColor = UIColor(usesSettingsPalette ? settings.surface : currentTheme.control)
        layer.borderColor = UIColor(field.isFirstResponder ? settings.accent : (usesSettingsPalette ? settings.border : currentTheme.border)).cgColor
        field.textColor = UIColor(usesSettingsPalette ? settings.ink : currentTheme.ink)
        field.tintColor = UIColor(settings.accent)
        icon.tintColor = UIColor(usesSettingsPalette ? settings.muted : currentTheme.muted)
    }

    private func updatePlaceholder() {
        guard let placeholder = field.placeholder else { return }
        let settings = currentTheme.settings
        field.attributedPlaceholder = NSAttributedString(
            string: placeholder,
            attributes: [.foregroundColor: UIColor(usesSettingsPalette ? settings.muted : currentTheme.muted)]
        )
    }
}
#endif
