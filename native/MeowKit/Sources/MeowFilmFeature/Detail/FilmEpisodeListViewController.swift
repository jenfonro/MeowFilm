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
    private var descending = false
    private var directory: FilmPlaybackSnapshot.Directory?
    private let footer = UIView()
    private let footerIndicator = UIActivityIndicatorView(style: .medium)
    private let footerButton = UIButton(type: .system)
    private let footerLabel = UILabel()
    private let seasonButton = UIButton(type: .system)
    private let sortButton = PageHeaderButton(image: UIImage(systemName: "arrow.up")!, accessibilityLabel: "正序")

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
        table.translatesAutoresizingMaskIntoConstraints = false
        table.delegate = self
        table.separatorStyle = .none
        table.backgroundColor = .clear
        table.register(FilmEpisodeListTableCell.self, forCellReuseIdentifier: FilmEpisodeListTableCell.reuseIdentifier)
        view.addSubview(table)
        NSLayoutConstraint.activate([
            table.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            table.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            table.topAnchor.constraint(equalTo: contentTopAnchor),
            table.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])

        dataSource = UITableViewDiffableDataSource<Int, String>(tableView: table) { [weak self] tableView, indexPath, identifier in
            let cell = tableView.dequeueReusableCell(
                withIdentifier: FilmEpisodeListTableCell.reuseIdentifier,
                for: indexPath
            ) as! FilmEpisodeListTableCell
            if let self, let item = self.projection[identifier] {
                cell.configure(item, images: self.images, theme: self.theme, poster: self.posterURL)
            }
            return cell
        }
    }

    private func configureFooter() {
        footer.frame.size.height = 44
        footer.addSubview(footerIndicator)
        footer.addSubview(footerButton)
        footer.addSubview(footerLabel)
        footerIndicator.translatesAutoresizingMaskIntoConstraints = false
        footerButton.translatesAutoresizingMaskIntoConstraints = false
        footerLabel.translatesAutoresizingMaskIntoConstraints = false
        footerButton.setTitle("加载更多", for: .normal)
        footerButton.titleLabel?.font = .systemFont(ofSize: 13, weight: .regular)
        footerButton.addTarget(self, action: #selector(loadMore), for: .touchUpInside)
        footerLabel.text = "暂无更多"
        footerLabel.font = .systemFont(ofSize: 13, weight: .regular)
        footerLabel.textAlignment = .center
        NSLayoutConstraint.activate([
            footerIndicator.centerXAnchor.constraint(equalTo: footer.centerXAnchor),
            footerIndicator.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
            footerButton.centerXAnchor.constraint(equalTo: footer.centerXAnchor),
            footerButton.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
            footerLabel.centerXAnchor.constraint(equalTo: footer.centerXAnchor),
            footerLabel.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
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
        let update = projection.update(section: 0, items: rows, id: \.id)
        dataSource.applyIfNeeded(update)
        updateHeader(snapshot)
        updateFooter()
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
        sortButton.setImage(UIImage(systemName: descending ? "arrow.down" : "arrow.up"), for: .normal)
        sortButton.accessibilityLabel = descending ? "倒序" : "正序"
    }

    private func updateFooter() {
        guard let directory else { return }
        footerIndicator.isHidden = !directory.loadingMore
        footerButton.isHidden = directory.loadingMore || !directory.canLoadMore
        footerLabel.isHidden = directory.loadingMore || directory.canLoadMore || rows.isEmpty
        if directory.loadingMore {
            footerIndicator.startAnimating()
        } else {
            footerIndicator.stopAnimating()
        }
        sizeFooter()
    }

    private func sizeFooter() {
        var frame = footer.frame
        frame.size.width = table.bounds.width
        frame.size.height = 44
        footer.frame = frame
        table.tableFooterView = footer
    }

    @objc private func toggleSort() {
        descending.toggle()
        render()
    }

    @objc private func loadMore() {
        filmPlaybackModel?.command("episodes.more")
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
    }

    public override func pageDidBecomeVisible() {
        filmPlaybackModel?.setPresentationVisible(true, owner: presentationOwner)
    }

    public override func pageDidBecomeHidden() {
        filmPlaybackModel?.setPresentationVisible(false, owner: presentationOwner)
    }

    public override func applyTheme() {
        super.applyTheme()
        footerButton.setTitleColor(UIColor(theme.muted), for: .normal)
        footerLabel.textColor = UIColor(theme.muted)
        footerIndicator.color = UIColor(theme.muted)
        seasonButton.setTitleColor(UIColor(theme.ink), for: .normal)
        sortButton.tintColor = UIColor(theme.ink)
        table.visibleCells.compactMap { $0 as? FilmEpisodeListTableCell }.forEach {
            $0.applyTheme(theme)
        }
    }

    public func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        let row = rows[indexPath.row]
        guard row.isPlayable else { return }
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
    private let titleLabel = UILabel()
    private let summaryLabel = UILabel()
    private let metaLabel = UILabel()
    private var imageViewWidth: NSLayoutConstraint!

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        backgroundColor = .clear
        contentView.backgroundColor = .clear
        selectionStyle = .none
        artwork.layer.cornerRadius = 8
        artwork.clipsToBounds = true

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
        titleLabel.text = nil
        summaryLabel.text = nil
        metaLabel.text = nil
        summaryLabel.isHidden = false
        metaLabel.isHidden = false
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard contentView.bounds.width > 0 else { return }
        imageViewWidth.constant = min(168, max(130, contentView.bounds.width * 0.38))
    }

    func configure(_ item: FilmDirectoryItem, images: ArtworkImages, theme: PageTheme, poster: URL?) {
        artwork.attachImages(images)
        let still = URL(string: item.still)
        artwork.load(still ?? poster, displayIdentity: item.id)
        titleLabel.text = item.title.isEmpty ? item.numberLabel : item.title
        summaryLabel.text = item.summary
        summaryLabel.isHidden = item.summary.isEmpty
        let metadata = [item.duration, item.airDate].filter { !$0.isEmpty }
        metaLabel.text = metadata.joined(separator: " · ")
        metaLabel.isHidden = metadata.isEmpty
        artwork.layer.borderWidth = item.active ? 2 : 0
        artwork.layer.borderColor = item.active ? UIColor(theme.accent).cgColor : nil
        let width = min(168, max(130, contentView.bounds.width * 0.38))
        imageViewWidth.constant = width
        applyTheme(theme)
    }

    func applyTheme(_ theme: PageTheme) {
        titleLabel.textColor = UIColor(theme.ink)
        summaryLabel.textColor = UIColor(theme.muted)
        metaLabel.textColor = UIColor(theme.muted).withAlphaComponent(0.75)
        artwork.applyTheme(theme)
    }
}
#endif
