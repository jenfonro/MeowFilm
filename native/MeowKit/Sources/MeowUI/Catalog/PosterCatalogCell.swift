#if os(iOS)
import UIKit
import MeowDebug

/// Three complete posters and a small part of the next poster fit in the viewport.
public struct PosterCatalogMetrics: Sendable {
    public static let inset: CGFloat = 16
    public static let spacing: CGFloat = 10
    public let width: CGFloat
    public var posterHeight: CGFloat { width * 1.5 }
    public var height: CGFloat { height(showsLabel: false) }
    public func height(showsLabel: Bool) -> CGFloat { posterHeight + (showsLabel ? 59 : 39) }
    public static func cardHeight(width: CGFloat, showsLabel: Bool = false) -> CGFloat {
        width * 1.5 + (showsLabel ? 59 : 39)
    }

    public init(viewportWidth: CGFloat) {
        width = max(1, (viewportWidth - Self.inset - Self.spacing * 3) / 3.2)
    }
}

public struct PosterCatalogArtwork {
    public let id: AnyHashable?
    public let placeholderSymbol: PageIcon.SystemSymbol?
    public let cached: @MainActor () -> UIImage?
    public let load: @MainActor () async -> UIImage?

    public init(
        id: AnyHashable?,
        placeholderSymbol: PageIcon.SystemSymbol? = nil,
        cached: @escaping @MainActor () -> UIImage?,
        load: @escaping @MainActor () async -> UIImage?
    ) {
        self.id = id
        self.placeholderSymbol = placeholderSymbol
        self.cached = cached
        self.load = load
    }

    public static func url(_ url: URL?, images: ArtworkImages, listImages: ArtworkListImages? = nil) -> Self {
        Self(
            id: url.map { AnyHashable($0) },
            cached: {
                guard let url else { return nil }
                if let image = listImages?.cached(url, maxPixelSize: ArtworkImages.DecodeBucket.card.rawValue) { return image }
                guard let hit = images.cachedBucketed(url, maxPixelSize: ArtworkImages.DecodeBucket.card.rawValue) else { return nil }
                listImages?.keep(hit.image, for: url, bucket: hit.bucket)
                return hit.image
            },
            load: {
                guard let url else { return nil }
                guard let image = try? await images.read(url, maxPixelSize: ArtworkImages.DecodeBucket.card.rawValue).0 else { return nil }
                listImages?.keep(image, for: url, bucket: .card)
                return image
            }
        )
    }

    public static func urls(_ urls: [URL], images: ArtworkImages, listImages: ArtworkListImages? = nil) -> Self {
        let ordered = urls.reduce(into: [URL]()) { result, url in
            if !result.contains(url) { result.append(url) }
        }
        return Self(
            id: ordered.isEmpty ? nil : AnyHashable(ordered),
            cached: {
                for url in ordered {
                    if let image = listImages?.cached(url, maxPixelSize: ArtworkImages.DecodeBucket.card.rawValue) { return image }
                    if let hit = images.cachedBucketed(url, maxPixelSize: ArtworkImages.DecodeBucket.card.rawValue) {
                        listImages?.keep(hit.image, for: url, bucket: hit.bucket)
                        return hit.image
                    }
                }
                return nil
            },
            load: {
                for url in ordered {
                    if let image = try? await images.read(url, maxPixelSize: ArtworkImages.DecodeBucket.card.rawValue).0 {
                        listImages?.keep(image, for: url, bucket: .card)
                        return image
                    }
                }
                return nil
            }
        )
    }

}

public struct PosterCatalogCard: Equatable {
    public let id: String
    public let title: String
    public let textBadge: String
    public let label: String
    public let accessibilityIdentifier: String
    public let artwork: PosterCatalogArtwork

    public init(
        id: String,
        title: String,
        textBadge: String = "",
        label: String = "",
        accessibilityIdentifier: String,
        artwork: PosterCatalogArtwork
    ) {
        self.id = id
        self.title = title
        self.textBadge = textBadge
        self.label = label
        self.accessibilityIdentifier = accessibilityIdentifier
        self.artwork = artwork
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.title == rhs.title && lhs.textBadge == rhs.textBadge &&
            lhs.label == rhs.label && lhs.accessibilityIdentifier == rhs.accessibilityIdentifier &&
            lhs.artwork.id == rhs.artwork.id
    }
}

public struct PosterCatalogSection: Equatable {
    public let id: String
    public let title: String
    public let hasMore: Bool
    public let actionTitle: String?
    public let isLoading: Bool
    public let statusText: String
    public let items: [PosterCatalogCard]

    public init(
        id: String,
        title: String,
        hasMore: Bool,
        actionTitle: String? = nil,
        isLoading: Bool = false,
        statusText: String,
        items: [PosterCatalogCard]
    ) {
        self.id = id
        self.title = title
        self.hasMore = hasMore
        self.actionTitle = actionTitle
        self.isLoading = isLoading
        self.statusText = statusText
        self.items = items
    }
}

@MainActor
public final class PosterCatalogCell: UICollectionViewCell, PageThemeable, DebugImageInspectable {
    public static let reuseIdentifier = "PosterCatalogCell"

    private let posterContainer = UIView()
    private let imageView = UIImageView()
    private let placeholder = UIImageView()
    private var artworkSpec: PosterCatalogArtwork?
    private var cardID: String?
    private var displayedArtworkID: AnyHashable?
    private var pendingLoad: Task<Void, Never>?
    private var lastLoadFailed = false

    public func debugDescribeImage() -> DebugImageSnapshot {
        let loading = pendingLoad != nil
        return DebugImageSnapshot(state: loading ? "loading" : lastLoadFailed ? "failed" : imageView.image != nil ? "loaded" : "idle", address: artworkSpec?.id.map(String.init(describing:)) ?? "", slot: nil, admitted: imageView.image != nil, hasSource: artworkSpec?.id != nil, pixelWidth: imageView.image?.cgImage?.width ?? 0, pixelHeight: imageView.image?.cgImage?.height ?? 0, canRetry: lastLoadFailed, errorCode: lastLoadFailed ? "IMAGE_LOAD_FAILED" : nil)
    }

    private let titleLabel = UILabel()
    private let badge = UILabel(), sourceLabel = UILabel()
    private let badgeContainer = UIView(), sourceContainer = UIView()
    private lazy var feedback = PressFeedback(view: contentView)

    public override var isHighlighted: Bool {
        didSet { feedback.setPressed(isHighlighted) }
    }

    public override init(frame: CGRect) {
        super.init(frame: frame)
        posterContainer.clipsToBounds = true
        posterContainer.layer.cornerRadius = PageCornerRadius.card
        imageView.contentMode = .scaleAspectFill
        imageView.clipsToBounds = true
        placeholder.contentMode = .scaleAspectFit
        placeholder.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 22, weight: .regular)
        posterContainer.addSubview(imageView)
        posterContainer.addSubview(placeholder)
        contentView.addSubview(posterContainer)

        titleLabel.font = .systemFont(ofSize: 13, weight: .regular)
        titleLabel.numberOfLines = 2
        titleLabel.lineBreakMode = .byTruncatingTail
        contentView.addSubview(titleLabel)
        badge.font = .systemFont(ofSize: 10, weight: .regular)
        badge.textColor = .white
        badge.textAlignment = .center
        badge.lineBreakMode = .byTruncatingTail
        badge.accessibilityIdentifier = "poster.badge"
        badgeContainer.backgroundColor = UIColor(PageColor(rgb: 0xf97316))
        badgeContainer.layer.cornerRadius = 8
        badgeContainer.layer.shadowColor = UIColor.black.cgColor
        badgeContainer.layer.shadowOpacity = 0.18
        badgeContainer.layer.shadowRadius = 8
        badgeContainer.layer.shadowOffset = CGSize(width: 0, height: 8)
        badgeContainer.accessibilityIdentifier = "poster.badge.container"
        sourceLabel.font = .systemFont(ofSize: 10, weight: .regular)
        sourceLabel.textAlignment = .center
        sourceLabel.lineBreakMode = .byTruncatingTail
        sourceLabel.accessibilityIdentifier = "poster.label"
        sourceContainer.layer.cornerRadius = 8
        sourceContainer.layer.borderWidth = 1
        sourceContainer.accessibilityIdentifier = "poster.label.container"
        badgeContainer.addSubview(badge)
        sourceContainer.addSubview(sourceLabel)
        contentView.addSubview(badgeContainer)
        contentView.addSubview(sourceContainer)
        isAccessibilityElement = true
        accessibilityTraits = .button
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    public func configure(card: PosterCatalogCard, theme: PageTheme, loadArtwork: Bool = true) {
        let spec = card.artwork
        let retainExisting = !card.id.isEmpty && cardID == card.id
        cardID = card.id
        placeholder.image = spec.placeholderSymbol.map { PageIcon.system($0, pointSize: PageIconMetrics.Size.pageHeader) }
        configureArtwork(spec, loadImmediately: loadArtwork, retainExisting: retainExisting)
        titleLabel.text = card.title
        badge.text = card.textBadge
        badge.isHidden = card.textBadge.isEmpty
        badgeContainer.isHidden = card.textBadge.isEmpty
        sourceLabel.text = card.label
        sourceLabel.isHidden = card.label.isEmpty
        sourceContainer.isHidden = card.label.isEmpty
        applyTheme(theme)
        accessibilityLabel = [card.title, card.textBadge, card.label].filter { !$0.isEmpty }.joined(separator: "，")
        accessibilityIdentifier = card.accessibilityIdentifier
        setNeedsLayout()
    }

    private func configureArtwork(_ spec: PosterCatalogArtwork, loadImmediately: Bool, retainExisting: Bool) {
        lastLoadFailed = false
        guard let id = spec.id else {
            cancelPendingLoad()
            artworkSpec = nil
            displayedArtworkID = nil
            imageView.image = nil
            placeholder.isHidden = placeholder.image == nil
            return
        }
        let sameArtworkID = artworkSpec?.id == id
        artworkSpec = spec
        if sameArtworkID && (displayedArtworkID == id || (pendingLoad != nil && loadImmediately)) { return }
        cancelPendingLoad()
        if let image = spec.cached() {
            if imageView.image !== image { imageView.image = image }
            displayedArtworkID = id
            placeholder.isHidden = true
            return
        }
        if !sameArtworkID && !retainExisting {
            imageView.image = nil
            displayedArtworkID = nil
        }
        placeholder.isHidden = imageView.image != nil || placeholder.image == nil
        if loadImmediately { startLoad(expectedID: id, loader: spec.load) }
    }

    private func startLoad(expectedID: AnyHashable, loader: @escaping @MainActor () async -> UIImage?) {
        pendingLoad = Task { [weak self] in
            let image = await loader()
            guard !Task.isCancelled, let self, self.artworkSpec?.id == expectedID else { return }
            self.pendingLoad = nil
            guard let image else { self.lastLoadFailed = true; return }
            self.displayedArtworkID = expectedID
            self.imageView.image = image
            self.placeholder.isHidden = true
        }
    }

    public func applyTheme(_ theme: PageTheme) {
        posterContainer.backgroundColor = UIColor(theme.chip)
        placeholder.tintColor = UIColor(theme.muted.mixed(with: theme.ink, ratio: 0.25))
        titleLabel.textColor = UIColor(theme.ink)
        sourceLabel.textColor = UIColor(PageColor(rgb: theme.dark ? 0x9ca3af : 0x6b7280))
        sourceContainer.backgroundColor = theme.dark ? UIColor.white.withAlphaComponent(0.06) : UIColor(PageColor(rgb: 0xf8fafc))
        sourceContainer.layer.borderColor = (theme.dark ? UIColor.white.withAlphaComponent(0.1) : UIColor(PageColor(rgb: 0xe2e8f0))).cgColor
    }

    public override func layoutSubviews() {
        feedback.layoutAtRest { super.layoutSubviews() }
        let height = contentView.bounds.width * 1.5
        posterContainer.frame = CGRect(x: 0, y: 0, width: contentView.bounds.width, height: height)
        imageView.frame = posterContainer.bounds
        if !placeholder.isHidden {
            placeholder.frame = CGRect(x: (posterContainer.bounds.width - 28) / 2,
                                       y: (posterContainer.bounds.height - 28) / 2, width: 28, height: 28)
        }
        titleLabel.frame = CGRect(x: 0, y: height + 7, width: contentView.bounds.width, height: 32)
        if !badgeContainer.isHidden {
            let badgeWidth = min(contentView.bounds.width * 0.7, ceil(badge.intrinsicContentSize.width) + 16)
            badgeContainer.frame = CGRect(x: contentView.bounds.width - badgeWidth - 8, y: 8, width: badgeWidth, height: 19)
            badge.frame = badgeContainer.bounds.insetBy(dx: 8, dy: 2)
            badgeContainer.layer.shadowPath = UIBezierPath(roundedRect: badgeContainer.bounds, cornerRadius: 8).cgPath
        }
        if !sourceContainer.isHidden {
            let sourceWidth = min(contentView.bounds.width, ceil(sourceLabel.intrinsicContentSize.width) + 18)
            sourceContainer.frame = CGRect(x: (contentView.bounds.width - sourceWidth) / 2, y: height + 41, width: sourceWidth, height: 18)
            sourceLabel.frame = sourceContainer.bounds.insetBy(dx: 9, dy: 3)
        }
    }

    public override func prepareForReuse() {
        super.prepareForReuse()
        resetPressFeedback()
        cancelPendingLoad()
        lastLoadFailed = false
        artworkSpec = nil
        cardID = nil
        displayedArtworkID = nil
        imageView.image = nil
        placeholder.isHidden = false
    }

    /// Detaches only the local UI task without cancelling upstream image downloads.
    private func cancelPendingLoad() {
        lastLoadFailed = false
        pendingLoad?.cancel()
        pendingLoad = nil
    }

    public func resumePendingLoad() {
        guard let spec = artworkSpec, let id = spec.id, displayedArtworkID != id, pendingLoad == nil else { return }
        if let image = spec.cached() {
            if imageView.image !== image { imageView.image = image }
            displayedArtworkID = id
            placeholder.isHidden = true
            return
        }
        startLoad(expectedID: id, loader: spec.load)
    }

    public override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { resetPressFeedback() }
    }

    public func resetPressFeedback() {
        isHighlighted = false
        feedback.reset()
    }
}

@MainActor
final class PosterSectionHeaderView: UICollectionReusableView, PageThemeable {
    static let reuseIdentifier = "PosterSectionHeaderView"
    private static let chevronImage = PageIcon.system(.chevronForward, pointSize: 12)
    private let titleButton = UIButton(type: .system)
    private let actionButton = UIButton(type: .system)
    private var onMore: (() -> Void)?
    private var onAction: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        var configuration = UIButton.Configuration.plain()
        configuration.imagePlacement = .trailing
        configuration.imagePadding = 8
        configuration.contentInsets = .zero
        configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer {
            var attributes = $0; attributes.font = .systemFont(ofSize: 18); return attributes
        }
        titleButton.configuration = configuration
        titleButton.contentHorizontalAlignment = .leading
        titleButton.titleLabel?.lineBreakMode = .byTruncatingTail
        titleButton.accessibilityTraits.insert(.header)
        titleButton.addAction(UIAction { [weak self] _ in self?.onMore?() }, for: .touchUpInside)

        actionButton.titleLabel?.font = .systemFont(ofSize: 13)
        actionButton.contentHorizontalAlignment = .trailing
        actionButton.addAction(UIAction { [weak self] _ in self?.onAction?() }, for: .touchUpInside)

        addSubview(titleButton)
        addSubview(actionButton)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func prepareForReuse() {
        super.prepareForReuse()
        onMore = nil
        onAction = nil
        titleButton.accessibilityIdentifier = nil
        titleButton.accessibilityLabel = nil
        actionButton.accessibilityIdentifier = nil
        actionButton.accessibilityLabel = nil
    }

    func configure(
        title: String,
        theme: PageTheme,
        moreAccessibilityID: String,
        onMore: (() -> Void)?,
        actionTitle: String? = nil,
        onAction: (() -> Void)? = nil
    ) {
        self.onMore = onMore
        self.onAction = onAction
        var configuration = titleButton.configuration ?? .plain()
        configuration.title = title
        configuration.image = onMore == nil ? nil : Self.chevronImage
        configuration.baseForegroundColor = UIColor(theme.ink)
        titleButton.configuration = configuration
        titleButton.isUserInteractionEnabled = onMore != nil
        titleButton.accessibilityTraits = onMore == nil ? .header : [.button, .header]
        titleButton.accessibilityIdentifier = onMore == nil ? nil : moreAccessibilityID
        titleButton.accessibilityLabel = onMore == nil ? title : "查看更多\(title)"

        let hasAction = actionTitle != nil && onAction != nil
        actionButton.isHidden = !hasAction
        actionButton.setTitle(actionTitle, for: .normal)
        actionButton.setTitleColor(UIColor(theme.muted), for: .normal)
        actionButton.accessibilityIdentifier = hasAction ? "\(moreAccessibilityID).action" : nil
        actionButton.accessibilityLabel = actionTitle
        setNeedsLayout()
    }

    func applyTheme(_ theme: PageTheme) {
        var configuration = titleButton.configuration ?? .plain()
        configuration.baseForegroundColor = UIColor(theme.ink)
        titleButton.configuration = configuration
        actionButton.setTitleColor(UIColor(theme.muted), for: .normal)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let actionWidth: CGFloat = actionButton.isHidden
            ? 0
            : max(44, ceil(actionButton.intrinsicContentSize.width) + 8)
        actionButton.frame = CGRect(x: max(0, bounds.width - actionWidth), y: 0, width: actionWidth, height: bounds.height)
        let availableWidth = max(0, bounds.width - (actionWidth > 0 ? actionWidth + 8 : 0))
        let width = onMore == nil ? availableWidth : min(availableWidth, ceil(titleButton.intrinsicContentSize.width))
        titleButton.frame = CGRect(x: 0, y: 0, width: width, height: bounds.height)
    }
}

@MainActor
final class PosterEmptyCell: UICollectionViewCell, PageThemeable {
    static let reuseIdentifier = "PosterEmptyCell"
    let label = UILabel()
    let activity = UIActivityIndicatorView(style: .medium)

    func applyTheme(_ theme: PageTheme) {
        label.textColor = UIColor(theme.muted)
        activity.color = UIColor(theme.muted)
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        label.font = .systemFont(ofSize: 13)
        label.textAlignment = .center
        activity.hidesWhenStopped = true
        contentView.addSubview(label)
        contentView.addSubview(activity)
        label.pinEdges(to: contentView)
        activity.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            activity.centerXAnchor.constraint(equalTo: contentView.centerXAnchor),
            activity.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}
#endif
