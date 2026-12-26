// SPDX-License-Identifier: GPL-3.0-only
#if os(iOS)
import UIKit

/// Lightweight centered empty-state label shared by library, browse, queue and picker pages.
@MainActor
public final class PageEmptyStateView: UIView, PageThemeable {
    public let label = UILabel()
    public var text: String? {
        get { label.text }
        set {
            label.text = newValue
            isHidden = newValue?.isEmpty != false
        }
    }
    private var currentTheme: PageTheme?

    public init(text: String = "", theme: PageTheme? = nil) {
        super.init(frame: .zero)
        label.text = text
        label.numberOfLines = 0
        label.textAlignment = .center
        label.font = .systemFont(ofSize: PageTypography.size14, weight: .regular)
        label.adjustsFontForContentSizeCategory = true
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 24),
            label.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -24),
            label.centerXAnchor.constraint(equalTo: centerXAnchor),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.topAnchor.constraint(greaterThanOrEqualTo: topAnchor, constant: 24),
            label.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -24),
        ])
        isHidden = text.isEmpty
        applyTheme(theme ?? PageTheme(dark: traitCollection.userInterfaceStyle == .dark))
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    public func applyTheme(_ theme: PageTheme) {
        currentTheme = theme
        label.textColor = UIColor(theme.muted)
    }
}
#endif
