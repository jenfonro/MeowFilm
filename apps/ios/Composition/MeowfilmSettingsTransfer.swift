import Foundation
import Combine
import MeowContracts
import MeowDebug
import MeowPlayback
import MeowMusicFeature
import MeowMusicPlatform
import MeowMusicNativeService
import MeowFilmFeature
import MeowNovelFeature
import MeowJSON
import MeowRuntime
import MeowStorage
import MeowUI

enum MeowfilmSettingsTransferError: LocalizedError {
    case unavailable
    case busy
    case invalidFile

    var errorDescription: String? {
        switch self {
        case .unavailable: return "数据服务暂不可用"
        case .busy: return "正在处理其他导入导出任务"
        case .invalidFile: return "设置文件无效（需为 UTF-8 JSON 对象）"
        }
    }
}

/// Cross-domain plaintext settings export and tolerant partial-consumption import (`meowfilm.settings` v1).
/// External documents retain exact JSON values; persistence uses typed native/runtime owners.
@MainActor
final class MeowfilmSettingsTransfer: ObservableObject {
    weak var assembly: MeowfilmAssembly?
    @Published private(set) var isBusy = false
    private var activeImportTask: Task<Void, Error>?

    init(assembly: MeowfilmAssembly) {
        self.assembly = assembly
    }

    func exportData() async throws -> Data {
        guard !isBusy else { throw MeowfilmSettingsTransferError.busy }
        guard let assembly, !assembly.closed, let resources = assembly.resources else {
            throw MeowfilmSettingsTransferError.unavailable
        }
        isBusy = true
        defer { isBusy = false }

        let root = try await buildExportDocument(assembly: assembly, resources: resources)
        return try JSONObject.encode(root)
    }

    func importData(_ rawData: Data) async throws {
        guard !isBusy else { throw MeowfilmSettingsTransferError.busy }
        guard let assembly, !assembly.closed, let resources = assembly.resources else {
            throw MeowfilmSettingsTransferError.unavailable
        }
        let root: JSONObject.Fields
        do {
            guard let decoded = try JSONObject.decodeValue(rawData) as? JSONObject.Fields else { throw MeowfilmSettingsTransferError.invalidFile }
            root = decoded
        } catch is MeowfilmSettingsTransferError { throw MeowfilmSettingsTransferError.invalidFile
        } catch { throw MeowfilmSettingsTransferError.invalidFile }

        isBusy = true
        defer { isBusy = false }

        try await applyImportRoot(root, assembly: assembly, resources: resources)
    }

    func runManagedImport(_ url: URL) -> Task<Void, Error> {
        if activeImportTask != nil || isBusy {
            return Task { throw MeowfilmSettingsTransferError.busy }
        }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.activeImportTask = nil }
            let bytes = try await ImportedFileReader.read(url)
            try await self.importData(bytes)
        }
        activeImportTask = task
        return task
    }

    func waitForIdle() async {
        guard let task = activeImportTask else { return }
        _ = try? await task.value
        if activeImportTask != nil { activeImportTask = nil }
    }

    func exportToFile(path: String) async throws -> URL {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw MeowfilmSettingsTransferError.invalidFile }
        let bytes = try await exportData()
        let url = URL(fileURLWithPath: trimmed).standardizedFileURL
        try AtomicFileWriter.write(bytes, to: url)
        return url
    }

    func importFromFile(path: String) async throws {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw MeowfilmSettingsTransferError.invalidFile }
        let url = URL(fileURLWithPath: trimmed).standardizedFileURL
        let bytes = try await ImportedFileReader.read(url)
        try await importData(bytes)
    }

    private func buildExportDocument(assembly: MeowfilmAssembly, resources: MeowfilmResources) async throws -> [String: Any] {
        let appearance = assembly.appearance.exportTransferFields()
        let search = try await resources.music.preferences.exportSearchTransferFields()
        let playback = try await resources.music.preferences.exportPlaybackTransferFields()
        var musicPlayback = playback.playback
        musicPlayback.merge(try await resources.music.preferences.exportMetadataTransferFields()) { _, value in value }
        let sources = try await resources.filmSourceSettings.exportTransferFields()
        var novel = try await resources.novelLibrary.exportTransferFields()
        novel["sources"] = try await resources.novelSources.exportTransferFields()
        novel["cookies"] = try await NovelSourceClient(runtime: resources.novelRuntime).exportCookiesTransferFields()
        return [
            "format": "meowfilm.settings", "version": 1,
            "general": ["imageCacheLimitMb": assembly.cachePreferences.imageCacheLimitMb,
                "musicAppearance": appearance.appearance,
                "musicCatalogSource": try await resources.music.preferences.homeSourceSelection().selected.rawValue,
                "playbackVolumes": assembly.volumeStore.exportedVolumes()],
            "ios": ["musicAppearanceExtras": appearance.extras, "musicSearchPlaylists": search.searchPlaylists,
                "filmPlayer": assembly.playerPreferences.exportTransferFields()],
            "film": ["tmdb": try await resources.filmMetadata.exportTransferFields(),
                "douban": try await resources.filmDoubanSettings.exportTransferFields(),
                "preferences": try await resources.filmSettings.exportPreferencesTransferFields(),
                "rules": try await resources.filmRules.exportTransferFields(), "cat": sources.cat,
                "videoSources": sources.videoSources],
            "pan": ["accounts": try await resources.filmSettings.exportPanTransferFields()],
            "music": ["accounts": try await resources.music.accountTransfers.exportTransferJSON(),
                "playback": musicPlayback, "online": playback.online,
                "sourceExclusions": try await resources.music.exclusions.exportSourceExclusionsTransferFields(),
                "search": search.search, "feedback": try await resources.music.preferences.exportFeedbackTransferFields(),
                "sync": try await resources.music.sync.exportTransferFields(),
                "scripts": try await resources.music.scripts.exportTransferFields()],
            "novel": novel,
        ]
    }

    private func applyImportRoot(_ root: JSONObject.Fields, assembly: MeowfilmAssembly, resources: MeowfilmResources) async throws {
        do { try await applyImportRootImpl(root, assembly: assembly, resources: resources) } catch { throw error }
    }

    private func applyImportRootImpl(_ root: JSONObject.Fields, assembly: MeowfilmAssembly, resources: MeowfilmResources) async throws {
        let general = root.fields("general"), ios = root.fields("ios")
        try await assembly.appearance.importTransferFields(general?.fields("musicAppearance"), extras: ios?.fields("musicAppearanceExtras"))
        if let general {
            try await assembly.cachePreferences.importTransferFields(general)
            if let source = general.string("musicCatalogSource") {
                try await resources.music.preferences.importHomeTransferField(source)
            }
            if let volumes = general.fields("playbackVolumes") {
                let imported = Dictionary(uniqueKeysWithValues: ["music", "film"].compactMap { key in volumes.double(key).map { (key, $0) } })
                let touched = try await assembly.volumeStore.importVolumes(imported)
                if touched.contains("music") { await assembly.musicPlayback.reloadSavedVolume() }
                if touched.contains("film") { await assembly.videoPlayback.reloadSavedVolume() }
            }
        }
        if let player = ios?.fields("filmPlayer") { try await assembly.playerPreferences.importTransferFields(player) }
        var filmTouched = false
        if let accounts = root.fields("pan")?.fields("accounts") {
            try await resources.filmSettings.importPanTransferFields(accounts)
            filmTouched = true
        }
        if let film = root.fields("film") {
            if let fields = film.fields("tmdb") {
                if try await resources.filmMetadata.importTransferFields(fields) { assembly.filmSearch?.metadataSettingsChanged() }
            }
            if let fields = film.fields("douban") { _ = try await resources.filmDoubanSettings.importTransferFields(fields) }
            if let fields = film.fields("preferences") { try await resources.filmSettings.importPreferencesTransferFields(fields) }
            if let fields = film.fields("rules") { try await resources.filmRules.importTransferFields(fields) }
            try await resources.filmSourceSettings.importTransferFields(film)
            filmTouched = true
        }
        if filmTouched { try await assembly.filmSettings?.reloadAfterImport() }
        let music = root.fields("music")
        if let accounts = music?["accounts"] as? [Any] { try await resources.music.accountTransfers.importOfflineTransferJSON(accounts) }
        if music?.fields("playback") != nil || music?.fields("online") != nil {
            let fields = music?.fields("playback") ?? JSONObject.Fields()
            let modeChanged = try await resources.music.preferences.importPlaybackTransferFields(fields, online: music?.fields("online"))
            try await resources.music.preferences.importMetadataTransferFields(fields)
        }
        if let exclusions = music?["sourceExclusions"] as? [Any] {
            try await resources.music.exclusions.importSourceExclusionsTransferFields(exclusions)
        }
        if music?.fields("search") != nil || ios?.bool("musicSearchPlaylists") != nil {
            try await resources.music.preferences.importSearchTransferFields(music?.fields("search") ?? JSONObject.Fields(), searchPlaylists: ios?.bool("musicSearchPlaylists"))
            await assembly.music?.searchPreferences.reload()
        }
        if let fields = music?.fields("feedback") { try await resources.music.preferences.importFeedbackTransferFields(fields) }
        if let fields = music?.fields("sync") { try await resources.music.sync.importTransferFields(fields) }
        if let scripts = music?["scripts"] as? [Any] { try await resources.music.scripts.importTransferFields(scripts) }
        if let novel = root.fields("novel") {
            try await resources.novelLibrary.importTransferFields(novel)
            if let sources = novel["sources"] as? [Any] { try await resources.novelSources.importTransferFields(sources) }
            if let cookies = novel["cookies"] as? [Any] {
                try await NovelSourceClient(runtime: resources.novelRuntime).importCookiesTransferFields(cookies)
            }
            try await assembly.novel?.reloadLocal()
            try await assembly.novel?.refreshSources()
        }
    }
}
