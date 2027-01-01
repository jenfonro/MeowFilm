#if os(iOS)
import MeowUI
import MeowDebug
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
    private var highlightedBucket: Int?
    private var onSelect: ((Int, String) -> Void)?
    private var heightConstraint: NSLayoutConstraint!
    private var needsScrollToHighlighted = false

    private let horizontalInset: CGFloat
    private let managesVisibility: Bool
    var hasRanges: Bool { !buckets.isEmpty }
    var rangeTitles: [String] { buckets.map(\.title) }

    func selectRange(matching title: String) {
        if let bucket = buckets.first(where: { $0.title == title }) {
            onSelect?(bucket.bucket, bucket.firstItemID)
        }
    }

    static func bucket(for item: FilmDirectoryItem) -> Int {
        let number = item.episode ?? (item.index + 1)
        return max(0, (number - 1) / 50)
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

    func configure(items: [FilmDirectoryItem], mode: String, theme: PageTheme, onSelect: @escaping (Int, String) -> Void) {
        let themeChanged = self.theme != theme
        let previousHighlight = highlightedBucket
        self.onSelect = onSelect
        let nextBuckets = Self.makeBuckets(items: items, mode: mode)
        let bucketsChanged = nextBuckets != buckets
        let shouldInitializeHighlight = bucketsChanged
            || highlightedBucket == nil
            || !nextBuckets.contains(where: { $0.bucket == highlightedBucket })

        if shouldInitializeHighlight {
            let activeBucket = items.first(where: { $0.active }).map(Self.bucket(for:))
            if let activeBucket, nextBuckets.contains(where: { $0.bucket == activeBucket }) {
                highlightedBucket = activeBucket
            } else {
                highlightedBucket = nextBuckets.first?.bucket
            }
        }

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
                let bucketKey = bucket.bucket
                let targetID = bucket.firstItemID
                button.addAction(UIAction { [weak self] _ in
                    self?.onSelect?(bucketKey, targetID)
                }, for: .touchUpInside)
                stack.addArrangedSubview(button)
                buttons.append(button)
            }
            if managesVisibility { isHidden = nextBuckets.isEmpty }
            heightConstraint.constant = nextBuckets.isEmpty ? 0 : 28
        }

        if bucketsChanged || previousHighlight != highlightedBucket || themeChanged {
            applyTheme(theme)
        }

        if highlightedBucket != nil, shouldInitializeHighlight {
            scrollToHighlightedRange(animated: false)
        }
    }

    func setHighlightedBucket(_ bucket: Int, animated: Bool) {
        guard highlightedBucket != bucket,
              buckets.contains(where: { $0.bucket == bucket }) else { return }
        highlightedBucket = bucket
        applyTheme(theme)
        scrollToHighlightedRange(animated: animated)
    }

    func applyTheme(_ theme: PageTheme) {
        self.theme = theme
        for (bucket, button) in zip(buckets, buttons) {
            let selected = bucket.bucket == highlightedBucket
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
        if needsScrollToHighlighted, bounds.width > 0 {
            scrollToHighlightedRange(animated: false)
        }
    }

    func scrollToHighlightedRange(animated: Bool) {
        guard bounds.width > 0,
              let highlightedBucket,
              let index = buckets.firstIndex(where: { $0.bucket == highlightedBucket }),
              buttons.indices.contains(index) else {
            needsScrollToHighlighted = highlightedBucket != nil && !buckets.isEmpty
            return
        }
        needsScrollToHighlighted = false
        scroll.layoutIfNeeded()
        let button = buttons[index]
        guard button.frame.width > 0 else {
            needsScrollToHighlighted = true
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

@MainActor
final class FilmEpisodeThumbnailView: UIView, PageThemeable {
    let artwork: ArtworkView
    private var candidates: [URL] = []
    private var candidateIndex = 0
    private var focalY: CGFloat = 0.38
    private var currentURL: URL?
    private var displayIdentity = "episode"
    private var cache: FilmEpisodeFocalCache?
    private(set) var normalizedCropRect = CGRect(x: 0, y: 0, width: 1, height: 1)
    var listImages: ArtworkListImages? { get { artwork.listImages } set { artwork.listImages = newValue } }
    var defersLoadUntilListVisible: Bool { get { artwork.defersLoadUntilListVisible } set { artwork.defersLoadUntilListVisible = newValue } }
    var imageState: String { artwork.debugDescribeImage().state }
    var imageURL: URL? { currentURL }

    init(images: ArtworkImages?) {
        artwork = ArtworkView(size: 0, images: images)
        super.init(frame: .zero)
        clipsToBounds = true
        artwork.portraitCropFocus = false
        artwork.decodeMaxPixelSize = 720
        artwork.crossfadesOnImageChange = true
        artwork.layer.cornerRadius = 0
        addSubview(artwork)
        artwork.onFailure = { [weak self] _ in self?.advance() }
        artwork.onImage = { [weak self] image, _ in
            guard let self else { return }
            self.setNeedsLayout()
            guard let url = self.currentURL, image.size.width > 0, image.size.height > 0,
                  (self.bounds.height == 0 || self.bounds.width / self.bounds.height > image.size.width / image.size.height * 1.12
                    || image.size.height >= image.size.width * 0.75),
                  let cache = self.cache else { return }
            if let cached = cache.cachedFocalY(for: url) {
                self.focalY = cached
                self.setNeedsLayout()
                return
            }
            Task { [weak self] in
                guard let self else { return }
                let value = await cache.focalY(for: url, image: image)
                guard self.currentURL == url else { return }
                self.focalY = value
                self.setNeedsLayout()
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func attachImages(_ images: ArtworkImages) { artwork.attachImages(images) }
    func load(candidates: [URL], displayIdentity: String, focalCache: FilmEpisodeFocalCache?) {
        if self.candidates == candidates && self.displayIdentity == displayIdentity && currentURL != nil { return }
        if self.displayIdentity != displayIdentity {
            focalY = 0.38
            candidateIndex = 0
        }
        if self.displayIdentity == displayIdentity, let currentURL,
           let currentIndex = candidates.firstIndex(of: currentURL) {
            self.candidates = candidates
            candidateIndex = currentIndex
            cache = focalCache
            return
        }
        self.candidates = candidates
        self.displayIdentity = displayIdentity
        candidateIndex = 0
        cache = focalCache
        loadCurrent(displayIdentity: displayIdentity)
    }
    func resumePendingLoad() { artwork.load(currentURL, displayIdentity: displayIdentity) }
    func prepareForReuse() { currentURL = nil; artwork.load(nil) }
    func applyTheme(_ theme: PageTheme) { artwork.applyTheme(theme) }
    private func advance() { candidateIndex += 1; loadCurrent(displayIdentity: displayIdentity) }
    private func loadCurrent(displayIdentity: String) {
        currentURL = candidates.indices.contains(candidateIndex) ? candidates[candidateIndex] : nil
        artwork.load(currentURL, displayIdentity: displayIdentity)
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        guard let image = artwork.image, bounds.width > 0, bounds.height > 0,
              image.size.width > 0, image.size.height > 0,
              bounds.width / bounds.height > image.size.width / image.size.height * 1.12 else {
            artwork.frame = bounds
            normalizedCropRect = CGRect(x: 0, y: 0, width: 1, height: 1)
            return
        }
        let scaledHeight = bounds.width / (image.size.width / image.size.height)
        let offset = min(scaledHeight - bounds.height, max(0, focalY * scaledHeight - bounds.height * 0.5))
        artwork.frame = CGRect(x: 0, y: -offset, width: bounds.width, height: scaledHeight)
        normalizedCropRect = CGRect(x: 0, y: offset / scaledHeight, width: 1, height: bounds.height / scaledHeight)
    }
}
#endif
