#if os(iOS)
import MeowMusicPlatform
import MeowMusicNativeService
import MeowContracts
import UIKit
import Combine
import MeowUI

@MainActor
final class MusicSourceExclusionsViewController: SettingsListViewController {
    let exclusions: MusicExclusionService
    let queue: MusicQueueController
    let scriptService: NativeMusicScriptService
    var rows: [MusicSourceExclusion] = []
    var scripts: [MusicScriptSourceItem] = []
    var songs: [MusicSong] = []
    var song = ""
    var provider = "official:"
    var platform = MusicPlatformID.netease
    var busy = false
    private var loaded = false
    private var dirty = false

    init(exclusions: MusicExclusionService, queue: MusicQueueController, scripts: NativeMusicScriptService,
         appearance: MusicAppearancePreferencesStore, themeProvider: any PageThemeProviding) {
        self.exclusions = exclusions
        self.queue = queue
        scriptService = scripts
        super.init(themeProvider: themeProvider)
        pageTitle = "错源管理"
    }

    override func pageDidBecomeVisible() {
        super.pageDidBecomeVisible()
        if !loaded || dirty {
            dirty = false
            perform { try await self.reload() }
        }
    }

    override func pageDidBecomeActive() {
        super.pageDidBecomeActive()
        runObservationTask(key: "music.exclusions.changes") { [weak self] in
            guard let self else { return }
            for await _ in exclusions.changes() {
                if isPageVisible {
                    if busy { dirty = true }
                    else { perform { try await self.reload() } }
                }
                else { dirty = true }
            }
        }
    }

    func reload() async throws {
        rows = try await exclusions.sourceExclusions()
        scripts = try await scriptService.scriptSources()
        songs = queue.entries.map { queue.song(for: $0) }
        loaded = true
        dirty = false
        if !queue.entries.contains(where: { $0.songID == song }) { song = queue.current?.songID ?? queue.entries.first?.songID ?? "" }
        render()
    }

    func perform(_ work: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        render()
        runPageTask(onFinally: { [weak self] in
            guard let self else { return }
            self.busy = false
            if self.dirty, self.isPageVisible {
                self.dirty = false
                self.perform { try await self.reload() }
            }
            self.render()
        }) { try await work() }
    }

    func add() {
        let id = song, provider = provider, platform = platform.rawValue
        perform {
            try await self.exclusions.excludeSource(songID: id, provider: provider, platform: platform)
        }
    }

    func restore(_ id: String) {
        perform {
            try await self.exclusions.restoreSourceExclusion(id: id)
        }
    }

    private func render() {
        guard isViewLoaded else { return }
        let interactive = !busy

        let selectedSongTitle = songs.first { $0.songID == song }.map(songTitle) ?? "无"
        let songMenu = UIMenu(options: .singleSelection, children: songs.map { entry in
            UIAction(
                title: songTitle(entry),
                state: song == entry.songID ? .on : .off
            ) { [weak self] _ in
                self?.song = entry.songID
                self?.render()
            }
        })

        let selectedProviderTitle = provider == "official:"
            ? "官方音源"
            : scripts.first { $0.id == provider }?.name ?? ""
        var providerActions: [UIMenuElement] = [
            UIAction(title: "官方音源", state: provider == "official:" ? .on : .off) { [weak self] _ in
                self?.provider = "official:"
                self?.render()
            }
        ]
        providerActions += scripts.map { item in
            UIAction(title: item.name, state: provider == item.id ? .on : .off) { [weak self] _ in
                self?.provider = item.id
                self?.render()
            }
        }
        let providerMenu = UIMenu(options: .singleSelection, children: providerActions)

        let selectedPlatformTitle = platform.title
        let platformMenu = UIMenu(options: .singleSelection, children: MusicPlatformID.allCases.map { p in
            UIAction(title: p.title, state: platform == p ? .on : .off) { [weak self] _ in
                self?.platform = p
                self?.render()
            }
        })

        let addRows = [
            SettingsListRow(id: "music.exclusions.song", title: "歌曲",
                accessory: .menu(title: selectedSongTitle, menu: songMenu, enabled: interactive && !songs.isEmpty)),
            SettingsListRow(id: "music.exclusions.provider", title: "音源",
                accessory: .menu(title: selectedProviderTitle, menu: providerMenu, enabled: interactive)),
            SettingsListRow(id: "music.exclusions.platform", title: "平台",
                accessory: .menu(title: selectedPlatformTitle, menu: platformMenu, enabled: interactive)),
            SettingsListRow(id: "music.exclusions.add", title: "添加", enabled: interactive && !song.isEmpty,
                action: { [weak self] in self?.add() })
        ]

        let exclusionRows = rows.isEmpty ? [SettingsListRow(id: "music.exclusions.empty", title: "暂无错源", enabled: false)]
            : rows.map { row in
                SettingsListRow(id: "music.exclusions.row.\(row.id)", title: row.title + " — " + row.artist,
                    detail: exclusionLabel(row), accessory: .action(title: "恢复", enabled: interactive) { [weak self] in
                        self?.restore(row.id)
                    }, enabled: interactive)
            }

        applySections([
            SettingsListSection(id: "add", title: "添加错源", rows: addRows),
            SettingsListSection(id: "existing", title: "已排除", rows: exclusionRows),
        ])
    }

    private func songTitle(_ song: MusicSong) -> String {
        song.title + " — " + song.artistText
    }

    private func exclusionLabel(_ row: MusicSourceExclusion) -> String {
        let platform = MusicPlatformID(rawValue: row.platform)?.title ?? row.platform
        switch row.sourceKey {
        case nil: return providerName(row) + " · " + platform + " · 全部录音"
        case .some:
            let name = row.provider.isEmpty ? platform : providerName(row) + " · " + platform
            return name + " · 单录音"
        }
    }

    private func providerName(_ row: MusicSourceExclusion) -> String {
        row.provider.hasPrefix("official:") ? "官方音源" : scripts.first { $0.id == row.provider }?.name ?? row.provider
    }
}
#endif
