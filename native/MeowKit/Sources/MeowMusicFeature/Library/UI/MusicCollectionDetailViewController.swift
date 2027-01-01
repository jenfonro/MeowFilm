#if os(iOS)
import MeowMusicPlatform
import MeowMusicNativeService
import MeowContracts
import UIKit
import Combine
import MeowUI

@MainActor
public final class MusicCollectionViewController: MusicPageViewController, UITableViewDelegate {
    enum Content {
        case local(MusicCollectionViewModel)
        case remote(MusicPublicBrowseCollection?, MusicPublicBrowseViewModel)
    }

    enum RowID: Hashable, Sendable {
        case local(MusicReference)
        case remote(section: String, item: String)
    }

    struct Row: Equatable {
        let track: MusicSong
        let filteredIndex: Int
        let originalIndex: Int?
    }

    struct ProjectedRow: Equatable {
        let id: RowID
        let row: Row
    }

    let model: MusicFeature
    weak var router: (any MusicUIRouting)?
    let content: Content
    let table = UITableView(frame: .zero, style: .plain)
    lazy var detailHeader = MusicCollectionDetailHeaderView(themeProvider: themeProvider)
    let statusFooter = MusicCollectionStatusFooterView()
    weak var activeEditor: MusicCollectionEditorViewController?
    var projection = IndexedDiffableProjection<Int, RowID, ProjectedRow>()
    var dataSource: UITableViewDiffableDataSource<Int, RowID>!
    var orderedRows: [ProjectedRow] { projection.items }
    var remoteFilter = ""
    var searchButton: PageHeaderButton?
    var deleteButton: PageHeaderButton?
    var refreshButton: PageHeaderButton?
    let dailyBranches = SettingsSegmentedControl(items: ["默认推荐", "风格推荐"])
    var isRecommendation: Bool { remotePage?.request.dailyPlatform != nil }
    var recommendationTitle: String {
        remotePage?.request.dailyBranch == .style ? "风格推荐" : "每日推荐"
    }
    var automaticPaginationHeld = false
    private var renderedActionsEnabled: Bool?
    struct RowActionsIdentity: Equatable {
        let page: RowActionsKey?
        let collections: [MusicCollection]
    }
    var rowActionsRevision: RowActionsIdentity {
        .init(page: .init(collection: localPage?.collection, remoteRequest: remotePage?.request,
            filter: localPage?.searchQuery ?? remoteFilter, canEdit: localPage?.canEdit == true),
            collections: model.library.collections)
    }
    struct RowActionsKey: Equatable {
        let collection: MusicCollection?
        var remoteRequest: MusicPublicBrowseRequest? = nil
        let filter: String
        let canEdit: Bool
    }

    var localPage: MusicCollectionViewModel? {
        guard case .local(let page) = content else { return nil }
        return page
    }

    var remotePage: MusicPublicBrowseViewModel? {
        guard case .remote(_, let page) = content else { return nil }
        return page
    }

    public convenience init(model: MusicFeature, collectionID: String,
                            appearance: MusicAppearancePreferencesStore, themeProvider: any PageThemeProviding,
                            router: any MusicUIRouting) {
        let page = MusicCollectionViewModel(library: model.library, queue: model.queue, playback: model.playback,
            songs: model.services.songs, collectionID: collectionID)
        self.init(model: model, page: page, appearance: appearance, themeProvider: themeProvider, router: router)
    }
    convenience init(model: MusicFeature, page: MusicCollectionViewModel,
                     appearance: MusicAppearancePreferencesStore, themeProvider: any PageThemeProviding,
                     router: any MusicUIRouting) {
        self.init(model: model, content: .local(page), appearance: appearance, themeProvider: themeProvider, router: router)
    }
    public convenience init(model: MusicFeature, collection: MusicPublicBrowseCollection,
                            appearance: MusicAppearancePreferencesStore, themeProvider: any PageThemeProviding,
                            router: any MusicUIRouting) {
        let page = MusicPublicBrowseViewModel(catalog: model.services.catalog, songs: model.services.songs,
            accounts: model.accounts, preferences: model.services.preferences, request: .detail(collection))
        self.init(model: model, content: .remote(collection, page), appearance: appearance, themeProvider: themeProvider, router: router)
    }
    public convenience init(model: MusicFeature, recommendation request: MusicPublicBrowseRequest,
                            appearance: MusicAppearancePreferencesStore, themeProvider: any PageThemeProviding,
                            router: any MusicUIRouting) {
        let page = MusicPublicBrowseViewModel(catalog: model.services.catalog, songs: model.services.songs,
            accounts: model.accounts, preferences: model.services.preferences, request: request)
        self.init(model: model, content: .remote(nil, page), appearance: appearance, themeProvider: themeProvider, router: router)
    }
    private init(model: MusicFeature, content: Content,
                 appearance: MusicAppearancePreferencesStore, themeProvider: any PageThemeProviding, router: any MusicUIRouting) {
        self.model = model
        self.router = router
        self.content = content
        super.init(appearance: appearance, themeProvider: themeProvider)
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        pageTitle = nil

        table.backgroundColor = .clear
        table.accessibilityIdentifier = "music.collection.tracks"
        table.separatorStyle = .none
        table.contentInsetAdjustmentBehavior = .never
        table.delegate = self
        table.rowHeight = 72
        table.estimatedRowHeight = 72
        table.keyboardDismissMode = .onDrag
        table.setPageLongPressMenu { [weak self] point in
            guard let self,
                  let indexPath = self.table.indexPathForRow(at: point),
                  let row = self.row(at: indexPath) else { return nil }
            let sourceView = (self.table.cellForRow(at: indexPath) as? MusicCollectionTrackCell)?.moreButton
            return self.trackMenu(row, sourceView: sourceView)
        }
        table.register(MusicCollectionTrackCell.self, forCellReuseIdentifier: MusicCollectionTrackCell.reuseIdentifier)
        dataSource = UITableViewDiffableDataSource(tableView: table) { [weak self] view, path, id in
            guard let self, let row = self.projection[id]?.row else { return nil }
            let cell = view.dequeueReusableCell(withIdentifier: MusicCollectionTrackCell.reuseIdentifier, for: path) as! MusicCollectionTrackCell
            self.configure(cell, row: row)
            return cell
        }
        table.refreshControl = UIRefreshControl()
        table.refreshControl?.addAction(UIAction { [weak self] _ in self?.refresh() }, for: .valueChanged)
        view.addSubview(table)
        table.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            table.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            table.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            table.topAnchor.constraint(equalTo: contentTopAnchor),
            table.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor),
        ])
        view.addSubview(detailHeader.actionBar)

        if remotePage?.request.dailyPlatform == .netease {
            dailyBranches.style = .header
            dailyBranches.accessibilityIdentifier = "music.daily.branches"
            dailyBranches.selectedSegmentIndex = remotePage?.request.dailyBranch == .style ? 1 : 0
            dailyBranches.applyTheme(theme)
            dailyBranches.addAction(UIAction { [weak self] _ in self?.selectDailyBranch() }, for: .valueChanged)
            pageHeader.setTitleView(dailyBranches)
        }
        detailHeader.onStyle = { [weak self] in self?.openDailyStyle() }
        detailHeader.onPlay = { [weak self] in self?.playAll() }
        detailHeader.onSave = { [weak self] in self?.saveRemoteCollection() }
        detailHeader.onEdit = { [weak self] in self?.openEditor() }
        detailHeader.onRename = { [weak self] in self?.rename() }
        detailHeader.onSearchChange = { [weak self] in self?.updateSearch($0) }
        detailHeader.onSearchVisibilityChange = { [weak self] in
            guard let self else { return }
            self.searchButton?.accessibilityLabel = self.detailHeader.isSearchVisible
                ? "关闭歌单内搜索" : "歌单内搜索"
            self.updateHeaderFrame()
        }
        detailHeader.frame = CGRect(x: 0, y: 0, width: view.bounds.width, height: 0.01)
        table.tableHeaderView = detailHeader

        statusFooter.onPrevious = { [weak self] in self?.loadPreviousRemotePage() }
        statusFooter.onNext = { [weak self] in self?.loadNextRemotePage() }
        statusFooter.frame = CGRect(x: 0, y: 0, width: view.bounds.width, height: 0.01)
        table.tableFooterView = statusFooter

        searchButton = headerButton(.search, title: "歌单内搜索", id: "search") { [weak self] in self?.toggleSearch() }
        deleteButton = headerButton(.remove, title: "删除歌单", id: "delete") { [weak self] in self?.removeCollection() }
        refreshButton = PageHeaderButton(image: PageIcon.image(.refresh, size: 20), accessibilityLabel: "刷新歌单") { [weak self] in self?.refresh() }
        refreshButton?.accessibilityIdentifier = "music.collection.refresh"

        switch content {
        case .local(let page):
            observeDistinct(page.$tracks.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }
            observeDistinct(page.$searchQuery.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }
            observeDistinct(page.$collection.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.renderState() }
            observeDistinct(page.$isLoading.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.renderState() }
            observeDistinct(page.$isActing.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.renderState() }
            observeDistinct(page.$error.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.renderState() }
        case .remote(_, let page):
            observeDistinct(page.$sections.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }
            observeDistinct(page.$isLoading.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.renderState() }
            observeDistinct(page.$isActing.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.renderState() }
            observeDistinct(page.$error.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.renderState() }
            observeDistinct(page.$actionError.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.showRemoteActionError() }
        }
        observeDistinct(model.library.$favoriteSongIDs.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.updateVisibleCells(force: true) }
        observeDistinct(model.queue.$queueState.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in
            self?.updateVisibleCells()
            self?.renderHeader()
        }
        observeDistinct(model.playback.$phase.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in
            self?.updateVisibleCells()
            self?.renderHeader()
        }
        observeDistinct(model.library.$collections.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in
            self?.renderNavigationActions()
            self?.updateVisibleCells(force: true)
        }
        render()
    }

    private func headerButton(_ icon: PageIcon.Kind, title: String, id: String,
                              action: @escaping @MainActor () -> Void) -> PageHeaderButton {
        let button = PageHeaderButton(image: PageIcon.image(icon, size: 20), accessibilityLabel: title, action: action)
        button.accessibilityIdentifier = "music.collection." + id
        return button
    }

    public override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        updateHeaderFrame()
        updateFooterFrame()
    }

    public override func pageDidBecomeActive() {
        switch content {
        case .local(let page):
            page.appear()
            render()
        case .remote:
            activateRemotePage()
        }
    }

    public override func pageDidBecomeVisible() {
        if remotePage != nil { automaticPaginationHeld = false }
        remotePage?.setDisplayVisible(true)
        localPage?.setDisplayVisible(true)
        if let page = remotePage, page.needsDateRefresh {
            runPageTask { await page.refreshForDateIfNeeded() }
        }
        renderState()
        updateVisibleCells(force: true)

        model.artworkImages.retryFailedVisible()
    }

    public override func pageDidBecomeHidden() {
        table.refreshControl?.endRefreshing()
        statusFooter.setDisplayVisible(false)
        remotePage?.setDisplayVisible(false)
        localPage?.setDisplayVisible(false)
        if remotePage != nil { automaticPaginationHeld = true }
        for cell in table.visibleCells.compactMap({ $0 as? MusicCollectionTrackCell }) {
            cell.artwork.setListVisible(false)
            cell.pausePlaybackAnimation()
        }

    }

    public override func pageDidBecomeInactive() {
        statusFooter.setDisplayVisible(false)

        if let editor = activeEditor,
           navigationController?.viewControllers.contains(where: { $0 === editor }) == true {
            return
        }
        switch content {
        case .local(let page):
            page.disappear()
        case .remote(_, let page):
            page.disappear()
        }
    }

    public override func applyTheme() {
        super.applyTheme()
        guard isViewLoaded else { return }
        dailyBranches.applyTheme(theme)
        detailHeader.applyTheme(theme)
        statusFooter.applyTheme(theme)
        table.refreshControl?.tintColor = UIColor(theme.accent)
        updateVisibleCells(force: true)
    }

    func activateRemotePage() {
        guard isPageActive, let page = remotePage else { return }
        page.appear()
        page.setDisplayVisible(isPageVisible)
        if !page.loaded, !page.isLoading, page.error == nil {
            runPageTask { [weak self] in await self?.remotePage?.loadIfNeeded() }
        }
        render()
    }

    func render() {
        guard dataSource != nil else { return }
        let next: [(id: RowID, row: Row)]
        switch content {
        case .local(let page):
            let indices = Dictionary(page.tracks.enumerated().map { ($0.element.ref, $0.offset) },
                uniquingKeysWith: { first, _ in first })
            next = page.filteredTracks.enumerated().map { index, track in
                (.local(track.ref), Row(track: track, filteredIndex: index, originalIndex: indices[track.ref]))
            }
        case .remote(_, let page):
            next = page.sections.flatMap { section in
                section.items.compactMap { item -> (RowID, MusicSong)? in
                    guard case .track(let track) = item.content else { return nil }
                    return (.remote(section: section.id, item: item.id), track)
                }
            }.filter {
                remoteFilter.isEmpty || !MusicCollectionViewModel.filter([$0.1], query: remoteFilter).isEmpty
            }.enumerated().map { filteredIndex, value in
                (
                    value.0,
                    Row(track: value.1, filteredIndex: filteredIndex, originalIndex: nil)
                )
            }
        }
        applyRows(next)
        renderState()
    }

    func renderState() {
        guard isViewLoaded else { return }
        let enabled = localPage?.canAct ?? remotePage.map(canActRemotely) ?? false
        if renderedActionsEnabled != enabled {
            renderedActionsEnabled = enabled
            updateVisibleCells(force: true)
        }
        renderHeader()
        renderNavigationActions()
        switch content {
        case .local(let page):
            renderLocalState(page)
        case .remote(_, let page):
            renderRemoteState(page)
        }
    }

    func renderLocalState(_ page: MusicCollectionViewModel) {
        if page.collection == nil { detailHeader.setSearchVisible(false) }
        if page.isMissing, canPresentPageAlert, navigationController?.topViewController === self {
            navigationController?.popViewController(animated: true)
        }
        let empty = page.collection != nil && orderedRows.isEmpty
        configureFooter(text: empty && !page.isLoading ? (page.searchQuery.isEmpty ? "暂无歌曲" : "无匹配歌曲") : nil,
            loading: page.isLoading && orderedRows.isEmpty)
        syncErrorSource("read", message: page.error?.localizedDescription)
    }

    func renderRemoteState(_ page: MusicPublicBrowseViewModel) {
        let ready = !page.isLoading && page.error == nil
        let unfiltered = remoteFilter.isEmpty
        let empty = orderedRows.isEmpty && page.loaded && ready
        let previous = unfiltered && ready && page.usesPageNavigation && page.canPrevious ? "上一页" : nil
        let next: String? = unfiltered && ready && page.nextCursor != nil
            ? (page.usesPageNavigation ? "下一页" : page.requiresExplicitNext ? "继续加载" : nil) : nil
        configureFooter(text: empty ? (unfiltered ? "暂无歌曲" : "无匹配歌曲") : nil,
            previousTitle: previous, nextTitle: next, loading: page.isLoading && unfiltered && orderedRows.isEmpty)
        showRemoteActionError()
        showRemoteReadErrorIfNeeded()
        if page.tracks.isEmpty, page.loaded, !page.requiresExplicitNext { loadAutomaticRemoteNextPage() }
    }

    func renderHeader() {
        guard isViewLoaded else { return }
        let detail: MusicCollectionDetailContent?
        let search: String
        let playTitle: String
        let playing: Bool
        let canPlay: Bool
        let canSave: Bool
        let canEdit: Bool
        let canRename: Bool
        let showsEdit: Bool
        let count: Int
        switch content {
        case .local(let page):
            detail = page.collection.map {
                .init(title: $0.title, owner: "我的歌单", count: $0.count > 0 ? $0.count : page.tracks.count,
                    artwork: $0.artwork ?? page.tracks.first?.coverURL,
                    artworkIdentity: "local:\($0.id)")
            }
            search = page.searchQuery
            playTitle = page.playAllTitle
            playing = page.isPlayingCollection
            canPlay = page.canAct && !orderedRows.isEmpty
            canSave = false
            canEdit = page.canEdit
            canRename = page.canRename
            showsEdit = page.collection.map { ["playlist", "favorites"].contains($0.kind) } ?? false
            count = orderedRows.count
        case .remote(let requested, let page):
            let collection = page.collection ?? requested
            let total = page.total ?? collection?.count ?? page.tracks.count
            let identity = (requested ?? collection).map { "remote:\($0.platform.rawValue):\($0.kind.rawValue):\($0.nativeID)" }
            detail = .init(title: collection?.title ?? recommendationTitle,
                owner: collection.map { $0.creator.isEmpty ? $0.platform.title : $0.creator } ?? "",
                count: total,
                artwork: requested?.artwork ?? collection?.artwork ?? page.tracks.first?.coverURL,
                artworkIdentity: identity)
            search = remoteFilter
            let current = isCurrentRemoteCollection(page)
            playing = current && (model.playback.phase == .playing || model.playback.phase == .buffering)
            playTitle = playing ? "暂停播放" : current ? "继续播放" : "播放全部"
            canPlay = canActRemotely(page) && !orderedRows.isEmpty
            canSave = canActRemotely(page) && page.canSaveCollection
            canEdit = canActRemotely(page) && !page.tracks.isEmpty
            canRename = false
            showsEdit = true
            count = remoteFilter.isEmpty ? total : orderedRows.count
            let style = page.dailyStyle?.tags.map(\.name).joined(separator: " · ") ?? ""
            detailHeader.configureStyle(title: page.request.dailyBranch == .style ? (style.isEmpty ? "选择推荐风格" : style) : nil,
                enabled: canActRemotely(page) && page.dailyStyle != nil)
            dailyBranches.selectedSegmentIndex = page.request.dailyBranch == .style ? 1 : 0
            dailyBranches.isEnabled = !page.isActing
        }
        detailHeader.configure(content: detail, filteredCount: count, searchQuery: search,
            playTitle: playTitle, isPlaying: playing, canPlay: canPlay, showsSave: remotePage?.canSaveCollection == true,
            canSave: canSave, showsEdit: showsEdit, canEdit: canEdit,
            showsRename: localPage?.collection?.kind == "playlist", canRename: canRename,
            theme: theme, images: model.artworkImages, recommendation: isRecommendation)
        updateHeaderFrame()
    }

    func renderNavigationActions() {
        guard isViewLoaded else { return }
        searchButton?.isEnabled = localPage == nil || localPage?.collection != nil
        refreshButton?.isEnabled = !(localPage?.isLoading ?? remotePage?.isLoading ?? false) &&
            !(localPage?.isActing ?? remotePage?.isActing ?? false) && localPage?.isMissing != true
        deleteButton?.isEnabled = localPage?.canRename == true
        pageHeader.setTrailing([searchButton, localPage?.collection?.kind == "playlist" ? deleteButton : nil,
            refreshButton].compactMap { $0 })
    }

    func updateVisibleCells(force: Bool = false) {
        guard dataSource != nil else { return }
        for path in table.indexPathsForVisibleRows ?? [] {
            guard let id = dataSource.itemIdentifier(for: path), let row = projection[id]?.row,
                  let cell = table.cellForRow(at: path) as? MusicCollectionTrackCell else { continue }
            cell.artwork.setListVisible(isPageVisible)
            let active = model.queue.current?.songID == row.track.songID
            let playing = active && model.playback.phase == .playing
            if force || cell.representedActive != active || cell.representedPlaying != playing {
                configure(cell, row: row)
            }
        }
    }

    func updateHeaderFrame() {
        guard isViewLoaded else { return }
        let width = table.bounds.width > 0 ? table.bounds.width : view.bounds.width
        let height = max(0.01, detailHeader.preferredHeight(for: width))
        if abs(detailHeader.frame.width - width) > 0.5 ||
            abs(detailHeader.frame.height - height) > 0.5 {
            detailHeader.frame = CGRect(x: 0, y: 0, width: width, height: height)
            table.tableHeaderView = detailHeader
        } else {
            detailHeader.setNeedsLayout()
        }
        updateScrollChrome()
    }

    /// The information fades over its own height; the action bar follows it, then pins below navigation.
    func updateScrollChrome() {
        guard isViewLoaded else { return }
        let heroHeight = detailHeader.heroHeight(for: detailHeader.bounds.width)
        let offset = table.contentOffset.y
        let progress = heroHeight > 1 ? offset / heroHeight : 0
        detailHeader.setCollapseProgress(progress)
        let collapsed = detailHeader.hasContent && progress >= 0.98
        let nextTitle = isRecommendation ? recommendationTitle : collapsed ? collectionTitle : nil
        if pageHeader.title != nextTitle { pageHeader.title = nextTitle }
        let bar = detailHeader.actionBar
        bar.isHidden = !detailHeader.hasContent
        guard detailHeader.hasContent else { return }
        // The table starts below the app-owned header. Its own coordinate
        // space is zero at the header's bottom edge.
        let pin = table.frame.minY
        let heroBottom = table.convert(CGPoint(x: 0, y: detailHeader.frame.minY + heroHeight), to: view).y
        let frame = CGRect(x: 0, y: max(pin, heroBottom),
                           width: view.bounds.width, height: bar.preferredHeight)
        if bar.frame != frame {
            bar.frame = frame
            bar.updateBackgroundPosition()
        }
    }

    var collectionTitle: String? {
        switch content {
        case .local(let page): page.collection?.title
        case .remote(let requested, let page): (page.collection ?? requested)?.title ?? recommendationTitle
        }
    }

    func configureFooter(
        text: String? = nil,
        previousTitle: String? = nil,
        nextTitle: String? = nil,
        loading: Bool = false
    ) {
        statusFooter.configure(text: text, previousTitle: previousTitle, nextTitle: nextTitle,
            loading: loading, visible: isPageVisible, theme: theme)
        updateFooterFrame()
    }

    func updateFooterFrame() {
        guard isViewLoaded else { return }
        let width = table.bounds.width > 0 ? table.bounds.width : view.bounds.width
        let height = statusFooter.preferredHeight
        guard abs(statusFooter.frame.width - width) > 0.5 ||
              abs(statusFooter.frame.height - height) > 0.5 else {
            statusFooter.setNeedsLayout()
            return
        }
        statusFooter.frame = CGRect(x: 0, y: 0, width: width, height: height)
        table.tableFooterView = statusFooter
    }

    func row(at path: IndexPath) -> Row? {
        dataSource.itemIdentifier(for: path).flatMap { projection[$0]?.row }
    }

    private let thumbnails = ArtworkListImages()
    func applyRows(_ next: [(id: RowID, row: Row)]) {
        thumbnails.retain(Set(next.compactMap { $0.row.track.coverURL }))
        let projected = next.map { ProjectedRow(id: $0.id, row: $0.row) }
        let update = projection.update(section: 0, items: projected, id: { $0.id })
        dataSource.applyIfNeeded(update, animatingDifferences: false)
    }

    func configure(_ cell: MusicCollectionTrackCell, row: Row) {
        cell.artwork.listImages = thumbnails
        cell.artwork.defersLoadUntilListVisible = true
        let track = row.track
        let enabled = localPage?.canAct ?? remotePage.map(canActRemotely) ?? false
        let active = model.queue.current?.songID == track.songID
        cell.configure(track: track, active: active, playing: active && model.playback.phase == .playing,
            isFavorite: model.library.isFavorite(track),
            favoriteEnabled: enabled && !model.library.isChangingLibrary, actionsEnabled: enabled,
            theme: theme, images: model.artworkImages, actionRevision: rowActionsRevision,
            menu: trackMenu(row, sourceView: cell.moreButton), row: row,
            onPlay: { [weak self] in self?.play(row) },
            onFavorite: { [weak self] in self?.performTrack(row) { [weak self] in try await self?.model.library.toggleFavorite(track) } },
            onAppend: { [weak self] sourceView in
                guard let self else { return }
                if self.performTrack(row, { [weak self] in try await self?.model.queue.append([track]) }) {
                    self.router?.animateAddToQueue(from: sourceView)
                }
            })
    }

    public func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard let row = row(at: indexPath) else { return }
        play(row)
    }

    public func tableView(_ tableView: UITableView, trailingSwipeActionsConfigurationForRowAt path: IndexPath) -> UISwipeActionsConfiguration? {
        guard let page = localPage, let row = row(at: path) else { return nil }
        let favorite = UIContextualAction(style: .normal, title: page.isFavorite(row.track) ? "取消收藏" : "收藏") {
            [weak page] _, _, finish in
            finish(page?.toggleFavorite(row.track) != nil)
        }
        favorite.backgroundColor = UIColor(theme.accent)
        var actions = [favorite]
        if page.canEdit, let index = row.originalIndex {
            actions.append(UIContextualAction(style: .destructive, title: "移除") { [weak self] _, _, finish in
                self?.confirmLocalRemoval(track: row.track, index: index, page: page)
                finish(true)
            })
        }
        return UISwipeActionsConfiguration(actions: actions)
    }

    public func tableView(
        _ tableView: UITableView,
        willDisplay cell: UITableViewCell,
        forRowAt indexPath: IndexPath
    ) {
        (cell as? MusicCollectionTrackCell)?.artwork.setListVisible(isPageVisible)
        guard remotePage != nil, remoteFilter.isEmpty,
              indexPath.row >= max(0, orderedRows.count - 3) else { return }
        loadAutomaticRemoteNextPage()
    }

    public func tableView(_ tableView: UITableView, didEndDisplaying cell: UITableViewCell, forRowAt indexPath: IndexPath) {
        (cell as? MusicCollectionTrackCell)?.artwork.setListVisible(false)
    }

    public func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        if remotePage != nil { automaticPaginationHeld = false }
    }

    public func scrollViewDidScroll(_ scrollView: UIScrollView) {
        updateScrollChrome()
    }

}
#endif
