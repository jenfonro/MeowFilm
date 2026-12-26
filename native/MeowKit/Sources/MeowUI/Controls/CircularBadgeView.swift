// SPDX-License-Identifier: GPL-3.0-only
#if os(iOS)
import UIKit

/// Shared 26×26pt circular quality/status badge used by music source cards and selection rows.
@MainActor
public final class CircularBadgeView: UIView, PageThemeable {
    public var text: String? {
        didSet {
            label.text = text
            isHidden = text?.isEmpty != false
        }
    }
    private let label = UILabel()
    private var currentTheme = PageTheme()

    public override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = true
        layer.cornerRadius = 13
        label.font = .systemFont(ofSize: 11, weight: .regular)
        label.textAlignment = .center
        label.adjustsFontSizeToFitWidth = true
        label.minimumScaleFactor = 0.7
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            widthAnchor.constraint(equalToConstant: 26),
            heightAnchor.constraint(equalToConstant: 26),
        ])
        isHidden = true
        applyTheme(currentTheme)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    public func applyTheme(_ theme: PageTheme) {
        currentTheme = theme
        backgroundColor = UIColor(theme.accent).withAlphaComponent(0.14)
        label.textColor = UIColor(theme.accent)
    }
}
#endif
