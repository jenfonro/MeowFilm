#if os(iOS)
import UIKit

@MainActor
public final class SelectionCardTableCell: UITableViewCell, PageThemeable {
    public static let reuseIdentifier = "MeowUI.SelectionCardTableCell"

    private let card = UIView()
    private let accentBar = UIView()
    private let badge = CircularBadgeView()
    private let titleLabel = UILabel()
    private let detailLabel = UILabel()
    private let labelStack = UIStackView()
    private let rowStack = UIStackView()
    private let checkView = UIView()
    private let checkIcon = UIImageView(image: PageIcon.system(.checkmark, pointSize: 10))

    private var currentTheme = PageTheme.light
    private var isRowSelected = false
    private var isRowDimmed = false

    public override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        backgroundColor = .clear
        contentView.backgroundColor = .clear
        selectionStyle = .none

        card.layer.cornerRadius = 12
        card.clipsToBounds = true
        card.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(card)

        accentBar.translatesAutoresizingMaskIntoConstraints = false

        badge.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.font = .systemFont(ofSize: 15, weight: .regular)
        titleLabel.numberOfLines = 1
        titleLabel.lineBreakMode = .byTruncatingTail
        detailLabel.font = .systemFont(ofSize: 12, weight: .regular)
        detailLabel.numberOfLines = 0

        labelStack.axis = .vertical
        labelStack.spacing = 3
        labelStack.addArrangedSubview(titleLabel)
        labelStack.addArrangedSubview(detailLabel)
        labelStack.translatesAutoresizingMaskIntoConstraints = false

        rowStack.axis = .horizontal
        rowStack.alignment = .center
        rowStack.spacing = 12
        rowStack.addArrangedSubview(badge)
        rowStack.addArrangedSubview(labelStack)
        rowStack.translatesAutoresizingMaskIntoConstraints = false

        checkView.layer.cornerRadius = 9
        checkView.layer.borderWidth = 1
        checkView.translatesAutoresizingMaskIntoConstraints = false
        checkIcon.contentMode = .scaleAspectFit
        checkIcon.translatesAutoresizingMaskIntoConstraints = false
        checkView.addSubview(checkIcon)

        card.addSubview(accentBar)
        card.addSubview(rowStack)
        card.addSubview(checkView)

        NSLayoutConstraint.activate([
            card.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 16),
            card.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -16),
            card.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 4),
            card.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -4),
            card.heightAnchor.constraint(greaterThanOrEqualToConstant: 52),

            accentBar.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            accentBar.topAnchor.constraint(equalTo: card.topAnchor),
            accentBar.bottomAnchor.constraint(equalTo: card.bottomAnchor),
            accentBar.widthAnchor.constraint(equalToConstant: 3),

            badge.widthAnchor.constraint(equalToConstant: 26),
            badge.heightAnchor.constraint(equalToConstant: 26),

            rowStack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 14),
            rowStack.trailingAnchor.constraint(equalTo: checkView.leadingAnchor, constant: -10),
            rowStack.topAnchor.constraint(greaterThanOrEqualTo: card.topAnchor, constant: 8),
            rowStack.bottomAnchor.constraint(lessThanOrEqualTo: card.bottomAnchor, constant: -8),
            rowStack.centerYAnchor.constraint(equalTo: card.centerYAnchor),

            checkView.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -12),
            checkView.centerYAnchor.constraint(equalTo: card.centerYAnchor),
            checkView.widthAnchor.constraint(equalToConstant: 18),
            checkView.heightAnchor.constraint(equalToConstant: 18),
            checkIcon.centerXAnchor.constraint(equalTo: checkView.centerXAnchor),
            checkIcon.centerYAnchor.constraint(equalTo: checkView.centerYAnchor),
        ])

        applyAppearance()
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    public override func prepareForReuse() {
        super.prepareForReuse()
        titleLabel.text = nil
        detailLabel.text = nil
        detailLabel.isHidden = false
        badge.text = nil
        isRowSelected = false
        isRowDimmed = false
        applyAppearance()
    }

    public func configure(
        title: String,
        detail: String,
        leadingBadgeText: String? = nil,
        selected: Bool,
        dimmed: Bool = false,
        theme: PageTheme
    ) {
        currentTheme = theme
        isRowSelected = selected
        isRowDimmed = dimmed
        titleLabel.text = title
        detailLabel.text = detail
        detailLabel.isHidden = detail.isEmpty
        badge.text = leadingBadgeText ?? ""
        badge.applyTheme(theme)
        applyAppearance()
    }

    public func applyTheme(_ theme: PageTheme) {
        currentTheme = theme
        applyAppearance()
    }

    private func applyAppearance() {
        card.backgroundColor = isRowSelected
            ? UIColor(currentTheme.accent).withAlphaComponent(0.12)
            : UIColor(currentTheme.chip).withAlphaComponent(0.55)
        card.alpha = isRowDimmed ? 0.55 : 1
        accentBar.backgroundColor = UIColor(currentTheme.accent)
        accentBar.isHidden = !isRowSelected
        badge.applyTheme(currentTheme)
        titleLabel.textColor = UIColor(currentTheme.ink)
        detailLabel.textColor = UIColor(currentTheme.muted)
        if isRowSelected {
            checkView.backgroundColor = UIColor(currentTheme.accent)
            checkView.layer.borderWidth = 0
            checkView.layer.borderColor = UIColor(currentTheme.accent).cgColor
            checkIcon.isHidden = false
            checkIcon.tintColor = UIColor(currentTheme.onAccent)
        } else {
            checkView.backgroundColor = .clear
            checkView.layer.borderWidth = 1
            checkView.layer.borderColor = UIColor(currentTheme.border).cgColor
            checkIcon.isHidden = true
        }
    }
}

@MainActor
public final class LoadMoreTableFooterView: UIView, PageThemeable {
    public var onLoadMore: (() -> Void)?
    public var loadMoreAccessibilityIdentifier: String? {
        didSet { button.accessibilityIdentifier = loadMoreAccessibilityIdentifier }
    }

    private let button = UIButton(type: .system)
    private let exhaustedLabel = UILabel()
    private let spinner = UIActivityIndicatorView(style: .medium)

    private var currentTheme = PageTheme.light
    private var hasMore = false
    private var isLoading = false
    private var exhaustedText: String?

    public override init(frame: CGRect) {
        super.init(frame: frame)

        var config = UIButton.Configuration.filled()
        config.title = "加载更多"
        config.cornerStyle = .fixed
        config.background.cornerRadius = 17
        config.background.strokeWidth = 1
        config.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 18, bottom: 0, trailing: 18)
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attrs in
            var updated = attrs
            updated.font = .systemFont(ofSize: 13, weight: .regular)
            return updated
        }
        button.configuration = config
        button.configurationUpdateHandler = { [weak self] button in
            self?.refreshButton(button)
        }
        button.translatesAutoresizingMaskIntoConstraints = false
        button.addAction(UIAction { [weak self] _ in self?.onLoadMore?() }, for: .touchUpInside)

        spinner.hidesWhenStopped = true
        spinner.isUserInteractionEnabled = false
        spinner.translatesAutoresizingMaskIntoConstraints = false

        exhaustedLabel.textAlignment = .center
        exhaustedLabel.font = .systemFont(ofSize: 12, weight: .regular)
        exhaustedLabel.numberOfLines = 1
        exhaustedLabel.translatesAutoresizingMaskIntoConstraints = false

        addSubview(button)
        addSubview(exhaustedLabel)
        button.addSubview(spinner)

        NSLayoutConstraint.activate([
            button.centerXAnchor.constraint(equalTo: centerXAnchor),
            button.centerYAnchor.constraint(equalTo: centerYAnchor),
            button.heightAnchor.constraint(equalToConstant: 34),

            spinner.centerXAnchor.constraint(equalTo: button.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: button.centerYAnchor),

            exhaustedLabel.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 16),
            exhaustedLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -16),
            exhaustedLabel.centerXAnchor.constraint(equalTo: centerXAnchor),
            exhaustedLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])

        applyAppearance()
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    public override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: 44)
    }

    public override func sizeThatFits(_ size: CGSize) -> CGSize {
        CGSize(width: size.width, height: 44)
    }

    public func configure(hasMore: Bool, loading: Bool, exhaustedText: String?, theme: PageTheme) {
        self.hasMore = hasMore
        self.isLoading = loading
        self.exhaustedText = exhaustedText
        self.currentTheme = theme
        applyAppearance()
    }

    public func applyTheme(_ theme: PageTheme) {
        currentTheme = theme
        applyAppearance()
    }

    private func refreshButton(_ button: UIButton) {
        guard var config = button.configuration else { return }
        config.baseBackgroundColor = UIColor(currentTheme.chip)
        config.background.strokeColor = UIColor(currentTheme.border)
        config.background.strokeWidth = 1
        config.baseForegroundColor = isLoading ? .clear : UIColor(currentTheme.ink)
        button.configuration = config
    }

    private func applyAppearance() {
        let text = exhaustedText ?? ""
        if isLoading {
            button.isHidden = false
            button.isEnabled = false
            spinner.color = UIColor(currentTheme.muted)
            spinner.startAnimating()
            exhaustedLabel.isHidden = true
        } else if hasMore {
            button.isHidden = false
            button.isEnabled = true
            spinner.stopAnimating()
            exhaustedLabel.isHidden = true
        } else {
            button.isHidden = true
            button.isEnabled = false
            spinner.stopAnimating()
            exhaustedLabel.text = text
            exhaustedLabel.isHidden = text.isEmpty
        }
        exhaustedLabel.textColor = UIColor(currentTheme.muted)
        spinner.color = UIColor(currentTheme.muted)
        button.setNeedsUpdateConfiguration()
    }
}
#endif
