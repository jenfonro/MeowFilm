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
    case invalidURL
    case httpStatus(Int)
    case downloadTooLarge

    var errorDescription: String? {
        switch self {
        case .unavailable: return "数据服务暂不可用"
        case .busy: return "正在处理其他导入导出任务"
        case .invalidFile: return "设置文件无效（需为 UTF-8 JSON 对象）"
        case .invalidFormat: return "设置文件格式无效"
        case .unsupportedVersion: return "设置文件版本不受支持"
        case .invalidURL: return "网络地址无效（仅支持无凭据的 HTTP 或 HTTPS 地址）"
        case .httpStatus(let status): return "网络导入失败（HTTP \(status)）"
        case .downloadTooLarge: return "网络导入文件超过 64 MiB 限制"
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
        isBusy = true
        defer { isBusy = false }
        try await applyImportDocument(rawData, assembly: assembly, resources: resources)
    }

    private func applyImportDocument(_ rawData: Data, assembly: MeowfilmAssembly, resources: MeowfilmResources) async throws {
        let payload = rawData.starts(with: [0xEF, 0xBB, 0xBF]) ? Data(rawData.dropFirst(3)) : rawData
        let root: JSONObject.Fields
        do {
            guard let decoded = try JSONObject.decodeValue(payload) as? JSONObject.Fields else { throw MeowfilmSettingsTransferError.invalidFile }
            root = decoded
        } catch is MeowfilmSettingsTransferError { throw MeowfilmSettingsTransferError.invalidFile
        } catch { throw MeowfilmSettingsTransferError.invalidFile }
        try validateImportRoot(root)
        guard root.string("format") == "meowfilm.settings" else { throw MeowfilmSettingsTransferError.invalidFormat }
        guard root.int("version") == 1 else { throw MeowfilmSettingsTransferError.unsupportedVersion }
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

    func runManagedURLImport(_ rawURLString: String) -> Task<Void, Error> {
        if activeImportTask != nil || isBusy {
            return Task { throw MeowfilmSettingsTransferError.busy }
        }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.activeImportTask = nil }
            try await self.importFromURL(rawURLString)
        }
        activeImportTask = task
        return task
    }

    func importFromURL(_ rawURLString: String) async throws {
        guard !isBusy else { throw MeowfilmSettingsTransferError.busy }
        guard let assembly, !assembly.closed, let resources = assembly.resources else { throw MeowfilmSettingsTransferError.unavailable }
        isBusy = true
        defer { isBusy = false }
        guard let components = URLComponents(string: rawURLString),
              let scheme = components.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil,
              let url = components.url else { throw MeowfilmSettingsTransferError.invalidURL }
        var forbiddenPorts = Set<Int>()
        if let runtimePort = await resources.scriptSession.currentEndpointPort() {
            forbiddenPorts.insert(runtimePort)
        }
        if let metadata = DebugRuntime.current?.session.currentMetadata {
            if metadata.port > 0 { forbiddenPorts.insert(metadata.port) }
            if let runtimePort = metadata.runtimeBaseUrl.flatMap(URL.init(string:))?.port {
                forbiddenPorts.insert(runtimePort)
            }
        }
        try Self.rejectOwnLoopbackEndpoint(url, forbiddenPorts: forbiddenPorts)
        let delegate = SettingsImportRedirectDelegate(scheme: scheme, forbiddenPorts: forbiddenPorts)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (stream, response) = try await session.bytes(from: url)
        guard let response = response as? HTTPURLResponse else { throw MeowfilmSettingsTransferError.invalidURL }
        guard (200..<300).contains(response.statusCode) else { throw MeowfilmSettingsTransferError.httpStatus(response.statusCode) }
        var bytes = Data()
        bytes.reserveCapacity(min(response.expectedContentLength > 0 ? Int(response.expectedContentLength) : 64 * 1_024, 64 * 1_024 * 1_024))
        for try await byte in stream {
            guard bytes.count < 64 * 1_024 * 1_024 else { throw MeowfilmSettingsTransferError.downloadTooLarge }
            bytes.append(byte)
        }
        try await applyImportDocument(bytes, assembly: assembly, resources: resources)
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

    fileprivate nonisolated static func rejectOwnLoopbackEndpoint(_ url: URL, forbiddenPorts: Set<Int>) throws {
        guard let host = url.host?.lowercased(),
              ["127.0.0.1", "localhost", "::1", "[::1]"].contains(host),
              let port = url.port,
              forbiddenPorts.contains(port) else { return }
        throw MeowfilmSettingsTransferError.invalidURL
    }

    private func validateImportRoot(_ root: JSONObject.Fields) throws {
        func isAbsent(_ value: Any?) -> Bool { value == nil || value is NSNull }
        for key in ["general", "ios", "pan", "film", "music", "novel"] {
            guard isAbsent(root[key]) || root[key] is JSONObject.Fields else { throw MeowfilmSettingsTransferError.invalidFormat }
        }
        if let general = root.fields("general") {
            for key in ["musicAppearance", "playbackVolumes"] where !isAbsent(general[key]) && !(general[key] is JSONObject.Fields) {
                throw MeowfilmSettingsTransferError.invalidFormat
            }
            if !isAbsent(general["musicCatalogSource"]) && general.string("musicCatalogSource") == nil { throw MeowfilmSettingsTransferError.invalidFormat }
            if !isAbsent(general["imageCacheLimitMb"]) && general.int("imageCacheLimitMb") == nil { throw MeowfilmSettingsTransferError.invalidFormat }
        }
        if let ios = root.fields("ios") {
            for key in ["musicAppearanceExtras", "filmPlayer", "novelExtras"] where !isAbsent(ios[key]) && !(ios[key] is JSONObject.Fields) {
                throw MeowfilmSettingsTransferError.invalidFormat
            }
            if !isAbsent(ios["musicSearchPlaylists"]) && ios.bool("musicSearchPlaylists") == nil { throw MeowfilmSettingsTransferError.invalidFormat }
        }
        if let pan = root.fields("pan"), !isAbsent(pan["accounts"]) && !(pan["accounts"] is JSONObject.Fields) { throw MeowfilmSettingsTransferError.invalidFormat }
        if let film = root.fields("film") {
            for key in ["tmdb", "douban", "preferences", "rules", "cat", "videoSources"]
                where !isAbsent(film[key]) && !(film[key] is JSONObject.Fields) {
                throw MeowfilmSettingsTransferError.invalidFormat
            }
        }
        if let novel = root.fields("novel") {
            if !isAbsent(novel["reading"]) && !(novel["reading"] is JSONObject.Fields) {
                throw MeowfilmSettingsTransferError.invalidFormat
            }
            for key in ["rules", "sources", "cookies"] where !isAbsent(novel[key]) && !(novel[key] is [Any]) {
                throw MeowfilmSettingsTransferError.invalidFormat
            }
        }
        if let music = root.fields("music") {
            for key in ["playback", "online", "search", "feedback", "sync"] where !isAbsent(music[key]) && !(music[key] is JSONObject.Fields) {
                throw MeowfilmSettingsTransferError.invalidFormat
            }
            for key in ["accounts", "sourceExclusions", "scripts"] where !isAbsent(music[key]) && !(music[key] is [Any]) {
                throw MeowfilmSettingsTransferError.invalidFormat
            }
        }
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
                "filmPlayer": assembly.playerPreferences.exportTransferFields(),
                "novelExtras": try await resources.novelLibrary.exportIOSNovelExtras()],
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
        var touchedDomains = Set<String>()
        var musicModeChanged = false

        func refreshTouched(throwing: Bool) async throws {
            var firstError: Error?
            func reload(_ domain: String, operation: () async throws -> Void) async {
                do { try await operation() }
                catch {
                    DebugRuntime.logError(.storage, sub: "settings.import", event: "\(domain).reload.failed", error: error)
                    if firstError == nil { firstError = error }
                }
            }
            if touchedDomains.contains("appearance") { await assembly.appearance.reload() }
            if touchedDomains.contains("cachePreferences") {
                await reload("cachePreferences") { try await assembly.cachePreferences.bind(database: resources.database, artworkByteCache: resources.artworkByteCache) }
            }
            if touchedDomains.contains("volumeStore") {
                await reload("volumeStore") { try await assembly.volumeStore.reload() }
                await assembly.musicPlayback.reloadSavedVolume()
                await assembly.videoPlayback.reloadSavedVolume()
            }
            if touchedDomains.contains("playerPreferences") { await assembly.playerPreferences.bind(database: resources.database) }
            if touchedDomains.contains("film") {
                await reload("film") { try await assembly.filmSettings?.reloadAfterImport() }
            }
            if touchedDomains.contains("music") {
                await reload("music") { try await assembly.music?.reloadAfterSettingsImport(modeChanged: musicModeChanged) }
            }
            if touchedDomains.contains("novel") { await assembly.novel?.preloadLocal() }
            if throwing, let firstError { throw firstError }
        }

        do {
            let general = root.fields("general"), ios = root.fields("ios")
            if general?.fields("musicAppearance") != nil || ios?.fields("musicAppearanceExtras") != nil { touchedDomains.insert("appearance") }
            try await assembly.appearance.importTransferFields(general?.fields("musicAppearance"), extras: ios?.fields("musicAppearanceExtras"))
            if let general {
                touchedDomains.insert("cachePreferences")
                try await assembly.cachePreferences.importTransferFields(general)
                if let source = general.string("musicCatalogSource") {
                    touchedDomains.insert("music")
                    try await resources.music.preferences.importHomeTransferField(source)
                }
                if let volumes = general.fields("playbackVolumes") {
                    touchedDomains.insert("volumeStore")
                    var imported: [String: Double] = [:]
                    for (key, rawValue) in volumes {
                        guard let number = rawValue as? JSONNumber, let value = number.exactDouble else {
                            throw MeowfilmSettingsTransferError.invalidFormat
                        }
                        imported[key] = value
                    }
                    let touched = try await assembly.volumeStore.importVolumes(imported)
                    if touched.contains("music") { await assembly.musicPlayback.reloadSavedVolume() }
                    if touched.contains("film") { await assembly.videoPlayback.reloadSavedVolume() }
                }
            }
            if let player = ios?.fields("filmPlayer") { touchedDomains.insert("playerPreferences"); try await assembly.playerPreferences.importTransferFields(player) }
            if let accounts = root.fields("pan")?.fields("accounts") {
                touchedDomains.insert("film")
                try await resources.filmSettings.importPanTransferFields(accounts)
                touchedDomains.insert("film")
            }
            if let film = root.fields("film") {
                touchedDomains.insert("film")
                if let fields = film.fields("tmdb") {
                    if try await resources.filmMetadata.importTransferFields(fields) { assembly.filmSearch?.metadataSettingsChanged() }
                    touchedDomains.insert("film")
                }
                if let fields = film.fields("douban") {
                    _ = try await resources.filmDoubanSettings.importTransferFields(fields)
                    touchedDomains.insert("film")
                }
                if let fields = film.fields("preferences") {
                    try await resources.filmSettings.importPreferencesTransferFields(fields)
                    touchedDomains.insert("film")
                }
                if let fields = film.fields("rules") {
                    try await resources.filmRules.importTransferFields(fields)
                    touchedDomains.insert("film")
                }
                try await resources.filmSourceSettings.importTransferFields(film)
                touchedDomains.insert("film")
            }
            if touchedDomains.contains("film") { try await assembly.filmSettings?.reloadAfterImport() }
            let music = root.fields("music")
            if let accounts = music?["accounts"] as? [Any] {
                touchedDomains.insert("music")
                try await resources.music.accountTransfers.importOfflineTransferJSON(accounts)
                touchedDomains.insert("music")
            }
            if music?.fields("playback") != nil || music?.fields("online") != nil {
                touchedDomains.insert("music")
                let fields = music?.fields("playback") ?? JSONObject.Fields()
                let changed = try await resources.music.preferences.importPlaybackTransferFields(fields, online: music?.fields("online"))
                musicModeChanged = musicModeChanged || changed
                touchedDomains.insert("music")
                try await resources.music.preferences.importMetadataTransferFields(fields)
            }
            if let exclusions = music?["sourceExclusions"] as? [Any] {
                touchedDomains.insert("music")
                try await resources.music.exclusions.importSourceExclusionsTransferFields(exclusions)
                touchedDomains.insert("music")
            }
            if music?.fields("search") != nil || ios?.bool("musicSearchPlaylists") != nil {
                touchedDomains.insert("music")
                try await resources.music.preferences.importSearchTransferFields(music?.fields("search") ?? JSONObject.Fields(), searchPlaylists: ios?.bool("musicSearchPlaylists"))
                touchedDomains.insert("music")
            }
            if let fields = music?.fields("feedback") {
                touchedDomains.insert("music")
                try await resources.music.preferences.importFeedbackTransferFields(fields)
                touchedDomains.insert("music")
            }
            if let fields = music?.fields("sync") {
                touchedDomains.insert("music")
                try await resources.music.sync.importTransferFields(fields)
                touchedDomains.insert("music")
            }
            if let scripts = music?["scripts"] as? [Any] {
                touchedDomains.insert("music")
                try await resources.music.scripts.importTransferFields(scripts)
                touchedDomains.insert("music")
            }
            if touchedDomains.contains("music") { try await assembly.music?.reloadAfterSettingsImport(modeChanged: musicModeChanged) }
            let extras = ios?.fields("novelExtras")
            if let novel = root.fields("novel") {
                touchedDomains.insert("novel")
                try await resources.novelLibrary.importTransferFields(novel, iosNovelExtras: extras)
                if let sources = novel["sources"] as? [Any] {
                    try await resources.novelSources.importTransferFields(sources)
                }
                if let cookies = novel["cookies"] as? [Any] {
                    try await NovelSourceClient(runtime: resources.novelRuntime).importCookiesTransferFields(cookies)
                }
            } else if let extras {
                touchedDomains.insert("novel")
                try await resources.novelLibrary.importIOSNovelExtras(extras)
            }
            if touchedDomains.contains("novel") { await assembly.novel?.preloadLocal() }
        } catch {
            do { try await refreshTouched(throwing: false) }
            catch { DebugRuntime.logError(.storage, sub: "settings.import", event: "rollback.failed", error: error) }
            throw error
        }
    }
}

private final class SettingsImportRedirectDelegate: NSObject, URLSessionTaskDelegate {
    private let scheme: String
    private let forbiddenPorts: Set<Int>
    init(scheme: String, forbiddenPorts: Set<Int>) {
        self.scheme = scheme
        self.forbiddenPorts = forbiddenPorts
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard let url = request.url, url.scheme?.lowercased() == scheme,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.user == nil, components.password == nil else { completionHandler(nil); return }
        do { try MeowfilmSettingsTransfer.rejectOwnLoopbackEndpoint(url, forbiddenPorts: forbiddenPorts) }
        catch { completionHandler(nil); return }
        completionHandler(request)
    }
}
