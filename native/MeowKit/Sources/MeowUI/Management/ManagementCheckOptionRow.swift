#if os(iOS)
import UIKit

@MainActor
public final class ManagementCheckOptionRow: UIControl, PageThemeable {
    public private(set) var isChecked: Bool
    private var appliedTheme: PageTheme?
    private let titleLabel = UILabel()
    private let subtitleLabel = UILabel()
    private let checkmark = UIImageView()

    public init(title: String, subtitle: String?, isChecked: Bool) {
        self.isChecked = isChecked
        super.init(frame: .zero)
        titleLabel.text = title
        subtitleLabel.text = subtitle
        subtitleLabel.isHidden = subtitle?.isEmpty ?? true
        titleLabel.font = .preferredFont(forTextStyle: .body)
        subtitleLabel.font = .preferredFont(forTextStyle: .footnote)
        titleLabel.adjustsFontForContentSizeCategory = true
        subtitleLabel.adjustsFontForContentSizeCategory = true
        subtitleLabel.numberOfLines = 0
        checkmark.contentMode = .scaleAspectFit
        let labels = UIStackView(arrangedSubviews: [titleLabel, subtitleLabel])
        labels.axis = .vertical
        labels.spacing = 3
        let row = UIStackView(arrangedSubviews: [labels, checkmark])
        row.axis = .horizontal
        row.isUserInteractionEnabled = false
        titleLabel.isUserInteractionEnabled = false
        subtitleLabel.isUserInteractionEnabled = false
        checkmark.isUserInteractionEnabled = false
        row.alignment = .center
        row.spacing = 12
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            row.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
            checkmark.widthAnchor.constraint(equalToConstant: 22),
            checkmark.heightAnchor.constraint(equalToConstant: 22),
        ])
        addTarget(self, action: #selector(toggle), for: .touchUpInside)
        accessibilityTraits = [.button]
        accessibilityLabel = title
        updateCheckmark()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc public func toggle() { setChecked(!isChecked) }

    public func setChecked(_ checked: Bool) {
        guard isChecked != checked else { return }
        isChecked = checked
        updateCheckmark()
        sendActions(for: .valueChanged)
    }

    public func applyTheme(_ theme: PageTheme) {
        appliedTheme = theme
        titleLabel.textColor = UIColor(theme.ink)
        subtitleLabel.textColor = UIColor(theme.muted)
        backgroundColor = UIColor(theme.panel)
        layer.cornerRadius = 10
        layer.borderWidth = 1
        layer.borderColor = UIColor(theme.border).cgColor
        if isChecked {
            let symbol = UIImage(systemName: "checkmark.circle.fill")
            checkmark.image = symbol?.applyingSymbolConfiguration(UIImage.SymbolConfiguration(paletteColors: [UIColor(theme.accent), UIColor(theme.onAccent)]))
        } else {
            checkmark.image = UIImage(systemName: "circle")?.withTintColor(UIColor(theme.border), renderingMode: .alwaysOriginal)
        }
        accessibilityValue = isChecked ? "已选中" : "未选中"
    }

    private func updateCheckmark() {
        if window != nil {
            applyTheme(currentTheme)
        } else {
            checkmark.image = UIImage(systemName: isChecked ? "checkmark.circle.fill" : "circle")
            accessibilityValue = isChecked ? "已选中" : "未选中"
        }
    }

    private var currentTheme: PageTheme { appliedTheme ?? PageTheme() }
}
#endif
