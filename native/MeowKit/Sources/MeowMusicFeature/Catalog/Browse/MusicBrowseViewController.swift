#if os(iOS)
import MeowMusicPlatform
import MeowMusicNativeService
import MeowContracts
import UIKit
import Combine
import MeowDebug
import MeowUI

@MainActor
public final class MusicBrowseViewController: MusicPageViewController, UICollectionViewDelegate, MusicHandoffEligiblePage {
    public var isMusicHandoffEligible: Bool {
        guard embedded, let request = page?.request else { return false }
        if case .discovery(.home) = request { return true }
        return false
    }
    static let sectionHorizontalInset: CGFloat = 16
    let catalog: MusicCatalogService
    let preferences: MusicPreferencesService
    let recommendations: MusicRecommendationService
    let queue: MusicQueueController
    let playback: MusicPlaybackController
    let library: MusicLibraryController
    let resolver: MusicSourceResolver
    let exclusions: MusicExclusionService
    let sourceSession: MusicSourceSessionController
    let songs: MusicSongService
    let accounts: MusicAccountAccessStore
    let artworkImages: MusicArtworkImages
    let listImages = ArtworkListImages()
    let page: MusicPublicBrowseViewModel?
    weak var router: (any MusicUIRouting)?
    let embedded: Bool
    var sections: [MusicPublicBrowseSection] = []
    struct ItemID: Hashable, Sendable {
        let section: String
        let item: String?
    }
    struct PlaybackOrigin {
        struct Identity: Equatable {
            let page: MusicPublicBrowseRequest
            let section: String
            let item: String
            let preview: MusicReference?
        }
        var id: Identity { .init(page: page, section: section, item: item.id, preview: preview) }
        let page: MusicPublicBrowseRequest
        let section: String
        let item: MusicPublicBrowseItem
        let preview: MusicReference?
    }
    // The page owns the action lifetime; this identifies its originating control.
    var playbackOrigin: PlaybackOrigin?
    var pendingOrigin: UUID?
    var showsSectionPlayback: Bool {
        guard let request = page?.request else { return false }
        switch request {
        case .discovery(.home): return false
        case .discovery(.channel(let channel, _)) where channel.kind == .cube: return false
        default: return true
        }
    }
    private struct MusicBrowseProjectionRow: Equatable {
        let id: ItemID
        let layout: MusicPublicBrowseSection.Layout
        let item: MusicPublicBrowseItem
        let banner: [MusicPublicBrowseItem]
    }
    var rows: [ItemID: (section: MusicPublicBrowseSection, item: MusicPublicBrowseItem)] = [:]
    private var projection = MeowUI.IndexedDiffableProjection<String, ItemID, MusicBrowseProjectionRow>()
    var dataSource: UICollectionViewDiffableDataSource<String, ItemID>!
    lazy var tags = FilterTagsView(themeProvider: themeProvider, identifier: "music.channel.tags", compact: false, showsExpandedBackground: true)
    let tagsBackdrop = UIButton(type: .custom)
    var tagsHeight: NSLayoutConstraint!
    var tagsLayoutWidth: CGFloat = -1
    var collectionTop: NSLayoutConstraint!
    var fmPreviews: [String: MusicFMPreview] = [:]
    var previewTasks: [String: Task<Void, Never>] = [:]
    var previewRequests = Set<String>()
    var observation: Task<Void, Never>?
    var observationNeedsRestart = false
    var renderedFilters: [MusicPublicBrowseFilter] = []
    var renderedFilter = ""
    private var observedAccounts: [MusicAccountPlatform: MusicAccountSnapshot] = [:]
    var automaticPaginationHeld = false
    var moreButton: PageHeaderButton?
    var renderedActionsKey: BrowseActionsKey?
    let statusView = UILabel()
    let loadingSkeleton = MeowUI.LoadingSkeletonView()
    lazy var collection = MusicBrowseCollectionView(frame: .zero, collectionViewLayout: makeLayout())

    struct BrowseActionsKey: Equatable {
        let pageID: MusicPublicBrowseRequest
        let request: MusicPublicBrowseRequest
        let hasError: Bool
        let canSave: Bool
        let canPrevious: Bool
        let nextTitle: String?
        let filters: [MusicPublicBrowseFilter]
        let selectedFilter: String
    }

    public init(title: String, catalog: MusicCatalogService, preferences: MusicPreferencesService,
                recommendations: MusicRecommendationService, queue: MusicQueueController,
                playback: MusicPlaybackController, library: MusicLibraryController,
                resolver: MusicSourceResolver, exclusions: MusicExclusionService,
                sourceSession: MusicSourceSessionController, songs: MusicSongService,
                accounts: MusicAccountAccessStore, artworkImages: MusicArtworkImages,
                request: MusicPublicBrowseRequest, appearance: MusicAppearancePreferencesStore,
                themeProvider: any PageThemeProviding, router: any MusicUIRouting, embedded: Bool = false) {
        self.catalog = catalog
        self.preferences = preferences
        self.recommendations = recommendations
        self.queue = queue
        self.playback = playback
        self.library = library
        self.resolver = resolver
        self.exclusions = exclusions
        self.sourceSession = sourceSession
        self.songs = songs
        self.accounts = accounts
        self.artworkImages = artworkImages
        self.router = router
        self.embedded = embedded
        page = .init(catalog: catalog, songs: songs, accounts: accounts, preferences: preferences, request: request)
        observedAccounts = accounts.snapshots
        super.init(appearance: appearance, themeProvider: themeProvider)
        embedsInParentHeader = embedded
        pageTitle = title
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        collection.backgroundColor = .clear
        collection.delegate = self
        collection.delaysContentTouches = false
        collection.canCancelContentTouches = true
        collection.alwaysBounceVertical = true
        collection.setPageLongPressMenu { [weak self] point in self?.trackLongPressMenu(at: point) }
        collection.register(MusicBrowseCell.self, forCellWithReuseIdentifier: MusicBrowseCell.reuseIdentifier)
        collection.register(MusicBrowseHeader.self,
                            forSupplementaryViewOfKind: UICollectionView.elementKindSectionHeader,
                            withReuseIdentifier: MusicBrowseHeader.reuseIdentifier)
        collection.register(MusicBannerCarouselCell.self, forCellWithReuseIdentifier: "Banner")
        dataSource = UICollectionViewDiffableDataSource(collectionView: collection) { [weak self] view, path, id in
            self?.makeCell(in: view, at: path, id: id)
        }
        dataSource.supplementaryViewProvider = { [weak self] view, kind, path in
            self?.makeHeader(in: view, kind: kind, at: path)
        }
        collection.refreshControl = UIRefreshControl()
        collection.refreshControl?.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            guard let page = self.page else { self.collection.refreshControl?.endRefreshing(); return }
            self.automaticPaginationHeld = false
            self.artworkImages.retryFailedVisible()
            self.runPageTask { [weak self] in
                await page.refresh()
                self?.collection.refreshControl?.endRefreshing()
            }
        }, for: .valueChanged)
        tags.onExpansionChanged = { [weak self] in self?.updateTagsHeight() }
        tagsBackdrop.backgroundColor = UIColor(PageTheme.scrim)
        tagsBackdrop.accessibilityLabel = "收起标签"
        tagsBackdrop.accessibilityIdentifier = "music.channel.tags.dismiss"
        tagsBackdrop.isHidden = true
        tagsBackdrop.addAction(UIAction { [weak self] _ in self?.tags.collapse() }, for: .touchUpInside)
        view.addSubview(collection); view.addSubview(tagsBackdrop); view.addSubview(tags)
        tags.translatesAutoresizingMaskIntoConstraints = false
        tagsBackdrop.translatesAutoresizingMaskIntoConstraints = false
        collection.translatesAutoresizingMaskIntoConstraints = false
        tagsHeight = tags.heightAnchor.constraint(equalToConstant: 0)
        collectionTop = collection.topAnchor.constraint(equalTo: contentTopAnchor)
        NSLayoutConstraint.activate([
            tags.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            tags.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            tags.topAnchor.constraint(equalTo: contentTopAnchor), tagsHeight,
            tagsBackdrop.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            tagsBackdrop.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            tagsBackdrop.topAnchor.constraint(equalTo: contentTopAnchor),
            tagsBackdrop.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            collection.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            collection.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            collectionTop,
            collection.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        if let page {
            observe(page.$sections.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }
            observeDistinct(page.$isLoading.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.renderState() }
            observeDistinct(page.$isActing.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.renderState() }
            observeDistinct(page.$error.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.renderState() }
            observeDistinct(page.$actionError.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.renderState() }
            observeDistinct(page.$filters.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.renderState() }
            observeDistinct(page.$selectedFilter.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.renderState() }
            observe(page.previewReset.eraseToAnyPublisher()) { [weak self] _ in self?.resetFMPreviews() }
        }
        observeDistinct(queue.$queueState.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in
            self?.updateVisiblePlaybackState()
            self?.updateVisiblePlaybackLoading()
        }
        observeDistinct(queue.$fmPlayback.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in
            self?.updateVisiblePlaybackState()
            self?.updateVisiblePlaybackLoading()
        }
        observeDistinct(queue.$similarMode.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in
            self?.updateVisiblePlaybackState()
            self?.updateVisiblePlaybackLoading()
        }
        observeDistinct(playback.$phase.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in
            self?.updateVisiblePlaybackState()
            self?.updateVisiblePlaybackLoading()
        }
        observeDistinct(playback.$wantsPlay.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.updateVisiblePlaybackLoading() }
        observeDistinct(queue.$isChangingQueue.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.updateVisiblePlaybackLoading() }
        observeDistinct(sourceSession.$isResolving.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.updateVisiblePlaybackLoading() }
        observeDistinct(accounts.$snapshots.eraseToAnyPublisher()) { [weak self] values in
            guard let self else { return }
            for platform in MusicAccountPlatform.allCases where self.observedAccounts[platform] != values[platform] {
                self.accountChanged(platform)
            }
            self.observedAccounts = values
        }
        render()
    }

    public override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if abs(view.bounds.width - tagsLayoutWidth) > 0.5 { updateTagsHeight() }
    }

    public override func pageDidBecomeActive() { activatePage() }

    public override func pageDidBecomeInactive() {
        loadingSkeleton.setDisplayVisible(false)
        for cell in collection.visibleCells.compactMap({ $0 as? MusicBrowseCell }) { cell.setDisplayVisible(false) }
        observationNeedsRestart = true
        cancelObservationTask(key: "observeHome")
        for cell in collection.visibleCells.compactMap({ $0 as? MusicBannerCarouselCell }) { cell.setActive(false) }
        page?.disappear()
        if pendingOrigin == nil { playbackOrigin = nil }
    }

    public override func pageDidBecomeVisible() {
        activatePage()
        updateFMArtwork()
        artworkImages.retryFailedVisible()
        updateVisiblePlaybackLoading()
        for cell in collection.visibleCells.compactMap({ $0 as? MusicBannerCarouselCell }) {
            cell.setActive(!tags.isExpanded)
        }
        if let page, page.needsDateRefresh { runPageTask { await page.refreshForDateIfNeeded() } }
        renderState()
    }

    public override func retryIfInitialNetworkFailed() {
        guard isPageVisible, let page, !page.loaded, !page.isLoading else { return }
        guard page.error == .connectionFailed || page.error == .networkOffline || page.error == .timeout else { return }
        clearErrorSource("read")
        runPageTask { await page.retry() }
    }

    public override func pageDidBecomeHidden() {
        collection.refreshControl?.endRefreshing()
        loadingSkeleton.setDisplayVisible(false)
        automaticPaginationHeld = true
        tags.collapse()
        for cell in collection.visibleCells.compactMap({ $0 as? MusicBrowseCell }) {
            cell.resetPressFeedback()
            cell.setDisplayVisible(false)
        }
        page?.setDisplayVisible(false)
        for cell in collection.visibleCells.compactMap({ $0 as? MusicBannerCarouselCell }) { cell.setActive(false) }
    }

    public override func applyTheme() {
        super.applyTheme()
        if isViewLoaded {
            statusView.textColor = UIColor(theme.muted)
            loadingSkeleton.configure(
                loading: (page?.sections.allSatisfy({ $0.items.isEmpty }) ?? true) && page?.isLoading == true && page?.loaded == false,
                visible: isPageVisible,
                theme: theme
            )
            collection.refreshControl?.tintColor = UIColor(theme.accent)
            updateVisibleCells()
            updateVisibleHeaders()
            if tagsHeight != nil { configureTags(force: true) }
        }
    }

    func activatePage() {
        guard isPageActive, let page else { return }
        page.appear()
        page.setDisplayVisible(isPageVisible)
        guard isPageVisible else {
            render()
            return
        }
        if observation == nil {
            observationNeedsRestart = false
            var work: Task<Void, Never>?
            work = Task { [weak self] in
                defer {
                    if let self, self.observation == work {
                        let restart = self.observationNeedsRestart && self.isPageActive
                        self.observationNeedsRestart = false
                        self.observation = nil
                        if restart { self.activatePage() }
                    }
                }
                if self?.isPageVisible == true { await page.restoreHomeIfNeeded() }
                if self?.isPageVisible == true { await page.loadIfNeeded() }
            }
            observation = work
        } else if !observationNeedsRestart, !page.isLoading {
            runPageTask { [weak self] in
                guard self?.isPageVisible == true else { return }
                await page.restoreHomeIfNeeded()
                if self?.isPageVisible == true { await page.loadIfNeeded() }
            }
        }
        if !hasActiveObservationTask(key: "observeHome") {
            runObservationTask(key: "observeHome") { await page.observeHomeChanges() }
        }
        render()
        loadVisibleFMPreviews()
        for cell in collection.visibleCells.compactMap({ $0 as? MusicBannerCarouselCell }) {
            cell.setActive(isPageVisible && !tags.isExpanded)
        }
    }

    func resetFMPreviews() {
        guard !fmPreviews.isEmpty || !previewRequests.isEmpty || !previewTasks.isEmpty else { return }
        fmPreviews.removeAll()
        previewRequests.removeAll()
        previewTasks = [:]
        updateFMArtwork()
        if isPageActive, isPageVisible { loadVisibleFMPreviews() }
    }

    func accountChanged(_ platform: MusicAccountPlatform) {
        if platform == .netease { resetFMPreviews() }
        guard let page, page.invalidateAccount(platform) else { return }
        render()
        if isPageActive, isPageVisible {
            runPageTask { [weak self] in
                if self?.isPageVisible == true { await page.loadIfNeeded() }
            }
        }
    }

    func render() {
        guard isViewLoaded else { return }
        // Revocation still removes stale pixels immediately while a retained
        // page is hidden; nonempty display updates wait for the next appearance.
        guard isPageVisible || page?.sections.isEmpty != false else { return }
        let previousSections = sections
        var uniqueSections: [MusicPublicBrowseSection] = []
        var seenSections: Set<String> = []
        rows = [:]
        var projectedSections: [(id: String, items: [MusicBrowseProjectionRow])] = []
        for section in page?.sections ?? [] {
            guard seenSections.insert(section.id).inserted else { continue }
            uniqueSections.append(section)
            let items = section.layout == .banner ? Array(section.items.prefix(1)) : section.items
            var ids: [ItemID] = []
            ids.reserveCapacity(items.count)
            for item in items {
                let id = ItemID(section: section.id, item: section.layout == .banner ? nil : item.id)
                guard rows[id] == nil else { continue }
                rows[id] = (section, item)
                ids.append(id)
            }
            projectedSections.append((id: section.id, items: ids.compactMap { id in
                rows[id].map { MusicBrowseProjectionRow(id: id, layout: $0.section.layout, item: $0.item, banner: id.item == nil ? $0.section.items : []) }
            }))
        }
        let update = projection.update(sections: projectedSections, id: \.id)
        sections = uniqueSections
        retainBrowseArtworks()
        let oldSections = Dictionary(previousSections.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let changedHeaders = Set(sections.filter { section in
            guard let old = oldSections[section.id] else { return true }
            return !sameHeader(old, section)
        }.map(\.id))
        dataSource.applyIfNeeded(update, animatingDifferences: false)
        updateVisibleHeaders(sections: changedHeaders)
        renderState()
    }

    func renderState() {
        guard isViewLoaded, isPageVisible, tagsHeight != nil else { return }
        updateVisiblePlaybackLoading()
        configureTags()
        if page?.sections.allSatisfy({ $0.items.isEmpty }) ?? true {
            if page?.isLoading == true, page?.loaded == false {
                loadingSkeleton.configure(loading: true, visible: isPageVisible, theme: theme)
                collection.backgroundView = loadingSkeleton
            } else {
                setStatus(page?.isLoading == true ? nil : page?.loaded == true && page?.nextCursor == nil ? "暂无内容" : nil)
            }
            loadAutomaticNextPage()
        } else {
            collection.backgroundView = nil
        }
        configureActions()
        loadVisibleFMPreviews()
        updateVisibleArtworkDemand()
        showActionErrorIfNeeded()
        showReadErrorIfNeeded()
    }

    func row(at path: IndexPath) -> (section: MusicPublicBrowseSection, item: MusicPublicBrowseItem)? {
        dataSource?.itemIdentifier(for: path).flatMap { rows[$0] }
    }

    func section(at index: Int) -> MusicPublicBrowseSection? {
        guard let ids = dataSource?.snapshot().sectionIdentifiers, ids.indices.contains(index) else { return nil }
        return sections.first { $0.id == ids[index] }
    }

    func currentSection(for item: MusicPublicBrowseItem, id: String) -> MusicPublicBrowseSection? {
        guard let section = sections.first(where: { $0.id == id }),
              section.items.contains(item) else { return nil }
        return section
    }

    func sameHeader(_ lhs: MusicPublicBrowseSection, _ rhs: MusicPublicBrowseSection) -> Bool {
        lhs.title == rhs.title && lhs.avatars == rhs.avatars && lhs.channel == rhs.channel &&
            lhs.filters == rhs.filters && lhs.selectedFilter == rhs.selectedFilter &&
            lhs.tabs.map(\.id) == rhs.tabs.map(\.id) && lhs.tabs.map(\.title) == rhs.tabs.map(\.title) &&
            lhs.selectedTab == rhs.selectedTab && lhs.items.contains(where: {
                if case .track = $0.content { return true }; return false
            }) == rhs.items.contains(where: {
                if case .track = $0.content { return true }; return false
            })
    }

    func updateVisibleCells() {
        guard dataSource != nil else { return }
        for path in collection.indexPathsForVisibleItems {
            if let row = row(at: path), let cell = collection.cellForItem(at: path) {
                configure(cell, section: row.section, item: row.item)
            }
        }
    }

    func configurePlaybackLoading(_ cell: MusicBrowseCell, section: MusicPublicBrowseSection,
                                          item: MusicPublicBrowseItem) {
        let loading: MusicBrowseCell.PlaybackLoading?
        if let origin = playbackOrigin, page?.actionPageID == origin.page,
           origin.section == section.id, origin.item == item,
           isOriginLoading(origin) {
            loading = origin.preview.map { .preview($0) } ?? .card
        } else { loading = nil }
        cell.setPlaybackLoading(loading, visible: isPageVisible)
    }

    private func isOriginLoading(_ origin: PlaybackOrigin) -> Bool {
        if pendingOrigin != nil { return true }
        if !queue.isChangingQueue {
            guard playback.phase != .playing,
                  MusicPlaybackMatch.matchesBrowseItem(origin.item, isHome: page?.request == .discovery(.home), queue: queue) else { return false }
        }
        return MusicPlaybackMatch.isPlaybackLoading(
            wantsPlayback: playback.wantsPlayback,
            isChangingQueue: queue.isChangingQueue,
            isResolving: sourceSession.isResolving,
            phase: playback.phase
        )
    }

    func updateVisiblePlaybackLoading() {
        if let origin = playbackOrigin, !isOriginLoading(origin) {
            playbackOrigin = nil
        }
        guard dataSource != nil else { return }
        var paths = Set(collection.indexPathsForVisibleItems)
        for cell in collection.visibleCells { if let path = collection.indexPath(for: cell) { paths.insert(path) } }
        for path in paths {
            if let row = row(at: path), let cell = collection.cellForItem(at: path) as? MusicBrowseCell {
                configurePlaybackLoading(cell, section: row.section, item: row.item)
            }
        }
    }

    func updateVisibleHeaders(sections changed: Set<String>? = nil) {
        guard dataSource != nil else { return }
        let kind = UICollectionView.elementKindSectionHeader
        for path in collection.indexPathsForVisibleSupplementaryElements(ofKind: kind) {
            if let section = section(at: path.section),
               changed?.contains(section.id) != false,
               let header = collection.supplementaryView(forElementKind: kind, at: path) as? MusicBrowseHeader {
                configure(header, section: section, first: path.section == 0)
            }
        }
    }

    private func retainBrowseArtworks() {
        var urls = Set<URL>()
        for section in sections {
            urls.formUnion(section.avatars)
            for item in section.items {
                if let artwork = item.artwork { urls.insert(artwork) }
                urls.formUnion(item.previewSongs.compactMap(\.coverURL))
            }
        }
        urls.formUnion(fmPreviews.values.compactMap { preview in
            preview.authorization.isActive ? preview.artwork : nil
        })
        listImages.retain(urls)
    }

    func updateFMArtwork() {
        retainBrowseArtworks()
        guard dataSource != nil else { return }
        for path in collection.indexPathsForVisibleItems {
            if let row = row(at: path), case .action(let action) = row.item.content,
               action.isPersonalFM, let cell = collection.cellForItem(at: path) as? MusicBrowseCell {
                let url = artworkURL(for: row.item)
                if isPageVisible || url == nil { cell.updateArtwork(url) }
            }
        }
    }

    func artworkURL(for item: MusicPublicBrowseItem) -> URL? {
        let preview = fmPreviews[item.id]
        return (preview?.authorization.isActive == true ? preview?.artwork : nil) ?? item.artwork
    }

    func isCurrentDisplayPreview(_ item: MusicPublicBrowseItem) -> Bool {
        guard let page, page.canLoadDisplayPreviews else { return false }
        // Published loading and the collection projection settle separately.
        // Never start optional work for a retained cell already replaced by
        // the model, even if the collection has not rendered that replacement.
        return page.sections.contains { $0.items.contains(item) }
    }

    func loadFMPreview(_ item: MusicPublicBrowseItem, action: MusicHomeAction) {
        guard isPageActive, isPageVisible,
              item.artwork == nil,
              !previewRequests.contains(item.id), previewTasks[item.id] == nil,
              isCurrentDisplayPreview(item) else { return }
        let provider = recommendations
        let access = accounts.snapshots
        let request = page?.actionPageID
        previewRequests.insert(item.id)
        previewTasks[item.id] = Task { [weak self] in
            do {
                let value = try await provider.fmPreview(action)
                guard let self, !Task.isCancelled, self.isPageActive,
                      self.accounts.snapshots == access, self.page?.actionPageID == request,
                      self.isCurrentDisplayPreview(item) else { return }
                self.fmPreviews[item.id] = value
                self.updateFMArtwork()
            } catch {
                DebugRuntime.logError(.musicCatalog, sub: "browse", event: "preview.failed", error: error)
            }
            self?.previewTasks[item.id] = nil
        }
    }

    func loadVisibleFMPreviews() {
        guard isPageVisible else { return }
        for indexPath in collection.indexPathsForVisibleItems {
            guard let row = row(at: indexPath) else { continue }
            loadVisibleFMPreview(row.item.id)
        }
    }

    func loadVisibleFMPreview(_ id: String) {
        guard isPageActive, isPageVisible else { return }
        for indexPath in collection.indexPathsForVisibleItems {
            guard let row = row(at: indexPath) else { continue }
            let item = row.item
            guard item.id == id, case .action(let action) = item.content,
                  action.isPersonalFM else { continue }
            loadFMPreview(item, action: action)
            return
        }
    }

    nonisolated deinit {
        MainActor.assumeIsolated {
            observation?.cancel()
            previewTasks = [:]
        }
    }

    func showActionErrorIfNeeded() {
        guard let page, let error = page.actionError, !error.isCancellationError, let id = page.actionErrorID else { return }
        enqueueError(error.message(operation: page.actionOperation, platform: page.requestPlatform?.title ?? page.displayedHomeSource?.selected.title, diagnosticID: page.actionDiagnosticID), acknowledged: { [weak page] in
            page?.dismissActionError(id: id)
        })
    }

    func showReadErrorIfNeeded() {
        let section = sections.first { $0.error != nil }
        let error = page?.error ?? section?.error
        guard let error, !error.isCancellationError, let page else {
            clearErrorSource("read")
            return
        }
        let message = error.message(operation: page.errorContext,
            diagnosticID: page.errorDiagnosticID ?? section.flatMap { page.sectionDiagnosticIDs[$0.id] })
        syncErrorSource("read", message: message)
    }

    func configureActions() {
        guard !embedded, let page else { return }
        let hasError = page.error != nil || sections.contains(where: { $0.error != nil })
        let nextTitle: String? = page.request == .discovery(.home) ? nil : page.nextCursor.map { _ in
            page.usesPageNavigation ? "下一页" : "继续加载"
        }
        let key = BrowseActionsKey(
            pageID: page.actionPageID, request: page.request,
            hasError: hasError, canSave: page.canSaveCollection,
            canPrevious: page.canPrevious, nextTitle: nextTitle,
            filters: page.filters, selectedFilter: page.selectedFilter
        )
        if moreButton == nil {
            moreButton = PageHeaderButton(
                image: PageIcon.image(.more, size: 20), accessibilityLabel: "更多",
                pageMenu: nil
            )
        }
        guard let moreButton else { return }
        if renderedActionsKey == key {
            pageHeader.setTrailing([moreButton])
            return
        }
        var items: [PageMenuItem] = [
            PageMenuItem(title: "刷新", icon: PageIcon.image(.refresh, size: 16)) { [weak self] in
                guard let self, page.actionPageID == key.pageID else { return }
                self.automaticPaginationHeld = false
                self.artworkImages.retryFailedVisible()
                self.runMenuAction(pageID: key.pageID) { await page.refresh() }
            },
        ]
        if hasError {
            items.append(PageMenuItem(title: "重试") { [weak self] in
                self?.runMenuAction(pageID: key.pageID) { await page.retry() }
            })
        }
        if page.canSaveCollection {
            items.append(PageMenuItem(title: "收藏歌单", icon: PageIcon.image(.heart, filled: false, size: 16)) {
                [weak self] in
                guard page.actionPageID == key.pageID else { return }
                self?.saveCollection()
            })
        }
        if page.canPrevious {
            items.append(PageMenuItem(title: "上一页") { [weak self] in
                self?.runMenuAction(pageID: key.pageID) { await page.previous() }
            })
        }
        if let nextTitle {
            items.append(PageMenuItem(title: nextTitle) { [weak self] in
                self?.runMenuAction(pageID: key.pageID) { await page.appendNext() }
            })
        }
        if !page.filters.isEmpty {
            items.append(PageMenuItem(title: "筛选", submenu: PageMenu(title: "筛选", items: page.filters.map { value in
                PageMenuItem(title: value.title, id: value.id, isSelected: value.selected || value.id == page.selectedFilter) {
                    [weak self] in
                    self?.runMenuAction(pageID: key.pageID) { await page.selectFilter(value.id) }
                }
            })))
        }
        moreButton.setPageMenu(PageMenu(items: items))
        renderedActionsKey = key
        pageHeader.setTrailing([moreButton])
    }

    func runMenuAction(pageID: MusicPublicBrowseRequest, _ action: @escaping @MainActor () async -> Void) {
        guard page?.actionPageID == pageID else { return }
        runPageTask { [weak self] in
            guard self?.page?.actionPageID == pageID else { return }
            await action()
        }
    }

    func setStatus(_ text: String?) {
        guard let text else {
            statusView.text = nil
            collection.backgroundView = nil
            return
        }
        statusView.text = text
        statusView.numberOfLines = 0
        statusView.textAlignment = .center
        statusView.textColor = UIColor(theme.muted)
        collection.backgroundView = statusView
    }

    func selectChoice(_ id: String, section: MusicPublicBrowseSection) {
        guard let page else { return }
        if section.tabs.contains(where: { $0.id == id }) {
            runPageTask { await page.selectSectionTab(id, sectionID: section.id) }
        } else {
            runPageTask { await page.selectSectionFilter(id, sectionID: section.id) }
        }
    }

    func play(_ item: MusicPublicBrowseItem, section: MusicPublicBrowseSection,
              startingAt selected: MusicSong? = nil) {
        guard let page else { return }
        let origin = PlaybackOrigin(page: page.actionPageID, section: section.id, item: item, preview: selected?.ref)
        let pending = UUID()
        pendingOrigin = pending
        perform(operation: "播放歌曲") { [weak self] in
            guard let self else { return }
            defer {
                if self.pendingOrigin == pending { self.pendingOrigin = nil }
                self.updateVisiblePlaybackLoading()
            }
            self.playbackOrigin = origin
            self.updateVisiblePlaybackLoading()
            let operation: @MainActor () async throws -> Void = {
                if MusicPlaybackMatch.matchesBrowseItem(item, isHome: page.request == .discovery(.home), queue: self.queue),
                   (selected == nil || selected?.songID == self.queue.current?.songID) {
                    try await self.playback.togglePlayback()
                    return
                }
                switch item.content {
                case .track(let song):
                    let tracks = section.items.compactMap { item -> MusicSong? in
                        if case .track(let song) = item.content { return song }
                        return nil
                    }
                    guard let index = tracks.firstIndex(where: { $0.ref == song.ref }) else {
                        throw MusicServiceError.staleResult
                    }
                    if case .detail(let collection) = page.request {
                        try await self.playCollection(collection, selected: song, pending: pending)
                    } else {
                        try await self.queue.playDisplayed(tracks, index: index, title: section.title)
                    }
                case .collection(let collection):
                    try await self.playCollection(collection, selected: selected, pending: pending)
                case .action(let action):
                    try await self.queue.playHomeAction(action, title: item.title)
                case .daily(let platform):
                    let tracks = try await self.catalog.recommendationTracks(platform: platform, kind: "daily")
                    try await self.queue.playRemoteSongs(tracks, title: item.title, reference: .init(platform: MusicPlatformID(accountPlatform: platform), remoteID: "daily"), index: 0, sourceType: "daily")
                default: break
                }
            }
            if self.embedded, let presentation = self.router?.primaryPlaybackPresentation {
                try await self.queue.performPrimaryPlayback(presentation: presentation, operation: operation)
            } else { try await operation() }
        }
    }

    private func playCollection(_ collection: MusicPublicBrowseCollection, selected: MusicSong?, pending: UUID) async throws {
        let access = accounts.snapshots
        let own = page?.actionPageID
        let fetch = Task { try await catalog.collectionTracks(collection) }
        let tracks = try await fetch.value
        guard isPageActive, page?.actionPageID == own, accounts.snapshots == access,
              pendingOrigin == pending, !Task.isCancelled else {
            throw MusicServiceError.staleAccess
        }
        let index: Int
        if let selected {
            guard let position = tracks.firstIndex(where: {
                if let sourcePosition = selected.sourcePosition { return $0.sourcePosition == sourcePosition }
                return $0.songID == selected.songID
            }) else { throw MusicServiceError.notFound }
            index = position
        } else { index = 0 }
        try await queue.playRemoteSongs(tracks, title: collection.title,
            reference: .init(platform: collection.platform, remoteID: collection.nativeID, creator: collection.creator), index: index,
            sourceType: collection.kind == .album ? "album" : "playlist")
    }

    func perform(operation: String, kind: MusicRequestTrace.Operation = .playback,
                         _ action: @escaping @MainActor () async throws -> Void) {
        guard page != nil else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await action()
            } catch {
                let isCancelled = error is CancellationError ||
                    (error as? URLError)?.code == .cancelled ||
                    MusicServiceError.sanitized(error) == .staleAccess
                guard !isCancelled else { return }
                self.enqueueError(error.localizedDescription)
            }
        }
    }

    func saveCollection() {
        guard let page, let collection = page.networkSaveCollection else { return }
        let pageID = page.actionPageID
        presentPageConfirmation(title: "收藏歌单", confirmTitle: "收藏", onConfirm: { [weak self] in
            guard let self, page.actionPageID == pageID else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    try await self.library.saveNetworkPlaylist(collection)
                } catch {
                    let isCancelled = error is CancellationError || (error as? URLError)?.code == .cancelled
                    guard !isCancelled else { return }
                    self.enqueueError(error.localizedDescription)
                }
            }
        })
    }

    func showSources(_ track: MusicSong) {
        guard let page, canPresentPageAlert else { return }
        let request = page.actionPageID
        let sources = MusicSourcesViewController(resolver: resolver, exclusions: exclusions,
            sourceSession: sourceSession, queue: queue, accounts: accounts, tracks: [track],
            appearance: appearance, themeProvider: themeProvider,
            originIsCurrent: { [weak page] in page?.actionPageID == request })
        presentPageModal(sources)
    }

    func configureTags(force: Bool = false) {
        let values = page?.filters ?? []
        let selected = page?.selectedFilter ?? ""
        guard force || values != renderedFilters || selected != renderedFilter else { return }
        renderedFilters = values; renderedFilter = selected
        tags.configure(filters: values.map { FilterTag(id: $0.id, title: $0.title, group: $0.group, isSelected: $0.id == selected) }, selectedID: selected, theme: theme) { [weak self] id in
            guard let self, self.isPageVisible, let page = self.page else { return }
            self.runPageTask { await page.selectFilter(id) }
        }
        updateTagsHeight()
    }

    func updateTagsHeight() {
        guard isViewLoaded, tagsHeight != nil else { return }
        let width = view.bounds.width
        tagsLayoutWidth = width
        tags.updateLayout(width: width)
        let height = tags.preferredHeight(for: width)
        let collapsed = tags.collapsedHeight
        let wasExpanded = !tagsBackdrop.isHidden
        if abs(tagsHeight.constant - height) > 0.5 { tagsHeight.constant = height }
        if abs(collectionTop.constant - collapsed) > 0.5 { collectionTop.constant = collapsed }
        tags.isHidden = height == 0
        tagsBackdrop.isHidden = !tags.isExpanded
        collection.accessibilityElementsHidden = tags.isExpanded
        if wasExpanded != tags.isExpanded {
            for cell in collection.visibleCells.compactMap({ $0 as? MusicBannerCarouselCell }) {
                cell.setActive(isPageVisible && !tags.isExpanded)
            }
        }
    }

}
#endif
