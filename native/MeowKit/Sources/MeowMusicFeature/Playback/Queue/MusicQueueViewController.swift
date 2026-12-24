// SPDX-License-Identifier: GPL-3.0-only
#if os(iOS)
import MeowContracts
import MeowMusicNativeService
import MeowMusicPlatform
import UIKit
import Combine
import MeowUI

@MainActor
public final class MusicQueueViewController: MusicPageViewController,
    UICollectionViewDelegate, UITableViewDelegate
{
    private struct IndexedQueueEntry: Equatable {
        let entry: MusicQueueEntry
        let track: MusicSong
        let index: Int
    }

    private struct IndexedPlayedSong: Equatable {
        let song: MusicPlayedSong
        let index: Int

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.song.track == rhs.song.track
                && lhs.song.displayIdentity == rhs.song.displayIdentity
                && lhs.index == rhs.index
        }
    }

    let queue: MusicQueueController
    let playback: MusicPlaybackController
    let library: MusicLibraryController
    let artworkImages: MusicArtworkImages
    let accounts: MusicAccountAccessStore
    private let sheet = FixedSheetTransition { viewport in
        let metrics = MusicReferenceQueueMetrics(viewportWidth: Double(viewport.width),
                                                viewportHeight: Double(viewport.height))
        return CGSize(width: metrics.width, height: metrics.height)
    }
    private let handle = UIButton(type: .system), grabber = UIView(), categories = UIStackView()
    private let indicator = UIView()
    private lazy var tabs = {
        let theme = self.theme
        return MusicReferenceQueuePage.allCases.map { MusicQueueTabButton(page: $0, theme: theme) }
    }()
    private let clear = UIButton(type: .system), dots = UIPageControl()
    let pager = MusicQueuePagerViewController()
    private lazy var current = MusicQueueCurrentPage(artworkImages: artworkImages)
    private let songs = MusicQueueTablePage()
    private let emptyHistory = MusicQueueTablePage()
    private var histories: [String: MusicHistoryCardViewController] = [:]
    private var needsInitialScrollToCurrent = true
    public override var noticeHost: (any PageNoticeHost)? {
        didSet { for page in histories.values { page.noticeHost = noticeHost } }
    }
    private var currentDataSource: UICollectionViewDiffableDataSource<Int, String>!
    private var songsDataSource: UITableViewDiffableDataSource<String, String>!
    private var reorder: MusicQueueReorderController!
    var entries: [MusicQueueEntry] = []
    private var entryProjection = IndexedDiffableProjection<Int, String, IndexedQueueEntry>()
    private var playedProjection = IndexedDiffableProjection<String, String, IndexedPlayedSong>()
    private var displayed: MusicReferenceQueueIntent?
    private var dragIntent: MusicReferenceQueueIntent?
    private var reorderTask: Task<Void, Never>?
    private var historyLoaded = false
    private var previewedQueue: MusicReferenceQueueIntent?
    private var previewAccount: [MusicAccountPlatform: MusicAccountSnapshot]?
    var selected: String { pager.selectedID }

    public init(queue: MusicQueueController, playback: MusicPlaybackController,
                library: MusicLibraryController, artworkImages: MusicArtworkImages,
                accounts: MusicAccountAccessStore, appearance: MusicAppearancePreferencesStore,
                themeProvider: any PageThemeProviding) {
        self.queue = queue
        self.playback = playback
        self.library = library
        self.artworkImages = artworkImages
        self.accounts = accounts
        super.init(appearance: appearance, themeProvider: themeProvider)
        modalPresentationStyle = .custom
        transitioningDelegate = sheet
    }

    public override func loadView() { view = UIView() }
    public override var usesPageHeader: Bool { false }

    public override func viewDidLoad() {
        super.viewDidLoad()
        view.layer.cornerRadius = 24
        view.layer.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
        view.clipsToBounds = true
        view.isOpaque = true
        view.accessibilityIdentifier = "music.queue.sheet"
        grabber.layer.cornerRadius = 2
        handle.addSubview(grabber)
        handle.accessibilityLabel = "关闭播放队列"
        handle.accessibilityTraits = .button
        handle.isAccessibilityElement = true
        handle.addAction(UIAction { [weak self] _ in self?.dismissSelf(animated: true) }, for: .touchUpInside)
        sheet.install(on: self, dragHandle: handle)
        categories.distribution = .fillEqually
        categories.spacing = 4
        categories.accessibilityIdentifier = "music.queue.tabs"
        indicator.layer.cornerRadius = 12
        indicator.isUserInteractionEnabled = false
        indicator.accessibilityIdentifier = "music.queue.tab.indicator"
        categories.addSubview(indicator)
        for (index, tab) in tabs.enumerated() {
            categories.addArrangedSubview(tab)
            tab.accessibilityIdentifier = "music.queue.tab.\(index)"
            tab.addAction(UIAction { [weak self] _ in
                guard let self, let category = MusicReferenceQueuePage(rawValue: index) else { return }
                self.pager.select(MusicReferenceQueueStrip.tab(category, selected: self.selected,
                                                               history: self.queue.playedPlaylists.map(\.id)))
            }, for: .touchUpInside)
        }
        clear.setImage(PageIcon.image(.remove, size: 18), for: .normal)
        clear.accessibilityIdentifier = "music.queue.clear"
        clear.addAction(UIAction { [weak self] _ in self?.clearSelectedHistory() }, for: .touchUpInside)
        dots.addAction(UIAction { [weak self] _ in
            guard let self, self.queue.playedPlaylists.indices.contains(self.dots.currentPage) else { return }
            self.pager.select("history:" + self.queue.playedPlaylists[self.dots.currentPage].id)
        }, for: .valueChanged)
        pager.makePage = { [weak self] in self?.page($0) }
        pager.onCategoryPosition = { [weak self] in self?.positionIndicator($0) }
        pager.onSelect = { [weak self] in
            guard let self else { return }
            self.renderChrome()
            if self.selected.hasPrefix("history:") {
                self.histories[String(self.selected.dropFirst("history:".count))]?.selectionDidChange()
            }
        }
        addChild(pager)
        for item in [handle, categories, clear, pager.view!, dots] { view.addSubview(item) }
        pager.didMove(toParent: self)
        current.loadViewIfNeeded()
        current.collection.delegate = self
        current.collection.register(MusicQueueCell.self, forCellWithReuseIdentifier: MusicQueueCell.reuseIdentifier)
        songs.loadViewIfNeeded()
        songs.table.delegate = self
        songs.table.register(MusicQueueSongCell.self, forCellReuseIdentifier: MusicQueueSongCell.reuseIdentifier)
        songs.table.register(UITableViewHeaderFooterView.self, forHeaderFooterViewReuseIdentifier: "music.queue.date.header")
        currentDataSource = UICollectionViewDiffableDataSource(collectionView: current.collection) {
            [weak self] view, path, id in
            guard let self, let row = self.entryProjection[id] else { return nil }
            let cell = view.dequeueReusableCell(withReuseIdentifier: MusicQueueCell.reuseIdentifier,
                                                for: path) as! MusicQueueCell
            self.configure(cell, row: row)
            return cell
        }
        currentDataSource.reorderingHandlers.canReorderItem = { [weak self] _ in
            self?.selected == "current" && self?.captureQueueIntent() != nil
        }
        reorder = MusicQueueReorderController(collection: current.collection, pager: pager.scroll)
        reorder.onBegin = { [weak self] in
            guard let self, self.selected == "current", let intent = self.captureQueueIntent() else { return false }
            self.dragIntent = intent
            return true
        }
        reorder.onCancel = { [weak self] in self?.dragIntent = nil; self?.renderQueue(force: true) }
        reorder.onEnd = { [weak self] in
            guard let self else { return }
            let intent = self.dragIntent
            self.dragIntent = nil
            // Native movement has finished updating its diffable snapshot.
            if let intent { self.commitReorder(self.currentDataSource.snapshot().itemIdentifiers, intent: intent) }
            else { self.renderQueue(force: true) }
        }
        songsDataSource = UITableViewDiffableDataSource(tableView: songs.table) { [weak self] view, path, id in
            guard let self, let row = self.playedProjection[id] else { return nil }
            let cell = view.dequeueReusableCell(withIdentifier: MusicQueueSongCell.reuseIdentifier,
                                                for: path) as! MusicQueueSongCell
            self.configure(cell, row: row)
            return cell
        }
        current.retry.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            if let snapshot = self.queue.similarMode, snapshot.canRetry {
                self.runSimilar(snapshot) { try await self.queue.retryRecommendations(sessionID: snapshot.id) }
            } else if let snapshot = self.queue.queueRecommendations, snapshot.canRetry {
                self.runQueueRecommendation(snapshot) { try await self.queue.retryRecommendations(sessionID: snapshot.id) }
            }
        }, for: .touchUpInside)
        current.returnToQueue.addAction(UIAction { [weak self] _ in
            guard let self, self.isPageActive, self.selected == "current" else { return }
            let account = self.accounts.snapshots, snapshot = self.queue.similarMode?.id
            self.runPageTask { [weak self] in
                guard let self, self.accounts.snapshots == account,
                      self.queue.similarMode?.id == snapshot || self.queue.isChangingSimilarMode else { return }
                try await self.queue.exitSimilarMode()
            }
        }, for: .touchUpInside)
        current.onLayout = { [weak self] in self?.scrollCurrentToCenterIfNeeded() }
        current.onCandidate = { [weak self] snapshotID, candidateID in
            guard let self, let snapshot = self.queue.queueRecommendations, snapshot.id == snapshotID else { return }
            self.runQueueRecommendation(snapshot) {
                try await self.queue.playQueueRecommendation(snapshotID: snapshotID, candidateID: candidateID)
            }
        }
        observeDistinct(queue.$tracksByID.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.applyQueueRows() }
        observeDistinct(queue.$queueState.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in
            self?.renderQueue(); self?.renderChrome(); self?.previewRecommendationsIfNeeded()
        }
        observeDistinct(queue.$lastError.eraseToAnyPublisher(), whenVisible: true) { [weak self, weak queue] value in
            self?.syncErrorSource("queue", message: value, acknowledged: {
                if let value { queue?.dismissError(value) }
            })
        }
        observeDistinct(queue.$preferences.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.renderChrome() }
        observeDistinct(queue.$similarMode.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.renderChrome() }
        observeDistinct(queue.$queueRecommendations.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.renderChrome() }
        observeDistinct(queue.$fmPlayback.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.renderChrome() }
        observeDistinct(queue.$playedSongs.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.renderHistory() }
        observeDistinct(queue.$playedPlaylists.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.renderHistory() }
        observeDistinct(accounts.$snapshots.eraseToAnyPublisher()) { [weak self] _ in self?.reconcileAccess() }
        observeDistinct(playback.$phase.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.updateVisiblePlayback() }
        observeDistinct(library.$favoriteSongIDs.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.updateVisiblePlayback() }
        renderQueue(); renderHistory(); renderChrome()
    }

    public override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let viewport = view.window?.bounds.size ?? view.bounds.size
        let metrics = MusicReferenceQueueMetrics(viewportWidth: Double(viewport.width),
                                                viewportHeight: Double(viewport.height))
        let width = view.bounds.width, padding = CGFloat(metrics.horizontalPadding)
        let handleHeight = CGFloat(metrics.handleHeight)
        handle.frame = CGRect(x: 0, y: 0, width: width, height: handleHeight)
        grabber.frame = CGRect(x: (width - 32) / 2, y: (handleHeight - 4) / 2, width: 32, height: 4)
        for tab in tabs { tab.setFontSize(CGFloat(metrics.tabFontSize)) }
        let tabWidth = tabs.map { max(0, $0.intrinsicContentSize.width) }.max() ?? 0
        let preferred = tabWidth * CGFloat(tabs.count) + categories.spacing * CGFloat(tabs.count - 1)
        categories.frame = CGRect(x: padding + 2, y: handleHeight,
            width: min(preferred, max(0, width - padding * 2 - 4 - 48)), height: 44)
        positionIndicator(pager.categoryPosition)
        clear.frame = CGRect(x: width - padding - 44, y: handleHeight, width: 44, height: 44)
        let top = handleHeight + 44 + CGFloat(metrics.headingBottomPadding)
        let bottom = CGFloat(MusicReferenceQueueMetrics.bottomPadding(safeArea: Double(view.safeAreaInsets.bottom)))
        let dotHeight: CGFloat = dots.isHidden ? 0 : 32
        let height = max(0, view.bounds.height - top - bottom - dotHeight)
        pager.view.frame = CGRect(x: padding, y: top, width: max(0, width - padding * 2), height: height)
        dots.frame = CGRect(x: padding, y: top + height, width: width - padding * 2, height: dotHeight)
    }

    public override func pageDidBecomeActive() { reconcileAccess() }
    public override func pageDidBecomeVisible() { updateVisiblePlayback() }
    public override func pageDidBecomeHidden() { reorder?.cancel(); sheet.cancelInteraction(); dragIntent = nil; updateVisiblePlayback() }
    public override func pageDidBecomeInactive() {
        reorder?.cancel()
        dragIntent = nil
        pager.invalidateCachedPages()
        for card in histories.values { PageViewController.invalidatePages(in: card) }
        histories.removeAll()
    }
    public override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        reorder?.cancel(); sheet.cancelInteraction()
        super.viewWillTransition(to: size, with: coordinator)
    }
    public override func applyTheme() {
        super.applyTheme()
        guard isViewLoaded else { return }
        view.backgroundColor = UIColor(theme.surface)
        grabber.backgroundColor = UIColor(theme.border)
        indicator.backgroundColor = UIColor(theme.chip)
        clear.tintColor = UIColor(theme.muted)
        dots.pageIndicatorTintColor = UIColor(theme.border)
        dots.currentPageIndicatorTintColor = UIColor(theme.accent)
        if songsDataSource != nil {
            let muted = UIColor(theme.muted)
            for section in songsDataSource.snapshot().sectionIdentifiers.indices {
                guard let header = songs.table.headerView(forSection: section),
                      var content = header.contentConfiguration as? UIListContentConfiguration else { continue }
                content.textProperties.color = muted
                header.contentConfiguration = content
            }
        }
        updateVisiblePlayback()
        renderChrome()
    }

    private func configure(_ cell: MusicQueueCell, row: IndexedQueueEntry) {
        let track = row.track, active = row.entry.id == queue.queueState.currentID
        let playing = isPageVisible && active && MusicPlaybackMatch.isActivelyPlaying(playback.phase)
        cell.row.configure(title: track.title, artist: track.artistText, artworkURL: track.coverURL,
                           images: artworkImages, active: active, playing: playing,
                           favorite: library.isFavorite(track), removable: true, reorderable: true, theme: theme)
        cell.row.onFavorite = { [weak self] in
            guard let self, self.isPageActive, !self.playback.isClosed else { return }
            self.runPageTask { try await self.library.toggleFavorite(track) }
        }
        cell.row.onRemove = { [weak self] in
            guard let self, let intent = self.captureQueueIntent() else { return }
            self.runQueue(.remove(row.entry.id), intent: intent)
        }
        cell.accessibilityLabel = [track.title, track.artistText].filter { !$0.isEmpty }.joined(separator: "，")
        cell.accessibilityTraits = active ? [.button, .selected] : .button
        cell.accessibilityCustomActions = [
            UIAccessibilityCustomAction(name: library.isFavorite(track) ? "取消收藏" : "收藏") {
                [weak cell] _ in cell?.row.onFavorite?(); return true
            },
            UIAccessibilityCustomAction(name: "移出队列") { [weak cell] _ in cell?.row.onRemove?(); return true },
            UIAccessibilityCustomAction(name: "上移") { [weak self] _ in self?.move(row.entry.id, step: -1) ?? false },
            UIAccessibilityCustomAction(name: "下移") { [weak self] _ in self?.move(row.entry.id, step: 1) ?? false },
        ]
    }

    private func configure(_ cell: MusicQueueSongCell, row: IndexedPlayedSong) {
        let track = row.song.track
        let active = row.song.displayIdentity?.matches(queue.currentDisplayIdentity) == true
        let playing = isPageVisible && active && MusicPlaybackMatch.isActivelyPlaying(playback.phase)
        cell.row.configure(title: track.title, artist: track.artistText, artworkURL: track.coverURL,
                           images: artworkImages, active: active, playing: playing,
                           favorite: library.isFavorite(track), removable: false, reorderable: false, theme: theme)
        cell.row.onFavorite = { [weak self] in
            guard let self, self.isPageActive, !self.playback.isClosed else { return }
            self.runPageTask { try await self.library.toggleFavorite(track) }
        }
        cell.accessibilityLabel = [track.title, track.artistText].filter { !$0.isEmpty }.joined(separator: "，")
        cell.accessibilityTraits = active ? [.button, .selected] : .button
        cell.accessibilityCustomActions = [
            UIAccessibilityCustomAction(name: library.isFavorite(track) ? "取消收藏" : "收藏") {
                [weak cell] _ in cell?.row.onFavorite?(); return true
            },
        ]
    }

    public func collectionView(_ collectionView: UICollectionView, shouldSelectItemAt indexPath: IndexPath) -> Bool {
        selected == "current" && reorder?.isActive != true && reorderTask == nil
    }
    public func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        collectionView.deselectItem(at: indexPath, animated: false)
        guard let intent = captureQueueIntent(), let id = currentDataSource.itemIdentifier(for: indexPath) else { return }
        runQueue(.select(id), intent: intent, startPlayback: true)
    }
    public func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: false)
        guard let id = songsDataSource.itemIdentifier(for: indexPath), let row = playedProjection[id]?.song else { return }
        runPageTask { [weak self] in
            guard let self, self.selected == "songs", !self.playback.isClosed else { return }
            try await self.queue.play(row.track)
        }
    }
    public func tableView(_ tableView: UITableView, viewForHeaderInSection section: Int) -> UIView? {
        let dates = songsDataSource.snapshot().sectionIdentifiers
        guard dates.indices.contains(section) else { return nil }
        let header = tableView.dequeueReusableHeaderFooterView(withIdentifier: "music.queue.date.header")
            ?? UITableViewHeaderFooterView(reuseIdentifier: "music.queue.date.header")
        var content = header.defaultContentConfiguration()
        content.text = dates[section]; content.textProperties.font = .systemFont(ofSize: 12)
        content.textProperties.color = UIColor(theme.muted)
        header.contentConfiguration = content
        return header
    }
    public func tableView(_ tableView: UITableView, heightForHeaderInSection section: Int) -> CGFloat { 28 }

    private func reconcileAccess() {
        guard isPageActive else { return }
        reorder?.cancel(); dragIntent = nil
        renderQueue(force: true); renderHistory()
        guard !playback.isClosed else { historyLoaded = false; return }
        previewRecommendationsIfNeeded()
        guard !historyLoaded else { return }
        historyLoaded = true
        runPageTask { [weak self, queue] in
            guard !Task.isCancelled, self?.historyLoaded == true else { return }
            try await queue.loadHistory()
        }
    }

    private func previewRecommendationsIfNeeded() {
        guard isPageActive, !playback.isClosed, !queue.isChangingQueue, !playback.isNavigating,
              !queue.isChangingSimilarMode, !queue.isChangingQueueRecommendations, !queue.isFMActive,
              queue.similarMode?.active != true, queue.current != nil, queue.queueRecommendations != nil else { return }
        let intent = MusicReferenceQueueIntent(revision: queue.queueState.revision, ids: queue.entries.map(\.id))
        let account = accounts.snapshots
        guard previewAccount != account || previewedQueue != intent else { return }
        previewedQueue = intent; previewAccount = account
        runPageTask { [weak self] in
            guard let self, self.accounts.snapshots == account,
                  intent.admits(revision: self.queue.queueState.revision, ids: self.queue.entries.map(\.id),
                                permitted: self.isPageActive && !self.playback.isClosed) else { return }
            try await self.queue.previewQueueRecommendations()
        }
    }

    private func renderQueue(force: Bool = false) {
        guard currentDataSource != nil else { return }
        if reorder?.isActive == true {
            if dragIntent?.admits(revision: queue.queueState.revision, ids: queue.entries.map(\.id),
                                   permitted: !playback.isClosed) == true {
                return
            }
            reorder.cancel()
        }
        guard force || reorderTask == nil else { return }
        entries = !playback.isClosed ? queue.entries : []
        displayed = .init(revision: queue.queueState.revision, ids: entries.map(\.id))
        applyQueueRows()
        updateVisiblePlayback()
    }

    private func applyQueueRows() {
        guard currentDataSource != nil else { return }
        let indexed = entries.enumerated().map {
            IndexedQueueEntry(entry: $0.element, track: queue.song(for: $0.element), index: $0.offset)
        }
        let update = entryProjection.update(section: 0, items: indexed, id: \.entry.id)
        if update.hasChanges || currentDataSource.snapshot().itemIdentifiers != entryProjection.itemIDs {
            currentDataSource.apply(update.snapshot, animatingDifferences: false)
        }
        scrollCurrentToCenterIfNeeded()
    }

    private func scrollCurrentToCenterIfNeeded() {
        guard needsInitialScrollToCurrent, selected == "current", current.collection.bounds.height > 0 else { return }
        guard !entries.isEmpty, let currentID = queue.queueState.currentID else {
            needsInitialScrollToCurrent = false
            return
        }
        guard let index = entries.firstIndex(where: { $0.id == currentID }) else {
            needsInitialScrollToCurrent = false
            return
        }
        let rowHeight: CGFloat = 64
        let viewport = current.collection.bounds.height
        let contentHeight = max(current.collection.contentSize.height, CGFloat(entries.count) * rowHeight)
        let maxOffset = max(0, contentHeight - viewport)
        let targetY = min(maxOffset, max(0, CGFloat(index) * rowHeight + rowHeight / 2 - viewport / 2))
        current.collection.setContentOffset(CGPoint(x: 0, y: targetY), animated: false)
        needsInitialScrollToCurrent = false
    }

    private func renderHistory() {
        guard songsDataSource != nil else { return }
        var dates: [String] = [], groups: [String: [MusicPlayedSong]] = [:]
        for row in !playback.isClosed ? queue.playedSongs : [] {
            if groups[row.date] == nil { dates.append(row.date) }
            groups[row.date, default: []].append(row)
        }
        let sections: [(id: String, items: [IndexedPlayedSong])] = dates.map { date in
            let indexed = (groups[date] ?? []).enumerated().map {
                IndexedPlayedSong(song: $0.element, index: $0.offset)
            }
            return (id: date, items: indexed)
        }
        let update = playedProjection.update(sections: sections, id: \.song.id)
        songsDataSource.applyIfNeeded(update, animatingDifferences: false)
        let live = Set(queue.playedPlaylists.map(\.id))
        for (id, card) in histories where !live.contains(id) {
            PageViewController.invalidatePages(in: card)
        }
        histories = histories.filter { live.contains($0.key) }
        for summary in queue.playedPlaylists { histories[summary.id]?.update(summary: summary) }
        songs.setEmpty(playedProjection.items.isEmpty ? "还没有播放记录" : nil, theme: theme)
        let reconciled = MusicReferenceQueueStrip.reconciled(selected, history: queue.playedPlaylists.map(\.id))
        pager.setPages(MusicReferenceQueueStrip.ids(history: queue.playedPlaylists.map(\.id)), selected: reconciled)
        renderChrome()
    }

    private func updateVisiblePlayback() {
        guard currentDataSource != nil, songsDataSource != nil else { return }
        for path in current.collection.indexPathsForVisibleItems {
            if let id = currentDataSource.itemIdentifier(for: path), let row = entryProjection[id],
               let cell = current.collection.cellForItem(at: path) as? MusicQueueCell { configure(cell, row: row) }
        }
        for path in songs.table.indexPathsForVisibleRows ?? [] {
            if let id = songsDataSource.itemIdentifier(for: path), let row = playedProjection[id],
               let cell = songs.table.cellForRow(at: path) as? MusicQueueSongCell { configure(cell, row: row) }
        }
    }

    private func renderChrome() {
        guard currentDataSource != nil else { return }
        let category = MusicReferenceQueueStrip.category(selected)
        let theme = self.theme
        for (index, tab) in tabs.enumerated() {
            let active = index == category.rawValue
            tab.configure(count: index == MusicReferenceQueuePage.current.rawValue ? entries.count : nil,
                          theme: theme)
            tab.accessibilityTraits = active ? [.button, .selected] : .button
        }
        clear.accessibilityLabel = "清空" + category.title
        dots.numberOfPages = queue.playedPlaylists.count
        dots.currentPage = queue.playedPlaylists.firstIndex(where: { "history:" + $0.id == selected }) ?? 0
        dots.isHidden = category != .playlists || queue.playedPlaylists.isEmpty
        current.configure(snapshot: queue.similarMode, recommendations: queue.queueRecommendations,
                          changing: queue.isChangingSimilarMode || queue.isChangingQueueRecommendations,
                          count: entries.count, theme: theme)
        songs.setEmpty(playedProjection.items.isEmpty ? "还没有播放记录" : nil, theme: theme)
        emptyHistory.setEmpty("还没有已播歌单", theme: theme)
        positionIndicator(pager.categoryPosition)
        view.setNeedsLayout()
    }

    private func positionIndicator(_ position: CGFloat) {
        guard let interval = PagePagingTabTransition.interval(position: position, count: tabs.count) else { return }
        let position = CGFloat(interval.lower) + interval.progress
        UIView.performWithoutAnimation {
            for (index, tab) in tabs.enumerated() {
                tab.applySelection(PagePagingTabTransition.selectionAmount(position: position, index: index))
            }
            guard let first = tabs.first, first.bounds.width > 0 else { return }
            let x = PagePagingTabTransition.interpolate(
                tabs[interval.lower].frame.minX,
                tabs[interval.upper].frame.minX,
                progress: interval.progress
            )
            indicator.frame = CGRect(x: x, y: 6, width: first.bounds.width, height: 32)
        }
    }

    private func captureQueueIntent() -> MusicReferenceQueueIntent? {
        guard isPageActive, selected == "current", !playback.isClosed, reorderTask == nil,
              displayed != nil, entries == queue.entries else { return nil }
        return .init(revision: queue.queueState.revision, ids: entries.map(\.id))
    }

    private func move(_ id: String, step: Int) -> Bool {
        guard let intent = captureQueueIntent(), let index = intent.ids.firstIndex(of: id),
              intent.ids.indices.contains(index + step) else { return false }
        let destination = index + step + (step > 0 ? 1 : 0)
        guard let order = intent.moving(IndexSet(integer: index), to: destination) else { return false }
        commitReorder(order, intent: intent)
        return true
    }

    private func commitReorder(_ order: [String], intent: MusicReferenceQueueIntent) {
        guard order != intent.ids, order.count == intent.ids.count, Set(order) == Set(intent.ids),
              intent.admits(revision: queue.queueState.revision, ids: queue.entries.map(\.id),
                            permitted: isPageActive && !playback.isClosed && selected == "current"),
              reorderTask == nil else { renderQueue(force: true); return }
        entries = order.compactMap { entryProjection[$0]?.entry }
        applyQueueRows()
        updateVisiblePlayback()
        // An accepted drop belongs to the shared queue. Closing the sheet
        // releases its UI, not an already submitted local queue transaction.
        reorderTask = Task { [weak self, queue] in
            defer {
                if let self {
                    self.reorderTask = nil
                    if self.isPageActive { self.renderQueue(force: true); self.renderChrome() }
                }
            }
            do { try await queue.reorder(order, expectedRevision: intent.revision) }
            catch { if MusicServiceError.sanitized(error) != .cancelled { self?.enqueueError(MusicServiceError.sanitized(error).localizedDescription) } }
        }
    }

    private func clearQueue() {
        guard canPresentPageAlert, let intent = captureQueueIntent(), !intent.ids.isEmpty else { return }
        presentPageConfirmation(title: "停止播放并清空队列？", confirmTitle: "清空", destructive: true, onConfirm: { [weak self] in
            self?.runQueue(.clear, intent: intent)
        })
    }

    private func clearSelectedHistory() {
        switch MusicReferenceQueueStrip.category(selected) {
        case .current: clearQueue()
        case .songs: confirmClearHistory(.songs)
        case .playlists: confirmClearHistory(.playlists)
        }
    }

    private func confirmClearHistory(_ category: MusicHistoryCategory) {
        guard canPresentPageAlert, !playback.isClosed,
              !(category == .songs ? queue.playedSongs.isEmpty : queue.playedPlaylists.isEmpty) else { return }
        let page = MusicReferenceQueueStrip.category(selected)
        presentPageConfirmation(title: "清空\(page.title)？", confirmTitle: "清空", destructive: true, onConfirm: { [weak self] in
            self?.runPageTask {
                guard let self, !self.playback.isClosed,
                      MusicReferenceQueueStrip.category(self.selected) == page else { return }
                try await self.queue.clearHistory(category)
            }
        })
    }

    private enum QueueAction {
        case clear, remove(String), select(String)
    }

    private func runQueue(_ change: QueueAction, intent: MusicReferenceQueueIntent, startPlayback: Bool = false) {
        runPageTask { [weak self] in
            guard let self, self.selected == "current",
                  intent.admits(revision: self.queue.queueState.revision, ids: self.queue.entries.map(\.id),
                                permitted: self.isPageActive && !self.playback.isClosed) else { return }
            switch change {
            case .clear: try await self.queue.clearQueue()
            case .remove(let id): try await self.queue.removeOccurrences([id], expectedRevision: intent.revision)
            case .select(let id): try await self.queue.selectOccurrence(id)
            }
        }
    }

    private func runSimilar(_ snapshot: MusicSimilarModeSnapshot, operation: @escaping @MainActor () async throws -> Void) {
        guard let intent = captureQueueIntent() else { return }
        let account = accounts.snapshots
        runPageTask { [weak self] in
            guard let self, self.selected == "current", self.queue.similarMode?.id == snapshot.id,
                  self.queue.similarMode?.errorID == snapshot.errorID,
                  !self.queue.isChangingSimilarMode, self.accounts.snapshots == account,
                  intent.admits(revision: self.queue.queueState.revision, ids: self.queue.entries.map(\.id),
                                permitted: self.isPageActive && !self.playback.isClosed) else { return }
            try await operation()
        }
    }

    private func runQueueRecommendation(_ snapshot: MusicQueueRecommendationSnapshot,
                                        operation: @escaping @MainActor () async throws -> Void) {
        guard let intent = captureQueueIntent() else { return }
        let account = accounts.snapshots
        runPageTask { [weak self] in
            guard let self, self.selected == "current", self.queue.queueRecommendations?.id == snapshot.id,
                  self.queue.queueRecommendations?.errorID == snapshot.errorID,
                  self.accounts.snapshots == account, !self.queue.isChangingQueueRecommendations,
                  !self.queue.isChangingSimilarMode,
                  intent.admits(revision: self.queue.queueState.revision, ids: self.queue.entries.map(\.id),
                                permitted: self.isPageActive && !self.playback.isClosed) else { return }
            try await operation()
        }
    }

    private func page(_ id: String) -> UIViewController? {
        if id == "current" { return current }
        if id == "songs" { return songs }
        if id == "playlists" { return emptyHistory }
        guard let summary = queue.playedPlaylists.first(where: { "history:" + $0.id == id }) else { return nil }
        if let existing = histories[summary.id] { return existing }
        let card = MusicHistoryCardViewController(queue: queue, playback: playback, artworkImages: artworkImages, summary: summary, appearance: appearance, themeProvider: themeProvider)
        card.noticeHost = noticeHost
        card.isSelectedPage = { [weak self] in self?.selected == id }
        card.lifetimeOwner = self
        histories[summary.id] = card
        return card
    }

    nonisolated deinit {}
}

@MainActor
private final class MusicQueueTabButton: UIButton {
    private let page: MusicReferenceQueuePage, text = UILabel(), badge = UILabel()
    private var count: Int?, fontSize: CGFloat = 14
    private var primary: PageColor, secondary: PageColor
    private var primaryColor: UIColor, secondaryColor: UIColor

    init(page: MusicReferenceQueuePage, theme: PageTheme) {
        self.page = page
        primary = theme.ink; secondary = theme.muted
        primaryColor = UIColor(theme.ink); secondaryColor = UIColor(theme.muted)
        super.init(frame: .zero)
        text.numberOfLines = 1
        text.lineBreakMode = .byClipping
        text.textAlignment = .center
        text.textColor = secondaryColor
        text.isAccessibilityElement = false
        text.accessibilityIdentifier = "music.queue.tab.title.\(page.rawValue)"
        addSubview(text)
        badge.font = UIFont.monospacedDigitSystemFont(ofSize: 8, weight: .regular)
        badge.textColor = secondaryColor
        badge.isAccessibilityElement = false
        badge.accessibilityIdentifier = "music.queue.tab.badge.\(page.rawValue)"
        addSubview(badge)
        isAccessibilityElement = true
        renderTitle()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(count: Int?, theme: PageTheme) {
        if primary != theme.ink || secondary != theme.muted {
            primary = theme.ink; secondary = theme.muted
            primaryColor = UIColor(theme.ink); secondaryColor = UIColor(theme.muted)
        }
        if self.count != count { self.count = count; renderTitle() }
    }

    func setFontSize(_ size: CGFloat) {
        guard fontSize != size else { return }
        fontSize = size
        renderTitle()
    }

    override var intrinsicContentSize: CGSize {
        let side = max(18, badge.isHidden ? 0 : ceil(badge.intrinsicContentSize.width) + 4)
        return CGSize(width: ceil(text.intrinsicContentSize.width) + side * 2, height: 44)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let size = text.intrinsicContentSize
        text.bounds = CGRect(x: 0, y: 0, width: min(size.width, max(0, bounds.width - 36)), height: size.height)
        text.center = CGPoint(x: bounds.midX, y: bounds.midY)
        positionBadge()
    }

    func applySelection(_ amount: CGFloat) {
        let scale = (fontSize + 2 * amount) / (fontSize + 2)
        text.transform = CGAffineTransform(scaleX: scale, y: scale)
        text.textColor = amount == 0 ? secondaryColor : amount == 1 ? primaryColor :
            UIColor(secondary.mixed(with: primary, ratio: Double(amount)))
        badge.textColor = text.textColor
        positionBadge()
    }

    private func positionBadge() {
        guard !badge.isHidden else { return }
        let size = badge.intrinsicContentSize, title = text.frame
        badge.frame = CGRect(x: min(title.maxX, bounds.maxX - size.width),
                             y: title.minY - 1, width: size.width, height: size.height)
    }

    private func renderTitle() {
        // Draw at the largest size; paging only scales down and blends text color.
        let typeface = UIFont.systemFont(ofSize: fontSize + 2)
        text.font = typeface
        text.text = page.title
        badge.text = count.map(String.init)
        badge.isHidden = count == nil
        accessibilityLabel = count.map { "\(page.title) \($0)" } ?? page.title
        invalidateIntrinsicContentSize()
        setNeedsLayout()
    }
}
struct MusicReferenceQueueMetrics: Equatable, Sendable {
    let width: Double
    let height: Double
    let horizontalPadding: Double
    let handleHeight: Double
    let headingBottomPadding: Double
    let tabFontSize: Double
    let selectionGap: Double
    let rowControlWidth: Double

    init(viewportWidth: Double, viewportHeight: Double) {
        let w = viewportWidth.isFinite ? max(0, viewportWidth) : 0
        let h = viewportHeight.isFinite ? max(0, viewportHeight) : 0
        let narrow = w <= 350, short = h <= 500
        width = min(480, w)
        height = min(h, short ? max(180, h * 0.92) : max(260, min(640, h * 0.78)))
        horizontalPadding = narrow ? 6 : 12
        handleHeight = short ? 16 : 24
        headingBottomPadding = short ? 0 : 8
        tabFontSize = narrow ? 12 : 14
        selectionGap = narrow ? 5 : 8
        rowControlWidth = narrow ? 40 : 44
    }

    static func bottomPadding(safeArea: Double) -> Double {
        max(12, safeArea.isFinite ? safeArea : 0)
    }

    static func historyCardWidth(pageWidth: Double) -> Double {
        pageWidth.isFinite ? max(0, pageWidth - 32) : 0
    }

}

/// Display identity is separate from the selected card and its action token.
/// Paging must not erase/reload an unchanged, already read snapshot.
struct MusicReferenceHistoryDisplayIdentity: Equatable, Sendable {
    let id: String
    let title: String
    let count: Int
    let at: Double

    init(_ summary: MusicPlayedPlaylist) {
        id = summary.id; title = summary.title; count = summary.count
        at = summary.at
    }
}

#endif
