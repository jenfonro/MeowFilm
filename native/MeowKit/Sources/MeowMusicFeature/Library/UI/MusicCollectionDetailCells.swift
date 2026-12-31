#if os(iOS)
import MeowMusicPlatform
import MeowUI
import UIKit

@MainActor
final class MusicCollectionStatusFooterView: UIView, PageThemeable {
    private let label = UILabel()
    private let skeleton = MeowUI.LoadingSkeletonView()
    private let previousButton = UIButton(type: .system)
    private let nextButton = UIButton(type: .system)
    private let content = UIStackView()
    private var loading = false
    private var displayVisible = false
    var onPrevious: (() -> Void)?
    var onNext: (() -> Void)?
    var preferredHeight: CGFloat { loading ? MeowUI.LoadingSkeletonView.preferredHeight : content.isHidden ? 0.01 : 92 }

    override init(frame: CGRect) {
        super.init(frame: frame)
        label.textAlignment = .center
        label.numberOfLines = 0
        label.font = .systemFont(ofSize: 14, weight: .regular)
        previousButton.accessibilityIdentifier = "music.collection.previous"
        nextButton.accessibilityIdentifier = "music.collection.next"
        for button in [previousButton, nextButton] {
            button.titleLabel?.font = .systemFont(ofSize: 14, weight: .regular)
        }
        previousButton.addAction(UIAction { [weak self] _ in self?.onPrevious?() }, for: .touchUpInside)
        nextButton.addAction(UIAction { [weak self] _ in self?.onNext?() }, for: .touchUpInside)
        let buttons = UIStackView(arrangedSubviews: [previousButton, nextButton])
        buttons.spacing = 20
        content.axis = .vertical
        content.alignment = .center
        content.spacing = 8
        content.addArrangedSubview(label)
        content.addArrangedSubview(buttons)
        addSubview(content)
        content.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            content.centerXAnchor.constraint(equalTo: centerXAnchor),
            content.centerYAnchor.constraint(equalTo: centerYAnchor),
            content.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -32)
        ])
        addSubview(skeleton)
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(text: String?, previousTitle: String? = nil, nextTitle: String? = nil,
                   loading: Bool = false, visible: Bool = false, theme: PageTheme) {
        self.loading = loading
        displayVisible = visible
        label.text = text
        label.isHidden = text == nil
        previousButton.setTitle(previousTitle, for: .normal)
        previousButton.isHidden = previousTitle == nil
        nextButton.setTitle(nextTitle, for: .normal)
        nextButton.isHidden = nextTitle == nil
        content.isHidden = loading || (text == nil && previousTitle == nil && nextTitle == nil)
        isHidden = !loading && content.isHidden
        applyTheme(theme)
    }
    func applyTheme(_ theme: PageTheme) {
        skeleton.configure(loading: loading, visible: displayVisible, theme: theme)
        label.textColor = UIColor(theme.muted)
        for button in [previousButton, nextButton] { button.tintColor = UIColor(theme.ink) }
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        skeleton.frame = bounds
    }
    func setDisplayVisible(_ visible: Bool) {
        displayVisible = visible
        skeleton.setDisplayVisible(visible)
    }
}

@MainActor
final class MusicCollectionTrackCell: UITableViewCell {
    static let reuseIdentifier = "MusicCollectionTrackCell"
    private(set) var representedReference: MusicReference?
    private(set) var representedActive = false
    private(set) var representedPlaying = false

    private let info = UIButton(type: .custom)
    private let trackContent = MusicCollectionTrackContentView()
    var artwork: MusicArtworkView { trackContent.artwork }
    private let favorite = UIButton(type: .system)
    private let append = UIButton(type: .system)
    private let more = UIButton(type: .system)
    var moreButton: UIButton { more }
    private var currentTheme = PageTheme()
    private var favoriteSelected = false
    private var configuredTrack: MusicSong?
    private var configuredRow: MusicCollectionViewController.Row?
    private var configuredActionRevision: MusicCollectionViewController.RowActionsIdentity?
    private var hasMenu = false

    var onPlay: (() -> Void)?
    var onFavorite: (() -> Void)?
    var onAppend: ((UIView) -> Void)?

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        backgroundColor = .clear
        selectionStyle = .none
        contentView.addSubview(info)
        info.layer.cornerRadius = 10
        info.addSubview(trackContent)
        info.addAction(UIAction { [weak self] _ in self?.onPlay?() }, for: .touchUpInside)
        info.configurationUpdateHandler = { [weak self] button in
            guard let self else { return }
            button.backgroundColor = button.isHighlighted ? UIColor(self.currentTheme.chip) : .clear
        }

        favorite.setImage(PageIcon.image(.heart, size: 20), for: .normal)
        append.setImage(PageIcon.image(.append, size: 20), for: .normal)
        more.setImage(PageIcon.image(.more, size: 20), for: .normal)
        favorite.addAction(UIAction { [weak self] _ in self?.onFavorite?() }, for: .touchUpInside)
        append.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            self.onAppend?(self.append)
        }, for: .touchUpInside)
        for button in [favorite, append, more] { contentView.addSubview(button) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func prepareForReuse() {
        super.prepareForReuse()

        artwork.setListVisible(false)
        representedReference = nil
        representedActive = false
        representedPlaying = false
        trackContent.setPlayback(active: false, playing: false)
        configuredTrack = nil
        configuredRow = nil
        configuredActionRevision = nil
        onPlay = nil
        onFavorite = nil
        onAppend = nil
        hasMenu = false
        more.setPageMenu(nil)
    }
    func pausePlaybackAnimation() {
        representedPlaying = false
        trackContent.setPlayback(active: representedActive, playing: false)
    }


    func configure(
        track: MusicSong,
        active: Bool,
        playing: Bool,
        isFavorite: Bool,
        favoriteEnabled: Bool,
        actionsEnabled: Bool,
        theme: PageTheme,
        images: MusicArtworkImages,
        actionRevision: MusicCollectionViewController.RowActionsIdentity,
        menu: @autoclosure () -> PageMenu?,
        row: MusicCollectionViewController.Row,
        onPlay: @escaping () -> Void,
        onFavorite: @escaping () -> Void,
        onAppend: @escaping (UIView) -> Void
    ) {
        let contentChanged = configuredTrack != track
        let actionsChanged = configuredRow != row || configuredActionRevision != actionRevision
        let stateChanged = representedActive != active || representedPlaying != playing || favoriteSelected != isFavorite ||
            favorite.isEnabled != favoriteEnabled || info.isEnabled != actionsEnabled ||
            currentTheme != theme
        self.onPlay = onPlay
        self.onFavorite = onFavorite
        self.onAppend = onAppend
        guard contentChanged || actionsChanged || stateChanged else { return }
        representedReference = track.ref
        representedActive = active
        representedPlaying = playing
        if contentChanged {
            configuredTrack = track
            trackContent.configure(track, images: images)
            info.accessibilityLabel = ["播放 \(track.title)", track.artistText, track.album]
                .filter { !$0.isEmpty }.joined(separator: "，")
            info.accessibilityIdentifier = "music.collection.play.\(track.songID)"
            accessibilityIdentifier = "music.collection.track.\(track.songID)"
            favorite.accessibilityIdentifier = "music.collection.favorite.\(track.songID)"
            append.accessibilityLabel = "添加 \(track.title) 到播放队列"
            append.accessibilityIdentifier = "music.collection.append.\(track.songID)"
            more.accessibilityLabel = "\(track.title) 更多操作"
            more.accessibilityIdentifier = "music.collection.more.\(track.songID)"
        }
        if actionsChanged {
            configuredRow = row
            configuredActionRevision = actionRevision
            let resolved = menu()
            hasMenu = resolved != nil && resolved?.isEmpty == false
            more.setPageMenu(resolved)
        }
        favoriteSelected = isFavorite

        info.isEnabled = actionsEnabled
        info.accessibilityTraits = active ? [.button, .selected] : .button

        favorite.isEnabled = favoriteEnabled
        favorite.accessibilityLabel = "\(isFavorite ? "取消收藏" : "收藏") \(track.title)"
        favorite.accessibilityTraits = isFavorite ? [.button, .selected] : .button
        favorite.setImage(PageIcon.image(.heart, filled: isFavorite, size: 20), for: .normal)
        favorite.alpha = favoriteEnabled ? 1 : 0.38
        append.isEnabled = actionsEnabled
        append.alpha = actionsEnabled ? 1 : 0.38
        more.isEnabled = actionsEnabled && hasMenu
        more.alpha = more.isEnabled ? 1 : 0.38

        trackContent.setPlayback(active: active, playing: playing)
        applyTheme(theme, active: active)
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let width = contentView.bounds.width
        let compact = width < 359
        let buttonWidth: CGFloat = compact ? 32 : 36
        let buttonGap: CGFloat = compact ? 2 : 3
        let actionsWidth = buttonWidth * 3 + buttonGap * 2
        let actionsX = max(0, width - 16 - actionsWidth)
        info.frame = CGRect(x: 0, y: 0, width: actionsX, height: contentView.bounds.height)
        trackContent.frame = info.bounds.insetBy(dx: 16, dy: 0)
        for (index, button) in [favorite, append, more].enumerated() {
            button.frame = CGRect(x: actionsX + CGFloat(index) * (buttonWidth + buttonGap),
                                  y: (contentView.bounds.height - 44) / 2,
                                  width: buttonWidth, height: 44)
        }
    }

    private func applyTheme(_ theme: PageTheme, active: Bool) {
        currentTheme = theme
        trackContent.applyTheme(theme, active: active)
        favorite.tintColor = UIColor(favoriteSelected ? theme.accent : theme.muted)
        append.tintColor = UIColor(theme.muted)
        more.tintColor = UIColor(theme.muted)
        info.configurationUpdateHandler?(info)
    }
}
@MainActor
final class MusicCollectionTrackContentView: UIView {
    let artwork = MusicArtworkView(size: 0)
    private let coverScrim = UIView()
    private let playingBars = PlayingBarsView()
    private let title = UILabel()
    private let subtitle = UILabel()
    private var song: MusicSong?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        artwork.decodeMaxPixelSize = ArtworkImages.DecodeBucket.thumbnail.rawValue
        artwork.layer.cornerRadius = 6
        artwork.clipsToBounds = true
        coverScrim.backgroundColor = UIColor.black.withAlphaComponent(0.38)
        coverScrim.isHidden = true
        playingBars.barColor = .white
        playingBars.isHidden = true
        artwork.addSubview(coverScrim)
        artwork.addSubview(playingBars)
        title.font = .systemFont(ofSize: 16, weight: .regular)
        subtitle.font = .systemFont(ofSize: 12, weight: .regular)
        for view in [artwork, title, subtitle] {
            view.isAccessibilityElement = false
            addSubview(view)
        }
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(_ song: MusicSong, images: MusicArtworkImages) {
        guard self.song != song else { return }
        self.song = song
        artwork.load(song, images: images)
        title.text = song.title
        subtitle.text = [song.artistText, song.album].filter { !$0.isEmpty }.joined(separator: " · ")
        subtitle.isHidden = subtitle.text?.isEmpty == true
    }
    func applyTheme(_ theme: PageTheme, active: Bool = false) {
        artwork.backgroundColor = UIColor(theme.chip)
        title.textColor = UIColor(active ? theme.accent : theme.ink)
        subtitle.textColor = UIColor(theme.muted)
    }
    func setPlayback(active: Bool, playing: Bool) {
        coverScrim.isHidden = !active
        playingBars.isHidden = !active
        playingBars.setAnimating(active && playing)
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        artwork.frame = CGRect(x: 0, y: (bounds.height - 42) / 2, width: 42, height: 42)
        coverScrim.frame = artwork.bounds
        playingBars.frame = CGRect(x: (artwork.bounds.width - 12) / 2, y: (artwork.bounds.height - 13) / 2, width: 12, height: 13)
        let width = max(0, bounds.width - 54)
        title.frame = CGRect(x: 54, y: (bounds.height - (subtitle.isHidden ? 26 : 46)) / 2, width: width, height: 26)
        subtitle.frame = CGRect(x: 54, y: title.frame.maxY, width: width, height: 20)
    }
}
#endif
