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

struct SettingsExportOptions: Sendable, Equatable {
    var includePersonalData: Bool = true
    var includeMusicAccounts: Bool = false
}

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

extension SettingsTransferReceipt {
    func toDebugJSONValue() -> DebugJSONValue {
        .object([
            "applied": .int(totalApplied), "removed": .int(totalRemoved),
            "unchanged": .int(totalUnchanged), "unadopted": .int(totalUnadopted),
            "warnings": .array(warnings.map(DebugJSONValue.string)),
            "groups": .array(groups.map { group in
                .object(["domain": .string(group.domain), "group": .string(group.group),
                    "applied": .int(group.applied), "removed": .int(group.removed),
                    "unchanged": .int(group.unchanged), "unadopted": .int(group.unadopted),
                    "unadoptedReasons": .array(group.unadoptedReasons.map(DebugJSONValue.string)),
                    "warnings": .array(group.warnings.map(DebugJSONValue.string)),
                    "explicitlyCleared": .bool(group.explicitlyCleared), "touched": .bool(group.touched)])
            })
        ])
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

    func exportData(options: SettingsExportOptions = .init()) async throws -> Data {
        guard !isBusy else { throw MeowfilmSettingsTransferError.busy }
        guard let assembly, !assembly.closed, let resources = assembly.resources else {
            throw MeowfilmSettingsTransferError.unavailable
        }
        isBusy = true
        defer { isBusy = false }

        let root = try await buildExportDocument(assembly: assembly, resources: resources, options: options)
        return try JSONObject.encode(root)
    }

    func importData(_ rawData: Data) async throws -> SettingsTransferReceipt {
        guard !isBusy else { throw MeowfilmSettingsTransferError.busy }
        guard let assembly, !assembly.closed, let resources = assembly.resources else {
            throw MeowfilmSettingsTransferError.unavailable
        }
        isBusy = true
        defer { isBusy = false }
        return try await applyImportDocument(rawData, assembly: assembly, resources: resources)
    }

    private func applyImportDocument(_ rawData: Data, assembly: MeowfilmAssembly, resources: MeowfilmResources) async throws -> SettingsTransferReceipt {
        let payload = rawData.starts(with: [0xEF, 0xBB, 0xBF]) ? Data(rawData.dropFirst(3)) : rawData
        let root: JSONObject.Fields
        do {
            guard let decoded = try JSONObject.decodeValue(payload) as? JSONObject.Fields else { throw MeowfilmSettingsTransferError.invalidFile }
            root = decoded
        } catch is MeowfilmSettingsTransferError { throw MeowfilmSettingsTransferError.invalidFile
        } catch { throw MeowfilmSettingsTransferError.invalidFile }
        guard root.string("format") == "meowfilm.settings" else { throw MeowfilmSettingsTransferError.invalidFormat }
        guard root.int("version") == 1 else { throw MeowfilmSettingsTransferError.unsupportedVersion }
        return try await applyImportRoot(root, assembly: assembly, resources: resources)
    }

    func runManagedImport(_ url: URL) -> Task<SettingsTransferReceipt, Error> {
        if activeImportTask != nil || isBusy {
            return Task { throw MeowfilmSettingsTransferError.busy }
        }
        let task = Task { @MainActor [weak self] in
            guard let self else { throw MeowfilmSettingsTransferError.unavailable }
            defer { self.activeImportTask = nil }
            let bytes = try await ImportedFileReader.read(url)
            return try await self.importData(bytes)
        }
        activeImportTask = Task { _ = try await task.value }
        return task
    }

    func runManagedURLImport(_ rawURLString: String) -> Task<SettingsTransferReceipt, Error> {
        if activeImportTask != nil || isBusy {
            return Task { throw MeowfilmSettingsTransferError.busy }
        }
        let task = Task { @MainActor [weak self] in
            guard let self else { throw MeowfilmSettingsTransferError.unavailable }
            defer { self.activeImportTask = nil }
            return try await self.importFromURL(rawURLString)
        }
        activeImportTask = Task { _ = try await task.value }
        return task
    }

    func importFromURL(_ rawURLString: String) async throws -> SettingsTransferReceipt {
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
        return try await applyImportDocument(bytes, assembly: assembly, resources: resources)
    }

    func waitForIdle() async {
        guard let task = activeImportTask else { return }
        _ = try? await task.value
        if activeImportTask != nil { activeImportTask = nil }
    }

    func exportToFile(path: String, options: SettingsExportOptions = .init()) async throws -> URL {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw MeowfilmSettingsTransferError.invalidFile }
        let bytes = try await exportData(options: options)
        let url = URL(fileURLWithPath: trimmed).standardizedFileURL
        try AtomicFileWriter.write(bytes, to: url)
        return url
    }

    func importFromFile(path: String) async throws -> SettingsTransferReceipt {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw MeowfilmSettingsTransferError.invalidFile }
        let url = URL(fileURLWithPath: trimmed).standardizedFileURL
        let bytes = try await ImportedFileReader.read(url)
        return try await importData(bytes)
    }

    fileprivate nonisolated static func rejectOwnLoopbackEndpoint(_ url: URL, forbiddenPorts: Set<Int>) throws {
        guard let host = url.host?.lowercased(),
              ["127.0.0.1", "localhost", "::1", "[::1]"].contains(host),
              let port = url.port,
              forbiddenPorts.contains(port) else { return }
        throw MeowfilmSettingsTransferError.invalidURL
    }

    private func buildExportDocument(assembly: MeowfilmAssembly, resources: MeowfilmResources, options: SettingsExportOptions) async throws -> [String: Any] {
        let appearance = assembly.appearance.exportTransferFields()
        let search = try await resources.music.preferences.exportSearchTransferFields()
        let playback = try await resources.music.preferences.exportPlaybackTransferFields()
        var musicPlayback = playback.playback
        musicPlayback.merge(try await resources.music.preferences.exportMetadataTransferFields()) { _, value in value }
        let sources = try await resources.filmSourceSettings.exportTransferFields()
        var novel = try await resources.novelLibrary.exportTransferFields()
        novel["sources"] = try await resources.novelSources.exportTransferFields()
        novel["cookies"] = try await NovelSourceClient(runtime: resources.novelRuntime).exportCookiesTransferFields()
        var musicSection: [String: Any] = [
            "playback": musicPlayback, "online": playback.online,
            "sourceExclusions": try await resources.music.exclusions.exportSourceExclusionsTransferFields(),
            "search": search.search, "feedback": try await resources.music.preferences.exportFeedbackTransferFields(),
            "sync": try await resources.music.sync.exportTransferFields(),
            "scripts": try await resources.music.scripts.exportTransferFields(),
        ]
        if options.includeMusicAccounts {
            musicSection["accounts"] = try await resources.music.accountTransfers.exportTransferJSON()
        }
        var general: [String: Any] = ["imageCacheLimitMb": assembly.cachePreferences.imageCacheLimitMb,
            "filmVideoCacheLimitMb": assembly.cachePreferences.filmVideoCacheLimitMb,
            "musicAppearance": appearance.appearance,
            "musicCatalogSource": try await resources.music.preferences.homeSourceSelection().selected.rawValue,
            "playbackVolumes": assembly.volumeStore.exportedVolumes()]
        if assembly.cachePreferences.explicitFilmVideoMemoryBufferMb != nil {
            general["filmVideoMemoryBufferMb"] = assembly.cachePreferences.filmVideoMemoryBufferMb
        }
        var root: [String: Any] = [
            "format": "meowfilm.settings", "version": 1,
            "general": general,
            "ios": ["musicAppearanceExtras": appearance.extras, "musicSearchPlaylists": search.searchPlaylists,
                "filmPlayer": assembly.playerPreferences.exportTransferFields(),
                "novelExtras": try await resources.novelLibrary.exportIOSNovelExtras()],
            "film": ["danmaku": assembly.playerPreferences.danmaku.exportTransferFields(),
                "tmdb": try await resources.filmMetadata.exportTransferFields(),
                "douban": try await resources.filmDoubanSettings.exportTransferFields(),
                "preferences": try await resources.filmSettings.exportPreferencesTransferFields(),
                "rules": try await resources.filmRules.exportTransferFields(), "cat": sources.cat,
                "videoSources": sources.videoSources],
            "pan": ["accounts": try await resources.filmSettings.exportPanTransferFields()],
            "music": musicSection,
            "novel": novel,
        ]
        if options.includePersonalData {
            var personalData: [String: Any] = [
                "music": try await MusicPersonalDataTransfer.exportPersonalData(database: resources.database, scope: "device"),
                "film": try await FilmPersonalDataTransfer.exportPersonalData(database: resources.database),
                "novel": try await NovelPersonalDataTransfer.exportPersonalData(database: resources.database),
                "searchHistory": (try await resources.database.read { db in try SearchHistoryRepository.exportTransferFields(db) }).map {
                    ["query": $0.query, "usedAtMs": $0.usedAtMs] as [String: Any]
                },
            ]
            if let cloudSync = try await CloudSyncSettingsTransfer.exportCloudSyncFields(database: resources.database) {
                personalData["cloudSync"] = cloudSync
            }
            root["personalData"] = personalData
        }
        return root
    }

    private func applyImportRoot(_ root: JSONObject.Fields, assembly: MeowfilmAssembly, resources: MeowfilmResources) async throws -> SettingsTransferReceipt {
        var touchedDomains = Set<String>()
        var musicModeChanged = false
        var novelLibraryTouched = false
        var novelSourcesTouched = false
        var groups: [SettingsTransferGroupResult] = []
        for key in ["general", "ios", "pan", "film", "music", "novel", "personalData"] {
            if let raw = root[key], !(raw is NSNull), !(raw is JSONObject.Fields) {
                groups.append(SettingsTransferGroupResult(domain: key, group: "section", unadopted: 1))
            }
        }
        func malformed(_ fields: JSONObject.Fields?, objects: [String], arrays: [String], strings: [String] = [], booleans: [String] = [], domain: String) {
            guard let fields else { return }
            let present: (String) -> Bool = { fields[$0] != nil && !(fields[$0] is NSNull) }
            let count = objects.filter { present($0) && fields.fields($0) == nil }.count
                + arrays.filter { present($0) && !(fields[$0] is [Any]) }.count
                + strings.filter { present($0) && fields.string($0) == nil }.count
                + booleans.filter { present($0) && fields.bool($0) == nil }.count
            if count > 0 { groups.append(SettingsTransferGroupResult(domain: domain, group: "fields", unadopted: count)) }
        }
        malformed(root.fields("general"), objects: ["musicAppearance", "playbackVolumes"], arrays: [], strings: ["musicCatalogSource"], domain: "general")
        malformed(root.fields("ios"), objects: ["musicAppearanceExtras", "filmPlayer", "novelExtras"], arrays: [], booleans: ["musicSearchPlaylists"], domain: "ios")
        malformed(root.fields("pan"), objects: ["accounts"], arrays: [], domain: "pan")
        malformed(root.fields("film"), objects: ["danmaku", "tmdb", "douban", "preferences", "rules"], arrays: [], domain: "film")
        malformed(root.fields("music"), objects: ["playback", "online", "search", "feedback", "sync"], arrays: [], domain: "music")
        malformed(root.fields("novel"), objects: ["reading"], arrays: ["sources", "cookies"], domain: "novel")
        malformed(root.fields("personalData"), objects: ["music", "film", "novel", "cloudSync"], arrays: ["searchHistory"], domain: "personalData")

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
                await reload("cachePreferences") { try await assembly.cachePreferences.reload() }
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
            if touchedDomains.contains("novelLibrary") {
                await reload("novelLibrary") { try await assembly.novel?.reloadLocal() }
            }
            if touchedDomains.contains("novelSources") {
                await reload("novelSources") { try await assembly.novel?.refreshSources() }
            }
            if throwing, let firstError { throw firstError }
        }

        var cloudSyncDraft: CloudSyncTransferDraft?
        do {
            let personalData = root.fields("personalData")
            if let fields = personalData?.fields("cloudSync") {
                switch CloudSyncSettingsTransfer.validateAndDecode(fields) {
                case .valid(let draft): cloudSyncDraft = draft
                case .invalid:
                    groups.append(SettingsTransferGroupResult(domain: "personalData", group: "cloudSync", unadopted: 1))
                }
            }
            if let cloudSyncDraft {
                try await assembly.sync?.prepareForImportedCloudSyncConfig()
            }
            let general = root.fields("general"), ios = root.fields("ios")
            if general?.fields("musicAppearance") != nil || ios?.fields("musicAppearanceExtras") != nil { touchedDomains.insert("appearance") }
            groups.append(try await assembly.appearance.importTransferFields(general?.fields("musicAppearance"), extras: ios?.fields("musicAppearanceExtras")))
            if let general {
                let cacheResult = try await assembly.cachePreferences.importTransferFields(general)
                groups.append(cacheResult)
                if cacheResult.touched { touchedDomains.insert("cachePreferences") }
                if let source = general.string("musicCatalogSource") {
                    let result = try await resources.music.preferences.importHomeTransferField(source)
                    groups.append(result)
                    if result.touched { touchedDomains.insert("music") }
                }
                if let volumes = general.fields("playbackVolumes") {
                    var imported: [String: Double] = [:]
                    var invalid = 0
                    for (key, rawValue) in volumes {
                        guard ["music", "film"].contains(key), let number = rawValue as? JSONNumber,
                              let value = number.exactDouble, (0...1).contains(value) else { invalid += 1; continue }
                        imported[key] = value
                    }
                    let touched = try await assembly.volumeStore.importVolumes(imported)
                    if touched.contains("music") { await assembly.musicPlayback.reloadSavedVolume() }
                    if touched.contains("film") { await assembly.videoPlayback.reloadSavedVolume() }
                    if !touched.isEmpty { touchedDomains.insert("volumeStore") }
                    groups.append(SettingsTransferGroupResult(domain: "general", group: "playbackVolumes",
                        applied: touched.count, unadopted: invalid, touched: !touched.isEmpty))
                }
            }
            if let player = ios?.fields("filmPlayer") {
                let result = try await assembly.playerPreferences.importTransferFields(player)
                groups.append(result)
                if result.touched { touchedDomains.insert("playerPreferences") }
            }
            if let accounts = root.fields("pan")?.fields("accounts") {
                let result = try await resources.filmSettings.importPanTransferFields(accounts)
                groups.append(result)
                if result.touched { touchedDomains.insert("film") }
            }
            if let film = root.fields("film") {
                if let fields = film.fields("danmaku") {
                    groups.append(try await assembly.playerPreferences.danmaku.importTransferFields(fields))
                }
                if let fields = film.fields("tmdb") {
                    let result = try await resources.filmMetadata.importTransferFields(fields)
                    groups.append(result)
                    if result.touched { assembly.filmSearch?.metadataSettingsChanged(); touchedDomains.insert("film") }
                }
                if let fields = film.fields("douban") {
                    let result = try await resources.filmDoubanSettings.importTransferFields(fields)
                    groups.append(result)
                    if result.touched { touchedDomains.insert("film") }
                }
                if let fields = film.fields("preferences") {
                    let result = try await resources.filmSettings.importPreferencesTransferFields(fields)
                    groups.append(result)
                    if result.touched { touchedDomains.insert("film") }
                }
                if let fields = film.fields("rules") {
                    let receipt = try await resources.filmRules.importTransferFields(fields)
                    groups.append(contentsOf: receipt.groups)
                    if receipt.groups.contains(where: \.touched) { touchedDomains.insert("film") }
                }
                groups.append(try await resources.filmSourceSettings.importTransferFields(film))
                if let sourceResult = groups.last, sourceResult.domain == "film", sourceResult.group == "sources", sourceResult.touched { touchedDomains.insert("film") }
            }
            if touchedDomains.contains("film") { try await assembly.filmSettings?.reloadAfterImport() }
            let music = root.fields("music")
            if let accounts = music?["accounts"] as? [Any] {
                let result = try await resources.music.accountTransfers.importOfflineTransferJSON(accounts)
                groups.append(result)
                if result.touched { touchedDomains.insert("music") }
            } else if let rawAccounts = music?["accounts"], !(rawAccounts is NSNull) {
                groups.append(SettingsTransferGroupResult(domain: "music", group: "accounts", unadopted: 1))
            }
            if music?.fields("playback") != nil || music?.fields("online") != nil {
                let fields = music?.fields("playback") ?? JSONObject.Fields()
                let previousMode = try await resources.music.preferences.playbackPreferences().mode
                let playbackResult = try await resources.music.preferences.importPlaybackTransferFields(fields, online: music?.fields("online"))
                groups.append(playbackResult)
                if playbackResult.touched { touchedDomains.insert("music") }
                let importedMode = try await resources.music.preferences.playbackPreferences().mode
                musicModeChanged = musicModeChanged || importedMode != previousMode
                let metadataResult = try await resources.music.preferences.importMetadataTransferFields(fields)
                groups.append(metadataResult)
                if metadataResult.touched { touchedDomains.insert("music") }
            }
            if let exclusions = music?["sourceExclusions"] as? [Any] {
                let result = try await resources.music.exclusions.importSourceExclusionsTransferFields(exclusions)
                groups.append(result)
                if result.touched { touchedDomains.insert("music") }
            } else if let rawExclusions = music?["sourceExclusions"], !(rawExclusions is NSNull) {
                groups.append(SettingsTransferGroupResult(domain: "music", group: "sourceExclusions", unadopted: 1))
            }
            if music?.fields("search") != nil || ios?.bool("musicSearchPlaylists") != nil {
                let result = try await resources.music.preferences.importSearchTransferFields(music?.fields("search") ?? JSONObject.Fields(), searchPlaylists: ios?.bool("musicSearchPlaylists"))
                groups.append(result)
                if result.touched { touchedDomains.insert("music") }
            }
            if let fields = music?.fields("feedback") {
                let result = try await resources.music.feedback.importFeedbackTransferFields(fields)
                groups.append(result)
                if result.touched { touchedDomains.insert("music") }
            }
            if let fields = music?.fields("sync") {
                let result = try await resources.music.sync.importTransferFields(fields)
                groups.append(result)
                if result.touched { touchedDomains.insert("music") }
            }
            if let scripts = music?["scripts"] as? [Any] {
                let result = try await resources.music.scripts.importTransferFields(scripts)
                groups.append(result)
                if result.touched { touchedDomains.insert("music") }
            } else if let rawScripts = music?["scripts"], !(rawScripts is NSNull) {
                groups.append(SettingsTransferGroupResult(domain: "music", group: "scripts", unadopted: 1))
            }
            let extras = ios?.fields("novelExtras")
            if let novel = root.fields("novel") {
                let libraryReceipt = try await resources.novelLibrary.importTransferFields(novel, iosNovelExtras: extras)
                groups.append(contentsOf: libraryReceipt.groups)
                if libraryReceipt.groups.contains(where: \.touched) {
                    novelLibraryTouched = true
                    touchedDomains.insert("novelLibrary")
                }
                if let sources = novel["sources"] as? [Any] {
                    let result = try await resources.novelSources.importTransferFields(sources)
                    groups.append(result)
                    if result.touched {
                        novelSourcesTouched = true
                        touchedDomains.insert("novelSources")
                    }
                }
                if let cookies = novel["cookies"] as? [Any] {
                    let result = try await NovelSourceClient(runtime: resources.novelRuntime).importCookiesTransferFields(cookies)
                    groups.append(result)
                }
            } else if let extras {
                let receipt = try await resources.novelLibrary.importIOSNovelExtras(extras)
                groups.append(contentsOf: receipt.groups)
                if receipt.groups.contains(where: \.touched) {
                    novelLibraryTouched = true
                    touchedDomains.insert("novelLibrary")
                }
            }

            var queueChanged = false
            var musicLibraryChanged = false
            var filmChanged = false
            var searchHistoryChanged = false
            if let personalData = root.fields("personalData") {
                if let fields = personalData.fields("music") {
                    let outcome = try await MusicPersonalDataTransfer.importPersonalData(fields, database: resources.database,
                        songs: resources.music.songs, history: resources.music.history, scope: "device")
                    groups.append(contentsOf: outcome.groups)
                    queueChanged = outcome.queueChanged
                    musicLibraryChanged = outcome.collectionsChanged || outcome.historyChanged
                    if musicLibraryChanged { touchedDomains.insert("music") }
                }
                if let fields = personalData.fields("film") {
                    let outcome = try await FilmPersonalDataTransfer.importPersonalData(fields, database: resources.database)
                    groups.append(contentsOf: outcome.groups)
                    filmChanged = outcome.favoritesChanged || outcome.historyChanged || outcome.preferencesChanged
                    if outcome.preferencesChanged {
                        await resources.scriptSession.notifySettingsChanged(.filmPreferences())
                    }
                }
                if let fields = personalData.fields("novel") {
                    let outcome = try await NovelPersonalDataTransfer.importPersonalData(fields, database: resources.database)
                    groups.append(contentsOf: outcome.groups)
                    if outcome.booksChanged {
                        novelLibraryTouched = true
                        touchedDomains.insert("novelLibrary")
                    }
                }
                if let rows = personalData["searchHistory"] as? [Any] {
                    let batch = SearchHistoryRepository.parseTransferFields(rows)
                    let result = try await resources.database.transaction { db in
                        try SearchHistoryRepository.importTransferBatch(batch, db)
                    }
                    groups.append(result)
                    searchHistoryChanged = result.touched
                }
            }

            if let cloudSyncDraft {
                try await CloudSyncSettingsTransfer.applyDraft(cloudSyncDraft, database: resources.database)
                groups.append(SettingsTransferGroupResult(domain: "personalData", group: "cloudSync", applied: 1, touched: true))
            }
            if queueChanged {
                try await resources.music.queue.reloadFromDatabase()
                try await assembly.music?.queue.refresh()
            }
            if touchedDomains.contains("music") || musicLibraryChanged {
                try await assembly.music?.reloadAfterSettingsImport(modeChanged: musicModeChanged)
            }
            if filmChanged {
                try await assembly.filmLibrary.reloadFromDatabase()
                assembly.filmHistory?.reload()
            }
            if novelLibraryTouched { try await assembly.novel?.reloadLocal() }
            if novelSourcesTouched { try await assembly.novel?.refreshSources() }
            if searchHistoryChanged { await assembly.music?.searchHistory.reload() }
            if cloudSyncDraft != nil { await assembly.sync?.reloadProfileAfterSettingsImport() }
            return SettingsTransferReceipt(groups: groups)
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
