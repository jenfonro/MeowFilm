#if os(iOS)
import MeowContracts
import MeowMusicPlatform
import UIKit
import MeowUI

@MainActor
final class MusicQueueCurrentPage: UIViewController, UITableViewDelegate {
    private struct IndexedCandidate: Equatable {
        let candidate: MusicSimilarModeCandidate
        let index: Int

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.candidate.song == rhs.candidate.song && lhs.index == rhs.index
        }
    }

    private let artworkImages: MusicArtworkImages
    private let candidateImages = MusicSongListArtwork()
    private var artworkVisible = false
    private let layout = MusicQueueListLayout()
    lazy var collection = UICollectionView(frame: .zero, collectionViewLayout: layout)
    let retry = UIButton(type: .system), returnToQueue = UIButton(type: .system)
    let recommendations = UITableView(frame: .zero, style: .plain)
    private var recommendationDataSource: UITableViewDiffableDataSource<Int, String>!
    private let recommendationStatus = UILabel()
    private var candidateProjection = IndexedDiffableProjection<Int, String, IndexedCandidate>()
    private var snapshotID: UUID?
    private var theme = PageTheme()
    var onCandidate: ((UUID, String) -> Void)?
    var onLayout: (() -> Void)?
    private let controls = UIStackView()
    private let empty = UILabel()

    init(artworkImages: MusicArtworkImages) {
        self.artworkImages = artworkImages
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        layout.minimumLineSpacing = 0
        layout.minimumInteritemSpacing = 0
        collection.backgroundColor = .clear
        collection.contentInsetAdjustmentBehavior = .never
        collection.alwaysBounceVertical = true
        collection.isDirectionalLockEnabled = true
        collection.accessibilityIdentifier = "music.queue.current"
        controls.distribution = .fillEqually
        controls.spacing = 8
        for (button, id) in [(retry, "retry"), (returnToQueue, "return")] {
            controls.addArrangedSubview(button)
            button.accessibilityIdentifier = "music.queue." + id
        }
        retry.setTitle("重试", for: .normal)
        returnToQueue.setTitle("返回原队列", for: .normal)
        controls.isHidden = true
        empty.textAlignment = .center
        view.addSubview(collection)
        view.addSubview(controls)
        recommendations.backgroundColor = .clear
        recommendations.separatorStyle = .none
        recommendations.rowHeight = 64
        recommendations.contentInsetAdjustmentBehavior = .never
        recommendations.isDirectionalLockEnabled = true
        recommendations.delegate = self
        recommendations.accessibilityIdentifier = "music.queue.recommendations"
        recommendations.register(MusicQueueSongCell.self, forCellReuseIdentifier: MusicQueueSongCell.reuseIdentifier)
        recommendationDataSource = UITableViewDiffableDataSource<Int, String>(tableView: recommendations) { [weak self] tableView, indexPath, id in
            let cell = tableView.dequeueReusableCell(withIdentifier: MusicQueueSongCell.reuseIdentifier, for: indexPath)
            if let self, let entry = self.candidateProjection[id] {
                self.configure(cell, candidate: entry.candidate, index: entry.index)
            }
            return cell
        }
        recommendationDataSource.defaultRowAnimation = .none
        recommendationStatus.font = .systemFont(ofSize: 13)
        recommendationStatus.accessibilityIdentifier = "music.queue.recommendation.status"
        view.addSubview(recommendationStatus)
        view.addSubview(recommendations)
    }

    func configure(snapshot: MusicSimilarModeSnapshot?, recommendations: MusicQueueRecommendationSnapshot?,
                   changing: Bool, count: Int, theme: PageTheme) {
        loadViewIfNeeded()
        let themeChanged = self.theme != theme
        self.theme = theme
        retry.isHidden = snapshot?.canRetry != true && recommendations?.canRetry != true
        returnToQueue.isHidden = snapshot?.canRestoreQueue != true
        controls.isHidden = retry.isHidden && returnToQueue.isHidden
        for button in [retry, returnToQueue] {
            button.tintColor = UIColor(theme.ink)
            button.backgroundColor = UIColor(theme.chip)
            button.layer.cornerRadius = 12
            button.titleLabel?.font = .systemFont(ofSize: 13)
            button.isEnabled = button === returnToQueue || !changing
        }
        let indexed = (recommendations?.candidates ?? []).enumerated().map {
            IndexedCandidate(candidate: $0.element, index: $0.offset)
        }
        snapshotID = recommendations?.id
        candidateImages.retain(indexed.map(\.candidate.song))
        let update = candidateProjection.update(section: 0, items: indexed, id: \.candidate.id)
        recommendationDataSource.applyIfNeeded(update, animatingDifferences: false)
        if themeChanged && !update.structureChanged {
            for indexPath in self.recommendations.indexPathsForVisibleRows ?? [] {
                guard let id = recommendationDataSource.itemIdentifier(for: indexPath),
                      let entry = candidateProjection[id],
                      let cell = self.recommendations.cellForRow(at: indexPath) else { continue }
                configure(cell, candidate: entry.candidate, index: entry.index)
            }
        }
        self.recommendations.isHidden = candidateProjection.items.isEmpty
        self.recommendations.isUserInteractionEnabled = !changing
        recommendationStatus.isHidden = candidateProjection.items.isEmpty
        recommendationStatus.textColor = UIColor(theme.muted)
        recommendationStatus.text = "更多推荐"
        empty.text = count == 0 ? "没有正在播放歌曲" : nil
        empty.textColor = UIColor(theme.muted)
        collection.backgroundView = empty.text == nil ? nil : empty
        view.setNeedsLayout()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let width = view.bounds.width, height = view.bounds.height
        let footer: CGFloat = controls.isHidden ? 0 : 52
        let candidateHeight: CGFloat = recommendations.isHidden ? 0 : min(192, max(64, (height - footer) * 0.4))
        let heading: CGFloat = recommendationStatus.isHidden ? 0 : 28
        let queueHeight = max(0, height - footer - candidateHeight - heading)
        collection.frame = CGRect(x: 0, y: 0, width: width, height: queueHeight)
        recommendationStatus.frame = CGRect(x: 8, y: queueHeight, width: max(0, width - 16), height: heading)
        recommendations.frame = CGRect(x: 0, y: queueHeight + heading, width: width, height: candidateHeight)
        controls.frame = CGRect(x: 0, y: height - footer + 8, width: width, height: 44)
        if collection.bounds.height > 0 {
            onLayout?()
        }
    }

    private func configure(_ cell: UITableViewCell, candidate: MusicSimilarModeCandidate, index: Int) {
        guard let cell = cell as? MusicQueueSongCell else { return }
        cell.row.artwork.songList = candidateImages
        cell.row.configure(track: candidate.song, images: artworkImages,
                           active: false, playing: false, favorite: nil, removable: false, reorderable: false, theme: theme)
        cell.accessibilityIdentifier = "music.queue.recommendation." + candidate.id
        cell.accessibilityLabel = [candidate.song.title, candidate.song.artistText].filter { !$0.isEmpty }.joined(separator: "，")
        cell.accessibilityTraits = .button
    }
    func setArtworkVisible(_ visible: Bool) {
        artworkVisible = visible
        for case let cell as MusicQueueSongCell in recommendations.visibleCells {
            cell.row.artwork.setListVisible(visible)
        }
    }
    func tableView(_ tableView: UITableView, willDisplay cell: UITableViewCell, forRowAt indexPath: IndexPath) {
        (cell as? MusicQueueSongCell)?.row.artwork.setListVisible(artworkVisible)
    }
    func tableView(_ tableView: UITableView, didEndDisplaying cell: UITableViewCell, forRowAt indexPath: IndexPath) {
        (cell as? MusicQueueSongCell)?.row.artwork.setListVisible(false)
    }
    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: false)
        guard let snapshotID, let id = recommendationDataSource.itemIdentifier(for: indexPath) else { return }
        onCandidate?(snapshotID, id)
    }
}

@MainActor
private final class MusicQueueListLayout: UICollectionViewFlowLayout {
    override func prepare() {
        if let collectionView, collectionView.bounds.width > 0 {
            let insets = collectionView.adjustedContentInset
            let size = CGSize(width: max(0, collectionView.bounds.width - insets.left - insets.right), height: 64)
            if itemSize != size { itemSize = size }
        }
        super.prepare()
    }

    override func shouldInvalidateLayout(forBoundsChange newBounds: CGRect) -> Bool {
        newBounds.width != collectionView?.bounds.width || super.shouldInvalidateLayout(forBoundsChange: newBounds)
    }
}

@MainActor
final class MusicQueueTablePage: UIViewController {
    let table = UITableView(frame: .zero, style: .plain)
    private let empty = UILabel()
    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        table.backgroundColor = .clear
        table.separatorStyle = .none
        table.rowHeight = 64
        table.contentInsetAdjustmentBehavior = .never
        table.isDirectionalLockEnabled = true
        empty.textAlignment = .center
        view.addSubview(table)
    }
    func setEmpty(_ text: String?, theme: PageTheme) {
        loadViewIfNeeded()
        empty.text = text; empty.textColor = UIColor(theme.muted)
        table.backgroundView = text == nil ? nil : empty
    }
    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        table.frame = view.bounds
    }
}
#endif
