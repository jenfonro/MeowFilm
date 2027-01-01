#if os(iOS)
import Combine
import MeowContracts
import MeowUI
import UIKit

@MainActor
public final class FilmEpisodeListViewController: PageViewController, FilmPlaybackPage, UITableViewDelegate {
    public let filmPlaybackModel: FilmPlaybackModel?
    public var onPresentPlayback: (() -> Void)?

    public var renderedRowCount: Int { rows.count }
    public var renderedItems: [FilmDirectoryItem] { rows }

    private let images: ArtworkImages
    private let resolvedPosterURL: URL?
    private let posterFallbackCandidates: [URL]
    private let focalCache: FilmEpisodeFocalCache?
    private let listImages = ArtworkListImages()
    private let presentationOwner = UUID()
    private let table = UITableView(frame: .zero, style: .plain)
    private var projection = IndexedDiffableProjection<Int, String, FilmDirectoryItem>()
    private var dataSource: UITableViewDiffableDataSource<Int, String>!
    private var rows: [FilmDirectoryItem] = []
    private var episodesByID: [String: FilmEpisode] = [:]
    private var descending = false
    private var directory: FilmPlaybackSnapshot.Directory?
    private let footer = UIView()
    private let footerIndicator = UIActivityIndicatorView(style: .medium)
    private let seasonButton = UIButton(type: .system)
    var debugSeasonHeaderTitle: String? { seasonButton.title(for: .normal) }
    var debugSeasonHeaderSelectable: Bool { seasonButton.isUserInteractionEnabled }
    private let sortButton = PageHeaderButton(
        image: PageIcon.system(.arrowUp, pointSize: PageIconMetrics.Size.inline),
        accessibilityLabel: "正序"
    )
    private let rangeBar = FilmEpisodeRangeBarView(accessibilityPrefix: "film.episodes.range")
    private struct ScrollIdentity: Equatable {
        let source: String?
        let line: String?
        let season: Int?
        let descending: Bool
        let activeID: String?
    }
    private var lastScrollIdentity: ScrollIdentity?
    private var pendingScrollRow: Int?
    private var programmaticRangeTargetBucket: Int?
    private var renderScheduled = false

    public init(
        model: FilmPlaybackModel?,
        images: ArtworkImages,
        themeProvider: any PageThemeProviding,
        resolvedPosterURL: URL? = nil,
        posterFallbackCandidates: [URL] = []
    ) {
        filmPlaybackModel = model
        self.images = images
        self.resolvedPosterURL = resolvedPosterURL
        self.posterFallbackCandidates = posterFallbackCandidates
        self.focalCache = model?.media.episodeFocalCache
        super.init(themeProvider: themeProvider)
        pageTitle = "选集"
    }

    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        configureHeader()
        configureTable()
        configureFooter()
        if let model = filmPlaybackModel {
            observeDistinct(model.$presentation.removeDuplicates(by: { lhs, rhs in
                switch (lhs, rhs) { case (nil, nil): true; case (let lhs?, let rhs?): lhs.hasSameDetailPresentation(as: rhs); default: false }
            }).eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in
                self?.scheduleRender()
            }
            observeDistinct(model.$snapshot.removeDuplicates(by: { lhs, rhs in
                switch (lhs, rhs) { case (nil, nil): true; case (let lhs?, let rhs?): lhs.hasSameDetailPresentation(as: rhs); default: false }
            }).eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in
                self?.scheduleRender()
            }
            observeDistinct(model.$presentationStatus.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in
                self?.updateVisiblePlaybackState()
            }
        }
        render()
        applyTheme()
    }

    private func configureHeader() {
        let seasonImage = UIImage(
            systemName: "chevron.up.chevron.down",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .regular)
        )
        seasonButton.setImage(seasonImage, for: .normal)
        seasonButton.titleLabel?.font = .systemFont(ofSize: 17, weight: .regular)
        seasonButton.semanticContentAttribute = .forceRightToLeft
        seasonButton.imageEdgeInsets = UIEdgeInsets(top: 0, left: 8, bottom: 0, right: -8)
        seasonButton.setPageMenu(options: nil) { [weak self] in
            guard let self, let directory = self.directory, directory.seasons.count > 1 else { return nil }
            let items = directory.seasons.map { season in
                PageMenuItem(title: season.label, isSelected: season.season == directory.selectedSeason) { [weak model = self.filmPlaybackModel] in
                    guard let value = season.season else { return }
                    model?.command("browse.season", parameters: ["season": .number(Double(value))])
                }
            }
            return PageMenu(title: "选择季度", items: items)
        }
        pageHeader.setTitleView(seasonButton)

        sortButton.accessibilityIdentifier = "film.episodes.sort"
        sortButton.addTarget(self, action: #selector(toggleSort), for: .touchUpInside)
        pageHeader.setTrailing([sortButton])
    }

    private func configureTable() {
        rangeBar.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(rangeBar)

        table.translatesAutoresizingMaskIntoConstraints = false
        table.delegate = self
        table.separatorStyle = .none
        table.backgroundColor = .clear
        table.register(FilmEpisodeListTableCell.self, forCellReuseIdentifier: FilmEpisodeListTableCell.reuseIdentifier)
        view.addSubview(table)
        NSLayoutConstraint.activate([
            rangeBar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            rangeBar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            rangeBar.topAnchor.constraint(equalTo: contentTopAnchor),
            table.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            table.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            table.topAnchor.constraint(equalTo: rangeBar.bottomAnchor),
            table.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])

        dataSource = UITableViewDiffableDataSource<Int, String>(tableView: table) { [weak self] tableView, indexPath, identifier in
            let cell = tableView.dequeueReusableCell(
                withIdentifier: FilmEpisodeListTableCell.reuseIdentifier,
                for: indexPath
            ) as! FilmEpisodeListTableCell
            if let self, let item = self.projection[identifier] {
                let episode = self.episodesByID[identifier] ?? FilmPlaybackPresentation.episode(
                    from: item,
                    mode: self.directory?.mode ?? "episodes",
                    fallbackArtworkURL: nil
                )
                cell.configure(
                    item,
                    episode: episode,
                    images: self.images,
                    theme: self.theme,
                    posterFallbackCandidates: self.posterFallbackCandidates,
                    resolvedPosterURL: self.resolvedPosterURL,
                    focalCache: self.focalCache,
                    listImages: self.listImages,
                    isActive: item.active,
                    isPlaying: self.filmPlaybackModel?.playbackStatus == .playing
                )
            }
            return cell
        }
    }

    private func configureFooter() {
        footer.frame.size.height = 44
        footer.addSubview(footerIndicator)
        footerIndicator.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            footerIndicator.centerXAnchor.constraint(equalTo: footer.centerXAnchor),
            footerIndicator.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
        ])
        table.tableFooterView = footer
    }

    private func scheduleRender() {
        guard !renderScheduled else { return }
        renderScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.renderScheduled = false
            guard self.isViewLoaded, self.isPageVisible else { return }
            self.render()
        }
    }

    private func render() {
        guard let snapshot = filmPlaybackModel?.presentation ?? filmPlaybackModel?.snapshot else { return }
        directory = snapshot.directory
        let items = descending ? Array(snapshot.directory.items.reversed()) : snapshot.directory.items
        rows = items
        let episodes = FilmPlaybackPresentation.episodes(
            from: items,
            mode: snapshot.directory.mode,
            fallbackArtworkURL: nil
        )
        listImages.retain(Set(episodes.compactMap(\.artworkURL) + [resolvedPosterURL].compactMap { $0 } + posterFallbackCandidates))
        episodesByID = Dictionary(zip(items.map(\.id), episodes), uniquingKeysWith: { first, _ in first })
        let update = projection.update(section: 0, items: rows, id: \.id)
        dataSource.applyIfNeeded(update)
        updateHeader(snapshot)
        rangeBar.configure(items: items, mode: snapshot.directory.mode, theme: theme) { [weak self] bucket, firstItemID in
            guard let self else { return }
            self.programmaticRangeTargetBucket = bucket
            self.rangeBar.setHighlightedBucket(bucket, animated: true)
            self.scrollToEpisode(id: firstItemID)
        }
        updateFooter()
        updateVisiblePlaybackState()
        scrollToActiveEpisodeIfNeeded(snapshot)
    }

    private func updateHeader(_ snapshot: FilmPlaybackSnapshot) {
        let selectedLabel = snapshot.directory.seasons.first(where: { $0.season == snapshot.directory.selectedSeason })?.label
        let title = selectedLabel.flatMap { $0.isEmpty ? nil : $0 }
            ?? (snapshot.work.title.isEmpty ? "选集" : snapshot.work.title)
        seasonButton.setTitle(title, for: .normal)
        let selectable = snapshot.directory.seasons.count > 1
        seasonButton.setImage(selectable ? UIImage(
            systemName: "chevron.up.chevron.down",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .regular)
        ) : nil, for: .normal)
        seasonButton.isUserInteractionEnabled = selectable
        seasonButton.imageEdgeInsets = selectable ? UIEdgeInsets(top: 0, left: 8, bottom: 0, right: -8) : .zero
        seasonButton.accessibilityTraits = selectable ? [.header, .button] : .header
        seasonButton.accessibilityLabel = title
        sortButton.setImage(
            PageIcon.system(descending ? .arrowDown : .arrowUp, pointSize: PageIconMetrics.Size.inline),
            for: .normal
        )
        sortButton.accessibilityLabel = descending ? "倒序" : "正序"
    }

    private func updateFooter() {
        guard let directory else { return }
        if directory.loadingMore {
            footerIndicator.startAnimating()
        } else {
            footerIndicator.stopAnimating()
        }
        sizeFooter()
    }

    private func sizeFooter() {
        let height: CGFloat = directory?.loadingMore == true ? 44 : 0
        let width = table.bounds.width
        guard footer.frame.width != width || footer.frame.height != height else { return }
        footer.frame = CGRect(x: 0, y: 0, width: width, height: height)
        table.tableFooterView = footer
    }

    @objc private func toggleSort() {
        descending.toggle()
        render()
    }


    public override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        sizeFooter()
        applyPendingScroll()
    }

    public override func pageDidBecomeVisible() {
        filmPlaybackModel?.setPresentationVisible(true, owner: presentationOwner)
    }

    public override func pageDidBecomeHidden() {
        filmPlaybackModel?.setPresentationVisible(false, owner: presentationOwner)
    }

    public override func applyTheme() {
        super.applyTheme()
        footerIndicator.color = UIColor(theme.muted)
        rangeBar.applyTheme(theme)
        seasonButton.setTitleColor(UIColor(theme.ink), for: .normal)
        sortButton.tintColor = UIColor(theme.ink)
        table.visibleCells.compactMap { $0 as? FilmEpisodeListTableCell }.forEach {
            $0.applyTheme(theme)
        }
    }

    private func updateVisiblePlaybackState() {
        guard isViewLoaded else { return }
        let playing = filmPlaybackModel?.playbackStatus == .playing
        for indexPath in table.indexPathsForVisibleRows ?? [] {
            guard indexPath.row < rows.count,
                  let cell = table.cellForRow(at: indexPath) as? FilmEpisodeListTableCell else { continue }
            cell.updateState(isActive: rows[indexPath.row].active, isPlaying: playing, theme: theme)
        }
    }

    private func scrollToEpisode(id: String) {
        guard let row = rows.firstIndex(where: { $0.id == id }) else { return }
        table.layoutIfNeeded()
        table.scrollToRow(at: IndexPath(row: row, section: 0), at: .top, animated: true)
    }

    private func scrollToActiveEpisodeIfNeeded(_ snapshot: FilmPlaybackSnapshot) {
        let activeID = rows.first(where: { $0.active })?.id
        let identity = ScrollIdentity(
            source: snapshot.sourceMenu.selectedID,
            line: snapshot.lineMenu.selectedID,
            season: snapshot.directory.selectedSeason,
            descending: descending,
            activeID: activeID
        )
        guard identity != lastScrollIdentity else { return }
        lastScrollIdentity = identity
        guard let activeID, let row = rows.firstIndex(where: { $0.id == activeID }) else { return }
        pendingScrollRow = row
        applyPendingScroll()
    }

    private func applyPendingScroll() {
        guard let row = pendingScrollRow else { return }
        guard row < rows.count else { pendingScrollRow = nil; return }
        guard table.bounds.height > 0 else { return }
        pendingScrollRow = nil
        table.layoutIfNeeded()
        table.scrollToRow(at: IndexPath(row: row, section: 0), at: .middle, animated: false)
    }

    public func tableView(_ tableView: UITableView, willDisplay cell: UITableViewCell, forRowAt indexPath: IndexPath) {
        (cell as? FilmEpisodeListTableCell)?.resumePendingLoad()
    }

    public func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        guard rows.indices.contains(indexPath.row) else { return }
        let row = rows[indexPath.row]
        guard row.isPlayable else { return }
        tableView.deselectRow(at: indexPath, animated: true)
        if row.active {
            guard let model = filmPlaybackModel, model.canStartPlayback else { return }
            model.playSelection()
            onPresentPlayback?()
        } else {
            filmPlaybackModel?.previewSelectItem(row.id)
        }
    }

    public func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        programmaticRangeTargetBucket = nil
    }

    public func scrollViewDidScroll(_ scrollView: UIScrollView) {
        updateRangeHighlightForVisibleRows()
    }

    public func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        programmaticRangeTargetBucket = nil
        updateRangeHighlightForVisibleRows()
    }

    private func updateRangeHighlightForVisibleRows() {
        guard let topIndexPath = table.indexPathsForVisibleRows?.min(),
              rows.indices.contains(topIndexPath.row) else { return }
        let bucket = FilmEpisodeRangeBarView.bucket(for: rows[topIndexPath.row])
        if let target = programmaticRangeTargetBucket {
            guard bucket == target else { return }
            programmaticRangeTargetBucket = nil
        }
        rangeBar.setHighlightedBucket(bucket, animated: true)
    }

}

@MainActor
private final class FilmEpisodeListTableCell: UITableViewCell {
    static let reuseIdentifier = "film.episode"

    private let artwork: FilmEpisodeThumbnailView
    private let playOverlay = FilmEpisodePlaybackOverlayView()
    private let titleLabel = UILabel()
    private let summaryLabel = UILabel()
    private let metaLabel = UILabel()
    private var imageViewWidth: NSLayoutConstraint!
    private var isActive = false
    private var isPlaying = false

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        artwork = FilmEpisodeThumbnailView(images: nil)
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        backgroundColor = .clear
        contentView.backgroundColor = .clear
        selectionStyle = .none
        artwork.layer.cornerRadius = 8
        playOverlay.translatesAutoresizingMaskIntoConstraints = false
        artwork.addSubview(playOverlay)
        NSLayoutConstraint.activate([
            playOverlay.centerXAnchor.constraint(equalTo: artwork.centerXAnchor),
            playOverlay.centerYAnchor.constraint(equalTo: artwork.centerYAnchor),
        ])

        titleLabel.font = .systemFont(ofSize: 15, weight: .regular)
        titleLabel.numberOfLines = 1
        titleLabel.lineBreakMode = .byTruncatingTail
        summaryLabel.font = .systemFont(ofSize: 12.5, weight: .regular)
        summaryLabel.numberOfLines = 3
        metaLabel.font = .systemFont(ofSize: 11.5, weight: .regular)

        let labels = UIStackView(arrangedSubviews: [titleLabel, summaryLabel, metaLabel])
        labels.axis = .vertical
        labels.alignment = .fill
        labels.spacing = 4

        let row = UIStackView(arrangedSubviews: [artwork, labels])
        row.axis = .horizontal
        row.alignment = .top
        row.spacing = 12
        row.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(row)
        artwork.translatesAutoresizingMaskIntoConstraints = false
        imageViewWidth = artwork.widthAnchor.constraint(equalToConstant: 150)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 16),
            row.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -16),
            row.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 10),
            row.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -10),
            imageViewWidth,
            artwork.heightAnchor.constraint(equalTo: artwork.widthAnchor, multiplier: 9.0 / 16.0),
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        artwork.prepareForReuse()
        isActive = false
        isPlaying = false
        playOverlay.configure(active: false, playing: false)
        titleLabel.text = nil
        summaryLabel.text = nil
        metaLabel.text = nil
        summaryLabel.isHidden = false
        metaLabel.isHidden = false
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard contentView.bounds.width > 0 else { return }
        imageViewWidth.constant = min(136, max(112, contentView.bounds.width * 0.32))
    }

    func resumePendingLoad() { artwork.resumePendingLoad() }

    func configure(_ item: FilmDirectoryItem, episode: FilmEpisode, images: ArtworkImages, theme: PageTheme, posterFallbackCandidates: [URL], resolvedPosterURL: URL?, focalCache: FilmEpisodeFocalCache?, listImages: ArtworkListImages, isActive: Bool, isPlaying: Bool) {
        self.isActive = isActive
        self.isPlaying = isPlaying
        artwork.attachImages(images)
        artwork.listImages = listImages
        artwork.defersLoadUntilListVisible = false
        let candidates = ([episode.artworkURL, resolvedPosterURL].compactMap { $0 } + posterFallbackCandidates)
            .reduce(into: [URL]()) { if !$0.contains($1) { $0.append($1) } }
        artwork.load(candidates: candidates, displayIdentity: item.id, focalCache: focalCache)
        titleLabel.text = episode.title.isEmpty ? item.numberLabel : episode.title
        summaryLabel.text = episode.summary
        summaryLabel.isHidden = episode.summary.isEmpty
        let metadata = [episode.duration, episode.releaseDate].compactMap { $0 }.filter { !$0.isEmpty }
        metaLabel.text = metadata.joined(separator: " · ")
        metaLabel.isHidden = metadata.isEmpty
        let width = min(136, max(112, contentView.bounds.width * 0.32))
        imageViewWidth.constant = width
        applyTheme(theme)
    }

    func updateState(isActive: Bool, isPlaying: Bool, theme: PageTheme) {
        guard self.isActive != isActive || self.isPlaying != isPlaying else { return }
        self.isActive = isActive
        self.isPlaying = isPlaying
        updateActiveAppearance()
    }

    func applyTheme(_ theme: PageTheme) {
        titleLabel.textColor = UIColor(theme.ink)
        summaryLabel.textColor = UIColor(theme.muted)
        metaLabel.textColor = UIColor(theme.muted).withAlphaComponent(0.75)
        artwork.applyTheme(theme)
        updateActiveAppearance()
    }

    private func updateActiveAppearance() {
        playOverlay.configure(active: isActive, playing: isPlaying)
    }
}
#endif
