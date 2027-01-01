#if os(iOS)
import UIKit
import MeowUI
import Combine

@MainActor
public final class FilmSettingsViewController: SettingsListViewController {
    let model: FilmSettingsModel
    public let isServerStandardUser: Bool
    let images: ArtworkImages?

    public override var avoidsKeyboard: Bool { false }

    public init(model: FilmSettingsModel, images: ArtworkImages? = nil, themeProvider: any PageThemeProviding, isServerStandardUser: Bool = false) {
        self.model = model
        self.images = images
        self.isServerStandardUser = isServerStandardUser
        super.init(themeProvider: themeProvider)
        pageTitle = "影视设置"
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        renderMenu()
        observeDistinct(model.$loadError.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.showLoadError() }
    }

    public override func pageDidBecomeVisible() {
        super.pageDidBecomeVisible()
        showLoadError()
    }

    private func renderMenu() {
        let playbackAvailable = model.playback != nil
        let destinations = FilmSettingsDestination.allCases.filter { destination in
            !(isServerStandardUser && destination == .dataSources)
        }
        let rows = destinations.map { destination in
            SettingsListRow(
                id: "film.settings.\(destination.rawValue)",
                title: destination.title,
                accessory: .disclosure,
                enabled: !destination.needsPlayback || playbackAvailable,
                action: { [weak self] in self?.open(destination) }
            )
        }
        applySections([SettingsListSection(id: "film.settings.main", rows: rows)])
    }

    private func open(_ destination: FilmSettingsDestination) {
        if isServerStandardUser && destination == .dataSources { return }
        let page: UIViewController
        switch destination {
        case .search:
            page = FilmRulePageViewController(owner: model.rules, group: .search, themeProvider: themeProvider)
        case .matching:
            page = FilmSmartMatchingViewController(model: model, themeProvider: themeProvider)
        case .cats:
            page = FilmCatSourcesViewController(service: model.sources, initialSnapshot: model.snapshot, themeProvider: themeProvider)
        case .videos:
            page = FilmVideoSourcesViewController(service: model.sources, initialSnapshot: model.snapshot, themeProvider: themeProvider)
        case .dataSources:
            page = FilmDataSourceSettingsViewController(model: model, themeProvider: themeProvider)
        case .pan:
            page = PanAccountsViewController(model: model.pan, themeProvider: themeProvider)
        case .panInterception:
            page = FilmPanInterceptionViewController(model: model, themeProvider: themeProvider)
        case .preferences:
            guard let playback = model.playback else { enqueueError("播放设置暂不可用"); return }
            page = FilmSmartPlaybackSettingsController(owner: playback, images: images, themeProvider: themeProvider)
        case .danmaku:
            page = FilmDanmakuSettingsController(owner: model.player.danmaku, themeProvider: themeProvider)
        case .player:
            page = FilmPlayerSettingsController(owner: model.player, playback: model.playback, themeProvider: themeProvider)
        }
        navigationController?.pushViewController(page, animated: true)
    }

    private func showLoadError() {
        syncErrorSource("load", message: model.loadError)
    }
}

private enum FilmSettingsDestination: String, CaseIterable {
    case search, matching, cats, videos, dataSources, pan, panInterception, preferences, player, danmaku
    var title: String {
        switch self {
        case .search: return "搜索净化设置"
        case .matching: return "智能匹配设置"
        case .cats: return "猫源"
        case .videos: return "视频源"
        case .dataSources: return "刮削设置"
        case .pan: return "网盘账号"
        case .panInterception: return "内置网盘接管"
        case .preferences: return "智能播放设置"
        case .danmaku: return "弹幕设置"
        case .player: return "播放器设置"
        }
    }
    var needsPlayback: Bool {
        switch self {
        case .preferences: return true
        default: return false
        }
    }
}

@MainActor
final class FilmPanInterceptionViewController: SettingsListViewController {
    override var avoidsKeyboard: Bool { false }
    private let model: FilmSettingsModel
    private var saved: [PanProviderID: Bool]? { model.cachedPanInterception }
    private var busy = false

    init(model: FilmSettingsModel, themeProvider: any PageThemeProviding) {
        self.model = model
        super.init(themeProvider: themeProvider)
        pageTitle = "内置网盘接管"
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        table.accessibilityIdentifier = "film.panInterception"
        update()
    }

    override func pageDidBecomeActive() { load() }

    private func load() {
        guard isPageActive, !busy, saved == nil else { return }
        busy = true; update()
        runPageTask(
            key: "load",
            onFinally: { [weak self] in
                guard let self else { return }
                self.busy = false
                self.update()
            }
        ) { [model] in
            let value = try await model.sources.readPanInterception()
            model.cachedPanInterception = value
        }
    }

    private func save(_ provider: PanProviderID, enabled: Bool) {
        guard isPageActive, !busy else { return }
        busy = true; update()
        // An admitted write completes even if navigation pops the page.
        Task { [weak self, model] in
            defer {
                self?.busy = false
                self?.update()
            }
            do {
                let value = try await model.sources.savePanInterception(provider, enabled: enabled)
                model.cachedPanInterception = value
            } catch is CancellationError {
            } catch {
                if let self, self.isPageActive, !FilmPlaybackError.isCancelled(error) {
                    self.enqueueError(error.localizedDescription)
                }
            }
        }
    }

    private func update() {
        let rows = PanProviderID.allCases.map { provider in
            SettingsListRow(
                id: "film.panInterception.\(provider.rawValue)",
                title: provider.title,
                accessory: .toggle(isOn: saved?[provider] ?? true, enabled: saved != nil && !busy) { [weak self] enabled in
                    self?.save(provider, enabled: enabled)
                },
                enabled: saved != nil && !busy
            )
        }
        applySections([SettingsListSection(id: "film.panInterception", rows: rows)])
    }
}

@MainActor
final class FilmSmartMatchingViewController: SettingsListViewController {
    override var avoidsKeyboard: Bool { false }
    private let model: FilmSettingsModel

    init(model: FilmSettingsModel, themeProvider: any PageThemeProviding) {
        self.model = model
        super.init(themeProvider: themeProvider)
        pageTitle = "智能匹配设置"
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        let groups: [(FilmRuleGroup, String)] = [
            (.episodeClean, "剧集列表净化规则"),
            (.episode, "集数匹配规则"),
            (.movie, "电影匹配规则"),
            (.season, "原始标题季度提取"),
        ]
        var rows = groups.map { group, title in
            SettingsListRow(
                id: "film.matching.\(group.rawValue)",
                title: title,
                accessory: .disclosure,
                action: { [weak self] in
                    guard let self else { return }
                    navigationController?.pushViewController(
                        FilmRulePageViewController(owner: model.rules, group: group, themeProvider: themeProvider),
                        animated: true
                    )
                }
            )
        }
        rows.append(SettingsListRow(
            id: "film.matching.siteClean",
            title: "站点净化设置",
            accessory: .disclosure,
            enabled: model.playback != nil,
            action: { [weak self] in
                guard let self, let playback = model.playback else { return }
                navigationController?.pushViewController(
                    FilmSiteCleanSettingsViewController(owner: playback, themeProvider: themeProvider),
                    animated: true
                )
            }
        ))
        applySections([SettingsListSection(id: "film.matching", rows: rows)])
    }
}

@MainActor
final class FilmSmartPlaybackSettingsController: SettingsListViewController {
    override var avoidsKeyboard: Bool { false }
    private let owner: FilmPlaybackSettingsModel
    private let images: ArtworkImages?

    init(owner: FilmPlaybackSettingsModel, images: ArtworkImages? = nil, themeProvider: any PageThemeProviding) {
        self.owner = owner
        self.images = images
        super.init(themeProvider: themeProvider)
        pageTitle = "智能播放设置"
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        applySections([SettingsListSection(id: "film.smartPlayback", rows: [
            SettingsListRow(id: "film.smartPlayback.preferences", title: "偏好设置", accessory: .disclosure, action: { [weak self] in
                guard let self else { return }
                navigationController?.pushViewController(
                    FilmPlaybackPreferencesController(owner: owner, area: .preferences, themeProvider: themeProvider),
                    animated: true
                )
            }),
            SettingsListRow(id: "film.smartPlayback.autoPrepare", title: "自动准备", accessory: .disclosure, action: { [weak self] in
                guard let self else { return }
                navigationController?.pushViewController(
                    FilmPlaybackPreferencesController(owner: owner, area: .autoPrepare, themeProvider: themeProvider),
                    animated: true
                )
            }),
            SettingsListRow(id: "film.smartPlayback.manual", title: "Manual 匹配源管理", accessory: .disclosure, action: { [weak self] in
                guard let self else { return }
                navigationController?.pushViewController(
                    FilmPlaybackLibraryController(owner: owner, area: .manual, images: images, themeProvider: themeProvider),
                    animated: true
                )
            }),
            SettingsListRow(id: "film.smartPlayback.blocks", title: "匹配禁用管理", accessory: .disclosure, action: { [weak self] in
                guard let self else { return }
                navigationController?.pushViewController(
                    FilmPlaybackLibraryController(owner: owner, area: .blocks, images: images, themeProvider: themeProvider),
                    animated: true
                )
            }),
        ])])
    }
}
#endif

#if os(iOS)

#endif
