#if os(iOS)
import MeowUI
import UIKit

@MainActor
final class FilmEpisodePlaybackOverlayView: UIView {
    private let icon = UIImageView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = UIColor(white: 1.0, alpha: 0x52/255.0)
        layer.cornerRadius = 16
        layer.borderWidth = 1
        layer.borderColor = UIColor(white: 1.0, alpha: 0xA6/255.0).cgColor
        isUserInteractionEnabled = false
        isHidden = true
        icon.contentMode = .scaleAspectFit
        icon.tintColor = .white
        icon.translatesAutoresizingMaskIntoConstraints = false
        addSubview(icon)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 32),
            heightAnchor.constraint(equalToConstant: 32),
            icon.centerXAnchor.constraint(equalTo: centerXAnchor),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 14),
            icon.heightAnchor.constraint(equalToConstant: 14),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(active: Bool, playing: Bool) {
        isHidden = !active
        if active {
            icon.image = PageIcon.image(playing ? .pause : .play, size: 14)
        }
    }
}

@MainActor
final class FilmEpisodeRangeBarView: UIView, PageThemeable {
    private struct EpisodeRangeBucket: Equatable {
        let bucket: Int
        let title: String
        let firstItemID: String
    }

    private let scroll = UIScrollView()
    private let stack = UIStackView()
    private let prefix: String
    private var theme = PageTheme.light
    private var buckets: [EpisodeRangeBucket] = []
    private var buttons: [UIButton] = []
    private var activeBucket: Int?
    private var onSelect: ((String) -> Void)?
    private var heightConstraint: NSLayoutConstraint!
    private var needsScrollToActive = false

    private let horizontalInset: CGFloat
    private let managesVisibility: Bool
    var hasRanges: Bool { !buckets.isEmpty }
    var rangeTitles: [String] { buckets.map(\.title) }
    var preferredWidth: CGFloat {
        buttons.reduce(horizontalInset * 2) { $0 + $1.intrinsicContentSize.width } +
            CGFloat(max(0, buttons.count - 1)) * stack.spacing
    }

    func selectRange(matching title: String) {
        if let bucket = buckets.first(where: { $0.title == title }) { onSelect?(bucket.firstItemID) }
    }

    init(accessibilityPrefix: String, horizontalInset: CGFloat = 16, managesVisibility: Bool = true) {
        self.horizontalInset = horizontalInset
        self.managesVisibility = managesVisibility
        prefix = accessibilityPrefix
        super.init(frame: .zero)
        isHidden = true
        scroll.showsHorizontalScrollIndicator = false
        scroll.alwaysBounceHorizontal = true
        scroll.translatesAutoresizingMaskIntoConstraints = false
        stack.axis = .horizontal
        stack.alignment = .center
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)
        scroll.addSubview(stack)
        heightConstraint = heightAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([
            heightConstraint,
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.topAnchor.constraint(equalTo: topAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor, constant: horizontalInset),
            stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -horizontalInset),
            stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
            stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
            stack.heightAnchor.constraint(equalTo: scroll.frameLayoutGuide.heightAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(items: [FilmDirectoryItem], mode: String, theme: PageTheme, onSelect: @escaping (String) -> Void) {
        self.theme = theme
        self.onSelect = onSelect
        let nextBuckets = Self.makeBuckets(items: items, mode: mode)
        let nextActiveBucket = items.first(where: { $0.active }).map { item -> Int in
            let number = item.episode ?? (item.index + 1)
            return max(0, (number - 1) / 50)
        }
        let activeChanged = nextActiveBucket != activeBucket
        let bucketsChanged = nextBuckets != buckets
        activeBucket = nextActiveBucket

        if bucketsChanged {
            buckets = nextBuckets
            buttons.removeAll()
            stack.arrangedSubviews.forEach {
                stack.removeArrangedSubview($0)
                $0.removeFromSuperview()
            }
            for bucket in nextBuckets {
                var config = UIButton.Configuration.filled()
                config.cornerStyle = .capsule
                config.title = bucket.title
                config.contentInsets = .init(top: 0, leading: 12, bottom: 0, trailing: 12)
                config.background.strokeWidth = 1
                config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer {
                    var attrs = $0
                    attrs.font = .systemFont(ofSize: 12, weight: .regular)
                    return attrs
                }
                let button = UIButton(configuration: config)
                button.translatesAutoresizingMaskIntoConstraints = false
                button.heightAnchor.constraint(equalToConstant: 28).isActive = true
                button.accessibilityIdentifier = "\(prefix).\(bucket.title)"
                let targetID = bucket.firstItemID
                button.addAction(UIAction { [weak self] _ in
                    self?.onSelect?(targetID)
                }, for: .touchUpInside)
                stack.addArrangedSubview(button)
                buttons.append(button)
            }
            if managesVisibility { isHidden = nextBuckets.isEmpty }
            heightConstraint.constant = nextBuckets.isEmpty ? 0 : 28
        }

        applyTheme(theme)

        if activeBucket != nil, (bucketsChanged || activeChanged) {
            scrollToActiveRange(animated: !bucketsChanged)
        }
    }

    func applyTheme(_ theme: PageTheme) {
        self.theme = theme
        for (bucket, button) in zip(buckets, buttons) {
            let selected = bucket.bucket == activeBucket
            var config = button.configuration ?? UIButton.Configuration.filled()
            config.baseBackgroundColor = UIColor(selected ? theme.accent : theme.chip)
            config.baseForegroundColor = UIColor(selected ? theme.onAccent : theme.ink)
            config.background.strokeWidth = selected ? 0 : 1
            config.background.strokeColor = selected ? .clear : UIColor(theme.border)
            button.configuration = config
            button.accessibilityTraits = selected ? [.button, .selected] : .button
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if needsScrollToActive, bounds.width > 0 {
            scrollToActiveRange(animated: false)
        }
    }

    func scrollToActiveRange(animated: Bool) {
        guard bounds.width > 0,
              let activeBucket,
              let index = buckets.firstIndex(where: { $0.bucket == activeBucket }),
              buttons.indices.contains(index) else {
            needsScrollToActive = activeBucket != nil && !buckets.isEmpty
            return
        }
        needsScrollToActive = false
        scroll.layoutIfNeeded()
        let button = buttons[index]
        guard button.frame.width > 0 else {
            needsScrollToActive = true
            return
        }
        scroll.scrollRectToVisible(button.convert(button.bounds, to: scroll).insetBy(dx: -horizontalInset, dy: 0), animated: animated)
    }

    private static func makeBuckets(items: [FilmDirectoryItem], mode: String) -> [EpisodeRangeBucket] {
        guard mode != "movies" else { return [] }
        var firstByBucket: [Int: String] = [:]
        var bucketOrder: [Int] = []
        for item in items {
            let number = item.episode ?? (item.index + 1)
            let bucket = max(0, (number - 1) / 50)
            if firstByBucket[bucket] == nil {
                firstByBucket[bucket] = item.id
                bucketOrder.append(bucket)
            }
        }
        guard bucketOrder.count > 1 else { return [] }
        return bucketOrder.sorted().compactMap { key in
            guard let firstID = firstByBucket[key] else { return nil }
            let start = key * 50 + 1
            return EpisodeRangeBucket(bucket: key, title: "\(start)-\(start + 49)", firstItemID: firstID)
        }
    }
}
#endif
