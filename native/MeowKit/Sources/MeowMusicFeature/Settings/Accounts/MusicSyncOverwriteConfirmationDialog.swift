// SPDX-License-Identifier: GPL-3.0-only
#if os(iOS)
import UIKit
import MeowDebug
import MeowMusicPlatform
import MeowMusicNativeService
import MeowUI

@MainActor
final class MusicSyncOverwriteConfirmationDialog: ManagementDialog, PageThemeable, UITableViewDelegate {
    private struct Row: Hashable, Sendable {
        let group: Int
        var song: Int?
    }

    private let preview: MusicSyncConfirmationPreview
    private let table = UITableView(frame: .zero, style: .plain)
    private var source: UITableViewDiffableDataSource<Int, Row>!
    private var expanded = Set<Int>()

    init(preview: MusicSyncConfirmationPreview, themeProvider: any PageThemeProviding) {
        self.preview = preview
        let overwrite = preview.mode == .overwriteRemote
        super.init(title: overwrite ? "以本地覆盖平台" : "确认同步变更",
                   action: overwrite ? "确认覆盖" : "确认继续", themeProvider: themeProvider)
        acceptButton.buttonStyle = .destructive
        let warning = UILabel()
        warning.text = preview.warningText
        warning.font = .preferredFont(forTextStyle: .subheadline)
        warning.numberOfLines = 0
        warning.adjustsFontForContentSizeCategory = true
        registerDangerLabel(warning)
        addBodyView(warning)
        let count = UILabel()
        count.text = "\(preview.platform.title) · \(preview.groups.count) 项 · \(preview.groups.reduce(0) { $0 + $1.songs.count }) 首"
        count.font = .preferredFont(forTextStyle: .footnote)
        count.numberOfLines = 0
        count.adjustsFontForContentSizeCategory = true
        registerMutedLabel(count)
        addBodyView(count)
        addBodyView(SettingsDividerView())
        table.backgroundColor = .clear
        table.separatorInset = .zero
        table.rowHeight = UITableView.automaticDimension
        table.estimatedRowHeight = 56
        table.heightAnchor.constraint(equalToConstant: min(320, max(120, CGFloat(preview.groups.count) * 58))).isActive = true
        table.register(SyncDiffCell.self, forCellReuseIdentifier: "sync.diff")
        table.delegate = self
        addBodyView(table)
        source = UITableViewDiffableDataSource<Int, Row>(tableView: table) { [weak self] table, path, row in
            let cell = table.dequeueReusableCell(withIdentifier: "sync.diff", for: path) as! SyncDiffCell
            if let self { self.configure(cell, row, theme: self.theme) }
            return cell
        }
        var snapshot = NSDiffableDataSourceSnapshot<Int, Row>()
        snapshot.appendSections([0])
        snapshot.appendItems(preview.groups.indices.map { Row(group: $0) })
        source.apply(snapshot, animatingDifferences: false)
    }

    override func applyTheme() {
        super.applyTheme()
        applyTheme(theme)
    }

    func applyTheme(_ theme: PageTheme) {
        table.separatorColor = UIColor(theme.settings.separator)
        for path in table.indexPathsForVisibleRows ?? [] {
            if let cell = table.cellForRow(at: path) as? SyncDiffCell,
               let row = source.itemIdentifier(for: path) { configure(cell, row, theme: theme) }
        }
    }

    private func configure(_ cell: SyncDiffCell, _ row: Row, theme: PageTheme) {
        let group = preview.groups[row.group]
        if let index = row.song {
            let song = group.songs[index]
            cell.configure(title: "\(song.title) - \(song.artist)", badge: song.actionLabel,
                           detail: "目标：\(song.targetPlatform.title)", added: song.action == .add,
                           expanded: nil, child: true, theme: theme)
        } else {
            cell.configure(title: group.title, badge: group.badgeText,
                           detail: "目标：\(group.targetPlatform.title) · \(group.summaryText)",
                           added: group.action == .createPlaylist || group.action == .subscribeNetwork,
                           expanded: group.songs.isEmpty ? nil : expanded.contains(row.group), child: false, theme: theme)
        }
    }

    private func toggle(_ row: Row) {
        let songs = preview.groups[row.group].songs
        guard row.song == nil, !songs.isEmpty else { return }
        let children = songs.indices.map { Row(group: row.group, song: $0) }
        var snapshot = source.snapshot()
        if expanded.remove(row.group) != nil {
            snapshot.deleteItems(children)
        } else {
            expanded.insert(row.group)
            snapshot.insertItems(children, afterItem: row)
        }
        snapshot.reconfigureItems([row])
        source.apply(snapshot, animatingDifferences: false)
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: false)
        if let row = source.itemIdentifier(for: indexPath) { toggle(row) }
    }

    func summary(maxItems: Int) -> DebugJSONValue {
        let groups = preview.groups.indices.prefix(maxItems).map { index -> DebugJSONValue in
            let group = preview.groups[index]
            return .object(["index": .int(index), "title": .string(group.title), "action": .string(group.badgeText),
                            "target": .string(group.targetPlatform.rawValue), "count": .int(group.songs.count),
                            "expanded": .bool(expanded.contains(index))])
        }
        return .object(["mode": .string(preview.mode.rawValue), "platform": .string(preview.platform.rawValue),
                        "kind": .string(preview.kind.rawValue), "warning": .string(preview.warningText),
                        "groupCount": .int(preview.groups.count), "groups": .array(groups)])
    }

    override var debugDialogMessage: String? { preview.warningText }

    override func debugDialogActions() -> [DebugDialogActionDescriptor] {
        var actions = super.debugDialogActions()
        for row in source.snapshot().itemIdentifiers {
            let group = preview.groups[row.group]
            if let index = row.song {
                let song = group.songs[index]
                actions.append(.init(index: actions.count, label: "\(song.actionLabel) · \(song.title) - \(song.artist) · 目标：\(song.targetPlatform.title)",
                                     kind: "readonly", enabled: false))
            } else {
                actions.append(.init(index: actions.count, label: "\(group.badgeText) · \(group.title) · 目标：\(group.targetPlatform.title) · \(group.summaryText)",
                                     kind: group.songs.isEmpty ? "readonly" : expanded.contains(row.group) ? "collapse" : "expand",
                                     enabled: !group.songs.isEmpty))
            }
        }
        return actions
    }

    override func performDebugDialogAction(_ action: DebugDialogActionDescriptor) throws {
        guard action.enabled else { return }
        if action.index < 2 { try super.performDebugDialogAction(action) }
        else { toggle(source.snapshot().itemIdentifiers[action.index - 2]) }
    }
}

private extension MusicSyncDiffSong {
    var actionLabel: String {
        switch action {
        case .add: return "添加"
        case .remove: return "移出"
        case .deleteWithPlaylist: return "随歌单删除"
        case .clearWithDefaultCollection: return "清空歌曲"
        default: preconditionFailure("Expected song action")
        }
    }
}

@MainActor
private final class SyncDiffCell: UITableViewCell {
    private let arrow = UIImageView()
    private let name = UILabel(), info = UILabel()
    private let badge = SettingsStatusBadge(status: .neutral, text: "", theme: .light)
    private let line = UIStackView()

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        backgroundColor = .clear
        selectionStyle = .none
        arrow.contentMode = .center
        name.font = .preferredFont(forTextStyle: .subheadline)
        info.font = .preferredFont(forTextStyle: .caption1)
        for label in [name, info] {
            label.numberOfLines = 0
            label.adjustsFontForContentSizeCategory = true
        }
        let status = UIStackView(arrangedSubviews: [badge, info])
        status.spacing = 6
        status.alignment = .center
        let text = UIStackView(arrangedSubviews: [name, status])
        text.axis = .vertical
        text.spacing = 4
        line.addArrangedSubview(arrow)
        line.addArrangedSubview(text)
        line.alignment = .center
        line.spacing = 10
        line.isLayoutMarginsRelativeArrangement = true
        line.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(line)
        NSLayoutConstraint.activate([
            arrow.widthAnchor.constraint(equalToConstant: 20),
            line.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            line.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -8),
            line.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 7),
            line.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -7)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(title: String, badge text: String, detail: String, added: Bool, expanded: Bool?, child: Bool, theme: PageTheme) {
        line.directionalLayoutMargins = .init(top: 0, leading: child ? 16 : 0, bottom: 0, trailing: 0)
        arrow.image = expanded.map { $0 ? PageIcon.image(.down, size: 18) : PageIcon.system(.chevronRight, pointSize: 14) }
        arrow.tintColor = UIColor(theme.settings.muted)
        name.text = title
        name.textColor = UIColor(theme.settings.ink)
        info.text = detail
        info.textColor = UIColor(theme.settings.muted)
        badge.update(status: added ? .success : .warning, text: text, theme: theme)
        accessibilityValue = expanded.map { $0 ? "已展开" : "已收起" }
    }
}
#endif
