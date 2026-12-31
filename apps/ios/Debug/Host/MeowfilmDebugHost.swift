#if os(iOS)
import UIKit
import Darwin
import MeowDebug
import MeowRuntime
import MeowStorage
import MeowMusicFeature
import MeowContracts
import MeowMusicPlatform
import MeowMusicNativeService

/// Application-level Debug host. Instantiated ONLY when `--debug` is present.
final class MeowfilmDebugHost: DebugControlDelegate, @unchecked Sendable {
    let runtime: DebugRuntime
    private var server: DebugHTTPServer?
    @MainActor weak var window: UIWindow?
    @MainActor weak var coordinator: MeowfilmCoordinator?
    @MainActor weak var maintenance: MeowfilmMaintenanceViewController?
    @MainActor var isIsolatedMode: Bool { maintenance != nil && coordinator == nil }
    weak var appDelegate: MeowfilmAppDelegate?
    private let shutdownLock = NSLock()
    private var didShutdown = false
    private var memoryWarningObserver: NSObjectProtocol?

    @MainActor
    init(configuration: DebugLaunchConfiguration, appDelegate: MeowfilmAppDelegate) throws {
        let initialDataRoot: URL
        if let override = configuration.dataRootOverride {
            initialDataRoot = override
        } else {
            let support = try FileManager.default.url(
                for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
            )
            initialDataRoot = support.standardizedFileURL.appendingPathComponent("meowfilm", isDirectory: true)
        }

        let appVersion = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "0.0.0"
        let runtime = try DebugRuntime(
            configuration: configuration, dataRoot: initialDataRoot, appVersion: appVersion
        )
        DebugRuntime.install(runtime)

        self.runtime = runtime
        self.appDelegate = appDelegate
        self.server = DebugHTTPServer(runtime: runtime, delegate: self)
    }

    func start() throws {
        try server?.start()
        shutdownLock.lock()
        if !didShutdown {
            memoryWarningObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main
            ) { [weak self] _ in
                guard let self else { return }
                self.shutdownLock.lock()
                defer { self.shutdownLock.unlock() }
                guard !self.didShutdown else { return }
                let memory = self.runtime.diagnostics.memorySnapshot()
                DebugRuntime.log(.diagnostics, sub: "memory", event: "warning", level: .warn, data: .object([
                    "physFootprintBytes": .uint64(memory.physFootprintBytes),
                    "availableMemoryBytes": memory.availableMemoryBytes.map(DebugJSONValue.uint64) ?? .null,
                    "residentBytes": .uint64(memory.residentBytes)
                ]))
            }
        }
        shutdownLock.unlock()
        DebugRuntime.log(.lifecycle, sub: "debug.host", event: "started", data: .object([
            "sessionId": .string(runtime.session.sessionId), "sessionDir": .string(runtime.session.sessionDir.path),
            "bind": .string(runtime.configuration.bindAddress), "requestedPort": .int(Int(runtime.configuration.port))
        ]))
    }

    @MainActor
    func attach(window: UIWindow?, coordinator: MeowfilmCoordinator?, maintenance: MeowfilmMaintenanceViewController? = nil) {
        self.window = window
        self.coordinator = coordinator
        self.maintenance = maintenance
        DebugRuntime.log(.lifecycle, sub: "debug.host", event: "window.attached", data: .object([
            "windowReady": .bool(isWindowReady), "coordinatorReady": .bool(coordinator != nil), "isolated": .bool(maintenance != nil)
        ]))
    }

    func shutdown(code: Int = 0, clean: Bool = true, lastError: String? = nil) {
        shutdownLock.lock()
        guard !didShutdown else {
            shutdownLock.unlock()
            return
        }
        didShutdown = true
        let memoryWarningObserver = self.memoryWarningObserver
        self.memoryWarningObserver = nil
        shutdownLock.unlock()

        server?.stop()
        if let memoryWarningObserver {
            NotificationCenter.default.removeObserver(memoryWarningObserver)
        }
        DebugRuntime.log(.lifecycle, sub: "debug.host", event: "shutdown", data: .object([ "code": .int(code),
            "clean": .bool(clean), "lastError": .optional(lastError)
        ]))
        runtime.session.markExited(code: code, clean: clean, lastError: lastError)
        runtime.logger.flush()
        runtime.logger.closeAll()
        DebugRuntime.uninstall()
    }

    // MARK: - Session & Config

    @MainActor func debugHealth() async throws -> DebugJSONValue {
        let meta = runtime.session.currentMetadata
        let runtimeStatus = isIsolatedMode ? nil : assembly?.resources?.scriptSession
        var runtimeConnected = false
        var runtimeBaseUrl: String? = nil
        if let runtimeStatus {
            let health = await runtimeStatus.probeDebugHealth()
            if !isIsolatedMode {
                runtimeConnected = health.connected
                runtimeBaseUrl = health.connected ? health.baseUrl : nil
            }
        }
        let fault: DebugJSONValue = maintenance.map { page in
            .object(["dataError": .optional(page.diagnosis.dataErrorCode),
                     "cacheError": .optional(page.diagnosis.cacheErrorCode)])
        } ?? .null
        return .object([ "platform": .string("ios"), "pid": .int(meta.pid), "appVersion": .string(meta.appVersion),
            "sessionId": .string(meta.sessionId), "sessionDir": .string(meta.sessionDir),
            "controlUrl": .string(meta.controlUrl), "uptimeMs": .number((runtime.session.uptimeMs * 100).rounded() / 100),
            "runtimeConnected": .bool(runtimeConnected), "runtimeBaseUrl": .optional(runtimeBaseUrl),
            "windowReady": .bool(isWindowReady), "dataRoot": .string(meta.dataRoot),
            "isolated": .bool(isIsolatedMode), "storageFault": fault
        ])
    }

    @MainActor func debugCapabilities() async throws -> DebugJSONValue {
        if isIsolatedMode {
            return .object([
                "platform": .string("ios"), "targets": .array([.string("app.maintenance")]),
                "actions": .array(MeowfilmMaintenanceViewController.debugActions.map(DebugJSONValue.string))
            ])
        }
        let supportedTargets = [
            "music.home", "music.channels", "music.discovery", "music.personal",
            "music.daily", "music.fm", "music.library", "music.favorites",
            "music.history", "music.archives", "music.playlist", "music.player", "music.queue",
            "library", "library.music", "library.film", "library.novel",
            "film.home", "film.data", "film.detail", "film.playback",
            "novel.home", "novel.data", "novel.book", "novel.reader", "search",
            "settings.general", "settings.general.sync", "settings.general.sync.users",
            "settings.music", "settings.film", "settings.novel", "settings.cache"
        ]
        let unsupportedTargets = [
            "history", "history.film", "history.novel", "settings.media-controls"
        ]
        let actions = [
            "menu.open", "menu.action", "menu.reorder", "menu.close", "section.item.invoke", "section.more", "tab.select",
            "list.item.invoke", "list.load_more", "search.submit",
            "search.history.open", "search.history.close", "search.history.select", "search.history.remove", "search.history.clear",
            "dialog.action", "setting.set", "setting.action", "app.quit",
            "sync.profile.get", "sync.profile.save", "sync.server.setup",
            "sync.connect.resolveInitial", "sync.connect.cancelPending", "sync.password.change",
            "sync.users.list", "sync.users.create", "sync.users.update", "sync.users.delete",
            "sync.package.export", "sync.package.import", "sync.subdir.migrate",
            "sync.trigger", "sync.queues.get", "sync.queues.put",
            "sync.handoff.probe", "sync.handoff.takeover", "sync.disconnect",
            "sync.cookies.publish", "sync.shared.publish"
        ]
        let waitConditions = [
            "idle", "route", "section_count", "row_count", "playback_state", "dialog", "log_event", "images_settled"
        ]
        let diagnostics = [
            "summary", "threads", "gc", "dump", "node/heapsnapshot", "node/cpu-profile", "exceptions"
        ]
        return .object([ "platform": .string("ios"), "targets": .array(supportedTargets.map(DebugJSONValue.string)),
            "unsupportedTargets": .array(unsupportedTargets.map(DebugJSONValue.string)),
            "actions": .array(actions.map(DebugJSONValue.string)),
            "waitConditions": .array(waitConditions.map(DebugJSONValue.string)),
            "diagnostics": .array(diagnostics.map(DebugJSONValue.string)),
            "logCategories": .array(DebugLogCategory.allNames.map(DebugJSONValue.string)), "platformFeatures": .object([
                "navForward": .bool(false), "screenshot": .bool(true), "uiImages": .bool(true), "imagesSettled": .bool(true),
                "fileDownload": .bool(true), "readonlyStorageQuery": .bool(true), "runtimeInvoke": .bool(true),
                "localNetworkBind": .bool(true), "targetNotes": .object([
                    "history": .string("windows_only; on_ios_use_library_film_or_library_novel"),
                    "settings.media-controls": .string("windows_only"), "settings.general.window": .string("windows_only"),
                    "settings.general.shortcuts": .string("windows_only"),
                    "music.history": .string("mapped_to_queue_songs_tab"),
                    "music.archives": .string("mapped_to_queue_playlists_tab"),
                    "music.personal": .string("mapped_to_music_library"),
                    "music.favorites": .string("mapped_to_favorites_collection_or_library")
                ])
            ])
        ])
    }

    func debugUpdateConfig(_ body: [String: DebugJSONValue]) async throws -> DebugJSONValue {
        var newModules: [String]?
        if let rawModules = body["modules"] {
            if let arr = rawModules.arrayValue {
                let strings = arr.compactMap(\.stringValue)
                guard strings.count == arr.count else {
                    throw DebugAPIError.invalidArgument("'modules' must be an array of strings")
                }
                do { newModules = try DebugLaunchConfiguration.parseModulesArray(strings) }
                catch { throw DebugAPIError.invalidArgument(error.localizedDescription) }
            } else if let csv = rawModules.stringValue {
                do { newModules = try DebugLaunchConfiguration.parseModules(csv) }
                catch { throw DebugAPIError.invalidArgument(error.localizedDescription) }
            } else {
                throw DebugAPIError.invalidArgument("'modules' must be string[] or comma-separated string")
            }
        }
        var newInlineLimit: Int?
        if let val = body["inlineLimit"] {
            guard let n = val.intValue, n >= 0 else {
                throw DebugAPIError.invalidArgument("'inlineLimit' must be an integer >= 0")
            }
            newInlineLimit = n
        }
        var newEventLimit: Int?
        if let val = body["eventBytesLimit"] {
            guard let n = val.intValue, n >= 0 else {
                throw DebugAPIError.invalidArgument("'eventBytesLimit' must be an integer >= 0")
            }
            newEventLimit = n
        }
        var newFirstChance: Bool?
        if let val = body["firstChanceExceptions"] {
            guard let b = val.boolValue else {
                throw DebugAPIError.invalidArgument("'firstChanceExceptions' must be boolean")
            }
            newFirstChance = b
        }

        let updated = runtime.session.updateOptions { opts in
            if let newModules { opts.modules = newModules }
            if let newInlineLimit { opts.inlineLimit = newInlineLimit }
            if let newEventLimit { opts.eventBytesLimit = newEventLimit }
            if let newFirstChance { opts.firstChanceExceptions = newFirstChance }
        }
        DebugRuntime.log(.lifecycle, sub: "debug.config", event: "updated", data: DebugJSONValue.fromEncodable(updated))

        var nodeSynced = false
        if let scriptSession = await MainActor.run(body: { self.assembly?.resources?.scriptSession }),
           let client = await scriptSession.connectionIfStarted() {
            nodeSynced = await client.debugSyncConfig(DebugJSONValue.fromEncodable(updated))
        }
        return .object([ "options": DebugJSONValue.fromEncodable(updated), "nodeSynced": .bool(nodeSynced)
        ])
    }

    @MainActor func performDebugQuit() async throws -> DebugJSONValue {
        DebugRuntime.log(.uiAction, sub: "debug.action", event: "app.quit")
        try await maintenance?.cancelActivePreviewIfNeeded()
        let (lastError, state) = await self.drainForQuit()
        let clean = (lastError == nil)
        server?.scheduleAfterNextResponse { [weak self] in
            self?.shutdown(code: 0, clean: clean, lastError: lastError)
            Darwin.exit(0)
        }
        return .object([ "action": .string("app.quit"), "result": .object([ "requested": .bool(true),
                "cleanDrain": .bool(clean), "lastError": .optional(lastError)
            ]), "state": state
        ])
    }

    private func requireResources() async throws -> MeowfilmResources {
        let resources = await MainActor.run { appDelegate?.assembly?.resources }
        guard let resources else {
            throw DebugAPIError.invalidState("Application resources are not initialized yet")
        }
        return resources
    }

    private func requireRuntimeClient() async throws -> RuntimeHTTPClient {
        let resources = try await requireResources()
        do {
            return try await resources.scriptSession.connection()
        } catch {
            throw DebugAPIError.runtimeUnavailable("Embedded Node runtime is unavailable: \(error.localizedDescription)")
        }
    }

    // MARK: - Runtime Invoke & Read-Only SQLite Query

    @MainActor func debugRuntimeInvoke(_ body: [String: DebugJSONValue]) async throws -> DebugJSONValue {
        if isIsolatedMode { throw DebugAPIError.runtimeUnavailable("RUNTIME_UNAVAILABLE") }
        let method = body["method"]?.stringValue
        let module = body["module"]?.stringValue
        let operation = body["operation"]?.stringValue
        let input = body["input"] ?? .object([:])
        let timeoutMs = body["timeoutMs"]?.intValue

        let resolved = try RuntimeHTTPClient.resolveDebugInvokeTarget(
            method: method, module: module, operation: operation
        )
        let client = try await requireRuntimeClient()
        return try await client.debugInvoke(
            method: nil, module: resolved.module, operation: resolved.operation, input: input, timeoutMs: timeoutMs
        )
    }

    @MainActor func debugStorageQuery(_ body: [String: DebugJSONValue]) async throws -> DebugJSONValue {
        if isIsolatedMode { throw DebugAPIError.invalidState("Storage query unavailable in isolated mode") }
        guard let sql = body["sql"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !sql.isEmpty else {
            throw DebugAPIError.invalidArgument("storage/query requires non-empty string 'sql'")
        }
        let dbName: String
        if let rawDB = body["db"] {
            guard let parsed = rawDB.stringValue, parsed == "data" || parsed == "cache" else {
                throw DebugAPIError.invalidArgument("storage/query 'db' must be 'data' or 'cache'")
            }
            dbName = parsed
        } else {
            dbName = "data"
        }
        let params: [DebugJSONValue]
        if let rawParams = body["params"] {
            guard let arr = rawParams.arrayValue else {
                throw DebugAPIError.invalidArgument("storage/query 'params' must be a JSON array")
            }
            params = arr
        } else {
            params = []
        }
        let maxRows: Int
        if let rawMax = body["maxRows"] {
            guard let parsed = rawMax.intValue, parsed >= 1 else {
                throw DebugAPIError.invalidArgument("storage/query 'maxRows' must be an integer >= 1")
            }
            maxRows = min(parsed, 5000)
        } else {
            maxRows = 200
        }
        let resources = try await requireResources()
        let targetDB = dbName == "cache" ? resources.cacheDatabase : resources.database
        do {
            let result = try await targetDB.debugReadOnlyQuery(sql: sql, params: params, maxRows: maxRows)
            return result.toJSON()
        } catch SQLiteStorageError.invalidQuery(let message) {
            throw DebugAPIError.invalidArgument(message)
        }
    }

    // MARK: - Diagnostics

    private func fetchNodeDiagnostics() async -> DebugJSONValue {
        if let resources = await MainActor.run(body: { appDelegate?.assembly?.resources }),
           let client = await resources.scriptSession.connectionIfStarted() {
            return await client.debugNodeDiagnostics()
        }
        return .object(["available": .bool(false), "reason": .string("RUNTIME_NOT_STARTED")])
    }

    func debugDiagSummary() async -> DebugJSONValue {
        let memory = runtime.diagnostics.memorySnapshot()
        let nativeLeases = await collectActiveLeases()
        let nodeDiag = await fetchNodeDiagnostics()
        let artworkCacheStats: DebugJSONValue
        if let cache = await MainActor.run(body: { appDelegate?.assembly?.resources?.artworkByteCache }) {
            artworkCacheStats = await cache.debugStats()
        } else {
            artworkCacheStats = .null
        }
        let meta = runtime.session.currentMetadata
        return .object([ "platform": .string("ios"), "pid": .int(meta.pid),
            "uptimeMs": .number((runtime.session.uptimeMs * 100).rounded() / 100), "native": .object([
                "memory": memory.toJSON(), "threadCount": .int(memory.threadCount), "fdCount": .int(memory.fdCount),
                "leases": nativeLeases, "artworkByteCache": artworkCacheStats
            ]), "node": nodeDiag
        ])
    }

    func debugDiagThreads() async -> DebugJSONValue {
        let (mainStack, mainMach): ([String], mach_port_t) = await MainActor.run {
            (Thread.callStackSymbols, pthread_mach_thread_np(pthread_self()))
        }
        let threads = runtime.diagnostics.threadsSnapshot(mainThreadStack: mainStack, mainMachThread: mainMach)
        let nodeDiag = await fetchNodeDiagnostics()
        return .object([ "platform": .string("ios"), "threadCount": .int(threads.count), "threads": .array(threads),
            "node": nodeDiag
        ])
    }

    func debugDiagGC() async -> DebugJSONValue {
        let before = runtime.diagnostics.memorySnapshot()

        URLCache.shared.removeAllCachedResponses()
        let musicModel = await MainActor.run { () -> MusicFeature? in
            autoreleasepool {
                appDelegate?.assembly?.initializedFilmImagesForDiagnostics?.debugClearMemoryCache()
                appDelegate?.assembly?.musicImages.debugClearMemoryCache()
                appDelegate?.assembly?.novel?.images.debugClearMemoryCache()
            }
            return appDelegate?.assembly?.music
        }
        await musicModel?.debugClearMemoryCaches()

        var nodeGC: DebugJSONValue = .object([ "available": .bool(false), "reason": .string("RUNTIME_NOT_STARTED")
        ])
        if let resources = await MainActor.run(body: { appDelegate?.assembly?.resources }),
           let client = await resources.scriptSession.connectionIfStarted() {
            nodeGC = await client.debugNodeGC()
        }

        let after = runtime.diagnostics.memorySnapshot()
        let deltaFootprint = Int64(before.physFootprintBytes) - Int64(after.physFootprintBytes)
        let deltaResident = Int64(before.residentBytes) - Int64(after.residentBytes)

        DebugRuntime.log(.diagnostics, sub: "gc", event: "complete", data: .object([
            "beforePhysFootprintBytes": .uint64(before.physFootprintBytes),
            "afterPhysFootprintBytes": .uint64(after.physFootprintBytes), "freedPhysFootprintBytes": .integer(deltaFootprint)
        ]))

        return .object([ "before": before.toJSON(), "after": after.toJSON(),
            "freedPhysFootprintBytes": .integer(deltaFootprint), "freedResidentBytes": .integer(deltaResident),
            "node": nodeGC
        ])
    }

    func debugDiagDump(_ body: [String: DebugJSONValue]) async throws -> DebugJSONValue {
        let mode = body["mode"]?.stringValue?.lowercased() ?? "mini"
        guard mode == "mini" || mode == "full" || mode == "heap" else {
            throw DebugAPIError.invalidArgument("Invalid diag/dump mode: \(mode) (expected mini, full, or heap)")
        }
        let defaultVMLimit = mode == "mini" ? 256 : 1024
        let vmLimit = min(max(body["vmRegionLimit"]?.intValue ?? defaultVMLimit, 16), 2048)
        let summary = await debugDiagSummary()
        let threads = await debugDiagThreads()
        let vmRegions = runtime.diagnostics.vmRegionsSummary(limit: vmLimit)
        let exceptions = runtime.exceptionBuffer.snapshot(limit: 100, kind: "all")
        let uiState = await self.debugUIState()
        let playback = await self.playbackSnapshot()

        let report: DebugJSONValue = .object([ "schemaVersion": .int(1), "generatedAt": .string(DebugTimestamp.iso8601UTC()),
            "sessionId": .string(runtime.session.sessionId), "mode": .string(mode), "summary": summary, "threads": threads,
            "vmRegions": vmRegions, "exceptions": .array(exceptions), "uiState": uiState, "playback": playback
        ])
        let data = try report.encode(pretty: true)
        let saved = try runtime.session.saveDump(kind: "ios-diag", ext: "json", data: data)

        DebugRuntime.log(.diagnostics, sub: "dump", event: "saved", data: .object([ "path": .string(saved.relativePath),
            "relativePath": .string(saved.relativePath), "mode": .string(mode), "bytes": .int(data.count)
        ]))

        return .object([ "path": .string(saved.relativePath), "relativePath": .string(saved.relativePath),
            "absolutePath": .string(saved.absoluteURL.path), "mode": .string(mode), "bytes": .int(data.count),
            "summary": summary
        ])
    }

    @MainActor func debugDiagNodeHeapSnapshot() async throws -> DebugJSONValue {
        if isIsolatedMode { throw DebugAPIError.runtimeUnavailable("RUNTIME_UNAVAILABLE") }
        let client = try await requireRuntimeClient()
        return try await client.debugNodeHeapSnapshot()
    }

    @MainActor func debugDiagNodeCPUProfile(_ body: [String: DebugJSONValue]) async throws -> DebugJSONValue {
        if isIsolatedMode { throw DebugAPIError.runtimeUnavailable("RUNTIME_UNAVAILABLE") }
        let durationMs: Int
        if let rawDuration = body["durationMs"] {
            guard let parsed = rawDuration.intValue, parsed >= 500, parsed <= 60000 else {
                throw DebugAPIError.invalidArgument("durationMs must be an integer between 500 and 60000")
            }
            durationMs = parsed
        } else {
            durationMs = 5000
        }
        let client = try await requireRuntimeClient()
        return try await client.debugNodeCPUProfile(durationMs: durationMs)
    }

    func debugDiagExceptions(limit: Int, kind: String) -> DebugJSONValue {
        let items = runtime.exceptionBuffer.snapshot(limit: limit, kind: kind)
        return .object([ "kind": .string(kind), "count": .int(items.count), "items": .array(items)
        ])
    }

    // MARK: - Active Business Leases

    private func probe(_ operation: () async throws -> DebugJSONValue) async -> DebugJSONValue {
        do { return try await operation() }
        catch { return .object(["error": .string(error.localizedDescription)]) }
    }

    private func collectActiveLeases() async -> DebugJSONValue {
        let (playbackSnap, filmMediaSnap, filmImagesStats, musicImagesStats, novelImagesStats, filmModelsCount, resources, musicModel, appearance) = await MainActor.run {
            let assembly = appDelegate?.assembly
            return (
                assembly?.musicPlayback.debugSnapshot(), assembly?.filmMediaForDiagnostics?.debugSnapshot(),
                assembly?.initializedFilmImagesForDiagnostics?.debugCacheStats(), assembly?.musicImages.debugCacheStats(),
                assembly?.novel?.images.debugCacheStats(), assembly?.activeFilmModels.count ?? 0, assembly?.resources,
                assembly?.music, assembly?.appearance
            )
        }
        let runtimeStatus: DebugJSONValue
        if let session = resources?.scriptSession {
            runtimeStatus = await session.debugStatus()
        } else {
            runtimeStatus = .object(["connected": .bool(false), "started": .bool(false)])
        }
        let audioCacheStats = await probe { try await resources?.musicAudioCache?.debugCacheStats() ?? .null }
        let presentationCacheStats = await probe { try await resources?.musicPresentationCache.debugStats() ?? .null }
        let discoveryCacheStats = await probe { try await resources?.music.matcher.debugStats() ?? .null }
        let homeSnapshotStats = await probe { try await resources?.music.homeSnapshot.debugStats() ?? .null }
        let songPaletteStats = await probe { try await appearance?.debugPaletteStats() ?? .null }
        let musicMemoryStats = await musicModel?.debugCacheStats() ?? .null
        return .object([ "playback": playbackSnap ?? .null, "filmMedia": filmMediaSnap ?? .null,
            "filmImagesCache": filmImagesStats ?? .null, "musicImagesCache": musicImagesStats ?? .null,
            "novelImagesCache": novelImagesStats ?? .null, "uiMetrics": .object(DebugUIMetrics.shared.snapshot()),
            "activeFilmModelsCount": .int(filmModelsCount), "musicAudioFileCache": audioCacheStats,
            "musicPresentationCache": presentationCacheStats, "musicSourceDiscoveryCache": discoveryCacheStats,
            "musicHomeSnapshot": homeSnapshotStats, "musicSongPalettes": songPaletteStats,
            "musicMemoryCaches": musicMemoryStats, "runtimeSession": runtimeStatus
        ])
    }
}
#endif
