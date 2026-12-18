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
    case invalidFormat
    case unsupportedVersion

    var errorDescription: String? {
        switch self {
        case .unavailable: return "数据服务暂不可用"
        case .busy: return "正在处理其他导入导出任务"
        case .invalidFile: return "设置文件无效（需为 UTF-8 JSON 对象）"
        case .invalidFormat: return "设置文件格式无效"
        case .unsupportedVersion: return "设置文件版本不受支持"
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

        guard root.string("format") == "meowfilm.settings" else { throw MeowfilmSettingsTransferError.invalidFormat }
        guard root.int("version") == 1 else { throw MeowfilmSettingsTransferError.unsupportedVersion }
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
        var filmTouched = false
        var musicTouched = false
        var musicModeChanged = false
        var novelTouched = false

        func refreshTouched(throwing: Bool) async throws {
            if filmTouched {
                if throwing { try await assembly.filmSettings?.reloadAfterImport() }
                else { try? await assembly.filmSettings?.reloadAfterImport() }
                filmTouched = false
            }
            if musicTouched {
                if throwing { try await assembly.music?.reloadAfterSettingsImport(modeChanged: musicModeChanged) }
                else { try? await assembly.music?.reloadAfterSettingsImport(modeChanged: musicModeChanged) }
                musicTouched = false
            }
            if novelTouched {
                if throwing {
                    try await assembly.novel?.reloadLocal()
                    try await assembly.novel?.refreshSources()
                } else {
                    try? await assembly.novel?.reloadLocal()
                    try? await assembly.novel?.refreshSources()
                }
                novelTouched = false
            }
        }

        do {
            let general = root.fields("general"), ios = root.fields("ios")
            try await assembly.appearance.importTransferFields(general?.fields("musicAppearance"), extras: ios?.fields("musicAppearanceExtras"))
            if let general {
                musicTouched = true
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
            if let accounts = root.fields("pan")?.fields("accounts") {
                try await resources.filmSettings.importPanTransferFields(accounts)
                filmTouched = true
            }
            if let film = root.fields("film") {
                if let fields = film.fields("tmdb") {
                    if try await resources.filmMetadata.importTransferFields(fields) { assembly.filmSearch?.metadataSettingsChanged() }
                    filmTouched = true
                }
                if let fields = film.fields("douban") {
                    _ = try await resources.filmDoubanSettings.importTransferFields(fields)
                    filmTouched = true
                }
                if let fields = film.fields("preferences") {
                    try await resources.filmSettings.importPreferencesTransferFields(fields)
                    filmTouched = true
                }
                if let fields = film.fields("rules") {
                    try await resources.filmRules.importTransferFields(fields)
                    filmTouched = true
                }
                try await resources.filmSourceSettings.importTransferFields(film)
                filmTouched = true
            }
            if filmTouched {
                try await assembly.filmSettings?.reloadAfterImport()
                filmTouched = false
            }
            let music = root.fields("music")
            if let accounts = music?["accounts"] as? [Any] {
                try await resources.music.accountTransfers.importOfflineTransferJSON(accounts)
                musicTouched = true
            }
            if music?.fields("playback") != nil || music?.fields("online") != nil {
                let fields = music?.fields("playback") ?? JSONObject.Fields()
                let changed = try await resources.music.preferences.importPlaybackTransferFields(fields, online: music?.fields("online"))
                musicModeChanged = musicModeChanged || changed
                musicTouched = true
                try await resources.music.preferences.importMetadataTransferFields(fields)
            }
            if let exclusions = music?["sourceExclusions"] as? [Any] {
                try await resources.music.exclusions.importSourceExclusionsTransferFields(exclusions)
                musicTouched = true
            }
            if music?.fields("search") != nil || ios?.bool("musicSearchPlaylists") != nil {
                try await resources.music.preferences.importSearchTransferFields(music?.fields("search") ?? JSONObject.Fields(), searchPlaylists: ios?.bool("musicSearchPlaylists"))
                musicTouched = true
            }
            if let fields = music?.fields("feedback") {
                try await resources.music.preferences.importFeedbackTransferFields(fields)
                musicTouched = true
            }
            if let fields = music?.fields("sync") {
                try await resources.music.sync.importTransferFields(fields)
                musicTouched = true
            }
            if let scripts = music?["scripts"] as? [Any] {
                try await resources.music.scripts.importTransferFields(scripts)
                musicTouched = true
            }
            if musicTouched {
                try await assembly.music?.reloadAfterSettingsImport(modeChanged: musicModeChanged)
                musicTouched = false
            }
            if let novel = root.fields("novel") {
                try await resources.novelLibrary.importTransferFields(novel)
                novelTouched = true
                if let sources = novel["sources"] as? [Any] {
                    try await resources.novelSources.importTransferFields(sources)
                }
                if let cookies = novel["cookies"] as? [Any] {
                    try await NovelSourceClient(runtime: resources.novelRuntime).importCookiesTransferFields(cookies)
                }
                try await assembly.novel?.reloadLocal()
                try await assembly.novel?.refreshSources()
                novelTouched = false
            }
        } catch {
            try? await refreshTouched(throwing: false)
            throw error
        }
    }
}
