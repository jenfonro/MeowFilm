#if os(iOS)
import MeowMusicPlatform
import MeowUI
import UIKit

@MainActor
final class MusicCollectionEditorToolbarView: UIView, PageThemeable {
    let selectAll = UIButton(type: .system)
    let done = UIButton(type: .system)
    var onSelectAll: (() -> Void)?
    var onDone: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        accessibilityIdentifier = "music.collection.editor.toolbar"
        selectAll.accessibilityIdentifier = "music.collection.editor.selectAll"
        done.accessibilityIdentifier = "music.collection.editor.done"
        selectAll.addAction(UIAction { [weak self] _ in self?.onSelectAll?() }, for: .touchUpInside)
        done.addAction(UIAction { [weak self] _ in self?.onDone?() }, for: .touchUpInside)
        done.setTitle("完成", for: .normal)
        for button in [selectAll, done] {
            button.titleLabel?.font = .systemFont(ofSize: 15, weight: .regular)
            addSubview(button)
        }
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(allSelected: Bool, canSelect: Bool, canSave: Bool, theme: PageTheme) {
        selectAll.setTitle(allSelected ? "取消全选" : "全选", for: .normal)
        selectAll.setImage(UIImage(systemName: allSelected ? "checkmark.circle.fill" : "circle", withConfiguration: UIImage.SymbolConfiguration(pointSize: 18, weight: .regular)), for: .normal)
        selectAll.accessibilityTraits = allSelected ? [.button, .selected] : .button
        selectAll.isEnabled = canSelect
        done.isEnabled = canSave
        applyTheme(theme)
    }
    func applyTheme(_ theme: PageTheme) {
        selectAll.tintColor = UIColor(theme.ink)
        done.tintColor = UIColor(theme.accent)
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        selectAll.frame = CGRect(x: 16, y: 4, width: 130, height: 44)
        done.frame = CGRect(x: bounds.width - 80, y: 4, width: 60, height: 44)
    }
}

@MainActor
final class MusicCollectionEditorActionsView: UIView, PageThemeable {
    let enqueue = UIButton(type: .system)
    let addToCollection = UIButton(type: .system)
    let deleteSelected = UIButton(type: .system)
    var showsDelete = true { didSet { deleteSelected.isHidden = !showsDelete } }
    private let divider = SettingsDividerView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        accessibilityIdentifier = "music.collection.editor.actions"
        let items: [(UIButton, String, UIImage?, String)] = [
            (enqueue, "下一首播放", UIImage(systemName: "text.line.first.and.arrowtriangle.forward", withConfiguration: UIImage.SymbolConfiguration(pointSize: 18, weight: .regular)), "enqueue"),
            (addToCollection, "收藏到歌单", PageIcon.image(.folder, size: 18), "addToCollection"),
            (deleteSelected, "删除", PageIcon.image(.remove, size: 18), "delete")
        ]
        for (button, title, image, identifier) in items {
            var config = UIButton.Configuration.plain()
            config.title = title
            config.image = image
            config.imagePlacement = .top
            config.imagePadding = 5
            config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
                var attributes = incoming
                attributes.font = .systemFont(ofSize: 12, weight: .regular)
                return attributes
            }
            button.configuration = config
            button.accessibilityIdentifier = "music.collection.editor." + identifier
        }
        let stack = UIStackView(arrangedSubviews: [enqueue, addToCollection, deleteSelected])
        stack.distribution = .fillEqually
        addSubview(stack)
        stack.pinEdges(to: self, insets: .init(top: 8, left: 12, bottom: 8, right: 12))
        addSubview(divider)
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func applyTheme(_ theme: PageTheme) {
        divider.applyTheme(theme)
        for button in [enqueue, addToCollection, deleteSelected] {
            button.configuration?.baseForegroundColor = UIColor(theme.ink)
        }
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        divider.frame = CGRect(x: 0, y: 0, width: bounds.width, height: 1)
    }
}

@MainActor
final class MusicCollectionEditorTrackCell: UITableViewCell {
    static let reuseIdentifier = "MusicCollectionEditorTrackCell"
    private(set) var representedReference: MusicReference?
    private(set) var isTrackSelected = false
    var onToggle: (() -> Void)?
    private let selectionControl = UIButton(type: .system)
    private let trackContent = MusicCollectionTrackContentView()
    private var representedTitle = ""

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        backgroundColor = .clear
        selectionStyle = .none
        indentationWidth = 0
        selectionControl.addAction(UIAction { [weak self] _ in self?.onToggle?() }, for: .touchUpInside)
        contentView.addSubview(selectionControl)
        contentView.addSubview(trackContent)
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func prepareForReuse() {
        super.prepareForReuse()
        representedReference = nil
        onToggle = nil
    }
    func configure(track: MusicSong, selected: Bool, selectable: Bool, showsReorder: Bool,
                   theme: PageTheme, images: MusicArtworkImages) {
        representedReference = track.ref
        representedTitle = track.title
        trackContent.configure(track, images: images)
        trackContent.applyTheme(theme)
        selectionControl.isEnabled = selectable
        showsReorderControl = showsReorder
        accessibilityIdentifier = "music.collection.editor.row.\(track.ref.id)"
        selectionControl.accessibilityIdentifier = "music.collection.editor.select.\(track.ref.id)"
        selectionControl.accessibilityValue = [track.artistText, track.album].filter { !$0.isEmpty }.joined(separator: " · ")
        setTrackSelected(selected, theme: theme)
    }
    func setTrackSelected(_ selected: Bool, theme: PageTheme) {
        isTrackSelected = selected
        selectionControl.setImage(UIImage(systemName: selected ? "checkmark.circle.fill" : "circle", withConfiguration: UIImage.SymbolConfiguration(pointSize: 18, weight: .regular)), for: .normal)
        selectionControl.tintColor = UIColor(selected ? theme.accent : theme.muted)
        selectionControl.accessibilityLabel = (selected ? "取消选择 " : "选择 ") + representedTitle
        selectionControl.accessibilityTraits = selected ? [.button, .selected] : .button
        contentView.backgroundColor = selected ? UIColor(theme.chip).withAlphaComponent(0.55) : .clear
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        selectionControl.frame = CGRect(x: 10, y: 14, width: 44, height: 44)
        trackContent.frame = CGRect(x: 56, y: 0, width: max(0, contentView.bounds.width - 64), height: contentView.bounds.height)
    }
}
#endif
