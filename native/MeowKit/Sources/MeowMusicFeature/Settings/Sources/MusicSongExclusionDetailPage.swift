#if os(iOS)
import UIKit
import MeowMusicPlatform
import MeowMusicNativeService
import MeowUI

@MainActor
final class MusicSongExclusionDetailViewController: SettingsListViewController {
    private final class Header: UIView, PageThemeable {
        private let art: MusicArtworkView
        private let title = UILabel()
        private let detail = UILabel()
        init(images: MusicArtworkImages) {
            art = MusicArtworkView(size: 64, images: images)
            super.init(frame: .zero)
            title.font = .systemFont(ofSize: 18, weight: .regular); detail.font = .systemFont(ofSize: 13, weight: .regular)
            let labels = UIStackView(arrangedSubviews: [title, detail]); labels.axis = .vertical; labels.spacing = 5
            [art, labels].forEach { $0.translatesAutoresizingMaskIntoConstraints = false; addSubview($0) }
            NSLayoutConstraint.activate([art.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16), art.centerYAnchor.constraint(equalTo: centerYAnchor), labels.leadingAnchor.constraint(equalTo: art.trailingAnchor, constant: 14), labels.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16), labels.centerYAnchor.constraint(equalTo: centerYAnchor), heightAnchor.constraint(greaterThanOrEqualToConstant: 92)])
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        func configure(song: MusicSong?, title: String, artist: String, count: Int) {
            self.title.text = title; detail.text = "\(artist) · 已禁用 \(count) 个源"
            if let song { art.load(song) }
        }
        func applyTheme(_ theme: PageTheme) { title.textColor = .label; detail.textColor = .secondaryLabel; art.applyTheme(theme) }
        func visible(_ value: Bool) { art.setListVisible(value) }
    }

    private let model: MusicFeature
    private let songID: String
    private var rows: [MusicSourceExclusion] = []
    private var song: MusicSong?
    private var header: Header!
    private var scriptNames: [String: String] = [:]

    init(model: MusicFeature, songID: String, themeProvider: any PageThemeProviding) {
        self.model = model; self.songID = songID
        super.init(themeProvider: themeProvider)
        pageTitle = "歌曲错源"
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        pageHeader.setTrailing([PageHeaderTextButton(title: "添加") { [weak self] in self?.add() }])
        header = Header(images: model.artworkImages)
    }

    override func pageDidBecomeVisible() { super.pageDidBecomeVisible(); load(); header?.visible(true) }
    override func pageDidBecomeInactive() { super.pageDidBecomeInactive(); header?.visible(false) }

    private func load() {
        runPageTask(key: "music.exclusion.detail") { [weak self] in
            guard let self else { return }
            let exclusions = try await model.services.exclusions.sourceExclusions()
            rows = exclusions.filter { $0.songID == self.songID }
            scriptNames = Dictionary(uniqueKeysWithValues: (try await model.services.scripts.scriptSources()).map { ($0.id, $0.name) })
            song = try await model.services.songs.readSongs([songID])[songID]
            if rows.isEmpty { navigationController?.popViewController(animated: true); return }
            render()
        }
    }

    private func render() {
        let title = song?.title ?? rows.first?.title ?? "歌曲"
        let artist = song?.artistText ?? rows.first?.artist ?? ""
        header.configure(song: song, title: title, artist: artist, count: rows.count)
        header.applyTheme(theme)
        let summary = SettingsListRow(id: "music.exclusion.detail.summary", embeddedContent: header, enabled: false)
        let items = rows.map { row in
            let platform = MusicPlatformID(rawValue: row.platform)?.title ?? row.platform
            let source = row.provider.hasPrefix("official:") ? "官方音源" : scriptNames[row.provider] ?? row.providerName.nonEmpty ?? "已移除脚本源"
            let scope = row.sourceKey == nil ? "全部录音" : "单个录音"
            return SettingsListRow(id: "music.exclusion.\(row.id)", title: "\(source) · \(platform)", detail: scope,
                accessory: .action(title: "恢复", enabled: true) { [weak self] in self?.restore(row.id) })
        }
        applySections([
            SettingsListSection(id: "song", rows: [summary]),
            SettingsListSection(id: "sources", rows: items.isEmpty ? [SettingsListRow(id: "empty", title: "暂无错源", enabled: false)] : items),
            SettingsListSection(id: "actions", rows: rows.isEmpty ? [] : [SettingsListRow(id: "restore-all", title: "恢复该歌曲全部错源", destructive: true, enabled: true, action: { [weak self] in self?.restoreAll() })]),
        ])
    }

    var debugSongID: String { songID }
    var debugSongTitle: String { song?.title ?? rows.first?.title ?? "" }
    var debugRows: [(id: String, label: String, scope: String)] {
        rows.map { row in
            let name = row.provider.hasPrefix("official:") ? "官方音源" : scriptNames[row.provider] ?? row.providerName.nonEmpty ?? "已移除脚本源"
            let platform = MusicPlatformID(rawValue: row.platform)?.title ?? row.platform
            return (row.id, "\(name) · \(platform)", row.sourceKey == nil ? "全部录音" : "单个录音")
        }
    }
    func debugRestore(_ id: String) async throws { try await model.services.exclusions.restoreSourceExclusion(id: id); rows.removeAll { $0.id == id }; if rows.isEmpty { navigationController?.popViewController(animated: false) } else { render() } }
    func debugRestoreAll() async throws { try await model.services.exclusions.restoreSongExclusions(songID: songID); rows.removeAll(); navigationController?.popViewController(animated: false) }
    func debugAdd() { add() }

    private func add() {
        let selected = song ?? MusicSong(songID: songID, title: rows.first?.title ?? "", artists: [rows.first?.artist ?? ""])
        navigationController?.pushViewController(MusicExclusionAddViewController(model: model, preselectedSong: selected, themeProvider: themeProvider), animated: true)
    }

    private func restore(_ id: String) {
        runPageTask(key: "music.exclusion.restore") { [weak self] in
            guard let self else { return }
            try await model.services.exclusions.restoreSourceExclusion(id: id)
            rows.removeAll { $0.id == id }
            if rows.isEmpty { navigationController?.popViewController(animated: true) } else { render() }
        }
    }

    private func restoreAll() {
        presentPageConfirmation(title: "恢复该歌曲全部错源", confirmTitle: "恢复", destructive: true) { [weak self] in
            guard let self else { return }
            runPageTask(key: "music.exclusion.restore-all") { [weak self] in
                guard let self else { return }
                try await model.services.exclusions.restoreSongExclusions(songID: songID)
                rows.removeAll()
                navigationController?.popViewController(animated: true)
            }
        }
    }
}
#endif

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
