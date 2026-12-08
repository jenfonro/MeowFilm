// SPDX-License-Identifier: GPL-3.0-only
#if os(iOS)
import MeowMusicPlatform
import UIKit
import MeowUI

@MainActor
final class MusicSearchPlaylistCell: UITableViewCell {
    private var tiles: [MusicBrowseCell] = []
    private var columns = 1
    private var items: [MusicPublicBrowseCollection] = []
    private var open: ((MusicPublicBrowseCollection) -> Void)?
    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        backgroundColor = .clear
        selectionStyle = .none
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func prepareForReuse() {
        super.prepareForReuse()
        for tile in tiles { tile.setDisplayVisible(false) }
        resetPressFeedback()
    }
    func resetPressFeedback() {
        for tile in tiles { tile.resetPressFeedback() }
    }
    func setDisplayVisible(_ visible: Bool) {
        for tile in tiles where !tile.isHidden { tile.setDisplayVisible(visible) }
    }
    func configure(_ items: [MusicPublicBrowseCollection], columns: Int, displayVisible: Bool, theme: PageTheme,
                   images: MusicArtworkImages, open: @escaping (MusicPublicBrowseCollection) -> Void) {
        self.columns = columns
        self.open = open
        self.items = items
        while tiles.count < items.count {
            let index = tiles.count
            let tile = MusicBrowseCell(frame: .zero)
            tile.setOpenAction { [weak self] in
                guard let self, self.items.indices.contains(index) else { return }
                self.open?(self.items[index])
            }
            contentView.addSubview(tile)
            tiles.append(tile)
        }
        for (index, tile) in tiles.enumerated() {
            guard items.indices.contains(index) else {
                tile.isHidden = true
                tile.setDisplayVisible(false)
                tile.resetPressFeedback()
                continue
            }
            let item = items[index]
            tile.isHidden = false
            tile.configure(item: .init(id: item.id, title: item.title,
                subtitle: [item.count.map { "\($0)首" }, item.creator].compactMap { $0 }.joined(separator: " · "),
                artwork: item.artwork, content: .collection(item)),
                layout: columns == 1 ? .list : .grid, theme: theme, images: images,
                showsPlayButton: false, onPlay: {})
            tile.setDisplayVisible(displayVisible)
        }
        setNeedsLayout()
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        let width = (bounds.width - 32 - CGFloat(columns - 1) * 12) / CGFloat(columns)
        for index in items.indices where tiles.indices.contains(index) {
            tiles[index].frame = CGRect(x: 16 + CGFloat(index) * (width + 12), y: 0,
                                        width: width, height: bounds.height)
        }
    }
}

@MainActor
final class MusicSearchTableController: UIViewController {
    let table = MusicSearchResultsTableView(frame: .zero, style: .plain)
    var dataSource: UITableViewDiffableDataSource<Int, MusicSearchResultRowID>!
    struct RowProjection: Equatable {
        let id: MusicSearchResultRowID
        let song: MusicSearchSong?
        let playlists: [MusicPublicBrowseCollection]
        let header: MusicSearchHeaderState?
        let footer: MusicSearchFooterState?
        let columns: Int
    }
    var projection = MeowUI.IndexedDiffableProjection<Int, MusicSearchResultRowID, RowProjection>()
    var playlistRows: [Data: [MusicPublicBrowseCollection]] = [:]
    var skeletons: [Int: MeowUI.LoadingSkeletonView] = [:]
    var columns = 1
    override func loadView() { view = table }
}

enum MusicSearchResultRowID: Hashable, Sendable { case heading(Int), song(Data), playlists(Data), status(Int) }

struct MusicSearchHeaderState: Equatable {
    let title: String
    let showsPlay: Bool
    let query: String
}

struct MusicSearchFooterState: Equatable {
    enum Action: Equatable { case cancel, more, category }
    let message: String?
    let label: String?
    let action: Action?
    let showsSkeleton: Bool
    let query: String
}


@MainActor
final class MusicSearchStatusCell: UITableViewCell {
    static let reuseIdentifier = "MusicSearchStatusCell"
    private var hostedFooter: UIView?

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        backgroundColor = .clear
        selectionStyle = .none
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func prepareForReuse() {
        super.prepareForReuse()
        setFooter(nil)
    }

    func setFooter(_ footer: UIView?) {
        if let hostedFooter, hostedFooter !== footer {
            hostedFooter.removeFromSuperview()
        }
        hostedFooter = footer
        guard let footer else { return }
        if footer.superview !== contentView {
            contentView.addSubview(footer)
            footer.pinEdges(to: contentView)
        }
    }
}

@MainActor
final class MusicSearchResultsTableView: UITableView {
    override func touchesShouldCancel(in view: UIView) -> Bool {
        view is UIButton || super.touchesShouldCancel(in: view)
    }
}

@MainActor
final class MusicSearchSongCell: UITableViewCell, PageThemeable {
    static let reuseIdentifier = "MusicSearchSongCell"
    private let info = MusicSearchHitButton(type: .custom)
    private let favorite = MusicSearchHitButton(type: .system)
    private let append = MusicSearchHitButton(type: .system)
    private let more = MusicSearchHitButton(type: .system)
    private let copy = UIListContentView(configuration: UIListContentConfiguration.subtitleCell())
    private var song: MusicSearchSong?
    private var active = false
    private var liked = false
    private var onPlay: (() -> Void)?
    private var onFavorite: (() -> Void)?
    private var onAppend: (() -> Void)?

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        backgroundColor = .clear
        selectionStyle = .none
        info.contentHorizontalAlignment = .leading
        copy.isUserInteractionEnabled = false
        info.addSubview(copy)
        copy.pinEdges(to: info)
        info.addAction(UIAction { [weak self] _ in self?.onPlay?() }, for: .touchUpInside)
        favorite.addAction(UIAction { [weak self] _ in self?.onFavorite?() }, for: .touchUpInside)
        append.addAction(UIAction { [weak self] _ in self?.onAppend?() }, for: .touchUpInside)
        more.showsMenuAsPrimaryAction = true
        for view in [info, favorite, append, more] { contentView.addSubview(view) }
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(song: MusicSearchSong, active: Bool, favorite: Bool, enabled: Bool, theme: PageTheme,
                   onPlay: @escaping () -> Void, onFavorite: @escaping () -> Void,
                   onAppend: @escaping () -> Void, menu: UIMenu) {
        self.song = song
        self.active = active
        liked = favorite
        self.onPlay = onPlay
        self.onFavorite = onFavorite
        self.onAppend = onAppend
        more.menu = menu
        let suffix = Data(song.id.utf8).base64EncodedString()
        accessibilityIdentifier = "music.search.song.\(suffix)"
        for (button, name) in [(info, "info"), (self.favorite, "favorite"), (append, "append"), (more, "more")] {
            button.isEnabled = enabled
            button.accessibilityIdentifier = "music.search.song.\(name).\(suffix)"
        }
        info.accessibilityLabel = "播放" + song.track.title
        self.favorite.accessibilityLabel = favorite ? "取消收藏" : "收藏"
        self.favorite.accessibilityTraits = favorite ? [.button, .selected] : .button
        append.accessibilityLabel = "添加到播放队列"
        more.accessibilityLabel = "更多"
        applyTheme(theme)
    }
    func applyTheme(_ theme: PageTheme) {
        guard let song else { return }
        var content = UIListContentConfiguration.subtitleCell()
        content.text = song.track.title
        content.secondaryText = [song.track.artistText, song.track.album].filter { !$0.isEmpty }.joined(separator: " · ")
        content.textProperties.font = .systemFont(ofSize: 14)
        content.secondaryTextProperties.font = .systemFont(ofSize: 12)
        content.textProperties.color = UIColor(active ? theme.accent : theme.ink)
        content.secondaryTextProperties.color = UIColor(theme.muted)
        content.directionalLayoutMargins = .zero
        copy.configuration = content
        favorite.setImage(PageIcon.image(.heart, filled: liked, size: 20), for: .normal)
        favorite.tintColor = UIColor(liked ? theme.accent : theme.muted)
        append.setImage(PageIcon.image(.append, size: 20), for: .normal)
        more.setImage(PageIcon.image(.more, size: 20), for: .normal)
        append.tintColor = UIColor(theme.muted)
        more.tintColor = UIColor(theme.muted)
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        let x = max(16, bounds.width - 126)
        info.frame = CGRect(x: 16, y: 0, width: max(0, x - 24), height: bounds.height)
        for (index, button) in [favorite, append, more].enumerated() {
            button.frame = CGRect(x: x + CGFloat(index) * 39, y: 14, width: 36, height: 44)
        }
    }
}

@MainActor
final class MusicSearchSectionHeaderCell: UITableViewCell, PageThemeable {
    static let reuseIdentifier = "MusicSearchSectionHeaderCell"
    private let play = MusicSearchHitButton(type: .system)
    private var action: (() -> Void)?
    private var title = ""

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        backgroundColor = .clear
        selectionStyle = .none
        play.setImage(PageIcon.image(.play, size: 18), for: .normal)
        play.accessibilityLabel = "播放全部"
        play.accessibilityIdentifier = "music.search.results.section.play"
        play.addAction(UIAction { [weak self] _ in self?.action?() }, for: .touchUpInside)
        accessoryView = play
        play.frame.size = CGSize(width: 44, height: 44)
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(title: String, showsPlay: Bool, theme: PageTheme, action: @escaping () -> Void) {
        self.title = title
        self.action = action
        play.isHidden = !showsPlay
        applyTheme(theme)
    }
    func applyTheme(_ theme: PageTheme) {
        var content = UIListContentConfiguration.cell()
        content.text = title
        content.textProperties.font = .systemFont(ofSize: 18)
        content.textProperties.color = UIColor(theme.ink)
        contentConfiguration = content
        play.tintColor = UIColor(theme.ink)
    }
}

@MainActor
final class MusicSearchHitButton: UIButton {
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        let horizontal = max(0, (44 - bounds.width) / 2)
        let vertical = max(0, (44 - bounds.height) / 2)
        return bounds.insetBy(dx: -horizontal, dy: -vertical).contains(point)
    }
}
#endif
