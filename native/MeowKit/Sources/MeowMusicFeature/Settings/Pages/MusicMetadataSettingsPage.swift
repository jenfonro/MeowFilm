#if os(iOS)
import MeowMusicPlatform
import MeowMusicNativeService
import UIKit
import MeowUI

@MainActor
final class MusicMetadataSettingsViewController: SettingsListViewController {
    let preferences: MusicPreferencesService
    let metadata: MusicMetadataController
    var value: MusicMetadataPreferences?
    private var loaded = false
    private var dirty = false
    override var allowsRowReordering: Bool { true }

    init(preferences: MusicPreferencesService, metadata: MusicMetadataController,
         appearance: MusicAppearancePreferencesStore, themeProvider: any PageThemeProviding) {
        self.preferences = preferences
        self.metadata = metadata
        super.init(themeProvider: themeProvider)
        pageTitle = "歌词／封面设置"
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        value = preferences.cachedMetadataPreferences
        loaded = value != nil
        render()
    }

    override func pageDidBecomeActive() {
        super.pageDidBecomeActive()
        runObservationTask(key: "music.metadata.changes") { [weak self] in
            guard let self else { return }
            for await _ in preferences.changes() {
                guard !Task.isCancelled else { return }
                if isPageVisible {
                    reload()
                } else {
                    dirty = true
                }
            }
        }
    }

    override func pageDidBecomeVisible() {
        super.pageDidBecomeVisible()
        if !loaded || dirty { reload() }
    }

    func reload() {
        dirty = false
        runPageTask { [self] in
            value = try await preferences.metadataPreferences()
            loaded = true
            render()
        }
    }

    func setEnabled(_ platform: MusicPlatformID, _ enabled: Bool) {
        guard let value else { return }
        var next = value.enabledPlatforms
        if enabled { next.insert(platform) }
        else { next.remove(platform) }
        save(.init(ifRevision: value.revision, enabledPlatforms: next))
    }

    func reorder(_ platforms: [MusicPlatformID]) {
        guard let value else { return }
        save(.init(ifRevision: value.revision, platforms: platforms))
    }

    func save(_ change: MusicMetadataPreferencesChange) {
        runPageTask(onFinally: { [weak self] in self?.render() }) { [self] in
            do {
                value = try await preferences.updateMetadataPreferences(change)
                loaded = true
                metadata.reloadPreferences()
            } catch {
                value = try? await preferences.metadataPreferences()
                throw error
            }
        }
    }

    func render() {
        guard isViewLoaded, let value else { return }
        applySections([SettingsListSection(id: "platforms", title: "图片优先级", rows: value.platforms.map { platform in
            SettingsListRow(id: "music.metadata.platform.\(platform.rawValue)", title: platform.title,
                leadingIcon: .asset(platform.settingsLogoName),
                accessory: .toggle(isOn: value.enabledPlatforms.contains(platform), enabled: true) { [weak self] in
                    self?.setEnabled(platform, $0)
                }, canMove: true)
        }), SettingsListSection(id: "lyrics", title: "歌词优先级", rows: value.lyricPriorityOrder.map { item in
            let title = switch item {
            case .karaoke: "逐字"
            case .translation: "翻译"
            case .romanization: "音译"
            case .origin: "原平台"
            }
            return SettingsListRow(id: "music.lyrics." + item.rawValue, title: title, canMove: true)
        })])
    }

    override func didMoveRow(from sourceIndexPath: IndexPath, to destinationIndexPath: IndexPath) {
        guard sourceIndexPath.section == destinationIndexPath.section else { render(); return }
        if sourceIndexPath.section == 1, let value {
            var order = value.lyricPriorityOrder
            let moved = order.remove(at: sourceIndexPath.row)
            order.insert(moved, at: destinationIndexPath.row)
            save(.init(ifRevision: value.revision, lyricPriorityOrder: order))
            return
        }
        guard var platforms = value?.platforms else { return }
        let moved = platforms.remove(at: sourceIndexPath.row)
        platforms.insert(moved, at: destinationIndexPath.row)
        reorder(platforms)
    }
}
#endif
