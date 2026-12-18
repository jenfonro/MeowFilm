#if os(iOS)
import MeowMusicPlatform
import MeowUI
import UIKit

struct MusicCollectionDetailContent {
    let title: String
    let owner: String
    let count: Int
    let artwork: URL?
    let artworkIdentity: String?
}

@MainActor
final class MusicCollectionDetailActionBar: UIView, PageThemeable {
    static let actionHeight: CGFloat = 62
    static let searchHeight: CGFloat = 52
    let play = MusicCollectionPlayAllButton()
    let edit = UIButton(type: .system)
    let searchField = UITextField()
    var searchVisible = false
    var preferredHeight: CGFloat { Self.actionHeight + (searchVisible ? Self.searchHeight : 0) }
    private let background: WindowGradientView

    init(themeProvider: any PageThemeProviding) {
        background = WindowGradientView(themeProvider: themeProvider)
        super.init(frame: .zero)
        accessibilityIdentifier = "music.collection.actions"
        background.isUserInteractionEnabled = false
        addSubview(background)
        play.accessibilityIdentifier = "music.collection.playAll"
        edit.setImage(PageIcon.image(.multiSelect), for: .normal)
        edit.accessibilityLabel = "多选"
        edit.accessibilityIdentifier = "music.collection.edit"
        searchField.placeholder = "歌单内搜索"
        searchField.accessibilityLabel = "歌单内搜索"
        searchField.accessibilityIdentifier = "music.collection.searchField"
        searchField.clearButtonMode = .whileEditing
        searchField.returnKeyType = .done
        searchField.autocorrectionType = .no
        searchField.autocapitalizationType = .none
        searchField.layer.cornerRadius = 20
        searchField.layer.borderWidth = 1
        searchField.font = .systemFont(ofSize: 15, weight: .regular)
        let inset = UIView(frame: CGRect(x: 0, y: 0, width: 36, height: 40))
        let icon = UIImageView(image: PageIcon.image(.search, size: 16))
        icon.frame = CGRect(x: 12, y: 12, width: 16, height: 16)
        inset.addSubview(icon)
        searchField.leftView = inset
        searchField.leftViewMode = .always
        searchField.isHidden = true
        for view in [play, edit, searchField] { addSubview(view) }
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func updateBackgroundPosition() { background.setNeedsLayout() }
    func applyTheme(_ theme: PageTheme) {
        play.applyTheme(theme)
        edit.tintColor = UIColor(theme.muted)
        searchField.tintColor = UIColor(theme.accent)
        searchField.textColor = UIColor(theme.ink)
        searchField.backgroundColor = UIColor(theme.control)
        searchField.layer.borderColor = UIColor(theme.border).cgColor
        searchField.leftView?.tintColor = UIColor(theme.muted)
        background.applyTheme()
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        background.frame = bounds
        play.frame = CGRect(x: 0, y: 0, width: max(0, bounds.width - (edit.isHidden ? 0 : 60)), height: Self.actionHeight)
        edit.frame = CGRect(x: bounds.width - 60, y: 9, width: 44, height: 44)
        searchField.frame = CGRect(x: 16, y: Self.actionHeight + 6, width: max(0, bounds.width - 32), height: 40)
    }
}

@MainActor
final class MusicCollectionPlayAllButton: UIControl {
    private let circle = UIView()
    private let icon = UIImageView()
    private let title = UILabel()
    private let count = UILabel()
    private var currentTheme = PageTheme()
    override init(frame: CGRect) {
        super.init(frame: frame)
        accessibilityIdentifier = "music.collection.playAll"
        circle.layer.cornerRadius = 17
        circle.isUserInteractionEnabled = false
        icon.contentMode = .center
        icon.isUserInteractionEnabled = false
        title.font = .systemFont(ofSize: 17, weight: .regular)
        count.font = .systemFont(ofSize: 12, weight: .regular)
        for view in [circle, icon, title, count] { addSubview(view) }
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    func configure(title: String, count: Int, playing: Bool) {
        self.title.text = title
        self.count.text = "\(count) 首"
        icon.image = PageIcon.image(playing ? .pause : .play, size: 16)
        accessibilityLabel = title
        accessibilityValue = "\(count) 首"
        accessibilityTraits = playing ? [.button, .selected] : .button
        setNeedsLayout()
    }
    func applyTheme(_ theme: PageTheme) {
        currentTheme = theme
        circle.backgroundColor = UIColor(theme.accent)
        icon.tintColor = UIColor(theme.onAccent)
        title.textColor = UIColor(theme.ink)
        count.textColor = UIColor(theme.muted)
    }
    override var isHighlighted: Bool {
        didSet { alpha = isHighlighted ? 0.68 : 1 }
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        circle.frame = CGRect(x: 16, y: (bounds.height - 34) / 2, width: 34, height: 34)
        icon.frame = circle.frame
        title.frame = CGRect(x: 62, y: (bounds.height - 40) / 2, width: max(0, bounds.width - 74), height: 22)
        count.frame = CGRect(x: 62, y: title.frame.maxY, width: max(0, bounds.width - 74), height: 16)
    }
}

@MainActor
final class MusicCollectionDetailHeaderView: UIView, UITextFieldDelegate, PageThemeable {
    let actionBar: MusicCollectionDetailActionBar
    private let information = UIView()
    private let cover = UIView()
    private let artwork = MusicArtworkView(size: 0)
    private let titleLabel = UILabel()
    private let ownerLabel = UILabel()
    private let countLabel = UILabel()
    private let save = UIButton(type: .system)
    private let styleChoice = UIButton(type: .system)
    private var recommendation = false
    private(set) var hasContent = false
    private(set) var collapseProgress: CGFloat = 0
    var isSearchVisible: Bool { actionBar.searchVisible }
    var searchField: UITextField { actionBar.searchField }
    var onStyle: (() -> Void)?
    var onPlay: (() -> Void)?
    var onSave: (() -> Void)?
    var onEdit: (() -> Void)?
    var onRename: (() -> Void)?
    var onSearchChange: ((String) -> Void)?
    var onSearchVisibilityChange: (() -> Void)?

    init(themeProvider: any PageThemeProviding) {
        actionBar = MusicCollectionDetailActionBar(themeProvider: themeProvider)
        super.init(frame: .zero)
        information.accessibilityIdentifier = "music.collection.information"
        addSubview(information)
        cover.accessibilityIdentifier = "music.collection.cover"
        cover.isAccessibilityElement = true
        cover.accessibilityTraits = .image
        cover.layer.cornerRadius = 10
        cover.layer.shadowColor = UIColor.black.cgColor
        cover.layer.shadowOpacity = 0.14
        cover.layer.shadowRadius = 10
        cover.layer.shadowOffset = CGSize(width: 0, height: 5)
        artwork.layer.cornerRadius = 10
        cover.addSubview(artwork)
        information.addSubview(cover)
        titleLabel.numberOfLines = 2
        for label in [titleLabel, ownerLabel, countLabel] {
            label.font = .systemFont(ofSize: label === titleLabel ? 20 : 13, weight: .regular)
            label.isAccessibilityElement = false
            information.addSubview(label)
        }
        save.setImage(PageIcon.image(.heart, size: 22), for: .normal)
        save.accessibilityLabel = "收藏歌单"
        save.accessibilityIdentifier = "music.collection.save"
        save.addAction(UIAction { [weak self] _ in self?.onSave?() }, for: .touchUpInside)
        information.addSubview(save)
        styleChoice.accessibilityIdentifier = "music.dailyStyle.current"
        styleChoice.titleLabel?.font = .systemFont(ofSize: 13, weight: .regular)
        styleChoice.titleLabel?.lineBreakMode = .byTruncatingTail
        styleChoice.layer.cornerRadius = 15
        styleChoice.isHidden = true
        styleChoice.addAction(UIAction { [weak self] _ in self?.onStyle?() }, for: .touchUpInside)
        addSubview(styleChoice)
        actionBar.play.addAction(UIAction { [weak self] _ in self?.onPlay?() }, for: .touchUpInside)
        actionBar.edit.addAction(UIAction { [weak self] _ in self?.onEdit?() }, for: .touchUpInside)
        searchField.delegate = self
        searchField.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            onSearchChange?(searchField.text ?? "")
        }, for: .editingChanged)
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(content: MusicCollectionDetailContent?, filteredCount: Int, searchQuery: String,
                   playTitle: String, isPlaying: Bool, canPlay: Bool, showsSave: Bool, canSave: Bool,
                   showsEdit: Bool, canEdit: Bool, showsRename: Bool, canRename: Bool,
                   theme: PageTheme, images: MusicArtworkImages, recommendation: Bool = false) {
        hasContent = content != nil
        isHidden = !hasContent
        actionBar.isHidden = !hasContent
        guard let content else {
            artwork.load(nil)
            return
        }
        self.recommendation = recommendation
        information.isHidden = recommendation
        titleLabel.text = content.title
        ownerLabel.text = content.owner
        countLabel.text = "\(content.count)首"
        cover.accessibilityLabel = [content.title, content.owner, countLabel.text].compactMap { $0 }.joined(separator: "，")
        accessibilityIdentifier = "music.collection.header"
        artwork.load(recommendation ? nil : content.artwork, displayIdentity: content.artworkIdentity, images: images)
        if searchField.text != searchQuery { searchField.text = searchQuery }
        actionBar.play.configure(title: playTitle, count: filteredCount, playing: isPlaying)
        actionBar.play.isEnabled = canPlay
        actionBar.play.alpha = canPlay ? 1 : 0.42
        actionBar.play.accessibilityLabel = playTitle
        save.isHidden = !showsSave
        save.isEnabled = canSave
        save.alpha = canSave ? 1 : 0.38
        actionBar.edit.isHidden = !showsEdit
        actionBar.edit.isEnabled = canEdit
        if showsRename {
            actionBar.edit.setPageLongPressMenu { [weak self] _ in
                PageMenu(items: [
                    PageMenuItem(title: "重命名", icon: UIImage(systemName: "pencil"), isEnabled: canRename) {
                        [weak self] in self?.onRename?()
                    }
                ])
            }
        } else {
            actionBar.edit.setPageLongPressMenu(nil)
        }
        applyTheme(theme)
        setNeedsLayout()
        actionBar.setNeedsLayout()
    }
    func configureStyle(title: String?, enabled: Bool) {
        styleChoice.isHidden = title == nil
        styleChoice.setTitle(title.map { $0 + "  ▾" }, for: .normal)
        styleChoice.accessibilityLabel = title.map { "选择推荐风格，" + $0 }
        styleChoice.isEnabled = enabled
        setNeedsLayout()
    }
    func preferredHeight(for width: CGFloat) -> CGFloat {
        hasContent ? heroHeight(for: width) + actionBar.preferredHeight + (styleChoice.isHidden ? 0 : 52) : 0
    }
    func heroHeight(for width: CGFloat) -> CGFloat { hasContent && !recommendation ? ceil(coverSide(width) + 46) : 0 }
    private func coverSide(_ width: CGFloat) -> CGFloat { max(0, width - 48) * 0.3 }
    func setCollapseProgress(_ progress: CGFloat) {
        collapseProgress = min(1, max(0, progress))
        information.alpha = max(0, 1 - collapseProgress * 1.25)
        let scale = 1 - collapseProgress * 0.04
        information.transform = CGAffineTransform(translationX: 0, y: -collapseProgress * 10).scaledBy(x: scale, y: scale)
    }
    func setSearchVisible(_ visible: Bool, focus: Bool = false) {
        guard actionBar.searchVisible != visible else {
            if visible, focus { searchField.becomeFirstResponder() }
            return
        }
        actionBar.searchVisible = visible
        searchField.isHidden = !visible
        if !visible {
            searchField.resignFirstResponder()
            if searchField.text?.isEmpty == false {
                searchField.text = ""
                onSearchChange?("")
            }
        }
        actionBar.setNeedsLayout()
        onSearchVisibilityChange?()
        if visible, focus { searchField.becomeFirstResponder() }
    }
    func applyTheme(_ theme: PageTheme) {
        titleLabel.textColor = UIColor(theme.ink)
        ownerLabel.textColor = UIColor(theme.accent)
        countLabel.textColor = UIColor(theme.muted)
        artwork.backgroundColor = UIColor(theme.chip)
        save.tintColor = UIColor(theme.accent)
        styleChoice.tintColor = UIColor(theme.accent)
        styleChoice.backgroundColor = UIColor(theme.chip)
        actionBar.applyTheme(theme)
        actionBar.play.alpha = actionBar.play.isEnabled ? 1 : 0.42
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        guard hasContent else { return }
        let width = bounds.width
        let side = coverSide(width)
        let transform = information.transform
        information.transform = .identity
        information.frame = CGRect(x: 12, y: 10, width: max(0, width - 24), height: side + 24)
        information.transform = transform
        cover.frame = CGRect(x: 12, y: 12, width: side, height: side)
        artwork.frame = cover.bounds
        cover.layer.shadowPath = UIBezierPath(roundedRect: cover.bounds, cornerRadius: 10).cgPath
        let x = cover.frame.maxX + 16
        let copyWidth = max(0, information.bounds.width - x - 12)
        let titleHeight: CGFloat = titleLabel.sizeThatFits(CGSize(width: copyWidth, height: 60)).height > 30 ? 56 : 28
        titleLabel.frame = CGRect(x: x, y: max(12, cover.frame.midY - (titleHeight + 47) / 2), width: copyWidth, height: titleHeight)
        let metaWidth = max(0, copyWidth - (save.isHidden ? 0 : 48))
        ownerLabel.frame = CGRect(x: x, y: titleLabel.frame.maxY + 8, width: metaWidth, height: 19.5)
        countLabel.frame = CGRect(x: x, y: ownerLabel.frame.maxY, width: metaWidth, height: 19.5)
        save.frame = CGRect(x: information.bounds.width - 50, y: ownerLabel.frame.minY - 2.5, width: 44, height: 44)
        if !styleChoice.isHidden {
            let size = styleChoice.sizeThatFits(CGSize(width: width - 56, height: 30))
            styleChoice.frame = CGRect(x: 16, y: heroHeight(for: width) + actionBar.preferredHeight + 8,
                width: min(width - 32, size.width + 24), height: 30)
        }
    }
    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        textField.resignFirstResponder()
        return true
    }
}
#endif
