#if os(iOS)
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
        observeDistinct(
            assembly.cachePreferences.$filmVideoCacheLimitMb.dropFirst().eraseToAnyPublisher(),
            immediateOnMain: false,
            whenVisible: true
        ) { [weak self] _ in
            self?.render()
        }
        observeDistinct(
            assembly.cachePreferences.$filmVideoMemoryBufferMb.dropFirst().eraseToAnyPublisher(),
            immediateOnMain: false,
            whenVisible: true
        ) { [weak self] _ in self?.render() }
        observeDistinct(
            assembly.cachePreferences.$filmVideoCacheStoredBytes.dropFirst().eraseToAnyPublisher(),
            immediateOnMain: false,
            whenVisible: true
        ) { [weak self] _ in
            self?.render()
        }
        observeDistinct(
            assembly.cachePreferences.$persistenceError.dropFirst().eraseToAnyPublisher(),
            immediateOnMain: false,
            whenVisible: true
        ) { [weak self] error in
            guard let error else { return }
            self?.enqueueError("图片缓存设置失败：\(error)")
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

    override func pageDidBecomeVisible() {
        super.pageDidBecomeVisible()
        let cachePreferences = assembly.cachePreferences
        runPageTask(key: "cache.videoStats") {
            await cachePreferences.refreshFilmVideoCacheStatistics()
        }
    }

    private func render() {
        let busy = hasActivePageTask(key: "cache")
        let currentLimit = assembly.cachePreferences.imageCacheLimitMb
        var options = AppCachePreferencesStore.presetMegabytes
        if currentLimit > 0, !options.contains(currentLimit) {
            options.append(currentLimit)
        }
        let items = options.map { mb in
            PageMenuItem(
                title: AppCachePreferencesStore.displayTitle(for: mb),
                id: "imageLimit.\(mb)",
                isSelected: mb == currentLimit
            ) { [weak self] in
                self?.saveImageCacheLimitMb(mb)
            }
        }
        let imageMenu = PageMenu(items: items)

        let videoLimit = assembly.cachePreferences.filmVideoCacheLimitMb
        let videoOptions = AppCachePreferencesStore.filmVideoPresetMegabytes.map { mb in
            PageMenuItem(title: AppCachePreferencesStore.filmVideoDisplayTitle(for: mb), id: "filmVideoLimit.\(mb)", isSelected: mb == videoLimit) { [weak self] in self?.saveFilmVideoCacheLimitMb(mb) }
        }
        let memoryMb = assembly.cachePreferences.filmVideoMemoryBufferMb
        let memoryOptions = AppCachePreferencesStore.filmVideoMemoryBufferPresetMegabytes + (AppCachePreferencesStore.filmVideoMemoryBufferPresetMegabytes.contains(memoryMb) ? [] : [memoryMb])
        var videoRows = [
            SettingsListRow(id: "settings.cache.filmVideoLimit", title: "视频缓存上限", accessory: .menu(title: AppCachePreferencesStore.filmVideoDisplayTitle(for: videoLimit), menu: PageMenu(items: videoOptions), enabled: !busy), enabled: !busy),
        ]
        if videoLimit == 0 {
            videoRows.append(SettingsListRow(id: "settings.cache.filmVideoMemoryBuffer", title: "内存缓冲大小", accessory: .menu(title: "\(memoryMb) MB", menu: PageMenu(items: memoryOptions.map { mb in PageMenuItem(title: "\(mb) MB", id: "filmVideoMemory.\(mb)", isSelected: mb == memoryMb) { [weak self] in self?.saveFilmVideoMemoryBufferMb(mb) } }), enabled: !busy), enabled: !busy))
        }
        let videoBytes = assembly.cachePreferences.filmVideoCacheStoredBytes
        var sections: [SettingsListSection] = [
            SettingsListSection(id: "film.cache.video", title: "视频缓存", rows: videoRows + [
                SettingsListRow(id: "settings.cache.clearFilmVideo", title: "清空视频缓存", detail: ByteCountFormatter.string(fromByteCount: videoBytes, countStyle: .file), enabled: !busy && assembly.resources != nil, action: { [weak self] in self?.confirmClearFilmVideoCache() })
            ]),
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

    private func saveFilmVideoCacheLimitMb(_ mb: Int) {
        guard !hasActivePageTask(key: "cache") else { return }
        let assembly = self.assembly
        runPageTask(key: "cache", onFinally: { [weak self] in self?.render() }) { [weak self] in
            try await assembly.cachePreferences.saveFilmVideoCacheLimitMb(mb)
            self?.render()
        }
        render()
    }

    private func saveFilmVideoMemoryBufferMb(_ mb: Int) {
        guard !hasActivePageTask(key: "cache") else { return }
        let assembly = self.assembly
        runPageTask(key: "cache", onFinally: { [weak self] in self?.render() }) { [weak self] in
            try await assembly.cachePreferences.saveFilmVideoMemoryBufferMb(mb)
            self?.render()
        }
        render()
    }

    private func confirmClearFilmVideoCache() {
        presentPageConfirmation(title: "清空视频缓存", message: nil, confirmTitle: "清空", cancelTitle: "取消", destructive: true, onConfirm: { [weak self] in self?.clearFilmVideoCache() })
    }

    private func clearFilmVideoCache() {
        guard !hasActivePageTask(key: "cache") else { return }
        let assembly = self.assembly
        runPageTask(key: "cache", onFinally: { [weak self] in self?.render() }) { [weak self] in
            try await assembly.cachePreferences.clearFilmVideoCache()
            self?.enqueueNotice(title: "已清空视频缓存")
        }
        render()
    }

    private func saveImageCacheLimitMb(_ mb: Int) {
        guard !hasActivePageTask(key: "cache") else { return }
        let assembly = self.assembly
        runPageTask(
            key: "cache",
            onFinally: { [weak self] in self?.render() }
        ) { [weak self] in
            try await assembly.cachePreferences.saveImageCacheLimitMb(mb)
            self?.render()
        }
        render()
    }

    private func confirmClearImageCaches() {
        presentPageConfirmation(title: "清空图片缓存", message: nil, confirmTitle: "清空",
            cancelTitle: "取消", destructive: true, onConfirm: { [weak self] in self?.clearImageCaches() })
    }

    private func clearImageCaches() {
        guard !hasActivePageTask(key: "cache") else { return }
        let assembly = self.assembly
        runPageTask(
            key: "cache",
            onFinally: { [weak self] in self?.render() }
        ) { [weak self] in
            try await assembly.clearAllImageCaches()
            self?.enqueueNotice(title: "已清空图片缓存")
        }
        render()
    }

    private func confirmClearMusicCaches() {
        presentPageConfirmation(title: "清空播放缓存", message: nil, confirmTitle: "清空",
            cancelTitle: "取消", destructive: true, onConfirm: { [weak self] in self?.clearMusicCaches() })
    }

    private func clearMusicCaches() {
        guard !hasActivePageTask(key: "cache") else { return }
        let assembly = self.assembly
        runPageTask(
            key: "cache",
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
            onFinally: { [weak self] in self?.render() }
        ) { [weak self] in
            try await owner.clearMetadataCache(scope)
            self?.enqueueNotice(title: "缓存已清空")
        }
        render()
    }
}

extension MeowfilmCacheManagementViewController: DebugSettingsListConfigurable {
    var debugSettingsSpec: DebugSettingsPageSpec { .init(target: "settings.cache", moduleId: "settings", route: "settings/cache", fallbackTitle: pageTitle ?? "缓存管理", domain: "general", section: "cache") }
    var debugIsBusy: Bool { hasActivePageTask(key: "cache") || (assembly.filmSettings?.playback?.busy == true) }
    func debugContent(maxItems: Int, includeRaw: Bool) -> DebugContentSnapshot {
        let sections = currentSections.enumerated().map { index, section in
            let items = section.rows.prefix(maxItems).enumerated().map { rowIndex, row in
                DebugContentItem(index: rowIndex, id: row.id,
                    kind: ["settings.cache.imageLimit", "settings.cache.filmVideoLimit"].contains(row.id) ? "setting" : row.id == "settings.cache.filmVideoMemoryBuffer" ? "menu" : "action", title: row.title,
                    subtitle: row.id == "settings.cache.imageLimit" ? AppCachePreferencesStore.displayTitle(for: assembly.cachePreferences.imageCacheLimitMb) : row.id == "settings.cache.filmVideoLimit" ? AppCachePreferencesStore.filmVideoDisplayTitle(for: assembly.cachePreferences.filmVideoCacheLimitMb) : row.id == "settings.cache.filmVideoMemoryBuffer" ? "\(assembly.cachePreferences.filmVideoMemoryBufferMb) MB" : nil,
                    actions: ["open"])
            }
            return DebugContentSection(index: index, id: section.id, title: section.title ?? "", kind: "settings",
                layout: "list", itemCount: section.rows.count, items: items)
        }
        return DebugContentSnapshot(
            target: "settings.cache",
            kind: "settings",
            loading: debugPageStatus.isBusy,
            sections: sections,
            settings: .object([
                "domain": .string("general"),
                "section": .string("cache"),
                "imageCacheLimitMb": .int(assembly.cachePreferences.imageCacheLimitMb),
                "filmVideoCacheLimitMb": .int(assembly.cachePreferences.filmVideoCacheLimitMb),
                "filmVideoMemoryBufferMb": .int(assembly.cachePreferences.filmVideoMemoryBufferMb),
                "filmVideoMemoryBufferVisible": .bool(assembly.cachePreferences.filmVideoCacheLimitMb == 0)
            ])
        )
    }

    func debugHandleExtraAction(_ request: DebugActionRequest) async throws -> DebugJSONValue? {
        switch request.action {
        case "list.item.invoke":
            let id = request.params["id"]?.stringValue ?? ""
            switch id {
            case "settings.cache.clearFilmVideo":
                confirmClearFilmVideoCache()
                return .object(["opened": .string("dialog.clear_film_video_cache")])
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
#endif
