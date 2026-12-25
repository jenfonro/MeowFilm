#if os(iOS)
import MeowMusicPlatform
import MeowMusicNativeService
import MeowContracts
import UIKit
import Combine
import MeowUI


@MainActor
final class MusicPlaybackSettingsViewController: SettingsListViewController {
    let queue: MusicQueueController
    let preferences: MusicPreferencesService
    private let appearance: MusicAppearancePreferencesStore

    init(queue: MusicQueueController, preferences: MusicPreferencesService, appearance: MusicAppearancePreferencesStore, themeProvider: any PageThemeProviding) {
        self.queue = queue
        self.preferences = preferences
        self.appearance = appearance
        super.init(themeProvider: themeProvider)
        pageTitle = "播放设置"
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        applySections([
            SettingsListSection(id: "main", rows: [
                SettingsListRow(
                    id: "music.playback.quality",
                    title: "音质设置",
                    leadingIcon: .symbol(.musicNoteList),
                    accessory: .disclosure,
                    action: { [weak self] in self?.openQuality(spatial: false) }
                ),
                SettingsListRow(
                    id: "music.playback.spatial",
                    title: "空间／全景音频设置",
                    leadingIcon: .symbol(.speakerWave2Fill),
                    accessory: .disclosure,
                    action: { [weak self] in self?.openQuality(spatial: true) }
                ),
            ])
        ])
    }

    private func openQuality(spatial: Bool) {
        let controller = MusicQualitySettingsViewController(queue: queue, preferences: preferences, spatial: spatial, appearance: appearance, themeProvider: themeProvider)
        controller.noticeHost = noticeHost
        navigationController?.pushViewController(controller, animated: true)
    }
}

@MainActor
final class MusicQualitySettingsViewController: SettingsListViewController {
    let queue: MusicQueueController
    let preferences: MusicPreferencesService
    let spatial: Bool

    override var allowsRowReordering: Bool { true }

    init(queue: MusicQueueController, preferences: MusicPreferencesService, spatial: Bool, appearance: MusicAppearancePreferencesStore, themeProvider: any PageThemeProviding) {
        self.queue = queue
        self.preferences = preferences
        self.spatial = spatial
        super.init(themeProvider: themeProvider)
        pageTitle = spatial ? "空间／全景音频设置" : "音质设置"
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        observeDistinct(queue.$preferences.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }
        render()
    }

    var value: MusicPlaybackPreferences { queue.preferences }
    func order() -> [String] { spatial ? value.spatialOrder : value.qualityOrder }
    func enabled(_ id: String) -> Bool { (spatial ? value.spatialEnabled : value.qualityEnabled).contains(id) }
    func setEnabled(_ id: String, _ enabled: Bool) {
        var values = spatial ? value.spatialEnabled : value.qualityEnabled
        if enabled { values.append(id) } else { values.removeAll { $0 == id } }
        save(spatial ? .init(ifRevision: value.revision, spatialEnabled: values)
                     : .init(ifRevision: value.revision, qualityEnabled: values))
    }
    func save(_ change: MusicSettingsChange) {
        runPageTask(onFinally: { [weak self] in self?.render() }) { [self] in
            do {
                _ = try await preferences.updatePlaybackPreferences(change)
                try await queue.refresh()
            } catch {
                _ = try? await queue.refresh()
                throw error
            }
        }
    }

    private func render() {
        guard isViewLoaded else { return }
        let interactive = isPageActive
        var sections: [SettingsListSection] = []
        if !spatial {
            let menu = PageMenu(items: (["auto"] + MusicQualityPolicy.qualities).map { quality in
                PageMenuItem(
                    title: MusicQualityLabel.name(quality),
                    id: quality,
                    isSelected: value.requestQuality == quality
                ) { [weak self] in
                    guard let self else { return }
                    save(.init(ifRevision: value.revision, requestQuality: quality))
                }
            })
            sections.append(SettingsListSection(id: "request", rows: [
                SettingsListRow(
                    id: "music.settings.quality.request",
                    title: "请求音质",
                    accessory: .menu(title: MusicQualityLabel.name(value.requestQuality), menu: menu, enabled: interactive),
                    enabled: interactive
                )
            ]))
        }
        let order = order()
        let rows = order.map { id -> SettingsListRow in
            let name = MusicQualityLabel.name(id)
            let symbol = MusicQualityLabel.symbol(id)
            let detail = (!symbol.isEmpty && symbol != name) ? symbol : nil
            let toggleEnabled = interactive
            return SettingsListRow(
                id: "music.settings." + (spatial ? "spatial." : "quality.") + id,
                title: name,
                detail: detail,
                accessory: .toggle(
                    isOn: enabled(id),
                    enabled: toggleEnabled,
                    onChange: { [weak self] value in self?.setEnabled(id, value) }
                ),
                enabled: interactive,
                canMove: interactive
            )
        }
        sections.append(SettingsListSection(
            id: "priority",
            title: spatial ? "空间／全景音频优先级" : "音质优先级",
            rows: rows
        ))
        applySections(sections)
    }

    override func didMoveRow(from sourceIndexPath: IndexPath, to destinationIndexPath: IndexPath) {
        let expectedSection = spatial ? 0 : 1
        guard sourceIndexPath.section == expectedSection,
              destinationIndexPath.section == expectedSection else { return }
        var values = order()
        guard values.indices.contains(sourceIndexPath.row),
              values.indices.contains(destinationIndexPath.row) else { return }
        let moved = values.remove(at: sourceIndexPath.row)
        values.insert(moved, at: destinationIndexPath.row)
        save(spatial ? .init(ifRevision: value.revision, spatialOrder: values)
                     : .init(ifRevision: value.revision, qualityOrder: values))
    }
}
#endif
