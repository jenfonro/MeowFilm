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
    private var play: ((MusicPublicBrowseCollection) -> Void)?
    private var isPlaying: ((MusicPublicBrowseCollection) -> Bool)?
    private var loadingID: String?
    private var displayVisible = false
    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        backgroundColor = .clear
        selectionStyle = .none
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func prepareForReuse() {
        super.prepareForReuse()
        for tile in tiles { tile.setDisplayVisible(false) }
        for tile in tiles { tile.setPlaying(false); tile.setPlaybackLoading(nil, visible: false) }
        loadingID = nil
        displayVisible = false
        resetPressFeedback()
    }
    func resetPressFeedback() {
        for tile in tiles { tile.resetPressFeedback() }
    }
    func setDisplayVisible(_ visible: Bool) {
        displayVisible = visible
        for tile in tiles where !tile.isHidden { tile.setDisplayVisible(visible) }
    }
    func updatePlayback(isPlaying: @escaping (MusicPublicBrowseCollection) -> Bool, loadingID: String?) {
        self.isPlaying = isPlaying
        self.loadingID = loadingID
        for (index, item) in items.enumerated() where tiles.indices.contains(index) {
            tiles[index].setPlaying(isPlaying(item))
            tiles[index].setPlaybackLoading(loadingID == item.id ? .card : nil, visible: displayVisible)
        }
    }
    func configure(_ items: [MusicPublicBrowseCollection], columns: Int, displayVisible: Bool, theme: PageTheme,
                   images: MusicArtworkImages, isPlaying: @escaping (MusicPublicBrowseCollection) -> Bool = { _ in false },
                   loadingID: String? = nil, onPlay: @escaping (MusicPublicBrowseCollection) -> Void = { _ in },
                   open: @escaping (MusicPublicBrowseCollection) -> Void) {
        self.columns = columns
        self.open = open
        self.play = onPlay
        self.isPlaying = isPlaying
        self.loadingID = loadingID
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
                showsPlayButton: true, onPlay: { [weak self] in self?.play?(item) })
            tile.setPlaying(isPlaying(item))
            tile.setPlaybackLoading(loadingID == item.id ? .card : nil, visible: displayVisible)
            tile.setDisplayVisible(displayVisible)
        }
        setNeedsLayout()
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        let width = max(0, (bounds.width - 32 - CGFloat(columns - 1) * 12) / CGFloat(columns))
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
    let reservedHeight: CGFloat?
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
private func makeSearchAppendButton(accessibilityLabel: String) -> MusicSearchHitButton {
    let button = MusicSearchHitButton(type: .system)
    button.setImage(PageIcon.image(.append, size: 20), for: .normal)
    button.accessibilityLabel = accessibilityLabel
    return button
}

@MainActor
final class MusicSearchSongCell: UITableViewCell, PageThemeable {
    static let reuseIdentifier = "MusicSearchSongCell"
    private let info = MusicSearchHitButton(type: .custom)
    private let titleLabel = UILabel()
    private let subtitleLabel = UILabel()
    private let playingBars = PlayingBarsView()
    private let favorite = MusicSearchHitButton(type: .system)
    private let append = makeSearchAppendButton(accessibilityLabel: "添加到播放队列")
    private let more = MusicSearchHitButton(type: .system)
    var moreButton: UIButton { more }
    private var song: MusicSearchSong?
    private var active = false
    private var theme = PageTheme()
    private var liked = false
    private var onPlay: (() -> Void)?
    private var onFavorite: (() -> Void)?
    private var onAppend: ((UIView) -> Void)?
    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        backgroundColor = .clear; selectionStyle = .none
        titleLabel.font = .systemFont(ofSize: 14, weight: .regular)
        subtitleLabel.font = .systemFont(ofSize: 12, weight: .regular)
        titleLabel.numberOfLines = 1; subtitleLabel.numberOfLines = 1
        titleLabel.lineBreakMode = .byTruncatingTail; subtitleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.isAccessibilityElement = false; subtitleLabel.isAccessibilityElement = false
        info.contentHorizontalAlignment = .leading
        for view in [titleLabel, playingBars, subtitleLabel] { info.addSubview(view) }
        playingBars.isHidden = true
        favorite.addAction(UIAction { [weak self] _ in self?.onFavorite?() }, for: .touchUpInside)
        append.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            self.onAppend?(self.append)
        }, for: .touchUpInside)
        for view in [info, favorite, append, more] { contentView.addSubview(view) }
        info.addAction(UIAction { [weak self] _ in self?.onPlay?() }, for: .touchUpInside)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    func configure(song: MusicSearchSong, active: Bool, favorite: Bool, enabled: Bool, theme: PageTheme,
                   playing: Bool = false, onPlay: @escaping () -> Void,
                   onFavorite: @escaping () -> Void, onAppend: @escaping (UIView) -> Void, menu: PageMenu) {
        self.song = song; self.active = active; self.theme = theme; liked = favorite
        self.onPlay = onPlay; self.onFavorite = onFavorite; self.onAppend = onAppend
        titleLabel.text = song.track.title
        subtitleLabel.text = [song.track.artistText, song.track.album].filter { !$0.isEmpty }.joined(separator: " · ")
        more.setPageMenu(menu)
        let suffix = Data(song.id.utf8).base64EncodedString()
        accessibilityIdentifier = "music.search.song.\(suffix)"
        for (button, name) in [(info, "info"), (self.favorite, "favorite"), (append, "append"), (more, "more")] {
            button.isEnabled = enabled; button.accessibilityIdentifier = "music.search.song.\(name).\(suffix)"
        }
        titleLabel.accessibilityIdentifier = "music.search.song.title.\(suffix)"
        subtitleLabel.accessibilityIdentifier = "music.search.song.subtitle.\(suffix)"
        info.accessibilityLabel = "播放" + song.track.title
        self.favorite.accessibilityLabel = favorite ? "取消收藏" : "收藏"
        self.favorite.accessibilityTraits = favorite ? [.button, .selected] : .button
        append.accessibilityLabel = "添加到播放队列"; more.accessibilityLabel = "更多"
        setPlayback(active: active, playing: playing, theme: theme)
        applyTheme(theme)
    }
    func setPlayback(active: Bool, playing: Bool, theme: PageTheme) {
        self.active = active; self.theme = theme
        playingBars.isHidden = !active
        playingBars.barColor = UIColor(theme.accent)
        playingBars.setAnimating(active && playing)
        applyTheme(theme); setNeedsLayout()
    }
    func applyTheme(_ theme: PageTheme) {
        guard song != nil else { return }
        titleLabel.textColor = UIColor(active ? theme.accent : theme.ink)
        subtitleLabel.textColor = UIColor(theme.muted)
        favorite.setImage(PageIcon.image(.heart, filled: liked, size: 20), for: .normal)
        favorite.tintColor = UIColor(liked ? theme.accent : theme.muted)
        append.setImage(PageIcon.image(.append, size: 20), for: .normal)
        more.setImage(PageIcon.image(.more, size: 20), for: .normal)
        append.tintColor = UIColor(theme.muted); more.tintColor = UIColor(theme.muted)
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        let actionWidth: CGFloat = 36, gap: CGFloat = 3
        let actionsWidth = actionWidth * 3 + gap * 2
        let actionsX = max(16, bounds.width - 12 - actionsWidth)
        info.frame = CGRect(x: 16, y: 0, width: max(0, actionsX - 24), height: bounds.height)
        let textOrigin: CGFloat = 0
        let titleY: CGFloat = 14, titleHeight: CGFloat = 21
        let barsWidth: CGFloat = active ? playingBars.intrinsicContentSize.width : 0
        let barsGap: CGFloat = active ? 5 : 0
        let available = max(0, info.bounds.width - (active ? barsWidth + barsGap : 0))
        let titleWidth = min(available, ceil(titleLabel.intrinsicContentSize.width))
        titleLabel.frame = CGRect(x: textOrigin, y: titleY, width: titleWidth, height: titleHeight)
        playingBars.frame = active ? CGRect(x: titleLabel.frame.maxX + barsGap, y: titleLabel.frame.midY - 6.5, width: barsWidth, height: 13) : .zero
        subtitleLabel.frame = CGRect(x: 0, y: 37, width: info.bounds.width, height: 18)
        for (index, button) in [favorite, append, more].enumerated() { button.frame = CGRect(x: actionsX + CGFloat(index) * (actionWidth + gap), y: 14, width: actionWidth, height: 44) }
    }
    override func prepareForReuse() {
        super.prepareForReuse(); active = false; playingBars.isHidden = true; playingBars.setAnimating(false)
        onPlay = nil; onFavorite = nil; onAppend = nil; more.setPageMenu(nil)
    }
}

@MainActor
final class MusicSearchSectionHeaderCell: UITableViewCell, PageThemeable {
    static let reuseIdentifier = "MusicSearchSectionHeaderCell"
    private let titleLabel = UILabel()
    private let play = CircularPlayButton(diameter: 30, iconSize: 13)
    private let append = makeSearchAppendButton(accessibilityLabel: "添加到播放列表")
    private var addSongs: ((UIView) -> Void)?
    private var action: (() -> Void)?
    private var title = ""
    private var showsPlay = false
    private var isPlaying = false
    private var theme = PageTheme()

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        backgroundColor = .clear
        selectionStyle = .none
        titleLabel.font = .systemFont(ofSize: 18, weight: .regular)
        titleLabel.numberOfLines = 1
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.accessibilityIdentifier = "music.search.results.section.title"
        play.accessibilityLabel = "播放全部"
        play.accessibilityIdentifier = "music.search.results.section.play"
        append.accessibilityIdentifier = "music.search.results.section.append"
        append.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            self.addSongs?(self.append)
        }, for: .touchUpInside)
        contentView.addSubview(append)
        play.addAction(UIAction { [weak self] _ in self?.action?() }, for: .touchUpInside)
        contentView.addSubview(titleLabel); contentView.addSubview(play)
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(title: String, showsPlay: Bool, isPlaying: Bool = false, theme: PageTheme, add: @escaping (UIView) -> Void, action: @escaping () -> Void) {
        self.title = title
        self.showsPlay = showsPlay
        self.addSongs = add
        setPlaying(isPlaying)
        self.action = action
        applyTheme(theme)
    }
    func setPlaying(_ playing: Bool) {
        isPlaying = playing
        play.setPlaying(playing, accessibilityLabel: playing ? "暂停" : "播放")
    }
    override func prepareForReuse() { super.prepareForReuse(); setPlaying(false); addSongs = nil; action = nil }
    func applyTheme(_ theme: PageTheme) {
        self.theme = theme
        titleLabel.text = title
        titleLabel.textColor = UIColor(theme.ink)
        append.setImage(PageIcon.image(.append, size: 20), for: .normal)
        append.tintColor = UIColor(theme.muted)
        append.isHidden = !showsPlay
        play.isHidden = !showsPlay
        play.configure(playing: isPlaying, accessibilityLabel: isPlaying ? "暂停" : "播放", theme: theme)
        setNeedsLayout()
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        append.frame = CGRect(x: bounds.width - 50, y: (bounds.height - 44) / 2, width: 44, height: 44)
        let size: CGFloat = play.isHidden ? 0 : 30
        let gap: CGFloat = play.isHidden ? 0 : 10
        let trailingAllowance: CGFloat = append.isHidden ? 0 : 56
        let width = min(max(0, bounds.width - 32 - size - gap - trailingAllowance), ceil(titleLabel.intrinsicContentSize.width))
        titleLabel.frame = CGRect(x: 16, y: 0, width: width, height: bounds.height)
        play.frame = play.isHidden ? .zero : CGRect(x: titleLabel.frame.maxX + gap, y: (bounds.height - 30) / 2, width: 30, height: 30)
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
