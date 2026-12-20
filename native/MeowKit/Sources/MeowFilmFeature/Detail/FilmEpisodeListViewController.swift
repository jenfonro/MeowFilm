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
    private let sortButton = PageHeaderButton(
        image: UIImage(systemName: "arrow.up",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .regular))!,
        accessibilityLabel: "正序"
    )
    private let rangeScroll = UIScrollView()
    private let rangeStack = UIStackView()
    private var rangeHeight: NSLayoutConstraint!
    private var rangeSignature: [String] = []
    private struct EpisodeRangeBucket {
        let title: String
        let firstItemID: String
    }
    private struct ScrollIdentity: Equatable {
        let source: String?
        let line: String?
        let season: Int?
        let descending: Bool
        let activeID: String?
    }
    private var lastScrollIdentity: ScrollIdentity?
    private var pendingScrollRow: Int?

    public init(
        model: FilmPlaybackModel?,
        images: ArtworkImages,
        themeProvider: any PageThemeProviding,
        onPresentPlayback: (() -> Void)? = nil
    ) {
        filmPlaybackModel = model
        self.images = images
        self.onPresentPlayback = onPresentPlayback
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
            observeDistinct(model.$presentation.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in
                self?.render()
            }
            observeDistinct(model.$snapshot.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in
                self?.render()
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
            guard let self, let directory = self.directory else { return nil }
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
        rangeScroll.showsHorizontalScrollIndicator = false
        rangeScroll.alwaysBounceHorizontal = true
        rangeScroll.translatesAutoresizingMaskIntoConstraints = false
        rangeStack.axis = .horizontal
        rangeStack.alignment = .center
        rangeStack.spacing = 8
        rangeStack.translatesAutoresizingMaskIntoConstraints = false
        rangeScroll.addSubview(rangeStack)
        rangeScroll.isHidden = true
        view.addSubview(rangeScroll)

        table.translatesAutoresizingMaskIntoConstraints = false
        table.delegate = self
        table.separatorStyle = .none
        table.backgroundColor = .clear
        table.register(FilmEpisodeListTableCell.self, forCellReuseIdentifier: FilmEpisodeListTableCell.reuseIdentifier)
        view.addSubview(table)
        rangeHeight = rangeScroll.heightAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([
            rangeScroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            rangeScroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            rangeScroll.topAnchor.constraint(equalTo: contentTopAnchor),
            rangeHeight,
            rangeStack.leadingAnchor.constraint(equalTo: rangeScroll.contentLayoutGuide.leadingAnchor, constant: 16),
            rangeStack.trailingAnchor.constraint(equalTo: rangeScroll.contentLayoutGuide.trailingAnchor, constant: -16),
            rangeStack.topAnchor.constraint(equalTo: rangeScroll.contentLayoutGuide.topAnchor),
            rangeStack.bottomAnchor.constraint(equalTo: rangeScroll.contentLayoutGuide.bottomAnchor),
            rangeStack.heightAnchor.constraint(equalTo: rangeScroll.frameLayoutGuide.heightAnchor),
            table.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            table.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            table.topAnchor.constraint(equalTo: rangeScroll.bottomAnchor),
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
                    fallbackArtworkURL: self.posterURL
                )
                cell.configure(
                    item,
                    episode: episode,
                    images: self.images,
                    theme: self.theme,
                    poster: self.posterURL,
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

    private var posterURL: URL? {
        guard let snapshot = filmPlaybackModel?.presentation ?? filmPlaybackModel?.snapshot else { return nil }
        return FilmPlaybackPresentation.artwork(.string(snapshot.work.poster))
    }

    private func render() {
        guard let snapshot = filmPlaybackModel?.presentation ?? filmPlaybackModel?.snapshot else { return }
        directory = snapshot.directory
        let items = descending ? Array(snapshot.directory.items.reversed()) : snapshot.directory.items
        rows = items
        let episodes = FilmPlaybackPresentation.episodes(
            from: items,
            mode: snapshot.directory.mode,
            fallbackArtworkURL: posterURL
        )
        episodesByID = Dictionary(zip(items.map(\.id), episodes), uniquingKeysWith: { first, _ in first })
        let update = projection.update(section: 0, items: rows, id: \.id)
        dataSource.applyIfNeeded(update)
        updateHeader(snapshot)
        updateEpisodeRanges(makeEpisodeRanges(items: items, mode: snapshot.directory.mode))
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
        seasonButton.accessibilityLabel = title
        sortButton.setImage(
            UIImage(systemName: descending ? "arrow.down" : "arrow.up",
                withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .regular)),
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

    private func loadMoreIfNeeded() {
        guard !rows.isEmpty,
              let directory,
              directory.canLoadMore,
              !directory.loadingMore else { return }
        filmPlaybackModel?.command("episodes.more")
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
        applyEpisodeRangeTheme()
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

    private func makeEpisodeRanges(items: [FilmDirectoryItem], mode: String) -> [EpisodeRangeBucket] {
        guard mode != "movies" else { return [] }
        var firstByBucket: [Int: String] = [:]
        var bucketOrder: [Int] = []
        for item in items {
            let number = item.episode ?? (item.index + 1)
            let bucket = max(0, (number - 1) / 50)
            if firstByBucket[bucket] == nil {
                firstByBucket[bucket] = item.id
                bucketOrder.append(bucket)
            }
        }
        guard bucketOrder.count > 1 else { return [] }
        return bucketOrder.sorted().compactMap { key in
            guard let firstID = firstByBucket[key] else { return nil }
            let start = key * 50 + 1
            return EpisodeRangeBucket(title: "\(start)-\(start + 49)", firstItemID: firstID)
        }
    }

    private func updateEpisodeRanges(_ buckets: [EpisodeRangeBucket]) {
        let signature = buckets.map { "\($0.title)|\($0.firstItemID)" }
        guard signature != rangeSignature else { return }
        rangeSignature = signature
        rangeStack.arrangedSubviews.forEach {
            rangeStack.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }
        for bucket in buckets {
            let button = UIButton(type: .system)
            button.translatesAutoresizingMaskIntoConstraints = false
            button.setTitle(bucket.title, for: .normal)
            button.titleLabel?.font = .systemFont(ofSize: 12, weight: .regular)
            button.layer.cornerRadius = 14
            button.layer.borderWidth = 1
            button.contentEdgeInsets = UIEdgeInsets(top: 0, left: 12, bottom: 0, right: 12)
            button.heightAnchor.constraint(equalToConstant: 28).isActive = true
            button.accessibilityIdentifier = "film.episodes.range.\(bucket.title)"
            button.addAction(UIAction { [weak self] _ in
                self?.scrollToEpisode(id: bucket.firstItemID)
            }, for: .touchUpInside)
            rangeStack.addArrangedSubview(button)
        }
        rangeScroll.isHidden = buckets.isEmpty
        rangeHeight.constant = buckets.isEmpty ? 0 : 28
        applyEpisodeRangeTheme()
    }

    private func applyEpisodeRangeTheme() {
        for case let button as UIButton in rangeStack.arrangedSubviews {
            button.backgroundColor = UIColor(theme.chip)
            button.layer.borderColor = UIColor(theme.border).cgColor
            button.setTitleColor(UIColor(theme.ink), for: .normal)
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
        table.scrollToRow(at: IndexPath(row: row, section: 0), at: .middle, animated: true)
    }

    public func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        let row = rows[indexPath.row]
        guard row.isPlayable else { return }
        tableView.deselectRow(at: indexPath, animated: true)
        filmPlaybackModel?.selectItem(row.id)
        onPresentPlayback?()
    }

    public func tableView(_ tableView: UITableView, willDisplay cell: UITableViewCell, forRowAt indexPath: IndexPath) {
        if indexPath.row >= rows.count - 2 {
            loadMoreIfNeeded()
        }
    }

    public func scrollViewDidScroll(_ scrollView: UIScrollView) {
        let distanceToBottom = scrollView.contentSize.height - scrollView.contentOffset.y - scrollView.bounds.height
        if distanceToBottom < 180 {
            loadMoreIfNeeded()
        }
    }
}

@MainActor
private final class FilmEpisodeListTableCell: UITableViewCell {
    static let reuseIdentifier = "film.episode"

    private let artwork = ArtworkView(size: 0)
    private let playOverlay = UIView()
    private let playIcon = UIImageView()
    private let titleLabel = UILabel()
    private let summaryLabel = UILabel()
    private let metaLabel = UILabel()
    private var imageViewWidth: NSLayoutConstraint!
    private var isActive = false
    private var isPlaying = false

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        backgroundColor = .clear
        contentView.backgroundColor = .clear
        selectionStyle = .none
        artwork.layer.cornerRadius = 8
        artwork.clipsToBounds = true
        artwork.portraitCropFocus = true
        playOverlay.isUserInteractionEnabled = false
        playOverlay.backgroundColor = UIColor.black.withAlphaComponent(0.28)
        playOverlay.isHidden = true
        playOverlay.translatesAutoresizingMaskIntoConstraints = false
        playIcon.contentMode = .scaleAspectFit
        playIcon.tintColor = .white
        playIcon.isHidden = true
        playIcon.translatesAutoresizingMaskIntoConstraints = false
        artwork.addSubview(playOverlay)
        playOverlay.addSubview(playIcon)
        NSLayoutConstraint.activate([
            playOverlay.leadingAnchor.constraint(equalTo: artwork.leadingAnchor),
            playOverlay.trailingAnchor.constraint(equalTo: artwork.trailingAnchor),
            playOverlay.topAnchor.constraint(equalTo: artwork.topAnchor),
            playOverlay.bottomAnchor.constraint(equalTo: artwork.bottomAnchor),
            playIcon.centerXAnchor.constraint(equalTo: playOverlay.centerXAnchor),
            playIcon.centerYAnchor.constraint(equalTo: playOverlay.centerYAnchor),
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
        artwork.load(nil)
        artwork.layer.borderWidth = 0
        artwork.layer.borderColor = nil
        isActive = false
        isPlaying = false
        playOverlay.isHidden = true
        playIcon.isHidden = true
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

    func configure(_ item: FilmDirectoryItem, episode: FilmEpisode, images: ArtworkImages, theme: PageTheme, poster: URL?, isActive: Bool, isPlaying: Bool) {
        self.isActive = isActive
        self.isPlaying = isPlaying
        artwork.attachImages(images)
        artwork.load(episode.artworkURL ?? poster, displayIdentity: item.id)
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
        updateActiveAppearance(theme: theme)
    }

    func applyTheme(_ theme: PageTheme) {
        titleLabel.textColor = UIColor(theme.ink)
        summaryLabel.textColor = UIColor(theme.muted)
        metaLabel.textColor = UIColor(theme.muted).withAlphaComponent(0.75)
        artwork.applyTheme(theme)
        updateActiveAppearance(theme: theme)
    }

    private func updateActiveAppearance(theme: PageTheme) {
        artwork.layer.borderWidth = isActive ? 2 : 0
        artwork.layer.borderColor = isActive ? UIColor(theme.accent).cgColor : UIColor.clear.cgColor
        playOverlay.isHidden = !isActive
        playIcon.isHidden = !isActive
        if isActive {
            playIcon.image = UIImage(
                systemName: isPlaying ? "pause.fill" : "play.fill",
                withConfiguration: UIImage.SymbolConfiguration(pointSize: 14, weight: .regular)
            )
        }
    }
}
#endif
