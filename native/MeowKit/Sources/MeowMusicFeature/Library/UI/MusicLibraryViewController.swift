#if os(iOS)
import Combine
import MeowMusicPlatform
import MeowMusicNativeService
import MeowContracts
import UIKit
import MeowDebug
import MeowUI

@MainActor
public final class MusicLibraryViewController: MusicPageViewController, UICollectionViewDelegateFlowLayout,
    PrimaryPageHeaderConfiguring
{
    let model: MusicFeature
    weak var router: (any MusicUIRouting)?
    lazy var collection = UICollectionView(frame: .zero, collectionViewLayout: UICollectionViewFlowLayout())
    private lazy var heartbeat = MusicLibraryHeartbeatButton { [weak self] in
        guard let self, self.isPageActive else { return }

        self.runPageTask { [weak self] in
            guard let self else { return }
            try await self.model.queue.startHeartbeat()
        }
    }
    var projection = IndexedDiffableProjection<Int, Data, MusicCollection>()
    private var dataSource: UICollectionViewDiffableDataSource<Int, Data>!
    private let emptyLabel = UILabel()
    private let loadingIndicator = UIActivityIndicatorView(style: .medium)
    private var activated = false
    var loading = false
    var loadError: String?
    private var renderedPlaylistAppearance: MusicPlaylistAppearance?
    public override var usesPageHeader: Bool { false }
    public init(model: MusicFeature, appearance: MusicAppearancePreferencesStore, themeProvider: any PageThemeProviding, router: any MusicUIRouting) {
        self.model = model
        self.router = router
        super.init(appearance: appearance, themeProvider: themeProvider)
    }
    public override func viewDidLoad() {
        super.viewDidLoad()
        heartbeat.accessibilityIdentifier = "music.library.heartbeat"
        view.addSubview(heartbeat)
        heartbeat.translatesAutoresizingMaskIntoConstraints = false
        collection.backgroundColor = .clear
        collection.delegate = self
        collection.alwaysBounceVertical = true
        collection.register(MusicLibraryCell.self, forCellWithReuseIdentifier: "collection")
        collection.register(MusicLibrarySectionHeader.self, forSupplementaryViewOfKind: UICollectionView.elementKindSectionHeader,
                            withReuseIdentifier: "section")
        dataSource = UICollectionViewDiffableDataSource(collectionView: collection) { [weak self] view, path, id in
            guard let self, let item = self.projection[id] else { return nil }
            let cell = view.dequeueReusableCell(withReuseIdentifier: "collection", for: path) as! MusicLibraryCell
            cell.configure(item, grid: self.appearance.preferences.playlistView == .grid, theme: self.theme, images: self.model.artworkImages)
            return cell
        }
        dataSource.supplementaryViewProvider = { [weak self] view, kind, path in
            guard let self, kind == UICollectionView.elementKindSectionHeader else { return nil }
            let sections = self.dataSource.snapshot().sectionIdentifiers
            guard sections.indices.contains(path.section) else { return nil }
            let header = view.dequeueReusableSupplementaryView(ofKind: kind, withReuseIdentifier: "section", for: path) as! MusicLibrarySectionHeader
            let section = sections[path.section]
            header.configure(title: section == 0 ? "我的歌单" : "网络歌单", theme: self.theme)
            return header
        }
        collection.refreshControl = UIRefreshControl()
        collection.refreshControl?.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            self.loadLibrary()
        }, for: .valueChanged)
        view.addSubview(collection)
        collection.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            collection.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            collection.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            heartbeat.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            heartbeat.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
            heartbeat.topAnchor.constraint(equalTo: contentTopAnchor, constant: PageLayoutMetrics.contentGap),
            heartbeat.heightAnchor.constraint(equalToConstant: 48),
            collection.topAnchor.constraint(equalTo: heartbeat.bottomAnchor, constant: 8),
            collection.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        emptyLabel.textAlignment = .center
        loadingIndicator.hidesWhenStopped = true
        observeDistinct(model.library.$collections.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }
        observeDistinct(model.queue.$isChangingQueue.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.renderHeartbeat() }
        observeDistinct(model.library.$isLoading.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.renderState() }
        observeDistinct(appearance.$preferences.map(\.playlistView).dropFirst().eraseToAnyPublisher(), immediateOnMain: false, whenVisible: true) {
            [weak self] _ in
            self?.updatePlaylistLayout()
        }
        render()
    }
    public override func pageDidBecomeActive() {
        reconcileAccess()
    }
    public override func pageDidBecomeHidden() {
        collection.refreshControl?.endRefreshing()
    }
    public override func pageDidBecomeVisible() {
        renderState()
        model.artworkImages.retryFailedVisible()
    }
    public override func applyTheme() {
        super.applyTheme()
        if isViewLoaded {
            emptyLabel.textColor = UIColor(theme.muted)
            loadingIndicator.color = UIColor(theme.muted)
            collection.refreshControl?.tintColor = UIColor(theme.accent)
            renderHeartbeat()
            for cell in collection.visibleCells { (cell as? MusicLibraryCell)?.applyTheme(theme) }
            for case let header as MusicLibrarySectionHeader in collection.visibleSupplementaryViews(ofKind: UICollectionView.elementKindSectionHeader) {
                header.applyTheme(theme)
            }
        }
    }
    public func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        guard let id = dataSource.itemIdentifier(for: indexPath), let item = projection[id] else { return }
        if let remote = item.remoteCollection { router?.showPublicCollection(remote) }
        else { router?.showLocalCollection(item) }
    }
    public func collectionView(_ collectionView: UICollectionView, contextMenuConfigurationForItemAt indexPath: IndexPath,
                               point: CGPoint) -> UIContextMenuConfiguration? {
        guard let id = dataSource.itemIdentifier(for: indexPath), let item = projection[id], item.networkReference != nil else { return nil }
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
            UIMenu(children: [UIAction(title: "取消收藏", image: UIImage(systemName: "star.slash"), attributes: .destructive) {
                [weak self] _ in
                guard let self, self.isPageActive, self.projection[id] == item else { return }
                self.presentPageConfirmation(title: "取消收藏歌单", confirmTitle: "取消收藏", destructive: true, onConfirm: { [weak self] in
                    guard let self, self.projection[id] == item else { return }
                    let model = self.model
                    self.runPageTask { try await model.library.removeNetworkPlaylist(item) }
                })
            }])
        }
    }
    public func collectionView(_ collectionView: UICollectionView, layout collectionViewLayout: UICollectionViewLayout,
                               sizeForItemAt indexPath: IndexPath) -> CGSize {
        if appearance.preferences.playlistView == .list {
            return CGSize(width: max(0, collectionView.bounds.width - 32), height: 68)
        }
        let count: CGFloat = collectionView.bounds.width < 359 ? 2 : 3
        let width = max(0, (collectionView.bounds.width - 32 - (count - 1) * 12) / count)
        return CGSize(width: width, height: width + 54)
    }
    public func collectionView(_ collectionView: UICollectionView, layout collectionViewLayout: UICollectionViewLayout,
                               insetForSectionAt section: Int) -> UIEdgeInsets {
        UIEdgeInsets(top: PageLayoutMetrics.contentGap, left: 16, bottom: 12, right: 16)
    }
    public func collectionView(_ collectionView: UICollectionView, layout collectionViewLayout: UICollectionViewLayout,
                               referenceSizeForHeaderInSection section: Int) -> CGSize {
        CGSize(width: collectionView.bounds.width, height: 30)
    }
    public func requestCreatePlaylist() {
        let dialog = ManagementDialog(title: "新建歌单", action: "创建", themeProvider: themeProvider)
        let form = ManagementFormView()
        var name = ""
        form.text("歌单名称", value: name, id: "music.library.create.name") { name = $0 }
        form.heightAnchor.constraint(equalToConstant: 100).isActive = true
        dialog.addBodyView(form)
        dialog.registerThemeable(form)
        dialog.submit = { [model] in
            try await model.library.createPlaylist(name)
            return true
        }
        presentPageModal(dialog)
    }

    public func makeHeaderTrailingButtons(host: PageViewController) -> [UIView] {
        let layout = PageHeaderButton(image: PageIcon.image(.list), accessibilityLabel: "切换为列表") { [weak self] in
            self?.togglePlaylistAppearance()
        }
        layout.accessibilityIdentifier = "music.library.layout"
        let update: (MusicPlaylistAppearance) -> Void = { [weak layout] value in
            layout?.setImage(PageIcon.image(value == .grid ? .list : .grid).withRenderingMode(.alwaysTemplate), for: .normal)
            layout?.accessibilityLabel = value == .grid ? "切换为列表" : "切换为网格"
            layout?.accessibilityValue = value == .grid ? "当前为网格" : "当前为列表"
        }
        update(appearance.preferences.playlistView)
        host.observeDistinct(appearance.$preferences.map(\.playlistView).dropFirst().eraseToAnyPublisher(),
                             whenVisible: true, update: update)
        let add = PageHeaderButton(image: PageIcon.image(.plus), accessibilityLabel: "新建歌单") { [weak self] in
            self?.requestCreatePlaylist()
        }
        add.accessibilityIdentifier = "app.primary.add"
        return [layout, add]
    }

    public func configurePrimaryHeader(
        _ header: PageHeaderView,
        title pageTitle: String,
        host: PageViewController,
        openSearch: @escaping @MainActor () -> Void
    ) -> ((PageTheme) -> Void)? {
        let titleButton = PageHeaderTextButton(title: pageTitle) {}
        titleButton.contentHorizontalAlignment = .leading
        titleButton.titleLabel?.font = .systemFont(ofSize: 20)
        titleButton.accessibilityIdentifier = "app.primary.title"
        titleButton.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        header.setTitleView(titleButton)
        header.setTrailing(makeHeaderTrailingButtons(host: host))
        return { theme in titleButton.setTitleColor(UIColor(theme.ink), for: .normal) }
    }

    public func togglePlaylistAppearance() {
        let next: MusicPlaylistAppearance = appearance.preferences.playlistView == .grid ? .list : .grid
        let appearance = self.appearance
        runPageTask(key: "playlistAppearance") { [weak self] in
            if !(await appearance.set(\.playlistView, next)), let error = appearance.persistenceError {
                self?.enqueueError(error)
            }
        }
    }

    private func updatePlaylistLayout() {
        guard renderedPlaylistAppearance != appearance.preferences.playlistView else { return }
        renderedPlaylistAppearance = appearance.preferences.playlistView
        let anchor = collection.indexPathsForVisibleItems.compactMap { path -> (IndexPath, CGRect)? in
            collection.layoutAttributesForItem(at: path).map { (path, $0.frame) }
        }.min { left, right in
            left.1.minY == right.1.minY ? left.1.minX < right.1.minX : left.1.minY < right.1.minY
        }
        let relativeY = anchor.map { $0.1.minY - collection.contentOffset.y }
        collection.collectionViewLayout.invalidateLayout()
        collection.layoutIfNeeded()

        if let anchor, let relativeY, let frame = collection.layoutAttributesForItem(at: anchor.0)?.frame {
            let top = -collection.adjustedContentInset.top
            let bottom = max(top, collection.contentSize.height - collection.bounds.height + collection.adjustedContentInset.bottom)
            collection.setContentOffset(CGPoint(x: collection.contentOffset.x,
                y: min(bottom, max(top, frame.minY - relativeY))), animated: false)
        }
        updateVisibleCells()
    }

    private func reconcileAccess() {
        guard isPageActive, !activated else { return }
        activated = true
        loadLibrary(refresh: false)
    }

    func loadLibrary(refresh: Bool = true) {
        guard isPageActive, !loading, !model.library.isLoading else {
            collection.refreshControl?.endRefreshing()
            return
        }
        if refresh { model.artworkImages.retryFailedVisible() }
        loading = true
        loadError = nil
        renderState()
        runPageTask { [self] in
            defer {
                loading = false
                collection.refreshControl?.endRefreshing()
                render()
            }
            do { try await model.library.load() }
            catch {
                let failure = MusicServiceError.sanitized(error)
                if failure != .cancelled { loadError = failure.localizedDescription }
            }
        }
    }

    private func render() {
        guard dataSource != nil else { return }
        renderHeartbeat()
        let values = model.library.collections
        var sections: [(id: Int, items: [MusicCollection])] = []
        for section in [0, 1] {
            let group = values.filter { ($0.networkReference == nil ? 0 : 1) == section }
            if !group.isEmpty { sections.append((id: section, items: group)) }
        }
        let update = projection.update(sections: sections, id: { Data($0.id.utf8) })
        dataSource.applyIfNeeded(update, animatingDifferences: false)
        renderState()
    }

    private func renderHeartbeat() {
        heartbeat.isEnabled = !model.queue.isChangingSimilarMode &&
            !model.queue.isChangingQueueRecommendations && !model.queue.isChangingQueue
        heartbeat.applyTheme(theme)
    }

    private func updateVisibleCells() {
        guard dataSource != nil else { return }
        for path in collection.indexPathsForVisibleItems {
            guard let id = dataSource.itemIdentifier(for: path), let item = projection[id],
                  let cell = collection.cellForItem(at: path) as? MusicLibraryCell else { continue }
            cell.configure(item, grid: appearance.preferences.playlistView == .grid, theme: theme, images: model.artworkImages)
        }
    }

    private func renderState() {
        guard isViewLoaded else { return }
        if projection.items.isEmpty, loading || model.library.isLoading {
            loadingIndicator.color = UIColor(theme.muted)
            loadingIndicator.startAnimating()
            collection.backgroundView = loadingIndicator
        } else if projection.items.isEmpty, !loading {
            loadingIndicator.stopAnimating()
            emptyLabel.text = "暂无歌单"
            emptyLabel.textColor = UIColor(theme.muted)
            collection.backgroundView = emptyLabel
        } else {
            loadingIndicator.stopAnimating()
            collection.backgroundView = nil
        }
        syncErrorSource("library", message: loadError, retry: { [weak self] in
            guard let self else { return }
            self.loadLibrary()
        })
    }
}

@MainActor
private final class MusicLibraryCell: UICollectionViewCell, PageThemeable {
    private let artwork = MusicArtworkView(size: 0)
    private let placeholderIcon = UIImageView()
    private let title = UILabel(), count = UILabel()
    private var grid = true
    override init(frame: CGRect) {
        super.init(frame: frame)
        artwork.layer.cornerRadius = 8
        artwork.layer.borderWidth = 0.5
        artwork.onImage = { [weak self] _, _ in self?.placeholderIcon.isHidden = true }
        placeholderIcon.contentMode = .scaleAspectFit
        placeholderIcon.isUserInteractionEnabled = false
        placeholderIcon.isAccessibilityElement = false
        title.numberOfLines = 2
        for item in [artwork, placeholderIcon, title, count] { contentView.addSubview(item) }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func prepareForReuse() {
        super.prepareForReuse()

        placeholderIcon.isHidden = true
    }


    func configure(_ item: MusicCollection, grid: Bool, theme: PageTheme, images: MusicArtworkImages) {
        self.grid = grid
        placeholderIcon.image = item.kind == "favorites"
            ? PageIcon.image(.heart, filled: false, size: grid ? 28 : 20)
            : UIImage(systemName: "music.note.list",
                      withConfiguration: UIImage.SymbolConfiguration(pointSize: grid ? 24 : 18, weight: .regular))
        artwork.load(item.artwork, images: images)
        placeholderIcon.isHidden = artwork.image != nil
        title.text = item.title
        count.text = item.networkReference.map { $0.platform.title } ?? "\(item.count)首"
        title.font = .systemFont(ofSize: grid ? 13 : 16, weight: .regular)
        count.font = .systemFont(ofSize: 11, weight: .regular)
        applyTheme(theme)
        accessibilityIdentifier = "music.library.collection.\(item.id)"
        setNeedsLayout()
    }
    func applyTheme(_ theme: PageTheme) {
        artwork.backgroundColor = UIColor(theme.chip)
        artwork.layer.borderColor = UIColor(theme.border).cgColor
        placeholderIcon.tintColor = UIColor(theme.muted)
        title.textColor = UIColor(theme.ink)
        count.textColor = UIColor(theme.muted)
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        if grid {
            artwork.frame = CGRect(x: 0, y: 0, width: bounds.width, height: bounds.width)
            title.frame = CGRect(x: 0, y: bounds.width + 4, width: bounds.width, height: 32)
            count.frame = CGRect(x: 0, y: bounds.width + 38, width: bounds.width, height: 14)
        } else {
            artwork.frame = CGRect(x: 0, y: 10, width: 48, height: 48)
            title.frame = CGRect(x: 60, y: 10, width: max(0, bounds.width - 60), height: 28)
            count.frame = CGRect(x: 60, y: 40, width: max(0, bounds.width - 60), height: 16)
        }
        let iconSide: CGFloat = grid ? 32 : 22
        placeholderIcon.frame = CGRect(
            x: artwork.frame.midX - iconSide / 2,
            y: artwork.frame.midY - iconSide / 2,
            width: iconSide,
            height: iconSide
        )
    }
}

@MainActor
private final class MusicLibraryHeartbeatButton: UIButton, PageThemeable {
    private var currentTheme = PageTheme()

    init(action: @escaping @MainActor () -> Void) {
        super.init(frame: .zero)
        var config = UIButton.Configuration.plain()
        config.title = "云喜欢心动"
        config.image = MusicPlaybackModeIcon.image(.heartbeat)
        config.imagePadding = 10
        config.contentInsets = .init(top: 10, leading: 14, bottom: 10, trailing: 14)
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var attributes = incoming
            attributes.font = .systemFont(ofSize: 15, weight: .regular)
            return attributes
        }
        configuration = config
        contentHorizontalAlignment = .leading
        layer.cornerRadius = 12
        layer.cornerCurve = .continuous
        layer.borderWidth = 1
        accessibilityLabel = "云喜欢心动"
        addAction(UIAction { _ in action() }, for: .touchUpInside)
        configurationUpdateHandler = { [weak self] button in
            guard let self else { return }
            button.configuration?.background.backgroundColor = UIColor(button.isHighlighted ? currentTheme.chip : currentTheme.surface)
            button.alpha = button.isEnabled ? 1 : 0.45
        }
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func applyTheme(_ theme: PageTheme) {
        currentTheme = theme
        configuration?.baseForegroundColor = UIColor(theme.ink)
        layer.borderColor = UIColor(theme.border).cgColor
        configurationUpdateHandler?(self)
    }
}

@MainActor
private final class MusicLibrarySectionHeader: UICollectionReusableView, PageThemeable {
    private let title = UILabel()
    override init(frame: CGRect) {
        super.init(frame: frame)
        title.font = .systemFont(ofSize: 14)
        addSubview(title)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    func configure(title: String, theme: PageTheme) {
        self.title.text = title
        applyTheme(theme)
        accessibilityIdentifier = title == "网络歌单" ? "music.library.network" : "music.library.managed"
    }
    func applyTheme(_ theme: PageTheme) { title.textColor = UIColor(theme.muted) }
    override func layoutSubviews() {
        super.layoutSubviews()
        title.frame = CGRect(x: 16, y: 4, width: max(0, bounds.width - 32), height: 22)
    }
}
#endif
