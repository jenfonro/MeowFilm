#if os(iOS)
import UIKit
import Combine
import MeowUI

@MainActor
private final class NovelSearchFooter: UICollectionReusableView {
    let spinner = UIActivityIndicatorView(style: .medium)
    override init(frame: CGRect) {
        super.init(frame: frame)
        addSubview(spinner)
        spinner.pinEdges(to: self)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
}

@MainActor
public final class NovelSearchResultsContent: PageViewController, SearchResultContent, UICollectionViewDelegateFlowLayout {
    public override var usesPageHeader: Bool { false }
    public var controller: UIViewController { self }
    public var trailingAccessoryView: UIView? { accessory }
    public var onSelect: ((NovelReaderOpenRequest) -> Void)?
    public private(set) var session: NovelSearchSession?
    private let feature: NovelFeature
    private let aggregateGrid = ModeGrid()
    private let rawGrid = ModeGrid()
    private var activeGrid: ModeGrid { session?.displayedRawMode == true ? rawGrid : aggregateGrid }
    private let retainedCovers = RetainedImageStore<NovelImageStore.Key>()
    private var retainedKeysByMode: [Bool: Set<NovelImageStore.Key>] = [:]
    private let sources = UILabel(), rawLabel = UILabel(), rawSwitch = CompactSettingsSwitch()
    private lazy var accessory = UIStackView(arrangedSubviews: [sources, rawLabel, rawSwitch])
    private let emptyLabel = UILabel(), spinner = UIActivityIndicatorView(style: .medium)
    private var subscription: AnyCancellable?
    private var stateSubscription: AnyCancellable?
    private var queryTask: Task<Void, Never>?
    private var keyword = ""
    private var paginationHeld = true
    private var isCoveredByImmersiveReader: Bool {
        if let navigationController, navigationController.topViewController is NovelReaderViewController { return true }
        var node: UIViewController? = self
        while let current = node {
            var presented = current.presentedViewController
            while let controller = presented {
                if controller is NovelReaderViewController, !controller.isBeingDismissed { return true }
                presented = controller.presentedViewController
            }
            node = current.parent
        }
        return false
    }
    var rows: [NovelSearchCard] { session?.cards ?? [] }

    public init(feature: NovelFeature, themeProvider: any PageThemeProviding) {
        self.feature = feature
        super.init(themeProvider: themeProvider)
        accessory.spacing = 6; accessory.alignment = .center
        rawLabel.text = "原始列表"; rawLabel.font = .systemFont(ofSize: 13)
        rawSwitch.accessibilityLabel = rawLabel.text
        rawSwitch.accessibilityIdentifier = "novel.search.mode"
        rawSwitch.changed = { [weak self] in
            self?.paginationHeld = true
            self?.session?.setRawMode($0)
        }
        sources.accessibilityIdentifier = "novel.search.progress"
        sources.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        sources.setContentCompressionResistancePriority(.required, for: .horizontal)
        rawLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        view.accessibilityIdentifier = "novel.search.results"
        view.backgroundColor = .clear
        setupGrid(aggregateGrid)
        setupGrid(rawGrid)
        let overlay = UIView()
        overlay.translatesAutoresizingMaskIntoConstraints = false
        overlay.isUserInteractionEnabled = false
        view.addSubview(overlay)
        NSLayoutConstraint.activate([overlay.leadingAnchor.constraint(equalTo: view.leadingAnchor), overlay.trailingAnchor.constraint(equalTo: view.trailingAnchor), overlay.topAnchor.constraint(equalTo: view.topAnchor), overlay.bottomAnchor.constraint(equalTo: view.bottomAnchor)])
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false
        spinner.translatesAutoresizingMaskIntoConstraints = false
        overlay.addSubview(emptyLabel); overlay.addSubview(spinner)
        NSLayoutConstraint.activate([emptyLabel.centerXAnchor.constraint(equalTo: overlay.centerXAnchor), emptyLabel.centerYAnchor.constraint(equalTo: overlay.centerYAnchor), spinner.centerXAnchor.constraint(equalTo: overlay.centerXAnchor), spinner.centerYAnchor.constraint(equalTo: overlay.centerYAnchor)])
        for targetGrid in [aggregateGrid, rawGrid] { targetGrid.collection.setPageLongPressMenu { [weak self] point in
            guard let self, let grid = self.grid(for: self.activeGrid.collection), let path = grid.collection.indexPathForItem(at: point), let id = grid.dataSource.itemIdentifier(for: path),
                  let card = grid.projection[id], card.candidates.count > 1 else { return nil }
            return PageMenu(items: card.candidates.map { candidate in
                PageMenuItem(title: self.feature.sources.first { $0.id == candidate.installationId }?.name ?? candidate.installationId) { [weak self] in
                    guard let self else { return }
                    self.onSelect?(self.readerOpenRequest(for: card, selectedBook: candidate))
                }
            })
        } }
        applyTheme(theme); render()
    }

    public func submit(_ query: String) {
        if keyword == query, session != nil || queryTask != nil { session?.resume(); return }
        let changed = keyword != query
        cancel()
        if changed { retainedCovers.retain([]); retainedKeysByMode.removeAll(); if isViewLoaded { aggregateGrid.reset(); rawGrid.reset() } }
        keyword = query
        queryTask = Task { [weak self, feature] in
            do {
                let session = try await feature.searchSession(forQuery: query)
                guard let self, !Task.isCancelled else { return }
                self.queryTask = nil
                self.session = session
                session.attach()
                subscription = Publishers.MergeMany([
                    session.$cards.map { _ in () }.eraseToAnyPublisher(),
                    session.$rawMode.map { _ in () }.eraseToAnyPublisher(),
                    session.$loading.map { _ in () }.eraseToAnyPublisher(),
                    session.$error.map { _ in () }.eraseToAnyPublisher()
                ]).receive(on: RunLoop.main).sink { [weak self] in self?.render() }
                stateSubscription = session.$states.receive(on: RunLoop.main).sink { [weak self] states in
                    self?.updateSourceProgress(states)
                }
                updateSourceProgress(session.states)
                render()
            } catch {
                guard let self, !Task.isCancelled else { return }
                queryTask = nil; render()
                if !PageViewController.isCancellationError(error) { (parent as? PageViewController ?? self).enqueueError(error.localizedDescription) }
            }
        }
        render()
    }
    public override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if !keyword.isEmpty, isPageVisible { submit(keyword) }
        for case let cell as PosterCatalogCell in activeGrid.collection.visibleCells { cell.resumePendingLoad() }
    }
    public override func pageDidBecomeVisible() {
        if !keyword.isEmpty {
            if let session { session.resume() } else { submit(keyword) }
        }
    }
    public override func pageDidBecomeHidden() { if !isCoveredByImmersiveReader { session?.suspend() } }
    public override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if !isCoveredByImmersiveReader { session?.suspend() }
    }
    public func cancel() {
        subscription = nil; stateSubscription = nil; queryTask?.cancel(); queryTask = nil
        session?.detach(); session = nil; paginationHeld = true
        retainedCovers.retain([])
        retainedKeysByMode.removeAll()
        if isViewLoaded { aggregateGrid.reset(); rawGrid.reset() }
    }
    public func close() { cancel(); keyword = "" }
    public override func applyTheme() { super.applyTheme(); applyTheme(theme) }
    public func applyTheme(_ theme: PageTheme) {
        guard isViewLoaded else { return }
        emptyLabel.textColor = UIColor(theme.muted); spinner.color = UIColor(theme.muted)
        sources.textColor = UIColor(theme.ink); rawLabel.textColor = UIColor(theme.ink)
        rawSwitch.applyTheme(theme)
        for grid in [aggregateGrid, rawGrid] { for case let cell as PosterCatalogCell in grid.collection.visibleCells { cell.applyTheme(theme) } }
    }
    private func render() {
        guard isViewLoaded else { return }
        let states = session?.states ?? []
        rawSwitch.isEnabled = session != nil; rawSwitch.isOn = session?.rawMode ?? false
        let loading = queryTask != nil || session?.loading == true
        if states.isEmpty { emptyLabel.text = "没有可搜索书源" }
        else if session?.allSourcesFailed == true { emptyLabel.text = "搜索失败" }
        else { emptyLabel.text = "未找到书籍" }
        let visibleRows = rows
        emptyLabel.isHidden = !visibleRows.isEmpty || loading
        spinner.isHidden = !visibleRows.isEmpty || !loading
        if loading && visibleRows.isEmpty { spinner.startAnimating() } else { spinner.stopAnimating() }
        let grid = activeGrid
        let footer = !visibleRows.isEmpty && loading
        if grid.showsFooter != footer {
            grid.showsFooter = footer
            grid.layout.footerReferenceSize = footer ? CGSize(width: 1, height: 44) : .zero
            for case let footerView as NovelSearchFooter in grid.collection.visibleSupplementaryViews(ofKind: UICollectionView.elementKindSectionFooter) {
                if footer { footerView.spinner.startAnimating() } else { footerView.spinner.stopAnimating() }
            }
        }
        if let session {
            let raw = session.displayedRawMode
            let keys = Set(visibleRows.flatMap { card in
                card.candidates.compactMap { book -> NovelImageStore.Key? in
                    guard !book.coverUrl.isEmpty, let source = try? feature.source(for: book) else { return nil }
                    return NovelImageStore.Key(source: source, bookUrl: book.bookUrl, url: book.coverUrl, kind: "cover")
                }
            })
            retainedKeysByMode[raw] = keys
            retainedCovers.retain(Set(retainedKeysByMode.values.flatMap { $0 }))
        }
        UIView.performWithoutAnimation { syncActiveGridChrome() }
        let update = grid.projection.update(section: 0, items: visibleRows, id: \.id) { old, new in
            old.title != new.title || old.author != new.author || old.poster != new.poster || old.badge != new.badge || old.subtitle != new.subtitle
        }
        grid.dataSource.applyIfNeeded(update, animatingDifferences: false) { [weak self, weak session] in
            guard let self, self.session === session, self.activeGrid === grid, self.isPageVisible else { return }
            for case let cell as PosterCatalogCell in grid.collection.visibleCells { cell.resumePendingLoad() }
        }
        if let error = session?.error {
            session?.error = nil
            (parent as? PageViewController ?? self).enqueueError(error)
        }
    }

    public func collectionView(_ collectionView: UICollectionView, willDisplay cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
        guard let grid = grid(for: collectionView), !grid.collection.isHidden else { return }
        if isPageVisible { (cell as? PosterCatalogCell)?.resumePendingLoad() }
    }

    private func updateSourceProgress(_ states: [NovelSearchSourceState]) {
        sources.isHidden = states.isEmpty
        let done = states.filter { $0.status != .idle && $0.status != .loading }.count
        sources.text = states.isEmpty ? nil : "书源 \(done)/\(states.count)"
        sources.textColor = UIColor(theme.ink)
    }
    public func collectionView(_ collectionView: UICollectionView, layout collectionViewLayout: UICollectionViewLayout,
                               sizeForItemAt indexPath: IndexPath) -> CGSize {
        let width = max(1, floor((collectionView.bounds.width - 32 - 2 * PosterCatalogMetrics.spacing) / 3))
        return CGSize(width: width, height: PosterCatalogMetrics.cardHeight(width: width, showsLabel: true))
    }
    public func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        guard let grid = grid(for: collectionView), let id = grid.dataSource.itemIdentifier(for: indexPath), let card = grid.projection[id] else { return }
        onSelect?(readerOpenRequest(for: card))
    }
    func readerOpenRequest(for card: NovelSearchCard, selectedBook: NovelBook? = nil) -> NovelReaderOpenRequest {
        let book = selectedBook ?? card.primaryBook
        let posterOwner = card.candidates.first { !$0.coverUrl.isEmpty && $0.coverUrl == card.poster }
        return NovelReaderOpenRequest(book: book, fallbackCoverBook: posterOwner == book ? nil : posterOwner)
    }
    public func scrollViewWillBeginDragging(_ scrollView: UIScrollView) { guard scrollView === activeGrid.collection else { return }; paginationHeld = false }
    public func scrollViewDidScroll(_ scrollView: UIScrollView) {
        let collection = activeGrid.collection
        guard scrollView === collection, !paginationHeld, isPageVisible, viewIfLoaded?.window != nil,
              collection.isDragging || collection.isDecelerating, collection.contentOffset.y > 0,
              let session, !rows.isEmpty, !session.loading, session.canLoadMore, collection.contentSize.height > 0,
              collection.contentOffset.y + collection.bounds.height >= collection.contentSize.height - 240 else { return }
        paginationHeld = true
        session.loadMore()
    }
    private func setupGrid(_ grid: ModeGrid) {
        let collection = grid.collection
        collection.backgroundColor = .clear; collection.delegate = self; collection.alwaysBounceVertical = true
        grid.layout.minimumInteritemSpacing = PosterCatalogMetrics.spacing
        grid.layout.sectionInset = .init(top: 10, left: 16, bottom: 0, right: 16)
        collection.register(PosterCatalogCell.self, forCellWithReuseIdentifier: "card")
        collection.register(NovelSearchFooter.self, forSupplementaryViewOfKind: UICollectionView.elementKindSectionFooter, withReuseIdentifier: "footer")
        grid.dataSource = UICollectionViewDiffableDataSource<Int, String>(collectionView: collection) { [weak self, weak grid] view, path, id in
            let cell = view.dequeueReusableCell(withReuseIdentifier: "card", for: path) as! PosterCatalogCell
            guard let self, let grid, let card = grid.projection[id] else { return cell }
            let owner = card.candidates.first(where: { $0.coverUrl == card.poster }) ?? card.primaryBook
            let artwork = NovelHomeViewController.makePosterCard(owner, feature: self.feature, retainedCovers: self.retainedCovers).artwork
            cell.configure(card: .init(id: id, title: card.title, textBadge: card.badge, label: card.subtitle, accessibilityIdentifier: "novel.poster." + id, artwork: artwork), theme: self.theme, loadArtwork: self.session != nil && self.isPageVisible && !grid.collection.isHidden && self.view.window != nil)
            return cell
        }
        grid.dataSource.supplementaryViewProvider = { [weak grid] view, kind, path in
            let footer = view.dequeueReusableSupplementaryView(ofKind: kind, withReuseIdentifier: "footer", for: path) as! NovelSearchFooter
            if let grid, grid.showsFooter { footer.spinner.startAnimating() } else { footer.spinner.stopAnimating() }
            return footer
        }
        var builder = DiffableSnapshotBuilder<Int, String>(); builder.appendSection(0)
        grid.dataSource.apply(builder.build(), animatingDifferences: false)
        view.addSubview(collection); collection.pinEdges(to: view)
    }
    private func syncActiveGridChrome() {
        aggregateGrid.collection.isHidden = activeGrid !== aggregateGrid
        rawGrid.collection.isHidden = activeGrid !== rawGrid
        aggregateGrid.collection.scrollsToTop = activeGrid === aggregateGrid
        rawGrid.collection.scrollsToTop = activeGrid === rawGrid
        aggregateGrid.collection.accessibilityIdentifier = activeGrid === aggregateGrid ? "novel.search.books" : nil
        rawGrid.collection.accessibilityIdentifier = activeGrid === rawGrid ? "novel.search.books" : nil
    }
    private func grid(for collection: UICollectionView) -> ModeGrid? {
        if collection === aggregateGrid.collection { return aggregateGrid }
        if collection === rawGrid.collection { return rawGrid }
        return nil
    }
    @MainActor private final class ModeGrid {
        let layout = UICollectionViewFlowLayout()
        lazy var collection = UICollectionView(frame: .zero, collectionViewLayout: layout)
        var dataSource: UICollectionViewDiffableDataSource<Int, String>!
        var projection = IndexedDiffableProjection<Int, String, NovelSearchCard>()
        var showsFooter = false
        func reset() {
            projection = IndexedDiffableProjection<Int, String, NovelSearchCard>()
            var builder = DiffableSnapshotBuilder<Int, String>(); builder.appendSection(0)
            dataSource.apply(builder.build(), animatingDifferences: false)
            showsFooter = false; layout.footerReferenceSize = .zero; collection.setContentOffset(.zero, animated: false)
        }
    }

}
#endif
