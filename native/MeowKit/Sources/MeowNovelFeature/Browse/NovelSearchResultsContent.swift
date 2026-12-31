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
    private let layout = UICollectionViewFlowLayout()
    private lazy var collection = UICollectionView(frame: .zero, collectionViewLayout: layout)
    private var dataSource: UICollectionViewDiffableDataSource<Int, String>!
    private let sources = UILabel(), rawLabel = UILabel(), rawSwitch = CompactSettingsSwitch()
    private lazy var accessory = UIStackView(arrangedSubviews: [sources, rawLabel, rawSwitch])
    private let emptyLabel = UILabel(), spinner = UIActivityIndicatorView(style: .medium)
    private var subscription: AnyCancellable?
    private var stateSubscription: AnyCancellable?
    private var queryTask: Task<Void, Never>?
    private var keyword = ""
    private var paginationHeld = true, showsFooter = false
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
    private var projection = IndexedDiffableProjection<Int, String, NovelSearchCard>()
    private var hasAppliedInitialSnapshot = false
    private var displayedRawMode: Bool?
    private var offsets: [Bool: CGPoint] = [:]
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
        view.backgroundColor = .clear; collection.backgroundColor = .clear
        collection.accessibilityIdentifier = "novel.search.books"
        collection.delegate = self; collection.alwaysBounceVertical = true
        layout.minimumInteritemSpacing = PosterCatalogMetrics.spacing
        layout.sectionInset = .init(top: 10, left: 16, bottom: 0, right: 16)
        collection.register(PosterCatalogCell.self, forCellWithReuseIdentifier: "card")
        collection.register(NovelSearchFooter.self, forSupplementaryViewOfKind: UICollectionView.elementKindSectionFooter, withReuseIdentifier: "footer")
        dataSource = UICollectionViewDiffableDataSource<Int, String>(collectionView: collection) { [weak self] grid, path, id in
            let cell = grid.dequeueReusableCell(withReuseIdentifier: "card", for: path) as! PosterCatalogCell
            guard let self, let card = projection[id] else { return cell }
            let posterOwner = card.candidates.first(where: { $0.coverUrl == card.poster }) ?? card.primaryBook
            let artwork = NovelHomeViewController.makePosterCard(posterOwner, feature: feature).artwork
            cell.configure(card: .init(id: id, title: card.title, textBadge: card.badge, label: card.subtitle,
                accessibilityIdentifier: "novel.poster." + id, artwork: artwork), theme: theme,
                loadArtwork: session != nil && view.window != nil)
            return cell
        }
        dataSource.supplementaryViewProvider = { [weak self] grid, kind, path in
            let footer = grid.dequeueReusableSupplementaryView(ofKind: kind, withReuseIdentifier: "footer", for: path) as! NovelSearchFooter
            if self?.showsFooter == true { footer.spinner.startAnimating() } else { footer.spinner.stopAnimating() }
            return footer
        }
        emptyLabel.textAlignment = .center
        view.addSubview(collection); collection.pinEdges(to: view)
        collection.setPageLongPressMenu { [weak self] point in
            guard let self, let path = collection.indexPathForItem(at: point), let id = dataSource.itemIdentifier(for: path),
                  let card = projection[id], card.candidates.count > 1 else { return nil }
            return PageMenu(items: card.candidates.map { candidate in
                PageMenuItem(title: self.feature.sources.first { $0.id == candidate.installationId }?.name ?? candidate.installationId) { [weak self] in
                    guard let self else { return }
                    self.onSelect?(self.readerOpenRequest(for: card, selectedBook: candidate))
                }
            })
        }
        applyTheme(theme); render()
    }

    public func submit(_ query: String) {
        if keyword == query, session != nil || queryTask != nil { session?.resume(); return }
        let changed = keyword != query
        cancel()
        if changed && isViewLoaded { collection.contentOffset = .zero }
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
        for case let cell as PosterCatalogCell in collection.visibleCells { cell.resumePendingLoad() }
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
        hasAppliedInitialSnapshot = false
        displayedRawMode = nil
        offsets.removeAll()
    }
    public func close() { cancel(); keyword = "" }
    public override func applyTheme() { super.applyTheme(); applyTheme(theme) }
    public func applyTheme(_ theme: PageTheme) {
        guard isViewLoaded else { return }
        emptyLabel.textColor = UIColor(theme.muted); spinner.color = UIColor(theme.muted)
        sources.textColor = UIColor(theme.ink); rawLabel.textColor = UIColor(theme.ink)
        rawSwitch.applyTheme(theme)
        for case let cell as PosterCatalogCell in collection.visibleCells { cell.applyTheme(theme) }
    }
    private func render() {
        guard isViewLoaded, dataSource != nil else { return }
        let states = session?.states ?? []
        rawSwitch.isEnabled = session != nil; rawSwitch.isOn = session?.rawMode ?? false
        let loading = queryTask != nil || session?.loading == true
        if rows.isEmpty && loading {
            collection.backgroundView = spinner; spinner.startAnimating()
        } else {
            spinner.stopAnimating()
            if states.isEmpty { emptyLabel.text = "没有可搜索书源" }
            else if session?.allSourcesFailed == true { emptyLabel.text = "搜索失败" }
            else { emptyLabel.text = "未找到书籍" }
            collection.backgroundView = rows.isEmpty ? emptyLabel : nil
        }
        let footer = !rows.isEmpty && loading
        if showsFooter != footer {
            showsFooter = footer
            for case let view as NovelSearchFooter in collection.visibleSupplementaryViews(ofKind: UICollectionView.elementKindSectionFooter) {
                if footer { view.spinner.startAnimating() } else { view.spinner.stopAnimating() }
            }
            layout.footerReferenceSize = footer ? CGSize(width: 1, height: 44) : .zero
        }
        let session = self.session
        let mode = session?.displayedRawMode
        let modeChanged = displayedRawMode != nil && mode != displayedRawMode
        if modeChanged, let displayedRawMode, mode != nil {
            offsets[displayedRawMode] = collection.contentOffset
        }
        displayedRawMode = mode
        let restoreOffset = modeChanged ? mode.map { offsets[$0] ?? .zero } : nil
        let update = projection.update(section: 0, items: rows, id: \.id) { old, new in
            old.title != new.title || old.author != new.author || old.poster != new.poster ||
            old.badge != new.badge || old.subtitle != new.subtitle
        }
        dataSource.applyIfNeeded(update, animatingDifferences: hasAppliedInitialSnapshot && !rows.isEmpty && !modeChanged) { [weak self, weak session] in
            guard let self, self.session === session, self.displayedRawMode == mode else { return }
            if let restoreOffset {
                collection.layoutIfNeeded()
                let inset = collection.adjustedContentInset
                let maxY = max(-inset.top, collection.contentSize.height - collection.bounds.height + inset.bottom)
                collection.setContentOffset(CGPoint(x: restoreOffset.x, y: min(restoreOffset.y, maxY)), animated: false)
            }
            guard isPageVisible else { return }
            for case let cell as PosterCatalogCell in collection.visibleCells { cell.resumePendingLoad() }
        }
        hasAppliedInitialSnapshot = !rows.isEmpty
        if let error = session?.error {
            session?.error = nil
            (parent as? PageViewController ?? self).enqueueError(error)
        }
    }
    public func collectionView(_ collectionView: UICollectionView, willDisplay cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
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
        guard let id = dataSource.itemIdentifier(for: indexPath), let card = projection[id] else { return }
        onSelect?(readerOpenRequest(for: card))
    }
    func readerOpenRequest(for card: NovelSearchCard, selectedBook: NovelBook? = nil) -> NovelReaderOpenRequest {
        let book = selectedBook ?? card.primaryBook
        let posterOwner = card.candidates.first { !$0.coverUrl.isEmpty && $0.coverUrl == card.poster }
        return NovelReaderOpenRequest(book: book, fallbackCoverBook: posterOwner == book ? nil : posterOwner)
    }
    public func scrollViewWillBeginDragging(_ scrollView: UIScrollView) { paginationHeld = false }
    public func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard !paginationHeld, isPageVisible, viewIfLoaded?.window != nil,
              collection.isDragging || collection.isDecelerating, collection.contentOffset.y > 0,
              let session, !rows.isEmpty, !session.loading, session.canLoadMore, collection.contentSize.height > 0,
              collection.contentOffset.y + collection.bounds.height >= collection.contentSize.height - 240 else { return }
        paginationHeld = true
        session.loadMore()
    }
}
#endif
