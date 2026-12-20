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
    var onNearEnd: (@MainActor () -> Void)?
    private var theme: PageTheme

    var currentItems: [FilmEpisodeListItem] { projection.items }
    var contentOffset: CGPoint { collectionView.contentOffset }
    func setContentOffset(_ offset: CGPoint, animated: Bool = false) {
        collectionView.setContentOffset(offset, animated: animated)
    }

    func scrollToItem(id: String, animated: Bool) {
        guard let indexPath = dataSource.indexPath(for: id), !collectionView.bounds.isEmpty else { return }
        collectionView.layoutIfNeeded()
        collectionView.scrollToItem(at: indexPath, at: .centeredHorizontally, animated: animated)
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
        let hasAnySummary = projection.items.contains { !$0.episode.summary.isEmpty }
        let titleFont = UIFontMetrics(forTextStyle: .footnote).scaledFont(for: .systemFont(ofSize: 13))
        let summaryFont = UIFontMetrics(forTextStyle: .caption1).scaledFont(for: .systemFont(ofSize: 11.5))
        let stillHeight = round(width * 9 / 16)
        let titleHeight = ceil(titleFont.lineHeight)
        let summaryHeight = ceil(summaryFont.lineHeight * 3)
        let target = stillHeight + 5 + titleHeight + (hasAnySummary ? 2 + summaryHeight + 6 : 8)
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
        if !currentItems.isEmpty && indexPath.item >= max(0, currentItems.count - 2) {
            onNearEnd?()
        }
    }

}

@MainActor
private final class FilmEpisodeCell: UICollectionViewCell {
    static let reuseIdentifier = "film.detail.episode.cell"

    private var artwork: ArtworkView?
    private let playOverlay = UIView()
    private let playIcon = UIImageView()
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
        stack.pinEdges(to: contentView)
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
        playOverlay.isHidden = true
        playIcon.isHidden = true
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
        playOverlay.isUserInteractionEnabled = false
        playOverlay.backgroundColor = UIColor.black.withAlphaComponent(0.28)
        playOverlay.isHidden = true
        playOverlay.translatesAutoresizingMaskIntoConstraints = false
        playIcon.contentMode = .scaleAspectFit
        playIcon.tintColor = .white
        playIcon.isHidden = true
        playIcon.translatesAutoresizingMaskIntoConstraints = false
        created.addSubview(playOverlay)
        playOverlay.addSubview(playIcon)
        NSLayoutConstraint.activate([
            playOverlay.leadingAnchor.constraint(equalTo: created.leadingAnchor),
            playOverlay.trailingAnchor.constraint(equalTo: created.trailingAnchor),
            playOverlay.topAnchor.constraint(equalTo: created.topAnchor),
            playOverlay.bottomAnchor.constraint(equalTo: created.bottomAnchor),
            playIcon.centerXAnchor.constraint(equalTo: playOverlay.centerXAnchor),
            playIcon.centerYAnchor.constraint(equalTo: playOverlay.centerYAnchor),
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
        updateActiveAppearance(theme: theme)
    }

    private func updateActiveAppearance(theme: PageTheme) {
        guard let artwork else { return }
        artwork.layer.borderWidth = isActive ? 2 : 0
        artwork.layer.borderColor = isActive ? UIColor(theme.accent).cgColor : UIColor.clear.cgColor
        playOverlay.isHidden = !isActive
        playIcon.isHidden = !isActive
        if isActive {
            playIcon.image = UIImage(
                systemName: isPlaying ? "pause.fill" : "play.fill",
                withConfiguration: UIImage.SymbolConfiguration(pointSize: 14, weight: .regular)
            )
        }
    }
}
#endif
