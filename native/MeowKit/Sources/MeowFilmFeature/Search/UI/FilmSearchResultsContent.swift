#if os(iOS)
import UIKit
import Combine
import MeowDebug
import MeowUI

@MainActor
public final class FilmSearchResultsContent: UIViewController, SearchResultContent, UICollectionViewDelegate {
    private var presentationVisible = false
    struct CardEntry {
        let id: Data
        let selection: FilmSearchCard
        let item: FilmItem
        var textBadge: String { selection.textBadge }
        var label: String { selection.label }

        func displayChanged(from old: Self) -> Bool {
            item.identity != old.item.identity || item.title != old.item.title ||
                item.posterURL != old.item.posterURL || (item.posterURL == nil && item.posterFallbackURLs != old.item.posterFallbackURLs) || textBadge != old.textBadge || label != old.label
        }
    }

    public var controller: UIViewController { self }
    public var onSelect: ((FilmSearchContext) -> Void)?
    public private(set) var session: FilmSearchSession?
    private let service: FilmSearchService
    private let images: ArtworkImages
    private var theme: PageTheme
    private var observation: AnyCancellable?
    private var errorObservation: AnyCancellable?
    private let progressLabel = UILabel()
    private let rawSwitch: CompactSettingsSwitch
    private let rawLabel: UILabel
    private let emptyIndicator = UIActivityIndicatorView(style: .medium)
    private let pendingSourcesView = UIView()
    private let pendingIndicator = UIActivityIndicatorView(style: .medium)
    private let pendingLabel = UILabel()
    private var paginationHeld = true
    private let empty = UILabel()
    private let accessoryStack: UIStackView
    public var trailingAccessoryView: UIView? { accessoryStack }
    private var raw = false
    var debugRawListMode: Bool { raw }
    private let listImages = ArtworkListImages()
    private let aggregateGrid = ModeGrid()
    private let rawGrid = ModeGrid()
    private var activeGrid: ModeGrid { raw ? rawGrid : aggregateGrid }
    var projection: IndexedDiffableProjection<Int, Data, CardEntry> {
        get { activeGrid.projection }
        set { activeGrid.projection = newValue }
    }
    var lastInputCards: [FilmSearchCard] {
        get { activeGrid.lastInputCards }
        set { activeGrid.lastInputCards = newValue }
    }
    private lazy var statusOverlay = UIView()

    public init(service: FilmSearchService, images: ArtworkImages, theme: PageTheme) {
        self.service = service; self.images = images; self.theme = theme
        progressLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        progressLabel.accessibilityIdentifier = "film.search.progress"
        progressLabel.isHidden = true
        progressLabel.setContentHuggingPriority(.required, for: .horizontal)
        progressLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        let rawLabel = UILabel()
        rawLabel.text = "原始列表"
        rawLabel.font = .systemFont(ofSize: 13, weight: .regular)
        rawLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        let rawSwitch = CompactSettingsSwitch()
        rawSwitch.accessibilityIdentifier = "film.search.mode"
        rawSwitch.accessibilityLabel = "原始列表"
        rawSwitch.setContentCompressionResistancePriority(.required, for: .horizontal)
        let accessory = UIStackView(arrangedSubviews: [progressLabel, rawLabel, rawSwitch])
        accessory.axis = .horizontal
        accessory.alignment = .center
        accessory.spacing = 6
        self.rawLabel = rawLabel
        self.rawSwitch = rawSwitch
        accessoryStack = accessory
        super.init(nibName: nil, bundle: nil)
        rawSwitch.changed = { [weak self] isOn in
            guard let self else { return }
            self.paginationHeld = true
            self.raw = isOn
            UIView.performWithoutAnimation { self.syncActiveGridChrome() }
            self.render()
            self.resumeVisibleArtworks()
        }
        applyTheme(theme)
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    public override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        view.accessibilityIdentifier = "film.search.results"
        setupGrid(aggregateGrid)
        setupGrid(rawGrid)
        empty.isHidden = true
        emptyIndicator.isHidden = true
        pendingSourcesView.isHidden = true
        empty.font = .systemFont(ofSize: 15)
        empty.textAlignment = .center
        emptyIndicator.hidesWhenStopped = true
        pendingIndicator.hidesWhenStopped = true
        pendingLabel.text = "正在加载视频源…"
        pendingLabel.font = .systemFont(ofSize: 14, weight: .regular)
        pendingLabel.textAlignment = .center
        let overlayItems: [UIView] = [empty, emptyIndicator, pendingSourcesView]
        statusOverlay.translatesAutoresizingMaskIntoConstraints = false
        statusOverlay.isUserInteractionEnabled = false
        view.addSubview(statusOverlay)
        NSLayoutConstraint.activate([
            statusOverlay.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            statusOverlay.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            statusOverlay.topAnchor.constraint(equalTo: view.topAnchor),
            statusOverlay.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        for item in overlayItems {
            item.translatesAutoresizingMaskIntoConstraints = false
            statusOverlay.addSubview(item)
            NSLayoutConstraint.activate([
                item.centerXAnchor.constraint(equalTo: statusOverlay.centerXAnchor),
                item.centerYAnchor.constraint(equalTo: statusOverlay.centerYAnchor),
            ])
        }
        let pendingStack = UIStackView(arrangedSubviews: [pendingIndicator, pendingLabel])
        pendingStack.axis = .vertical
        pendingStack.alignment = .center
        pendingStack.spacing = 10
        pendingStack.translatesAutoresizingMaskIntoConstraints = false
        pendingSourcesView.addSubview(pendingStack)
        NSLayoutConstraint.activate([
            pendingStack.leadingAnchor.constraint(equalTo: pendingSourcesView.leadingAnchor),
            pendingStack.trailingAnchor.constraint(equalTo: pendingSourcesView.trailingAnchor),
            pendingStack.topAnchor.constraint(equalTo: pendingSourcesView.topAnchor),
            pendingStack.bottomAnchor.constraint(equalTo: pendingSourcesView.bottomAnchor),
        ])
        syncActiveGridChrome()
        applyTheme(theme)
        render()
    }

    public func submit(_ query: String) {
        DebugRuntime.log(.search, sub: "film", event: "submit", level: .debug, data: .object([
            "query": .string(query)
        ]))
        do {
            paginationHeld = true
            let next = try service.session(for: query, reusing: session)
            guard session !== next || observation == nil else { return }
            let changed = session !== next
            let queryChanged = session.map { $0.snapshot.queryKey != next.snapshot.queryKey } ?? true
            observation?.cancel()
            errorObservation?.cancel()
            if changed { session?.detach(self) }
            session = next
            next.setPresentationVisible(presentationVisible, owner: self)
            if changed {
                if queryChanged {
                    listImages.retain([])
                    if isViewLoaded { aggregateGrid.reset(); rawGrid.reset() }
                }
                ancestorPage?.clearErrorSource("film.search.session")
                ancestorPage?.clearErrorSource("film.search.metadata")
            }
            observation = next.$snapshot.dropFirst().receive(on: RunLoop.main).sink { [weak self, weak next] _ in
                guard let self, let next, self.session === next else { return }
                self.render()
            }
            errorObservation = next.$error.dropFirst().receive(on: RunLoop.main).sink { [weak self, weak next] _ in
                guard let self, let next, self.session === next else { return }
                self.renderStatus()
            }

            render()
        } catch { presentError("影视搜索不可用") }
    }

    func debugSetRawListMode(_ isOn: Bool) {
        guard raw != isOn else { return }
        paginationHeld = true
        raw = isOn
        rawSwitch.setOn(isOn, animated: false)
        UIView.performWithoutAnimation { syncActiveGridChrome() }
        render()
        resumeVisibleArtworks()
    }

    public func cancel() {
        paginationHeld = true
        session?.setPresentationVisible(false, owner: self)
    }
    public func close() {
        if let session {
            self.session = nil
            session.detach(self)
        }
        observation?.cancel(); observation = nil
        errorObservation?.cancel(); errorObservation = nil
        listImages.retain([])
        if isViewLoaded { aggregateGrid.reset(); rawGrid.reset() }
    }
    public func applyTheme(_ theme: PageTheme) {
        let changed = self.theme != theme
        self.theme = theme
        progressLabel.textColor = UIColor(theme.muted)
        rawLabel.textColor = UIColor(theme.ink)
        rawSwitch.applyTheme(theme)
        guard isViewLoaded else { return }
        empty.textColor = UIColor(theme.muted)
        emptyIndicator.color = UIColor(theme.muted)
        pendingIndicator.color = UIColor(theme.muted)
        pendingLabel.textColor = UIColor(theme.muted)
        for grid in [aggregateGrid, rawGrid] {
            guard grid.dataSource != nil else { continue }
            configureVisibleFooters(grid)
            if changed {
                for cell in grid.collection.visibleCells { (cell as? PosterCatalogCell)?.applyTheme(theme) }
            }
        }
    }

    public override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        session?.setPresentationVisible(presentationVisible, owner: self)
        render()
        resumeVisibleArtworks()
    }

    public override func viewWillDisappear(_ animated: Bool) {
        paginationHeld = true
        setPresentationVisible(false)
        super.viewWillDisappear(animated)
    }

    public func setPresentationVisible(_ visible: Bool) {
        presentationVisible = visible
        session?.setPresentationVisible(visible, owner: self)
        if visible, isViewLoaded { resumeVisibleArtworks() }
    }

    private func render() {
        guard isViewLoaded, let session else { return }
        let state = session.snapshot
        let allURLs = Set((state.cards + state.rawCards).flatMap { $0.filmItem(imageURL: session.imageURL).posterURLs })
        listImages.retain(allURLs)
        let grid = activeGrid
        let visible = raw ? state.rawCards : state.cards
        if state.loading { paginationHeld = true }
        if grid.lastInputCards != visible {
            grid.lastInputCards = visible
            let entries = visible.map { card -> CardEntry in
                let key = Data(card.id.utf8)
                let item = grid.projection[key].flatMap { $0.selection == card ? $0.item : nil } ?? card.filmItem(imageURL: session.imageURL)
                return CardEntry(id: key, selection: card, item: item)
            }
            let update = grid.projection.update(section: 0, items: entries, id: \.id) { $1.displayChanged(from: $0) }
            grid.dataSource.applyIfNeeded(update, animatingDifferences: false) { [weak self, weak session] in
                guard let self, let session, self.session === session, self.activeGrid === grid else { return }
                self.resumeVisibleArtworks()
            }
        }
        renderStatus()
    }

    private func renderStatus() {
        guard isViewLoaded, let state = session?.snapshot else { return }
        if let total = state.sitesTotal, total > 0 {
            progressLabel.text = "站源 \(state.sitesCompleted ?? 0)/\(total)"
            progressLabel.isHidden = false
        } else {
            progressLabel.text = nil
            progressLabel.isHidden = true
        }
        let visible = raw ? state.rawCards : state.cards
        let pendingSources = state.noSources && state.sourcesPending
        let terminalNoSources = state.noSources && !state.sourcesPending
        if state.loading { paginationHeld = true }
        empty.text = state.failed || session?.displayError != nil
            ? (session?.displayError?.localizedDescription ?? "搜索失败")
            : terminalNoSources ? "暂无可用视频源" : "没有找到匹配影视"
        let loadingMore = !visible.isEmpty && state.loading
        let grid = activeGrid
        if grid.footerLoading != loadingMore {
            grid.footerLoading = loadingMore
            configureVisibleFooters(grid)
            grid.collection.collectionViewLayout.invalidateLayout()
        }
        empty.isHidden = !visible.isEmpty || pendingSources || state.loading
        emptyIndicator.isHidden = !visible.isEmpty || pendingSources || !state.loading
        pendingSourcesView.isHidden = !visible.isEmpty || !pendingSources
        if pendingSources { emptyIndicator.stopAnimating(); pendingIndicator.startAnimating() }
        else { pendingIndicator.stopAnimating(); if visible.isEmpty && state.loading { emptyIndicator.startAnimating() } else { emptyIndicator.stopAnimating() } }
        if state.failed || session?.displayError != nil {
            let message = session?.displayError?.localizedDescription ?? "影视搜索失败"
            ancestorPage?.syncErrorSource(
                "film.search.session",
                message: message,
                token: AnyHashable(state.sessionID)
            )
            return
        }
        ancestorPage?.clearErrorSource("film.search.session")
        switch state.metadataState {
        case .failed:
            ancestorPage?.syncErrorSource(
                "film.search.metadata",
                message: state.metadataError.map { FilmPlaybackError(code: $0).localizedDescription } ?? "元数据请求失败",
                token: AnyHashable("\(state.sessionID.uuidString):\(state.metadataError ?? "failed")")
            )
        default:
            ancestorPage?.clearErrorSource("film.search.metadata")
        }
    }

    private var ancestorPage: PageViewController? {
        var ancestor = parent
        while let page = ancestor {
            if let page = page as? PageViewController { return page }
            ancestor = page.parent
        }
        return nil
    }

    private func presentError(_ message: String) {
        ancestorPage?.enqueueError(message)
    }

    private func setupGrid(_ grid: ModeGrid) {
        let collection = grid.collection
        collection.backgroundColor = .clear
        collection.alwaysBounceVertical = true
        collection.delaysContentTouches = false
        collection.delegate = self
        collection.register(PosterCatalogCell.self, forCellWithReuseIdentifier: PosterCatalogCell.reuseIdentifier)
        collection.register(FilmSearchFooterView.self, forSupplementaryViewOfKind: UICollectionView.elementKindSectionFooter,
                           withReuseIdentifier: FilmSearchFooterView.reuseIdentifier)
        grid.dataSource = UICollectionViewDiffableDataSource(collectionView: collection) { [weak self, weak grid] view, path, key in
            guard let self, let grid, let entry = grid.projection[key] else { return nil }
            let cell = view.dequeueReusableCell(withReuseIdentifier: PosterCatalogCell.reuseIdentifier, for: path)
            let card = PosterCatalogCard(id: entry.selection.id, title: entry.item.title, textBadge: entry.textBadge,
                label: entry.label, accessibilityIdentifier: "film.poster.\(entry.item.sourceID).\(entry.item.id)",
                artwork: PosterCatalogArtwork.urls(entry.item.posterURLs, images: self.images, listImages: self.listImages))
            (cell as? PosterCatalogCell)?.configure(card: card, theme: self.theme,
                loadArtwork: self.presentationVisible && !grid.collection.isHidden)
            return cell
        }
        grid.dataSource.supplementaryViewProvider = { [weak self, weak grid] collection, kind, indexPath in
            let footer = collection.dequeueReusableSupplementaryView(ofKind: kind, withReuseIdentifier: FilmSearchFooterView.reuseIdentifier, for: indexPath) as! FilmSearchFooterView
            if let self, let grid { footer.configure(loading: grid.footerLoading, theme: self.theme) }
            return footer
        }
        var builder = DiffableSnapshotBuilder<Int, Data>(); builder.appendSection(0)
        grid.dataSource.apply(builder.build(), animatingDifferences: false)
        collection.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(collection)
        NSLayoutConstraint.activate([collection.topAnchor.constraint(equalTo: view.topAnchor),
            collection.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            collection.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
            collection.bottomAnchor.constraint(equalTo: view.bottomAnchor)])
    }

    private func syncActiveGridChrome() {
        aggregateGrid.collection.isHidden = raw
        rawGrid.collection.isHidden = !raw
        aggregateGrid.collection.scrollsToTop = !raw
        rawGrid.collection.scrollsToTop = raw
        aggregateGrid.collection.accessibilityIdentifier = raw ? nil : "film.search.grid"
        rawGrid.collection.accessibilityIdentifier = raw ? "film.search.grid" : nil
    }

    private func configureVisibleFooters(_ grid: ModeGrid) {
        for case let footer as FilmSearchFooterView in grid.collection.visibleSupplementaryViews(ofKind: UICollectionView.elementKindSectionFooter) {
            footer.configure(loading: grid.footerLoading, theme: theme)
        }
    }

    public func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        guard let grid = grid(for: collectionView), let id = grid.dataSource.itemIdentifier(for: indexPath), let card = grid.projection[id]?.selection,
              let session else { return }
        collectionView.deselectItem(at: indexPath, animated: false)
        onSelect?(session.context(for: card))
    }
    public func collectionView(_ collectionView: UICollectionView, willDisplay cell: UICollectionViewCell,
                               forItemAt indexPath: IndexPath) {
        guard let grid = grid(for: collectionView), !grid.collection.isHidden else { return }
        if presentationVisible { (cell as? PosterCatalogCell)?.resumePendingLoad() }
    }

    public func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard scrollView === activeGrid.collection, !paginationHeld, ancestorPage?.isPageVisible == true, viewIfLoaded?.window != nil,
              scrollView.isDragging || scrollView.isDecelerating, scrollView.contentOffset.y > 0,
              let session, !lastInputCards.isEmpty, !session.snapshot.loading, session.snapshot.hasMore,
              scrollView.contentSize.height > 0,
              scrollView.contentOffset.y + scrollView.bounds.height >= scrollView.contentSize.height - 240 else { return }
        paginationHeld = true
        session.loadMore()
    }

    public func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        guard scrollView === activeGrid.collection else { return }
        paginationHeld = false
        for cell in activeGrid.collection.visibleCells.compactMap({ $0 as? PosterCatalogCell }) { cell.resetPressFeedback() }
    }
    private func resumeVisibleArtworks() {
        guard presentationVisible else { return }
        for cell in activeGrid.collection.visibleCells.compactMap({ $0 as? PosterCatalogCell }) { cell.resumePendingLoad() }
    }
    private func grid(for collection: UICollectionView) -> ModeGrid? {
        if collection === aggregateGrid.collection { return aggregateGrid }
        if collection === rawGrid.collection { return rawGrid }
        return nil
    }

    @MainActor
    private final class ModeGrid {
        let collection: UICollectionView
        var dataSource: UICollectionViewDiffableDataSource<Int, Data>!
        var projection = IndexedDiffableProjection<Int, Data, CardEntry>()
        var lastInputCards: [FilmSearchCard] = []
        var footerLoading = false
        init() {
            collection = UICollectionView(frame: .zero, collectionViewLayout: UICollectionViewLayout())
            collection.collectionViewLayout = UICollectionViewCompositionalLayout { [weak self] _, environment in
                let width = max(1, (environment.container.effectiveContentSize.width - 32 - 20) / 3)
                let item = NSCollectionLayoutItem(layoutSize: .init(widthDimension: .absolute(width), heightDimension: .fractionalHeight(1)))
                let group = NSCollectionLayoutGroup.horizontal(layoutSize: .init(widthDimension: .fractionalWidth(1), heightDimension: .absolute(width * 1.5 + 59)), repeatingSubitem: item, count: 3)
                group.interItemSpacing = .fixed(PosterCatalogMetrics.spacing)
                let section = NSCollectionLayoutSection(group: group)
                section.interGroupSpacing = 16
                section.contentInsets = .init(top: 4, leading: PosterCatalogMetrics.inset, bottom: 16, trailing: PosterCatalogMetrics.inset)
                section.boundarySupplementaryItems = [NSCollectionLayoutBoundarySupplementaryItem(layoutSize: .init(widthDimension: .fractionalWidth(1), heightDimension: .absolute(self?.footerLoading == true ? 44 : 0.1)), elementKind: UICollectionView.elementKindSectionFooter, alignment: .bottom)]
                return section
            }
        }
        func reset() {
            lastInputCards = []
            projection = IndexedDiffableProjection<Int, Data, CardEntry>()
            var builder = DiffableSnapshotBuilder<Int, Data>(); builder.appendSection(0)
            dataSource.apply(builder.build(), animatingDifferences: false)
            footerLoading = false
            collection.collectionViewLayout.invalidateLayout()
            collection.setContentOffset(.zero, animated: false)
        }
    }

}

@MainActor
private final class FilmSearchFooterView: UICollectionReusableView {
    static let reuseIdentifier = "film.search.footer"
    private let spinner = UIActivityIndicatorView(style: .medium)

    override init(frame: CGRect) {
        super.init(frame: frame)
        spinner.translatesAutoresizingMaskIntoConstraints = false
        addSubview(spinner)
        NSLayoutConstraint.activate([
            spinner.centerXAnchor.constraint(equalTo: centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(loading: Bool, theme: PageTheme) {
        spinner.color = UIColor(theme.muted)
        if loading { spinner.startAnimating() } else { spinner.stopAnimating() }
    }
}
#endif
