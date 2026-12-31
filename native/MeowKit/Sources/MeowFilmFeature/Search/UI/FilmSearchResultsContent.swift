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
    private var footerLoading = false
    private var paginationHeld = true
    private let empty = UILabel()
    private let accessoryStack: UIStackView
    public var trailingAccessoryView: UIView? { accessoryStack }
    private var raw = false
    var debugRawListMode: Bool { raw }
    private(set) var projection = IndexedDiffableProjection<Int, Data, CardEntry>()
    private(set) var lastInputCards: [FilmSearchCard] = []
    private var offsets: [Bool: CGPoint] = [:]
    private var dataSource: UICollectionViewDiffableDataSource<Int, Data>!
    private var hasAppliedInitialSnapshot = false
    private lazy var collection = UICollectionView(frame: .zero, collectionViewLayout: makeLayout())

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
            self.offsets[self.raw] = self.collection.contentOffset
            self.raw = isOn
            self.render(restoringOffset: self.offsets[self.raw] ?? .zero)
        }
        applyTheme(theme)
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    public override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        view.accessibilityIdentifier = "film.search.results"
        collection.backgroundColor = .clear
        collection.alwaysBounceVertical = true
        collection.delaysContentTouches = false
        collection.delegate = self
        collection.accessibilityIdentifier = "film.search.grid"
        collection.register(PosterCatalogCell.self, forCellWithReuseIdentifier: PosterCatalogCell.reuseIdentifier)
        dataSource = UICollectionViewDiffableDataSource(collectionView: collection) { [weak self] view, path, key in
            guard let self, let entry = self.projection[key] else { return nil }
            let cell = view.dequeueReusableCell(withReuseIdentifier: PosterCatalogCell.reuseIdentifier, for: path)
            let card = PosterCatalogCard(
                id: entry.selection.id,
                title: entry.item.title,
                textBadge: entry.textBadge,
                label: entry.label,
                accessibilityIdentifier: "film.poster.\(entry.item.sourceID).\(entry.item.id)",
                artwork: .urls(entry.item.posterURLs, images: self.images)
            )
            (cell as? PosterCatalogCell)?.configure(card: card, theme: self.theme)
            return cell
        }
        collection.register(FilmSearchFooterView.self, forSupplementaryViewOfKind: UICollectionView.elementKindSectionFooter,
                            withReuseIdentifier: FilmSearchFooterView.reuseIdentifier)
        dataSource.supplementaryViewProvider = { [weak self] collection, kind, indexPath in
            let footer = collection.dequeueReusableSupplementaryView(ofKind: kind,
                withReuseIdentifier: FilmSearchFooterView.reuseIdentifier, for: indexPath) as! FilmSearchFooterView
            if let self { footer.configure(loading: self.footerLoading, theme: self.theme) }
            return footer
        }
        var initialBuilder = DiffableSnapshotBuilder<Int, Data>()
        initialBuilder.appendSection(0)
        dataSource.apply(initialBuilder.build(), animatingDifferences: false)
        empty.font = .systemFont(ofSize: 15)
        empty.textAlignment = .center
        collection.backgroundView = empty
        emptyIndicator.hidesWhenStopped = true
        pendingIndicator.hidesWhenStopped = true
        pendingLabel.text = "正在加载视频源…"
        pendingLabel.font = .systemFont(ofSize: 14, weight: .regular)
        pendingLabel.textAlignment = .center
        let pendingStack = UIStackView(arrangedSubviews: [pendingIndicator, pendingLabel])
        pendingStack.axis = .vertical
        pendingStack.alignment = .center
        pendingStack.spacing = 10
        pendingStack.translatesAutoresizingMaskIntoConstraints = false
        pendingSourcesView.addSubview(pendingStack)
        NSLayoutConstraint.activate([
            pendingStack.centerXAnchor.constraint(equalTo: pendingSourcesView.centerXAnchor),
            pendingStack.centerYAnchor.constraint(equalTo: pendingSourcesView.centerYAnchor),
        ])
        view.addSubview(collection)
        collection.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            collection.topAnchor.constraint(equalTo: view.topAnchor),
            collection.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            collection.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
            collection.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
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
                if queryChanged { offsets.removeAll() }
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
            if queryChanged, isViewLoaded { collection.setContentOffset(.zero, animated: false) }
            render()
        } catch { presentError("影视搜索不可用") }
    }

    func debugSetRawListMode(_ isOn: Bool) {
        guard raw != isOn else { return }
        paginationHeld = true
        if isViewLoaded { offsets[raw] = collection.contentOffset }
        raw = isOn
        rawSwitch.setOn(isOn, animated: false)
        render(restoringOffset: offsets[raw] ?? .zero)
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
    }
    public func applyTheme(_ theme: PageTheme) {
        let changed = self.theme != theme
        self.theme = theme
        progressLabel.textColor = UIColor(theme.muted)
        rawLabel.textColor = UIColor(theme.ink)
        rawSwitch.applyTheme(theme)
        guard isViewLoaded, dataSource != nil else { return }
        empty.textColor = UIColor(theme.muted)
        emptyIndicator.color = UIColor(theme.muted)
        pendingIndicator.color = UIColor(theme.muted)
        pendingLabel.textColor = UIColor(theme.muted)
        configureVisibleFooters()
        guard changed else { return }
        for cell in collection.visibleCells {
            (cell as? PosterCatalogCell)?.applyTheme(theme)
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

    private func render(restoringOffset: CGPoint? = nil) {
        guard isViewLoaded, dataSource != nil, let session else { return }
        let state = session.snapshot
        let visible = raw ? state.rawCards : state.cards
        if state.loading { paginationHeld = true }
        if lastInputCards != visible {
            lastInputCards = visible
            let entries = visible.map { card -> CardEntry in
                let key = Data(card.id.utf8)
                let item = projection[key].flatMap { $0.selection == card ? $0.item : nil } ?? card.filmItem(imageURL: session.imageURL)
                return CardEntry(id: key, selection: card, item: item)
            }
            let update = projection.update(section: 0, items: entries, id: \.id) { $1.displayChanged(from: $0) }
            if update.structureChanged || !update.changedItemIDs.isEmpty {
                let mode = raw
                UIView.performWithoutAnimation {
                    dataSource.apply(update.snapshot, animatingDifferences: false) { [weak self, weak session] in
                    guard let self, let session, self.session === session, self.raw == mode else { return }
                    self.restoreOffset(restoringOffset)
                    self.resumeVisibleArtworks()
                    }
                }
            }
            hasAppliedInitialSnapshot = !visible.isEmpty
            if !update.structureChanged && update.changedItemIDs.isEmpty {
                restoreOffset(restoringOffset)
            }
        } else {
            restoreOffset(restoringOffset)
        }
        renderStatus()
    }

    private func restoreOffset(_ offset: CGPoint?) {
        guard let offset else { return }
        paginationHeld = true
        collection.setContentOffset(offset, animated: false)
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
        if footerLoading != loadingMore {
            footerLoading = loadingMore
            configureVisibleFooters()
            collection.collectionViewLayout.invalidateLayout()
        }
        if visible.isEmpty, pendingSources {
            empty.isHidden = true
            emptyIndicator.stopAnimating()
            pendingIndicator.startAnimating()
            collection.backgroundView = pendingSourcesView
        } else if visible.isEmpty, state.loading {
            empty.isHidden = true
            pendingIndicator.stopAnimating()
            emptyIndicator.startAnimating()
            collection.backgroundView = emptyIndicator
        } else if visible.isEmpty {
            empty.isHidden = false
            pendingIndicator.stopAnimating()
            emptyIndicator.stopAnimating()
            collection.backgroundView = empty
        } else {
            pendingIndicator.stopAnimating()
            emptyIndicator.stopAnimating()
            collection.backgroundView = nil
        }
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

    private func configureVisibleFooters() {
        for case let footer as FilmSearchFooterView in collection.visibleSupplementaryViews(ofKind: UICollectionView.elementKindSectionFooter) {
            footer.configure(loading: footerLoading, theme: theme)
        }
    }

    private func makeLayout() -> UICollectionViewLayout {
        UICollectionViewCompositionalLayout { [weak self] _, environment in
            let width = max(1, (environment.container.effectiveContentSize.width - 32 - 20) / 3)
            let item = NSCollectionLayoutItem(layoutSize: .init(widthDimension: .absolute(width), heightDimension: .fractionalHeight(1)))
            let group = NSCollectionLayoutGroup.horizontal(layoutSize: .init(widthDimension: .fractionalWidth(1),
                heightDimension: .absolute(width * 1.5 + 59)), repeatingSubitem: item, count: 3)
            group.interItemSpacing = .fixed(PosterCatalogMetrics.spacing)
            let section = NSCollectionLayoutSection(group: group)
            section.interGroupSpacing = 16
            section.contentInsets = .init(top: 4, leading: PosterCatalogMetrics.inset, bottom: 16, trailing: PosterCatalogMetrics.inset)
            section.boundarySupplementaryItems = [
                NSCollectionLayoutBoundarySupplementaryItem(
                    layoutSize: .init(widthDimension: .fractionalWidth(1),
                                      heightDimension: .absolute(self?.footerLoading == true ? 44 : 0.1)),
                    elementKind: UICollectionView.elementKindSectionFooter, alignment: .bottom)
            ]
            return section
        }
    }

    public func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        guard let id = dataSource.itemIdentifier(for: indexPath), let card = projection[id]?.selection,
              let session else { return }
        collectionView.deselectItem(at: indexPath, animated: false)
        onSelect?(session.context(for: card))
    }
    public func collectionView(_ collectionView: UICollectionView, willDisplay cell: UICollectionViewCell,
                               forItemAt indexPath: IndexPath) {
        if presentationVisible { (cell as? PosterCatalogCell)?.resumePendingLoad() }
    }

    public func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard !paginationHeld, ancestorPage?.isPageVisible == true, viewIfLoaded?.window != nil,
              scrollView.isDragging || scrollView.isDecelerating, scrollView.contentOffset.y > 0,
              let session, !lastInputCards.isEmpty, !session.snapshot.loading, session.snapshot.hasMore,
              scrollView.contentSize.height > 0,
              scrollView.contentOffset.y + scrollView.bounds.height >= scrollView.contentSize.height - 240 else { return }
        paginationHeld = true
        session.loadMore()
    }

    public func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        paginationHeld = false
        for cell in collection.visibleCells.compactMap({ $0 as? PosterCatalogCell }) { cell.resetPressFeedback() }
    }
    private func resumeVisibleArtworks() {
        guard presentationVisible else { return }
        for cell in collection.visibleCells.compactMap({ $0 as? PosterCatalogCell }) { cell.resumePendingLoad() }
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
