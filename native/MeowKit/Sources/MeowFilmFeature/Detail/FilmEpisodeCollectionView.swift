#if os(iOS)
import UIKit
import MeowUI

@MainActor
final class FilmTouchScrollView: UIScrollView {
    override func touchesShouldCancel(in view: UIView) -> Bool { true }
}

struct FilmHeroGeometry {
    /// The poster starts slightly enlarged, so shrinking it never uncovers its fixed frame.
    static let restingZoom: CGFloat = 1.12
    let progress: CGFloat
    let zoom: CGFloat
    let translation: CGFloat

    init(offset: CGFloat, height: CGFloat, headerHeight: CGFloat, reduceMotion: Bool) {
        progress = min(1, max(0, offset / max(1, height - headerHeight)))
        zoom = reduceMotion ? 1 : Self.restingZoom - (Self.restingZoom - 1) * progress
        translation = -max(0, offset)
    }

    var headerAlpha: CGFloat { min(1, max(0, 5 * progress - 4)) }
}

/// Darkens only the status bar and header band over poster art and fades out as the header appears.
@MainActor
final class FilmHeroScrimView: UIView {
    override class var layerClass: AnyClass { CAGradientLayer.self }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        alpha = 0
        (layer as? CAGradientLayer)?.colors = [UIColor.black.withAlphaComponent(0.45).cgColor,
                                               UIColor.black.withAlphaComponent(0).cgColor]
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

@MainActor
struct FilmEpisodeListItem {
    let id: String
    let episode: FilmEpisode
    let accessibilityID: String
    var enabled: Bool
    var isActive: Bool = false
    var isPlaying: Bool = false
    let onSelect: (@MainActor () -> Void)?
}

/// Virtualized horizontal episode card rail backed by `MeowUI.IndexedDiffableProjection`.
@MainActor
final class FilmEpisodeCollectionView: UIView, UICollectionViewDelegate, UICollectionViewDelegateFlowLayout {
    private let images: ArtworkImages
    private let layout = UICollectionViewFlowLayout()
    let collectionView: UICollectionView
    private var projection = IndexedDiffableProjection<Int, String, FilmEpisodeListItem>()
    private var dataSource: UICollectionViewDiffableDataSource<Int, String>!
    private var heightConstraint: NSLayoutConstraint!
    private var viewportWidth: CGFloat = 375
    private var cardWidth: CGFloat = 152
    private var cardHeight: CGFloat = 0
    private var theme: PageTheme
    private var lastVisibleAnchorID: String?

    var onVisibleAnchorChanged: ((String) -> Void)?
    var onUserBeginDragging: (() -> Void)?
    var onProgrammaticScrollEnded: (() -> Void)?

    var currentItems: [FilmEpisodeListItem] { projection.items }
    var contentOffset: CGPoint { collectionView.contentOffset }
    func setContentOffset(_ offset: CGPoint, animated: Bool = false) {
        collectionView.setContentOffset(offset, animated: animated)
    }

    @discardableResult
    func scrollToItem(id: String, animated: Bool) -> Bool {
        guard let indexPath = dataSource.indexPath(for: id), !collectionView.bounds.isEmpty else { return false }
        collectionView.layoutIfNeeded()
        collectionView.scrollToItem(at: indexPath, at: .centeredHorizontally, animated: animated)
        return true
    }

    init(images: ArtworkImages, theme: PageTheme) {
        self.images = images
        self.theme = theme
        layout.scrollDirection = .horizontal
        layout.minimumLineSpacing = 10
        layout.minimumInteritemSpacing = 10
        layout.sectionInset = UIEdgeInsets(top: 0, left: 16, bottom: 0, right: 16)
        collectionView = UICollectionView(frame: .zero, collectionViewLayout: layout)
        super.init(frame: .zero)

        collectionView.backgroundColor = .clear
        collectionView.showsHorizontalScrollIndicator = false
        collectionView.showsVerticalScrollIndicator = false
        collectionView.delaysContentTouches = false
        collectionView.delegate = self
        collectionView.register(FilmEpisodeCell.self, forCellWithReuseIdentifier: FilmEpisodeCell.reuseIdentifier)
        collectionView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(collectionView)
        collectionView.pinEdges(to: self)
        heightConstraint = heightAnchor.constraint(equalToConstant: 0)
        heightConstraint.isActive = true

        dataSource = UICollectionViewDiffableDataSource<Int, String>(collectionView: collectionView) { [weak self] cv, indexPath, id in
            let cell = cv.dequeueReusableCell(withReuseIdentifier: FilmEpisodeCell.reuseIdentifier, for: indexPath) as! FilmEpisodeCell
            if let self, let item = self.projection[id] {
                cell.configure(item: item, images: self.images, theme: self.theme)
            }
            return cell
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func apply(items: [FilmEpisodeListItem], viewportWidth: CGFloat, theme: PageTheme) {
        self.theme = theme
        self.viewportWidth = viewportWidth
        collectionView.accessibilityIdentifier = "film.detail.episode-cards"
        layout.scrollDirection = .horizontal
        layout.minimumLineSpacing = 10
        layout.minimumInteritemSpacing = 10
        layout.sectionInset = UIEdgeInsets(top: 0, left: 16, bottom: 0, right: 16)

        let update = projection.update(
            section: 0,
            items: items,
            id: { $0.id },
            isChanged: { prev, next in
                prev.episode != next.episode || prev.enabled != next.enabled || prev.isActive != next.isActive ||
                    prev.isPlaying != next.isPlaying || prev.accessibilityID != next.accessibilityID
            }
        )
        dataSource.applyIfNeeded(update, animatingDifferences: false)
        if items.isEmpty { lastVisibleAnchorID = nil }
        updateCardSize()
    }

    func updateViewportWidth(_ width: CGFloat) {
        let next = width
        guard abs(viewportWidth - next) > 0.5 else { return }
        viewportWidth = next
        updateCardSize()
    }

    func updateAvailability(_ available: Bool) {
        let updatedItems = projection.items.map { item -> FilmEpisodeListItem in
            var copy = item
            copy.enabled = available && item.onSelect != nil
            return copy
        }
        let update = projection.update(
            section: 0,
            items: updatedItems,
            id: { $0.id },
            isChanged: { $0.enabled != $1.enabled }
        )
        guard !update.changedItemIDs.isEmpty else { return }
        for indexPath in collectionView.indexPathsForVisibleItems {
            guard let id = dataSource.itemIdentifier(for: indexPath),
                  let item = projection[id],
                  let cell = collectionView.cellForItem(at: indexPath) as? FilmEpisodeCell else { continue }
            cell.setItemEnabled(item.enabled)
        }
    }

    func applyTheme(_ theme: PageTheme) {
        self.theme = theme
        for cell in collectionView.visibleCells {
            (cell as? FilmEpisodeCell)?.applyTheme(theme)
        }
    }

    func resumeVisibleArtworks() {
        for cell in collectionView.visibleCells {
            (cell as? FilmEpisodeCell)?.resumePendingLoad()
        }
    }

    private func updateCardSize() {
        let width = min(160, max(136, floor((viewportWidth - 42) / 2.25)))
        cardWidth = width
        let titleFont = UIFontMetrics(forTextStyle: .footnote).scaledFont(for: .systemFont(ofSize: 13))
        let summaryFont = UIFontMetrics(forTextStyle: .caption1).scaledFont(for: .systemFont(ofSize: 11.5))
        let maxSummaryHeight = projection.items.map { item -> CGFloat in
            guard !item.episode.summary.isEmpty else { return 0 }
            let rect = (item.episode.summary as NSString).boundingRect(with: CGSize(width: width, height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: summaryFont], context: nil)
            return min(ceil(summaryFont.lineHeight * 3), ceil(rect.height))
        }.max() ?? 0
        let stillHeight = round(width * 9 / 16)
        let titleHeight = ceil(titleFont.lineHeight)
        let target = stillHeight + 5 + titleHeight + (maxSummaryHeight > 0 ? 2 + maxSummaryHeight + 6 : 8)
        if abs(heightConstraint.constant - target) > 0.5 || abs(cardHeight - target) > 0.5 {
            cardHeight = target
            heightConstraint.constant = target
            layout.invalidateLayout()
        }
    }

    func collectionView(_ collectionView: UICollectionView, layout collectionViewLayout: UICollectionViewLayout,
                        sizeForItemAt indexPath: IndexPath) -> CGSize {
        CGSize(width: cardWidth, height: cardHeight)
    }

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        guard let id = dataSource.itemIdentifier(for: indexPath),
              let item = projection[id], item.enabled else { return }
        collectionView.deselectItem(at: indexPath, animated: false)
        item.onSelect?()
    }

    func collectionView(_ collectionView: UICollectionView, willDisplay cell: UICollectionViewCell,
                        forItemAt indexPath: IndexPath) {
        (cell as? FilmEpisodeCell)?.resumePendingLoad()
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        onUserBeginDragging?()
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        reportVisibleAnchorIfChanged()
    }

    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        onProgrammaticScrollEnded?()
        reportVisibleAnchorIfChanged()
    }

    private func reportVisibleAnchorIfChanged() {
        let visiblePaths = collectionView.indexPathsForVisibleItems
        guard !visiblePaths.isEmpty else { return }
        let sorted = visiblePaths.sorted()
        let threshold = collectionView.contentOffset.x + layout.sectionInset.left + cardWidth * 0.35
        let anchorPath = sorted.first { path in
            guard let attrs = collectionView.layoutAttributesForItem(at: path) else { return false }
            return attrs.frame.maxX > threshold
        } ?? sorted.first
        guard let anchorPath,
              let id = dataSource.itemIdentifier(for: anchorPath),
              id != lastVisibleAnchorID else { return }
        lastVisibleAnchorID = id
        onVisibleAnchorChanged?(id)
    }

}

@MainActor
private final class FilmEpisodeCell: UICollectionViewCell {
    static let reuseIdentifier = "film.detail.episode.cell"

    private var artwork: ArtworkView?
    private let playOverlay = FilmEpisodePlaybackOverlayView()
    private var isActive = false
    private var isPlaying = false
    private let heading = UILabel()
    private let summary = UILabel()
    private let textStack = UIStackView()
    private let stack = UIStackView()
    private var currentURL: URL?
    private lazy var feedback = PressFeedback(view: contentView)

    override var isHighlighted: Bool {
        didSet { feedback.setPressed(isHighlighted) }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        heading.font = UIFontMetrics(forTextStyle: .footnote).scaledFont(for: .systemFont(ofSize: 13))
        heading.numberOfLines = 1
        heading.lineBreakMode = .byTruncatingTail
        summary.font = UIFontMetrics(forTextStyle: .caption1).scaledFont(for: .systemFont(ofSize: 11.5))
        summary.numberOfLines = 3
        summary.lineBreakMode = .byTruncatingTail
        textStack.axis = .vertical
        textStack.spacing = 2
        textStack.addArrangedSubview(heading)
        textStack.addArrangedSubview(summary)
        stack.axis = .vertical
        stack.alignment = .fill
        stack.spacing = 5
        stack.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: contentView.topAnchor),
            stack.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: contentView.bottomAnchor),
        ])
        isAccessibilityElement = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func prepareForReuse() {
        super.prepareForReuse()
        feedback.setPressed(false)
        currentURL = nil
        artwork?.load(nil)
        isActive = false
        isPlaying = false
        playOverlay.configure(active: false, playing: false)
        accessibilityIdentifier = nil
        accessibilityLabel = nil
    }

    func resumePendingLoad() {
        guard let currentURL else { return }
        artwork?.load(currentURL)
    }

    private func ensureArtwork(images: ArtworkImages) -> ArtworkView {
        if let artwork { return artwork }
        let created = ArtworkView(size: 0, images: images)
        created.layer.cornerRadius = 8
        created.clipsToBounds = true
        created.portraitCropFocus = true
        created.translatesAutoresizingMaskIntoConstraints = false
        stack.insertArrangedSubview(created, at: 0)
        stack.addArrangedSubview(textStack)
        created.heightAnchor.constraint(equalTo: created.widthAnchor, multiplier: 9.0 / 16.0).isActive = true
        playOverlay.translatesAutoresizingMaskIntoConstraints = false
        created.addSubview(playOverlay)
        NSLayoutConstraint.activate([
            playOverlay.centerXAnchor.constraint(equalTo: created.centerXAnchor),
            playOverlay.centerYAnchor.constraint(equalTo: created.centerYAnchor),
        ])
        artwork = created
        return created
    }

    func configure(item: FilmEpisodeListItem, images: ArtworkImages, theme: PageTheme) {
        let art = ensureArtwork(images: images)
        let episode = item.episode
        if currentURL != episode.artworkURL {
            currentURL = episode.artworkURL
            art.load(episode.artworkURL)
        }
        heading.text = episode.number.map {
            episode.title.isEmpty ? "第 \($0) 集" : "\($0). \(episode.title)"
        } ?? episode.title
        heading.textAlignment = .natural
        summary.text = episode.summary
        summary.isHidden = episode.summary.isEmpty
        accessibilityIdentifier = item.accessibilityID
        accessibilityLabel = [heading.text, episode.summary].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "，")
        setItemEnabled(item.enabled)
        isActive = item.isActive
        isPlaying = item.isPlaying
        applyTheme(theme)
    }

    func setItemEnabled(_ enabled: Bool) {
        contentView.alpha = enabled ? 1 : 0.55
        accessibilityTraits = enabled ? .button : [.button, .notEnabled]
    }

    func applyTheme(_ theme: PageTheme) {
        artwork?.backgroundColor = UIColor(theme.chip)
        heading.textColor = UIColor(theme.ink)
        summary.textColor = UIColor(theme.muted)
        playOverlay.configure(active: isActive, playing: isPlaying)
    }
}
#endif
