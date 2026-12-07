#if os(iOS)
import MeowMusicPlatform
import MeowMusicNativeService
import MeowContracts
import UIKit
import Combine
import MeowUI

struct MusicHomeSourceSettingsProjection: Equatable { let selection: MusicHomeSourceSelection?; let saving: Bool }

@MainActor
public final class MusicSettingsViewController: SettingsListViewController {
    let model: MusicViewModel
    let appearance: MusicAppearancePreferencesStore
    let tempRoot: URL
    weak var router: (any MusicUIRouting)?
    let sourceSettings: MusicHomeSourceSettingsModel

    public init(
        model: MusicViewModel,
        appearance: MusicAppearancePreferencesStore, themeProvider: any PageThemeProviding,
        tempRoot: URL, noticeHost: (any PageNoticeHost)? = nil,
        router: any MusicUIRouting
    ) {
        self.model = model
        self.appearance = appearance
        self.tempRoot = tempRoot
        self.router = router
        sourceSettings = MusicHomeSourceSettingsModel(model: model)
        super.init(themeProvider: themeProvider)
        self.noticeHost = noticeHost
        sourceSettings.noticeHost = noticeHost
        pageTitle = "音乐设置"
        sourceSettings.onError = { [weak self] in self?.enqueueError($0) }
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        table.accessibilityIdentifier = "music.settings.list"
        observeDistinct(appearance.$preferences.map(\.lockLyric).dropFirst().eraseToAnyPublisher(), immediateOnMain: false, whenVisible: true) { [weak self] _ in
            self?.render()
        }
        observeDistinct(sourceSettings.$selection.combineLatest(sourceSettings.$isSaving).map { MusicHomeSourceSettingsProjection(selection: $0, saving: $1) }.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }
        render()
    }

    public override func pageDidBecomeVisible() {
        super.pageDidBecomeVisible()
        sourceSettings.activate()
    }

    public override func pageDidBecomeHidden() {
        super.pageDidBecomeHidden()
        sourceSettings.deactivate()
    }

    public override func pageDidBecomeInactive() {
        super.pageDidBecomeInactive()
        sourceSettings.deactivate()
    }

    private func render() {
        guard isViewLoaded else { return }
        var mainRows: [SettingsListRow] = MusicSettingsDestination.allCases.map { destination in
            SettingsListRow(
                id: destination.accessibilityIdentifier,
                title: destination.title,
                leadingIcon: .symbol(destination.symbol),
                accessory: .disclosure,
                action: { [weak self] in self?.open(destination) }
            )
        }

        if let catalogSource = sourceSettings.selection, !catalogSource.available.isEmpty {
            let menu = UIMenu(options: .singleSelection, children: catalogSource.available.map { platform in
                UIAction(
                    title: platform.title,
                    state: platform == catalogSource.selected ? .on : .off
                ) { [weak self] _ in
                    self?.sourceSettings.select(platform)
                }
            })
            mainRows.append(SettingsListRow(
                id: "music.settings.catalogSource",
                title: "数据源",
                leadingIcon: .symbol("music.note.house"),
                accessory: .menu(title: catalogSource.selected.title, menu: menu, enabled: !sourceSettings.isSaving),
                enabled: !sourceSettings.isSaving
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
            controller = MusicSourceManagementViewController(model: model, appearance: appearance, themeProvider: themeProvider)
        case .exclusions:
            controller = MusicSourceExclusionsViewController(model: model, appearance: appearance, themeProvider: themeProvider)
        case .search:
            controller = MusicSearchSettingsViewController(appearance: appearance, themeProvider: themeProvider, store: model.searchPreferences)
        case .playback:
            controller = MusicPlaybackSettingsViewController(model: model, appearance: appearance, themeProvider: themeProvider)
        case .metadata:
            controller = MusicMetadataSettingsViewController(model: model, appearance: appearance, themeProvider: themeProvider)
        }
        (controller as? PageViewController)?.noticeHost = noticeHost
        navigationController?.pushViewController(controller, animated: animated)
    }
}
#endif
