#if os(iOS)
import UIKit
import MeowUI

/// Shared virtualized rail: stable identity projection, horizontal layout, theme and artwork lifecycle.
@MainActor
class FilmHorizontalRailView<Item, Cell: UICollectionViewCell>: UIView, UICollectionViewDelegate, PageThemeable {
    let images: ArtworkImages
    private let listImages: ArtworkListImages
    var theme: PageTheme
    var itemSize: CGSize {
        didSet { if itemSize != oldValue { collectionView.collectionViewLayout.invalidateLayout() } }
    }
    var onSelect: ((Item) -> Void)?
    private let collectionView: UICollectionView
    private let emptyLabel = UILabel()
    private var projection = IndexedDiffableProjection<Int, String, Item>()
    private var dataSource: UICollectionViewDiffableDataSource<Int, String>!
    private var heightConstraint: NSLayoutConstraint!
    private let configure: (Cell, Item, ArtworkImages, ArtworkListImages, PageTheme) -> Void
    private let applyCellTheme: (Cell, PageTheme) -> Void
    private let resume: (Cell) -> Void
    private let retainURLs: ([Item]) -> Set<URL>

    init(images: ArtworkImages, theme: PageTheme, size: CGSize, emptyText: String, reuseIdentifier: String,
         configure: @escaping (Cell, Item, ArtworkImages, ArtworkListImages, PageTheme) -> Void,
         applyTheme: @escaping (Cell, PageTheme) -> Void, resume: @escaping (Cell) -> Void,
         retainURLs: @escaping ([Item]) -> Set<URL>) {
        let listImages = ArtworkListImages()
        self.listImages = listImages
        self.images = images
        self.theme = theme
        itemSize = size
        self.configure = configure
        applyCellTheme = applyTheme
        self.resume = resume
        self.retainURLs = retainURLs
        collectionView = UICollectionView(frame: .zero, collectionViewLayout: UICollectionViewFlowLayout())
        super.init(frame: .zero)
        let configuration = UICollectionViewCompositionalLayoutConfiguration()
        configuration.scrollDirection = .horizontal
        collectionView.collectionViewLayout = UICollectionViewCompositionalLayout(sectionProvider: { [weak self] _, _ in
            guard let self else { return nil }
            let size = NSCollectionLayoutSize(widthDimension: .absolute(self.itemSize.width), heightDimension: .absolute(self.itemSize.height))
            let item = NSCollectionLayoutItem(layoutSize: .init(widthDimension: .fractionalWidth(1), heightDimension: .fractionalHeight(1)))
            let section = NSCollectionLayoutSection(group: .vertical(layoutSize: size, subitems: [item]))
            section.interGroupSpacing = 12
            section.contentInsets = .init(top: 0, leading: 16, bottom: 0, trailing: 16)
            return section
        }, configuration: configuration)
        collectionView.backgroundColor = .clear
        collectionView.showsHorizontalScrollIndicator = false
        collectionView.delaysContentTouches = false
        collectionView.delegate = self
        collectionView.register(Cell.self, forCellWithReuseIdentifier: reuseIdentifier)
        collectionView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(collectionView)
        collectionView.pinEdges(to: self)
        emptyLabel.text = emptyText
        emptyLabel.font = .systemFont(ofSize: 14)
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(emptyLabel)
        NSLayoutConstraint.activate([
            emptyLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            emptyLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        heightConstraint = heightAnchor.constraint(equalToConstant: size.height + 4)
        heightConstraint.isActive = true
        dataSource = UICollectionViewDiffableDataSource<Int, String>(collectionView: collectionView) { [weak self] cv, indexPath, id in
            let cell = cv.dequeueReusableCell(withReuseIdentifier: reuseIdentifier, for: indexPath) as! Cell
            if let self, let item = self.projection[id] { self.configure(cell, item, self.images, self.listImages, self.theme) }
            return cell
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func apply(items: [Item], theme: PageTheme, id: (Item) -> String, isChanged: (Item, Item) -> Bool) {
        self.theme = theme
        listImages.retain(retainURLs(items))
        emptyLabel.isHidden = !items.isEmpty
        emptyLabel.textColor = UIColor(theme.muted)
        collectionView.isHidden = items.isEmpty
        let update = projection.update(section: 0, items: items, id: id, isChanged: isChanged)
        dataSource.applyIfNeeded(update, animatingDifferences: false)
        updateHeight()
    }

    func updateHeight() { heightConstraint.constant = projection.itemIDs.isEmpty ? 36 : itemSize.height + 4 }
    func applyTheme(_ theme: PageTheme) {
        self.theme = theme
        emptyLabel.textColor = UIColor(theme.muted)
        for case let cell as Cell in collectionView.visibleCells { applyCellTheme(cell, theme) }
    }
    func resumeVisibleArtworks() {
        for case let cell as Cell in collectionView.visibleCells { resume(cell) }
    }
    func collectionView(_ collectionView: UICollectionView, willDisplay cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
        if let cell = cell as? Cell { resume(cell) }
    }
    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        guard let id = dataSource.itemIdentifier(for: indexPath), let item = projection[id] else { return }
        onSelect?(item)
    }
}

struct FilmCastRailMember: Equatable {
    let id: String
    let member: FilmCastMember
}

@MainActor
final class FilmCastRailView: FilmHorizontalRailView<FilmCastRailMember, FilmCastCell> {
    init(images: ArtworkImages, theme: PageTheme) {
        super.init(images: images, theme: theme, size: CGSize(width: 86, height: 176), emptyText: "暂无演职人员", reuseIdentifier: FilmCastCell.reuseIdentifier,
                   configure: { cell, member, images, listImages, theme in cell.configure(member: member.member, images: images, listImages: listImages, theme: theme) }, applyTheme: { $0.applyTheme($1) }, resume: { $0.resumePendingLoad() }, retainURLs: { Set($0.compactMap { $0.member.portraitURL }) })
    }
    func apply(members: [FilmCastMember], theme: PageTheme) {
        var occurrences: [String: Int] = [:]
        let indexed = members.map { member -> FilmCastRailMember in
            let occurrence = occurrences[member.id, default: 0]
            occurrences[member.id] = occurrence + 1
            return FilmCastRailMember(id: occurrence == 0 ? member.id : "\(member.id):\(occurrence)", member: member)
        }
        super.apply(items: indexed, theme: theme, id: { $0.id }, isChanged: { $0 != $1 })
    }
}

@MainActor
final class FilmRelatedRailView: FilmHorizontalRailView<FilmItem, PosterCatalogCell> {
    init(images: ArtworkImages, theme: PageTheme) {
        super.init(images: images, theme: theme, size: CGSize(width: 88, height: 174), emptyText: "暂无相似作品", reuseIdentifier: PosterCatalogCell.reuseIdentifier,
                   configure: { cell, item, images, listImages, theme in
                       cell.configure(card: PosterCatalogCard(id: "\(item.sourceID):\(item.id)", title: item.title,
                           accessibilityIdentifier: "film.similar.\(item.sourceID).\(item.id)", artwork: .urls(item.posterURLs, images: images, listImages: listImages)), theme: theme)
                   }, applyTheme: { $0.applyTheme($1) }, resume: { $0.resumePendingLoad() }, retainURLs: { Set($0.flatMap(\.posterURLs)) })
    }
    func apply(items: [FilmItem], viewportWidth: CGFloat, theme: PageTheme) {
        updateViewportWidth(viewportWidth)
        super.apply(items: items, theme: theme, id: { "\($0.sourceID):\($0.id)" }, isChanged: { $0 != $1 })
    }
    func updateViewportWidth(_ width: CGFloat) {
        let width = PosterCatalogMetrics(viewportWidth: max(240, width)).width
        itemSize = CGSize(width: width, height: ceil(width * 1.5) + 42)
        updateHeight()
    }
}

@MainActor
final class FilmCastCell: UICollectionViewCell {
    static let reuseIdentifier = "film.detail.cast.cell"

    private var portrait: ArtworkView?
    private let name = UILabel()
    private let role = UILabel()
    private let stack = UIStackView()
    private var currentURL: URL?
    private var currentDisplayIdentity: String?

    override init(frame: CGRect) {
        super.init(frame: frame)
        name.font = .systemFont(ofSize: 13)
        name.numberOfLines = 2
        name.textAlignment = .center
        role.font = .systemFont(ofSize: 12)
        role.numberOfLines = 2
        role.textAlignment = .center
        stack.axis = .vertical
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(stack)
        stack.pinEdges(to: contentView)
        isAccessibilityElement = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func prepareForReuse() {
        super.prepareForReuse()
        currentURL = nil
        currentDisplayIdentity = nil
        portrait?.load(nil)
    }

    func resumePendingLoad() {
        guard let currentURL else { return }
        portrait?.load(currentURL, displayIdentity: currentDisplayIdentity)
    }

    func configure(member: FilmCastMember, images: ArtworkImages, listImages: ArtworkListImages, theme: PageTheme) {
        let art: ArtworkView
        if let existing = portrait {
            art = existing
        } else {
            let created = ArtworkView(size: 0, images: images)
            created.layer.cornerRadius = 10
            created.heightAnchor.constraint(equalTo: created.widthAnchor, multiplier: 1.25).isActive = true
            stack.addArrangedSubview(created)
            stack.addArrangedSubview(name)
            stack.addArrangedSubview(role)
            portrait = created
            art = created
        }
        currentDisplayIdentity = member.id
        art.listImages = listImages
        art.defersLoadUntilListVisible = false
        if currentURL != member.portraitURL {
            currentURL = member.portraitURL
            art.load(member.portraitURL, displayIdentity: member.id)
        }
        name.text = member.name
        role.text = member.role
        accessibilityLabel = [member.name, member.role].filter { !$0.isEmpty }.joined(separator: "，")
        applyTheme(theme)
    }

    func applyTheme(_ theme: PageTheme) {
        portrait?.backgroundColor = UIColor(theme.chip)
        name.textColor = UIColor(theme.ink)
        role.textColor = UIColor(theme.muted)
    }
}
#endif
