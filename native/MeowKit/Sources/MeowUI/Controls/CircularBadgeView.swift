// SPDX-License-Identifier: GPL-3.0-only
#if os(iOS)
import UIKit

/// A single 26pt slot for a provider logo or a circular text badge.
@MainActor
public final class CircularBadgeView: UIView, PageThemeable {
    private let logo = UIImageView()
    public func configure(text: String?, logoName: String?) {
        logo.image = logoName.flatMap { UIImage(named: $0) }
        logo.isHidden = logo.image == nil
        label.text = logo.isHidden ? text : nil
        isHidden = logo.isHidden && label.text?.isEmpty != false
        layer.cornerRadius = logo.isHidden ? 13 : 7
        applyTheme(currentTheme)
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
        logo.contentMode = .scaleAspectFill
        logo.isHidden = true
        addSubview(logo)
        logo.pinEdges(to: self)
        let width = widthAnchor.constraint(equalToConstant: 26)
        width.priority = UILayoutPriority(999)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: centerXAnchor),
            label.widthAnchor.constraint(equalTo: widthAnchor, multiplier: 22.0 / 26.0),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            width,
            heightAnchor.constraint(equalToConstant: 26),
        ])
        isHidden = true
        applyTheme(currentTheme)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    public func applyTheme(_ theme: PageTheme) {
        currentTheme = theme
        backgroundColor = logo.isHidden ? UIColor(theme.accent).withAlphaComponent(0.14) : .clear
        label.textColor = UIColor(theme.accent)
    }
}
#endif
