import UIKit
import Combine
import MeowDebug
import MeowUI
import MeowFilmFeature

@MainActor
final class MeowfilmCacheManagementViewController: SettingsListViewController {
    private let assembly: MeowfilmAssembly

    override var avoidsKeyboard: Bool { false }

    init(assembly: MeowfilmAssembly, themeProvider: any PageThemeProviding) {
        self.assembly = assembly
        super.init(themeProvider: themeProvider)
        pageTitle = "缓存管理"
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        observeDistinct(
            assembly.cachePreferences.$imageCacheLimitMb.dropFirst().eraseToAnyPublisher(),
            immediateOnMain: false,
            whenVisible: true
        ) { [weak self] _ in
            self?.render()
        }
        if let filmPlayback = assembly.filmSettings?.playback {
            observeDistinct(
                filmPlayback.$busy.dropFirst().eraseToAnyPublisher(),
                immediateOnMain: false,
                whenVisible: true
            ) { [weak self] _ in
                self?.render()
            }
        }
        render()
    }

    private func render() {
        let busy = hasActivePageTask(key: "cache")
        let currentLimit = assembly.cachePreferences.imageCacheLimitMb
        var options = AppCachePreferencesStore.presetMegabytes
        if currentLimit > 0, !options.contains(currentLimit) {
            options.append(currentLimit)
        }
        let actions = options.map { mb in
            UIAction(
                title: AppCachePreferencesStore.displayTitle(for: mb),
                state: mb == currentLimit ? .on : .off
            ) { [weak self] _ in
                self?.saveImageCacheLimitMb(mb)
            }
        }
        let imageMenu = UIMenu(options: .singleSelection, children: actions)

        var sections: [SettingsListSection] = [
            SettingsListSection(
                id: "image.cache",
                title: "图片缓存",
                rows: [
                    SettingsListRow(
                        id: "settings.cache.imageLimit",
                        title: "图片缓存上限",
                        accessory: .menu(
                            title: AppCachePreferencesStore.displayTitle(for: currentLimit),
                            menu: imageMenu,
                            enabled: !busy
                        ),
                        enabled: !busy
                    ),
                    SettingsListRow(
                        id: "settings.cache.clearImages",
                        title: "清空图片缓存",
                        enabled: !busy,
                        action: { [weak self] in self?.confirmClearImageCaches() }
                    )
                ]
            ),
            SettingsListSection(
                id: "music.cache",
                title: "播放缓存",
                rows: [
                    SettingsListRow(
                        id: "settings.cache.clearMusic",
                        title: "清空播放缓存",
                        enabled: !busy && assembly.resources != nil,
                        action: { [weak self] in self?.confirmClearMusicCaches() }
                    )
                ]
            )
        ]

        if let filmPlayback = assembly.filmSettings?.playback {
            let filmBusy = busy || filmPlayback.busy
            let filmRows = FilmMetadataCacheScope.allCases.map { scope in
                SettingsListRow(
                    id: "settings.cache." + scope.rawValue,
                    title: scope.title,
                    enabled: !filmBusy,
                    action: { [weak self] in self?.clearFilmMetadataCache(scope, owner: filmPlayback) }
                )
            }
            sections.append(SettingsListSection(id: "film.cache.metadata", title: "影视数据缓存", rows: filmRows))
        }

        applySections(sections)
    }

    private func saveImageCacheLimitMb(_ mb: Int) {
        guard !hasActivePageTask(key: "cache") else { return }
        let assembly = self.assembly
        runPageTask(
            key: "cache",
            retry: { [weak self] in self?.saveImageCacheLimitMb(mb) },
            onFinally: { [weak self] in self?.render() }
        ) { [weak self] in
            try await assembly.cachePreferences.saveImageCacheLimitMb(mb)
            self?.render()
        }
        render()
    }

    private func confirmClearImageCaches() {
        presentPageAlert(
            title: "清空图片缓存",
            message: nil,
            actions: [
                PageAlertAction(title: "取消", style: .cancel),
                PageAlertAction(title: "清空", style: .destructive) { [weak self] in
                    self?.clearImageCaches()
                }
            ]
        )
    }

    private func clearImageCaches() {
        guard !hasActivePageTask(key: "cache") else { return }
        let assembly = self.assembly
        runPageTask(
            key: "cache",
            retry: { [weak self] in self?.clearImageCaches() },
            onFinally: { [weak self] in self?.render() }
        ) { [weak self] in
            try await assembly.clearAllImageCaches()
            self?.enqueueNotice(title: "已清空图片缓存")
        }
        render()
    }

    private func confirmClearMusicCaches() {
        presentPageAlert(
            title: "清空播放缓存",
            message: nil,
            actions: [
                PageAlertAction(title: "取消", style: .cancel),
                PageAlertAction(title: "清空", style: .destructive) { [weak self] in
                    self?.clearMusicCaches()
                }
            ]
        )
    }

    private func clearMusicCaches() {
        guard !hasActivePageTask(key: "cache") else { return }
        let assembly = self.assembly
        runPageTask(
            key: "cache",
            retry: { [weak self] in self?.clearMusicCaches() },
            onFinally: { [weak self] in self?.render() }
        ) { [weak self] in
            try await assembly.clearAllMusicCaches()
            self?.enqueueNotice(title: "已清空播放缓存")
        }
        render()
    }

    private func clearFilmMetadataCache(_ scope: FilmMetadataCacheScope, owner: FilmPlaybackSettingsModel) {
        guard !owner.busy, !hasActivePageTask(key: "cache") else { return }
        runPageTask(
            key: "cache",
            retry: { [weak self] in self?.clearFilmMetadataCache(scope, owner: owner) },
            onFinally: { [weak self] in self?.render() }
        ) { [weak self] in
            try await owner.clearMetadataCache(scope)
            self?.enqueueNotice(title: "缓存已清空")
        }
        render()
    }
}

extension MeowfilmCacheManagementViewController: DebugPageInspectable, DebugPageActionable {
    var debugPageStatus: DebugPageStatus {
        DebugPageStatus(
            target: "settings.cache",
            moduleId: "settings",
            route: "settings/cache",
            title: pageTitle ?? "缓存管理",
            isBusy: hasActivePageTask(key: "cache") || (assembly.filmSettings?.playback?.busy == true),
            settingsDomain: "general",
            settingsSection: "cache"
        )
    }

    func debugContent(maxItems: Int, includeRaw: Bool) -> DebugContentSnapshot {
        let imageItems: [DebugContentItem] = [
            DebugContentItem(
                index: 0,
                id: "settings.cache.imageLimit",
                kind: "setting",
                title: "图片缓存上限",
                subtitle: AppCachePreferencesStore.displayTitle(for: assembly.cachePreferences.imageCacheLimitMb),
                actions: ["open"]
            ),
            DebugContentItem(
                index: 1,
                id: "settings.cache.clearImages",
                kind: "action",
                title: "清空图片缓存",
                actions: ["open"]
            )
        ]
        let musicItems: [DebugContentItem] = [
            DebugContentItem(
                index: 0,
                id: "settings.cache.clearMusic",
                kind: "action",
                title: "清空播放缓存",
                actions: ["open"]
            )
        ]
        var sections: [DebugContentSection] = [
            DebugContentSection(
                index: 0,
                id: "image.cache",
                title: "图片缓存",
                kind: "settings",
                layout: "list",
                itemCount: imageItems.count,
                items: Array(imageItems.prefix(maxItems))
            ),
            DebugContentSection(
                index: 1,
                id: "music.cache",
                title: "播放缓存",
                kind: "settings",
                layout: "list",
                itemCount: musicItems.count,
                items: Array(musicItems.prefix(maxItems))
            )
        ]
        if assembly.filmSettings?.playback != nil {
            let filmItems = FilmMetadataCacheScope.allCases.enumerated().map { idx, scope in
                DebugContentItem(
                    index: idx,
                    id: "settings.cache." + scope.rawValue,
                    kind: "action",
                    title: scope.title,
                    actions: ["open"]
                )
            }
            sections.append(DebugContentSection(
                index: 2,
                id: "film.cache.metadata",
                title: "影视数据缓存",
                kind: "settings",
                layout: "list",
                itemCount: filmItems.count,
                items: Array(filmItems.prefix(maxItems))
            ))
        }
        return DebugContentSnapshot(
            target: "settings.cache",
            kind: "settings",
            loading: debugPageStatus.isBusy,
            sections: sections,
            settings: .object([
                "domain": .string("general"),
                "section": .string("cache"),
                "imageCacheLimitMb": .int(assembly.cachePreferences.imageCacheLimitMb)
            ])
        )
    }

    func debugPerformAction(_ request: DebugActionRequest) async throws -> DebugJSONValue {
        switch request.action {
        case "list.item.invoke":
            let id = request.params["id"]?.stringValue ?? ""
            switch id {
            case "settings.cache.clearImages":
                confirmClearImageCaches()
                return .object(["opened": .string("dialog.clear_images")])
            case "settings.cache.clearMusic":
                confirmClearMusicCaches()
                return .object(["opened": .string("dialog.clear_music")])
            default:
                let prefix = "settings.cache."
                if id.hasPrefix(prefix),
                   let scope = FilmMetadataCacheScope(rawValue: String(id.dropFirst(prefix.count))),
                   let filmPlayback = assembly.filmSettings?.playback {
                    clearFilmMetadataCache(scope, owner: filmPlayback)
                    return .object(["executed": .bool(true), "scope": .string(scope.rawValue)])
                }
                throw DebugAPIError.invalidArgument("Unknown cache management item: \(id)")
            }
        default:
            throw DebugAPIError.invalidArgument("Unsupported action '\(request.action)' on MeowfilmCacheManagementViewController")
        }
    }
}
