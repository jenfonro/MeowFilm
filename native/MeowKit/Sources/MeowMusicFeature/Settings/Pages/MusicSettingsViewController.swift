#if os(iOS)
import MeowMusicPlatform
import MeowMusicNativeService
import MeowContracts
import UIKit
import Combine
import MeowUI

enum MusicSettingsDestination: CaseIterable, Hashable {
    case aggregation, sources, exclusions, search, playback, metadata

    private var labels: (title: String, symbol: String, id: String) {
        switch self {
        case .aggregation: ("平台账号", "person.crop.circle", "music.settings.aggregation")
        case .sources: ("音源管理", "music.note.list", "music.settings.sources")
        case .exclusions: ("错源管理", "speaker.slash", "music.settings.exclusions")
        case .search: ("搜索设置", "magnifyingglass", "settings.search")
        case .playback: ("播放设置", "play.circle", "music.settings.playback")
        case .metadata: ("歌词／封面设置", "text.alignleft", "music.settings.metadata")
        }
    }
    var title: String { labels.title }
    var symbol: String { labels.symbol }
    var accessibilityIdentifier: String { labels.id }
}

extension MusicPlatformID {
    var settingsLogoName: String? {
        switch self {
        case .netease: return "MusicPlatformNetease"
        case .qq: return "MusicPlatformQQ"
        case .kugou: return "MusicPlatformKugou"
        case .kuwo: return "MusicPlatformKuwo"
        case .migu: return "MusicPlatformMigu"
        }
    }
}

extension MusicAccountPlatform {
    var settingsLogoName: String? { MusicPlatformID(accountPlatform: self).settingsLogoName }
}


@MainActor
public final class MusicSettingsViewController: SettingsListViewController {
    let model: MusicFeature
    let appearance: MusicAppearancePreferencesStore
    let tempRoot: URL
    weak var router: (any MusicUIRouting)?
    var selection: MusicHomeSourceSelection?
    private var loaded = false
    private var dirty = false

    public init(
        model: MusicFeature,
        appearance: MusicAppearancePreferencesStore, themeProvider: any PageThemeProviding,
        tempRoot: URL, noticeHost: (any PageNoticeHost)? = nil,
        router: any MusicUIRouting
    ) {
        self.model = model
        self.appearance = appearance
        self.tempRoot = tempRoot
        self.router = router
        super.init(themeProvider: themeProvider)
        self.noticeHost = noticeHost
        pageTitle = "音乐设置"
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        selection = model.services.preferences.cachedHomeSourceSelection
        loaded = selection != nil
        table.accessibilityIdentifier = "music.settings.list"
        observeDistinct(appearance.$preferences.map(\.lockLyric).dropFirst().eraseToAnyPublisher(), immediateOnMain: false, whenVisible: true) { [weak self] _ in
            self?.render()
        }
        render()
    }

    public override func pageDidBecomeActive() {
        super.pageDidBecomeActive()
        runObservationTask(key: "music.settings.changes") { [weak self] in
            guard let self else { return }
            for await _ in model.services.preferences.changes() {
                guard !Task.isCancelled else { return }
                if isPageVisible {
                    loadHomeSource()
                } else {
                    dirty = true
                }
            }
        }
    }

    public override func pageDidBecomeVisible() {
        super.pageDidBecomeVisible()
        guard !loaded || dirty else { return }
        loadHomeSource()
    }

    private func loadHomeSource() {
        dirty = false
        runPageTask { [self] in
            selection = try await model.services.preferences.homeSourceSelection()
            loaded = true
            render()
        }
    }

    func selectHomeSource(_ platform: MusicPlatformID) {
        guard isPageVisible else { return }
        runPageTask(onFinally: { [weak self] in self?.render() }) { [self] in
            do { try await applyHomeSource(platform) }
            catch {
                selection = try? await model.services.preferences.homeSourceSelection()
                throw error
            }
        }
    }

    func applyHomeSource(_ platform: MusicPlatformID) async throws {
        if selection == nil { selection = try await model.services.preferences.homeSourceSelection() }
        guard let current = selection else { return }
        selection = try await model.services.preferences.selectHomeSource(platform, ifRevision: current.revision)
        loaded = true
        render()
    }

    private func render() {
        guard isViewLoaded else { return }
        var mainRows: [SettingsListRow] = MusicSettingsDestination.allCases.map { destination in
            SettingsListRow(id: destination.accessibilityIdentifier, title: destination.title,
                leadingIcon: .symbol(PageIcon.SystemSymbol(rawValue: destination.symbol) ?? .musicNoteList), accessory: .disclosure,
                action: { [weak self] in self?.open(destination) })
        }

        if let catalogSource = selection, !catalogSource.available.isEmpty {
            let menu = PageMenu(items: catalogSource.available.map { platform in
                PageMenuItem(title: platform.title, id: platform.rawValue, isSelected: platform == catalogSource.selected) {
                    [weak self] in self?.selectHomeSource(platform)
                }
            })
            mainRows.append(SettingsListRow(
                id: "music.settings.catalogSource",
                title: "数据源",
                leadingIcon: .symbol(.musicNoteList),
                accessory: .menu(title: catalogSource.selected.title, menu: menu),
            ))
        }

        let lyricRow = SettingsListRow(
            id: "music.settings.lockLyric",
            title: "锁屏歌词",
            accessory: .toggle(isOn: appearance.preferences.lockLyric, enabled: true) { [weak self] value in
                guard let self else { return }
                let appearance = self.appearance
                Task { [self] in
                    if !(await appearance.set(\.lockLyric, value)) {
                        self.render()
                        if let message = appearance.persistenceError {
                            if self.isPageVisible { self.enqueueError(message) }
                            else { self.noticeHost?.enqueueNotice(.init(key: "music.settings.lockLyric", text: message, persistent: true)) }
                        }
                    } else { self.noticeHost?.clearNotice(key: "music.settings.lockLyric") }
                }
            }
        )

        applySections([
            SettingsListSection(id: "main", rows: mainRows),
            SettingsListSection(id: "lyric", title: "歌词", rows: [lyricRow]),
        ])
    }

    func open(_ destination: MusicSettingsDestination, animated: Bool = true) {
        let controller: UIViewController
        switch destination {
        case .aggregation:
            controller = MusicAccountsViewController(model: model, appearance: appearance, themeProvider: themeProvider, tempRoot: tempRoot, router: router)
        case .sources:
            controller = MusicSourceManagementViewController(services: model.services, queue: model.queue, accounts: model.accounts, appearance: appearance, themeProvider: themeProvider)
        case .exclusions:
            controller = MusicSourceExclusionsViewController(exclusions: model.services.exclusions, queue: model.queue, scripts: model.services.scripts, appearance: appearance, themeProvider: themeProvider)
        case .search:
            controller = MusicSearchSettingsViewController(themeProvider: themeProvider, store: model.searchPreferences)
        case .playback:
            controller = MusicPlaybackSettingsViewController(queue: model.queue, preferences: model.services.preferences, appearance: appearance, themeProvider: themeProvider)
        case .metadata:
            controller = MusicMetadataSettingsViewController(preferences: model.services.preferences, metadata: model.metadata, appearance: appearance, themeProvider: themeProvider)
        }
        (controller as? PageViewController)?.noticeHost = noticeHost
        navigationController?.pushViewController(controller, animated: animated)
    }
}
#endif
