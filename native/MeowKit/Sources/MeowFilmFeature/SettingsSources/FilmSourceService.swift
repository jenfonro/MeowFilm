import Foundation
import MeowContracts
import MeowJSON
import MeowDebug
import MeowRuntime
import MeowStorage

/// App-scoped owner. Local state works before Node is available; all durable
/// mutations commit before publishing a snapshot. The runtime is borrowed.
public actor FilmSourceService {
    let transport: CatScriptTransport
    private let settingsRepository: FilmSettingsRepository
    private let settings: CatSourceSettings
    private let localInput: CatLocalSourceInput
    private let repository: FilmSourceRepository
    private var revision = 0
    private var document = FilmSourceState()
    private let observeConnection: @Sendable () async -> RuntimeHTTPClient?
    private let notifySettingsChanged: @Sendable (RuntimeSettingsChange) async -> RuntimeSettingsDelivery
    private var runtimeObservation: (UUID, Task<Void, Never>)?
    private var initialized = false
    private var closed = false
    private var preparing = false
    private var active: [UUID: @Sendable () -> Void] = [:]
    private var drains: [CheckedContinuation<Void, Never>] = []
    private var managementBusy = false
    private var managementWaiters: [CheckedContinuation<Void, Never>] = []
    private var changingCats: Set<String> = []
    private var probes: [FilmSourceKey: (UUID, Task<FilmSourceDetection, Error>)] = [:]
    private var observers: [UUID: AsyncStream<FilmSourceSnapshot>.Continuation] = [:]
    public private(set) var snapshot = FilmSourceSnapshot(cats: [], videos: [], runtimeError: nil)

    public init(transport: CatScriptTransport, database: SQLiteDatabase,
                settingsRepository: FilmSettingsRepository, runtimeSourceRoot: URL,
                observeConnection: @escaping @Sendable () async -> RuntimeHTTPClient? = { nil },
                notifySettingsChanged: @escaping @Sendable (RuntimeSettingsChange) async -> RuntimeSettingsDelivery = { _ in .runtimeNotStarted }) {
        self.transport = transport; self.repository = FilmSourceRepository(database: database)
        self.settingsRepository = settingsRepository
        self.settings = CatSourceSettings(repository: settingsRepository)
        self.localInput = CatLocalSourceInput(runtimeRoot: runtimeSourceRoot)
        self.observeConnection = observeConnection
        self.notifySettingsChanged = notifySettingsChanged
    }

    public func snapshots() -> AsyncStream<FilmSourceSnapshot> {
        let id = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            if closed { continuation.finish(); return }
            observers[id] = continuation
            continuation.yield(snapshot)
            continuation.onTermination = { [weak self] _ in Task { await self?.removeObserver(id) } }
        }
    }

    private func removeObserver(_ id: UUID) { observers[id] = nil }
    private func publish(_ value: FilmSourceSnapshot) {
        guard snapshot != value else { return }
        snapshot = value
        for observer in observers.values { observer.yield(value) }
    }

    public func initialize() async throws {
        try available()
        try await load()
        observeStartedRuntime()
    }

    public func readPanInterception() async throws -> [PanProviderID: Bool] {
        try await run { try await self.settings.readPanInterception() }
    }

    public func savePanInterception(_ provider: PanProviderID, enabled: Bool) async throws -> [PanProviderID: Bool] {
        try await run {
            let saved = try await self.settings.savePanInterception(provider, enabled: enabled)
            if let change = saved.change { await self.notifySettingsChanged(change) }
            await self.panInterceptionChanged()
            return saved.value
        }
    }

    private func panInterceptionChanged() {
        cancelDetections()
        observeStartedRuntime()
    }

    private func ensureBuiltinDouban(_ videos: [FilmVideoSource]) -> [FilmVideoSource] {
        var result = videos
        if let index = result.firstIndex(where: \.isBuiltin) {
            var builtin = FilmVideoSource.builtinDouban()
            builtin.options.enabled = result[index].options.enabled
            builtin.options.homeVisible = result[index].options.homeVisible
            builtin.order = result[index].order
            result[index] = builtin
        } else {
            let builtin = snapshot.videos.first(where: \.isBuiltin) ?? .builtinDouban()
            result.insert(builtin, at: min(max(builtin.order, 0), result.count))
            for index in result.indices { result[index].order = index }
        }
        return result
    }

    private func load() async throws {
        let configured = try await settings.read()
        if initialized { applyConfiguration(configured, received: snapshot.cats); return }
        let (loaded, revision) = try await repository.load()
        cancelDetections()
        document = loaded; self.revision = revision; initialized = true
        let cats = configured.map { input in
            emptyCat(input)
        }
        let ids = Set(configured.map(\.installationId))
        let deleted = Set(loaded.deleted).subtracting([FilmVideoSource.builtinDoubanKey])
        let videos = loaded.videos.filter { $0.isBuiltin || (ids.contains($0.key.installationId) && !deleted.contains($0.key)) }
        publish(.init(cats: cats, videos: ensureBuiltinDouban(sorted(videos)), runtimeError: snapshot.runtimeError))
    }

    private func videoSettingsEqual(_ a: [FilmVideoSource], _ b: [FilmVideoSource]) -> Bool {
        a.count == b.count && zip(a, b).allSatisfy { lhs, rhs in
            lhs.key == rhs.key && lhs.name == rhs.name && lhs.order == rhs.order && lhs.options == rhs.options
        }
    }

    private func commit(cats: [FilmCatSource], videos: [FilmVideoSource], deleted: Set<FilmSourceKey>,
                        videoAction: String? = nil, videoKeys: [RuntimeVideoSourceKey]? = nil, notify: Bool = true) async throws {
        try Task.checkCancellation()
        let videos = ensureBuiltinDouban(videos)
        let candidate = FilmSourceState(videos: videos,
            deleted: deleted.subtracting([FilmVideoSource.builtinDoubanKey]).sorted(by: FilmSourceKey.ordered))
        let videosChanged = !videoSettingsEqual(document.videos, candidate.videos)
        let deletionsChanged = document.deleted != candidate.deleted
        if candidate != document {
            do { revision = try await repository.save(candidate, previous: document, expected: revision) }
            catch {
                initialized = false
                throw error
            }
            if notify && (videosChanged || deletionsChanged) {
                let changedKeys = videoKeys ?? Set(document.videos.map(\.key) + candidate.videos.map(\.key))
                    .filter { key in
                        let before = document.videos.filter { $0.key == key }
                        let after = candidate.videos.filter { $0.key == key }
                        return !videoSettingsEqual(before, after) ||
                            document.videos.firstIndex(where: { $0.key == key }) != candidate.videos.firstIndex(where: { $0.key == key })
                    }
                    .sorted(by: FilmSourceKey.ordered)
                    .map { RuntimeVideoSourceKey(installationId: $0.installationId, siteKey: $0.siteKey) }
                await settingsRepository.notifyVideoSourcesChanged(action: videoAction, keys: changedKeys)
            }
        }
        document = candidate; initialized = true
        publish(.init(cats: cats, videos: videos, runtimeError: snapshot.runtimeError))
    }

    public func start() async throws {
        try await run {
            do {
                try await self.managed {
                    _ = try await self.transport.call("start")
                    try await self.synchronize()
                    try await self.convergeTransitionalCats { try await self.synchronize() }
                }
            } catch {
                if !(error is CancellationError), !Task.isCancelled { await self.reportRuntime(error) }
                throw error
            }
        }
    }

    private func hasTransitionalCats() -> Bool {
        snapshot.cats.contains { $0.state == "starting" || $0.state == "stopping" }
    }

    private func convergeTransitionalCats(_ step: () async throws -> Void) async throws {
        guard hasTransitionalCats() else { return }
        let deadline = ContinuousClock().now.advanced(by: .seconds(30))
        while hasTransitionalCats(), ContinuousClock().now < deadline, !Task.isCancelled {
            try await ContinuousClock().sleep(for: .milliseconds(250))
            try Task.checkCancellation()
            try await step()
        }
    }

    public func refresh() async throws {
        try await runMutation { try await self.synchronize() }
        observeStartedRuntime()
    }

    public func reorderVideos(_ orderedKeys: [FilmSourceKey]) async throws {
        try await runMutation { try await self.reorderVideosCore(orderedKeys, homeOnly: false) }
    }

    public func reorderHomeVideos(_ orderedKeys: [FilmSourceKey]) async throws {
        try await runMutation { try await self.reorderVideosCore(orderedKeys, homeOnly: true) }
    }

    private func reorderVideosCore(_ orderedKeys: [FilmSourceKey], homeOnly: Bool) async throws {
        let movable = homeOnly ? snapshot.homeVideos : snapshot.videos
        let current = snapshot.videos
        let visibleKeys = Set(movable.map(\.key))
        var remaining = Dictionary(uniqueKeysWithValues: movable.map { ($0.key, $0) })
        var ordered = orderedKeys.compactMap { remaining.removeValue(forKey: $0) }
        ordered.append(contentsOf: movable.compactMap { remaining.removeValue(forKey: $0.key) })
        var reordered = current
        let slots = current.indices.filter { visibleKeys.contains(current[$0].key) }
        for (slot, video) in zip(slots, ordered) { reordered[slot] = video }
        for index in reordered.indices { reordered[index].order = index }
        try await commit(cats: snapshot.cats, videos: reordered, deleted: Set(document.deleted), videoAction: "reorder")
    }

    public func importLocal(name: String, fileURL: URL) async throws -> FilmCatSource {
        try await runMutation {
            let source = try await Self.readSource(fileURL)
            return try await self.importLocalCore(name: name, source: source)
        }
    }

    public func importLocal(name: String, source: String) async throws -> FilmCatSource {
        try await runMutation { try await self.importLocalCore(name: name, source: source) }
    }

    private func importLocalCore(name: String, source: String) async throws -> FilmCatSource {
        try CatSourceSettings.validateSource(name: name, type: "local", url: nil)
        let hash = try localInput.prepare(source)
        return try await importConfigurationCore(name: name, type: "local", url: nil, hash: hash)
    }

    public func importNetwork(name: String, sourceURL: String) async throws -> FilmCatSource {
        try CatSourceSettings.validateSource(name: name, type: "network", url: sourceURL)
        let url = Self.normalizedSourceURL(sourceURL)
        return try await runMutation {
            try await self.importConfigurationCore(name: name, type: "network", url: url, hash: nil)
        }
    }

    private static func normalizedSourceURL(_ value: String) -> String {
        var components = URLComponents(string: CatSourceSettings.trim(value))!
        components.scheme = components.scheme?.lowercased()
        components.host = components.host?.lowercased()
        if components.scheme == "https" && components.port == 443 || components.scheme == "http" && components.port == 80 {
            components.port = nil
        }
        if components.path.isEmpty { components.path = "/" }
        return components.url!.standardized.absoluteString
    }

    private func importConfigurationCore(name: String, type: String, url: String?, hash: String?) async throws -> FilmCatSource {
        let inputs = try await self.settings.read()
        let existing = inputs.first { input in
            guard input.sourceType == type else { return false }
            if type == "local" { return input.localHash == hash }
            return input.sourceUrl.map(Self.normalizedSourceURL) == url
        }
        let id = existing?.installationId ?? UUID().uuidString.lowercased()
        let result = try await self.saveConfiguration(id) { current in
            guard current == inputs else { throw FilmSourceError(code: "STORAGE_CONFLICT") }
            var next = CatSourceConfiguration(installationId: id, name: CatSourceSettings.trim(name), sourceType: type,
                sourceUrl: url, localPath: nil, localHash: hash, enabled: existing?.enabled ?? true,
                inputRevision: existing.map { CatSourceSettings.nextRevision($0.inputRevision) } ?? 1)
            if let existing { next.localPath = existing.localPath }
            return existing == nil ? current + [next] : current.map { $0.installationId == id ? next : $0 }
        }
        let previousDeleted = document.deleted
        let deleted = Set(previousDeleted.filter { $0.installationId != id })
        try await self.commit(cats: self.snapshot.cats, videos: self.snapshot.videos, deleted: deleted, videoAction: "sync", notify: false)
        if deleted.count != previousDeleted.count { await self.notifySettingsChanged(.filmVideoSources(action: "sync")) }
        observeStartedRuntime()
        return result
    }

    public func editCat(_ installationId: String, name: String, sourceURL: String? = nil) async throws -> FilmCatSource {
        try available(); try await load()
        let cat = try findCat(installationId)
        return try await editCat(installationId, name: name, sourceType: cat.sourceType,
            sourceURL: sourceURL ?? cat.sourceUrl)
    }

    public func editCat(_ installationId: String, name: String, sourceType: String,
                        sourceURL: String? = nil, fileURL: URL? = nil) async throws -> FilmCatSource {
        try CatSourceSettings.validateSource(name: name, type: sourceType, url: sourceURL)
        try available(); try await load()
        let previous = try await configuredCat(installationId)
        return try await runMutation {
            let source: String?
            if let fileURL { source = try await Self.readSource(fileURL) } else { source = nil }
            return try await self.editCore(previous, name: name, type: sourceType, url: sourceURL, source: source)
        }
    }

    public func editCat(_ installationId: String, name: String, sourceType: String,
                        sourceURL: String? = nil, source: String) async throws -> FilmCatSource {
        try available(); try await load()
        let previous = try await configuredCat(installationId)
        return try await runMutation {
            try await self.editCore(previous, name: name, type: sourceType, url: sourceURL, source: source)
        }
    }

    private func editCore(_ previous: CatSourceConfiguration, name: String, type: String,
                          url: String?, source: String?) async throws -> FilmCatSource {
        try CatSourceSettings.validateSource(name: name, type: type, url: url)
        guard source == nil || type == "local" else { throw FilmSourceError(code: "INVALID_SOURCE") }
        let hash = try source.map { try localInput.prepare($0) }
        return try await saveConfiguration(previous.installationId) { inputs in
            guard inputs.first(where: { $0.installationId == previous.installationId }) == previous else {
                throw FilmSourceError(code: "STORAGE_CONFLICT")
            }
            var next = previous
            next.name = CatSourceSettings.trim(name); next.sourceType = type; next.sourceUrl = url
            next.localPath = type == "local" && source == nil && previous.sourceType == "local" ? previous.localPath : nil
            next.localHash = type == "local" ? hash ?? (previous.sourceType == "local" ? previous.localHash : nil) : nil
            guard type != "local" || next.localHash != nil else { throw FilmSourceError(code: "INVALID_SOURCE") }
            if !next.hasSameInput(as: previous) { next.inputRevision = CatSourceSettings.nextRevision(previous.inputRevision) }
            return inputs.map { $0.installationId == previous.installationId ? next : $0 }
        }
    }

    public func updateCat(_ installationId: String, fileURL: URL? = nil) async throws -> FilmCatSource {
        try available(); try await load()
        let cat = try findCat(installationId)
        if cat.sourceType == "local" {
            guard let fileURL else { throw FilmSourceError(code: "INVALID_SOURCE") }
            return try await editCat(installationId, name: cat.name, sourceType: "local", fileURL: fileURL)
        }
        guard fileURL == nil else { throw FilmSourceError(code: "INVALID_SOURCE") }
        return try await updateCat(installationId, source: nil)
    }

    public func updateCat(_ installationId: String, source: String?) async throws -> FilmCatSource {
        try available(); try await load()
        let cat = try findCat(installationId)
        if cat.sourceType == "local" {
            guard let source else { throw FilmSourceError(code: "INVALID_SOURCE") }
            return try await editCat(installationId, name: cat.name, sourceType: "local", source: source)
        }
        guard source == nil else { throw FilmSourceError(code: "INVALID_SOURCE") }
        return try await runMutation {
            try await self.manageCore(installationId) {
                try await self.transport.call("update", ["installationId": .string(installationId)])
            }
        }
    }

    public func restartCat(_ installationId: String) async throws -> FilmCatSource {
        try await runMutation {
            try await self.manageCore(installationId) {
                guard try await self.findCat(installationId).enabled else { throw FilmSourceError(code: "DISABLED") }
                return try await self.transport.call("restart", ["installationId": .string(installationId)])
            }
        }
    }

    public func enableCat(_ installationId: String, enabled: Bool) async throws -> FilmCatSource {
        try await runMutation {
            try await self.saveConfiguration(installationId) { inputs in
                guard inputs.contains(where: { $0.installationId == installationId }) else { throw FilmSourceError(code: "NOT_FOUND") }
                return inputs.map { input in
                    var next = input
                    if input.installationId == installationId { next.enabled = enabled }
                    return next
                }
            }
        }
    }

    private func manageCore(_ id: String,
                            operation: @Sendable () async throws -> RuntimeValue) async throws -> FilmCatSource {
        try nonempty(id)
        let before = try await configuredCat(id)
        invalidateCat(id); changingCats.insert(id)
        defer { changingCats.remove(id) }
        do {
            _ = try await operation()
            try Task.checkCancellation()
        } catch {
            if !(error is CancellationError), !Task.isCancelled {
                do { try await synchronize() }
                catch { DebugRuntime.logError(.filmCatalog, sub: "sources", event: "manage.reconcile.error", error: error) }
            }
            throw error
        }
        try await synchronize()
        let current = try await configuredCat(id)
        guard current.hasSameInput(as: before), current.inputRevision == before.inputRevision,
              current.enabled == before.enabled else { throw CancellationError() }
        let result = try findCat(id)
        if result.state == "starting" || result.state == "stopping" {
            observeStartedRuntime()
        }
        return result
    }

    public func deleteCat(_ installationId: String) async throws {
        try await runMutation {
            try await self.removeConfiguration(installationId)
        }
    }

    private func configuredCat(_ id: String) async throws -> CatSourceConfiguration {
        guard let input = try await settings.read().first(where: { $0.installationId == id }) else {
            throw FilmSourceError(code: "NOT_FOUND")
        }
        return input
    }

    private func saveConfiguration(_ id: String,
                                   edit: @escaping @Sendable ([CatSourceConfiguration]) throws -> [CatSourceConfiguration]) async throws -> FilmCatSource {
        try available(); try Task.checkCancellation()
        let saved = try await settings.change(edit)
        // A failed cache write or runtime request cannot revoke this native commit.
        applyConfiguration(saved.value, received: snapshot.cats)
        let cat = try findCat(id)
        if let change = saved.change { await notifySettingsChanged(change) }
        observeStartedRuntime()
        return cat
    }

    private func removeConfiguration(_ id: String) async throws {
        try available(); try Task.checkCancellation()
        let saved = try await settings.change { inputs in
            guard inputs.contains(where: { $0.installationId == id }) else { throw FilmSourceError(code: "NOT_FOUND") }
            return inputs.filter { $0.installationId != id }
        }
        applyConfiguration(saved.value, received: snapshot.cats)
        if let change = saved.change { await notifySettingsChanged(change) }
        observeStartedRuntime()
    }

    private func emptyCat(_ input: CatSourceConfiguration) -> FilmCatSource {
        .init(installationId: input.installationId, name: input.name, sourceType: input.sourceType,
            sourceUrl: input.sourceUrl, enabled: input.enabled, state: input.enabled ? "stopped" : "disabled",
            inputRevision: input.inputRevision)
    }

    private func configuredCats(_ configured: [CatSourceConfiguration], received: [FilmCatSource]) -> [FilmCatSource] {
        configured.map { input in
            let cached = snapshot.cats.first { $0.installationId == input.installationId }
            var observed = received.first { $0.installationId == input.installationId }
            if let previous = cached, input.matches(previous), let candidate = observed,
               input.matches(candidate), candidate.generation < previous.generation {
                observed = previous
            }
            let current = observed.map(input.matches) == true
            let value = current ? observed! : cached ?? emptyCat(input)
            let sameInput = current || value.inputRevision == input.inputRevision
            return FilmCatSource(installationId: input.installationId, name: input.name, sourceType: input.sourceType,
                sourceUrl: input.sourceUrl, enabled: input.enabled, importedAt: value.importedAt, updatedAt: value.updatedAt,
                updateState: sameInput ? value.updateState : "idle", updateError: sameInput ? value.updateError : nil,
                generation: current ? value.generation : 0,
                state: current ? value.state : input.enabled ? "stopped" : "disabled",
                sourceHash: value.sourceHash, error: current ? value.error : nil,
                sites: current && value.canDetect ? value.sites : cached?.sites ?? value.sites,
                inputRevision: input.inputRevision, managementUrl: current && value.state == "ready" ? value.managementUrl : nil)
        }
    }

    private func applyConfiguration(_ configured: [CatSourceConfiguration], received: [FilmCatSource]) {
        let cats = configuredCats(configured, received: received), ids = Set(configured.map(\.installationId))
        for previous in snapshot.cats {
            let current = cats.first { $0.installationId == previous.installationId }
            if current == nil || current?.inputRevision != previous.inputRevision || current?.enabled != previous.enabled {
                invalidateCat(previous.installationId)
            }
        }
        publish(.init(cats: cats, videos: snapshot.videos.filter { $0.isBuiltin || ids.contains($0.key.installationId) },
            runtimeError: snapshot.runtimeError))
    }

    public func deleteVideo(_ key: FilmSourceKey) async throws {
        try await runMutation { try await self.deleteVideoCore(key) }
    }

    private func deleteVideoCore(_ key: FilmSourceKey) async throws {
        guard key != FilmVideoSource.builtinDoubanKey else { throw FilmSourceError(code: "INVALID_ARGUMENT") }
        _ = try findVideo(key)
        cancelDetection(key)
        var deleted = Set(document.deleted); deleted.insert(key)
        try await commit(cats: snapshot.cats, videos: snapshot.videos.filter { $0.key != key }, deleted: deleted,
            videoAction: "remove", videoKeys: [.init(installationId: key.installationId, siteKey: key.siteKey)])
    }

    public func saveVideoOptions(_ key: FilmSourceKey, options: FilmVideoOptions, order: Int? = nil) async throws {
        try await runMutation { try await self.saveVideoOptionsCore(key, options: options, order: order) }
    }

    private func saveVideoOptionsCore(_ key: FilmSourceKey, options: FilmVideoOptions, order: Int?) async throws {
        let previous = try findVideo(key)
        var options = options
        if previous.isBuiltin { options.searchEnabled = false; options.aggregateImages = false }
        if previous.isConfigSite { options.searchEnabled = false; options.aggregateImages = false }
        if !options.enabled || !options.searchEnabled { options.aggregateImages = false }
        var videos = snapshot.videos.map { original in
            var video = original
            if video.key == key { video.options = options; video.order = order ?? video.order }
            else if options.aggregateImages { video.options.aggregateImages = false }
            return video
        }
        videos.sort { a, b in
            if a.order != b.order { return a.order < b.order }
            return order != nil && a.key == key && b.key != key
        }
        try await commit(cats: snapshot.cats, videos: videos, deleted: Set(document.deleted),
            videoAction: order != nil && previous.options == options ? "reorder" : "upsert")
    }

    public func setVideosEnabled(installationId: String?, onlySiteKeys: Set<String>?, enableSiteKeys: Set<String>?, disableSiteKeys: Set<String>?) async throws -> [FilmVideoSource] {
        try await runMutation { try await self.setVideosEnabledCore(
            installationId: installationId,
            onlySiteKeys: onlySiteKeys,
            enableSiteKeys: enableSiteKeys,
            disableSiteKeys: disableSiteKeys
        ) }
    }

    private func setVideosEnabledCore(installationId: String?, onlySiteKeys: Set<String>?, enableSiteKeys: Set<String>?, disableSiteKeys: Set<String>?) async throws -> [FilmVideoSource] {
        let videos = snapshot.videos
        let scopedVideos = installationId.map { id in videos.filter { $0.key.installationId == id } } ?? videos
        guard !scopedVideos.isEmpty else { throw FilmSourceError(code: "NOT_FOUND", message: "未找到该猫源对应的视频源") }
        let scopedKeys = Set(scopedVideos.map(\.key.siteKey))
        for keys in [onlySiteKeys, enableSiteKeys, disableSiteKeys].compactMap({ $0 }) {
            for key in keys where !scopedKeys.contains(key) { throw FilmSourceError(code: "NOT_FOUND", message: "未找到对应视频源") }
        }
        let updated = videos.map { original -> FilmVideoSource in
            var video = original
            guard installationId == nil || video.key.installationId == installationId else { return video }
            var nextEnabled = onlySiteKeys.map { $0.contains(video.key.siteKey) } ?? video.options.enabled
            if enableSiteKeys?.contains(video.key.siteKey) == true { nextEnabled = true }
            if disableSiteKeys?.contains(video.key.siteKey) == true { nextEnabled = false }
            video.options.enabled = nextEnabled
            if video.isConfigSite { video.options.searchEnabled = false }
            else { video.options.searchEnabled = !video.isBuiltin && nextEnabled }
            if video.isBuiltin || video.isConfigSite || !nextEnabled { video.options.aggregateImages = false }
            return video
        }
        try await commit(cats: snapshot.cats, videos: updated, deleted: Set(document.deleted), videoAction: "upsert")
        return updated.filter { installationId == nil || $0.key.installationId == installationId }
    }

    private func synchronize(using observedTransport: CatScriptTransport? = nil) async throws {
        let incoming: [FilmCatSource]
        do {
            let root = try await (observedTransport ?? transport).call("status")
            guard let values = root.filmObject?["instances"]?.filmArray else { throw FilmSourceError(code: "INVALID_RESPONSE") }
            incoming = try values.map(parseFilmCat)
            guard Set(incoming.map(\.installationId)).count == incoming.count else { throw FilmSourceError(code: "INVALID_RESPONSE") }
        } catch {
            if !(error is CancellationError), !Task.isCancelled { reportRuntime(error) }
            throw error
        }
        try Task.checkCancellation()
        // Native intent may have changed while status was in flight. Neither a
        // missing runtime instance nor an old revision may delete that intent.
        try await load()
        let configured = try await settings.read()
        let ids = Set(configured.map(\.installationId))
        let deleted = Set(document.deleted.filter { ids.contains($0.installationId) })
        var videos = snapshot.videos.filter { $0.isBuiltin || ids.contains($0.key.installationId) }
        let cats = configuredCats(configured, received: incoming)
        for cat in cats {
            let previous = snapshot.cats.first { $0.installationId == cat.installationId }
            if let previous, previous.generation != cat.generation || previous.state != cat.state ||
                previous.enabled != cat.enabled || previous.sourceHash != cat.sourceHash ||
                previous.inputRevision != cat.inputRevision { invalidateCat(cat.installationId) }
            guard cat.canDetect else { continue }
            let keys = Set(cat.sites.map { $0.identity(installationId: cat.installationId) })
            for video in videos where video.key.installationId == cat.installationId && !keys.contains(video.key) {
                cancelDetection(video.key)
            }
            videos.removeAll { $0.key.installationId == cat.installationId && !keys.contains($0.key) }
            for site in cat.sites {
                let key = FilmSourceKey(installationId: cat.installationId, siteKey: site.key)
                if deleted.contains(key) { continue }
                if let index = videos.firstIndex(where: { $0.key == key }) {
                    if videos[index].api != site.api || videos[index].actions != site.actions || videos[index].methods != site.methods {
                        cancelDetection(key)
                    }
                    videos[index].name = site.name; videos[index].api = site.api
                    videos[index].actions = site.actions; videos[index].methods = site.methods
                    if site.isConfigSite {
                        videos[index].options.searchEnabled = false; videos[index].options.aggregateImages = false
                    }
                } else {
                    let highest = videos.map(\.order).max()
                    let order = highest.map { $0 == Int.max ? $0 : $0 + 1 } ?? 0
                    videos.append(.init(key: key, name: site.name, api: site.api, actions: site.actions,
                        methods: site.methods, options: site.isConfigSite ? .init(enabled: true, homeVisible: false, searchEnabled: false, aggregateImages: false) : .init(), order: order))
                }
            }
        }
        try await commit(cats: cats, videos: sorted(videos), deleted: deleted, videoAction: "sync")
        publish(.init(cats: snapshot.cats, videos: snapshot.videos, runtimeError: nil))
    }

    /// Refreshes facts once from an already-running runtime.
    private func observeStartedRuntime() {
        guard !closed, !preparing else { return }
        let id = UUID()
        runtimeObservation = (id, Task { [weak self] in
            guard let self else { return }
            await self.convergeRuntime(id)
        })
    }

    private func convergeRuntime(_ id: UUID) async {
        defer { if runtimeObservation?.0 == id { runtimeObservation = nil } }
        guard let client = await observeConnection(), !Task.isCancelled, !client.isClosed else { return }
        // Never use the ordinary transport here: its provider may start Node or
        // return a different runtime epoch after a suspension.
        let captured = CatScriptTransport(connectionProvider: { client })
        do {
            try available()
            try await managed { try await self.synchronize(using: captured) }
            try await convergeTransitionalCats {
                try available()
                guard !client.isClosed else { throw CancellationError() }
                try await managed { try await self.synchronize(using: captured) }
            }
        } catch {
            if !(error is CancellationError), !Task.isCancelled {
                DebugRuntime.logError(.filmCatalog, sub: "sources", event: "runtime.converge.error", error: error)
            }
        }
    }

    private func reportRuntime(_ error: Error) {
        cancelDetections()
        let code = (error as? FilmSourceError)?.code ?? "RUNTIME_UNAVAILABLE"
        let cats = snapshot.cats.map { original in
            var cat = original; cat.generation = 0; cat.state = cat.enabled ? "failed" : "disabled"; cat.managementUrl = nil; cat.error = code
            return cat
        }
        publish(.init(cats: cats, videos: snapshot.videos, runtimeError: code))
    }

    public func detect(_ key: FilmSourceKey) async throws -> FilmSourceDetection {
        try await run { try await self.detectCore(key) }
    }

    private func detectCore(_ key: FilmSourceKey) async throws -> FilmSourceDetection {
        guard key != FilmVideoSource.builtinDoubanKey else { throw FilmSourceError(code: "INVALID_ARGUMENT") }
        let cat = try findCat(key.installationId), video = try findVideo(key)
        guard cat.enabled else { throw FilmSourceError(code: "DISABLED") }
        guard !changingCats.contains(cat.installationId) else { throw FilmSourceError(code: "BUSY") }
        guard cat.canDetect else { throw FilmSourceError(code: "NOT_READY") }
        let id = UUID(), transport = transport
        let task = Task { try await FilmSourceProbe(transport: transport, cat: cat, site: video).run() }
        probes[key] = (id, task)
        defer { if probes[key]?.0 == id { probes[key] = nil } }
        let result = try await task.value
        return try await managed {
            try await self.finishDetection(result, key: key, id: id, generation: cat.generation)
        }
    }

    private func finishDetection(_ result: FilmSourceDetection, key: FilmSourceKey,
                                 id: UUID, generation: Int64) async throws -> FilmSourceDetection {
        try Task.checkCancellation()
        guard probes[key]?.0 == id, let current = snapshot.cats.first(where: { $0.installationId == key.installationId }),
              current.canDetect, current.generation == generation,
              snapshot.videos.contains(where: { $0.key == key }) else { throw CancellationError() }
        var videos = snapshot.videos
        if let index = videos.firstIndex(where: { $0.key == key }) {
            var video = videos[index]
            switch result.result {
            case "valid":
                if !video.isBuiltin && !video.isConfigSite { video.options.enabled = true; video.options.homeVisible = true; video.options.searchEnabled = true }
            case "search_error":
                if !video.isBuiltin && !video.isConfigSite { video.options.enabled = true; video.options.homeVisible = true; video.options.searchEnabled = false; video.options.aggregateImages = false }
            case "category_error":
                if !video.isBuiltin && !video.isConfigSite { video.options.enabled = true; video.options.homeVisible = false; video.options.searchEnabled = true }
            case "invalid":
                if !video.isBuiltin && !video.isConfigSite { video.options.enabled = false; video.options.homeVisible = false; video.options.searchEnabled = false; video.options.aggregateImages = false }
            case "skipped": break
            default: break
            }
            video.detection = result
            videos[index] = video
        }
        try await commit(cats: snapshot.cats, videos: videos, deleted: Set(document.deleted), videoAction: "upsert")
        return result
    }

    public func cancelDetection(_ key: FilmSourceKey) { probes.removeValue(forKey: key) }
    private func cancelDetections() {
        let running = probes.values; probes.removeAll()
        for (_, task) in running { task.cancel() }
    }
    private func invalidateCat(_ id: String) {
        for key in Array(probes.keys) where key.installationId == id { cancelDetection(key) }
    }

    public func prepareShutdown() async {
        preparing = true
        let observation = runtimeObservation?.1
        observation?.cancel()
        for cancel in active.values { cancel() }
        cancelDetections()
        await observation?.value
        if !active.isEmpty { await withCheckedContinuation { drains.append($0) } }
    }

    public func close() async {
        closed = true
        await prepareShutdown()
        for observer in observers.values { observer.finish() }
        observers.removeAll()
    }

    private func run<T: Sendable>(_ operation: @escaping @Sendable () async throws -> T) async throws -> T {
        try available(); try Task.checkCancellation(); try await load()
        let id = UUID()
        let task = Task { try Task.checkCancellation(); return try await operation() }
        active[id] = { task.cancel() }
        defer {
            active[id] = nil
            if active.isEmpty { let waiting = drains; drains.removeAll(); waiting.forEach { $0.resume() } }
        }
        return try await task.value
    }

    private func runMutation<T: Sendable>(_ operation: @escaping @Sendable () async throws -> T) async throws -> T {
        try await run { try await self.managed(operation) }
    }

    private func managed<T: Sendable>(_ operation: @Sendable () async throws -> T) async throws -> T {
        if managementBusy { await withCheckedContinuation { managementWaiters.append($0) } }
        else { managementBusy = true }
        defer {
            if managementWaiters.isEmpty { managementBusy = false }
            else { managementWaiters.removeFirst().resume() }
        }
        try Task.checkCancellation()
        return try await operation()
    }

    private func available() throws {
        if closed { throw FilmSourceError(code: "CLOSED") }
        if preparing { throw FilmSourceError(code: "SHUTTING_DOWN") }
    }
    private func findCat(_ id: String) throws -> FilmCatSource {
        guard let cat = snapshot.cats.first(where: { $0.installationId == id }) else { throw FilmSourceError(code: "NOT_FOUND") }
        return cat
    }
    private func findVideo(_ key: FilmSourceKey) throws -> FilmVideoSource {
        guard let video = snapshot.videos.first(where: { $0.key == key }) else { throw FilmSourceError(code: "NOT_FOUND") }
        return video
    }
    private func sorted(_ videos: [FilmVideoSource]) -> [FilmVideoSource] { videos.sorted { $0.order < $1.order } }
    private func nonempty(_ value: String) throws {
        if value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { throw FilmSourceError(code: "INVALID_REQUEST") }
    }
    private static func readSource(_ url: URL) async throws -> String {
        guard url.pathExtension.lowercased() == "js" else { throw FilmSourceError(code: "INVALID_SOURCE") }
        let bytes = try await ImportedFileReader.read(url)
        guard let source = String(data: bytes, encoding: .utf8) else { throw FilmSourceError(code: "INVALID_SOURCE") }
        return source
    }

    public func exportSettings() async throws -> (cat: ExportedFilmCatSettings, videoSources: ExportedFilmVideoSources) {
        try await run {
            try await self.exportSettingsCore()
        }
    }

    public func replaceImportedCatSettings(
        port: Int?,
        providers: [String: Bool]?,
        mappings: [ExportedFilmCatMapping]?,
        scripts: [ExportedFilmCatScript]?
    ) async throws -> (changed: Bool, delivery: RuntimeSettingsDelivery) {
        try await run {
            let change = try await self.managed {
                try await self.replaceImportedCatSettingsCore(
                    port: port,
                    providers: providers,
                    mappings: mappings,
                    scripts: scripts
                )
            }
            let delivery: RuntimeSettingsDelivery
            if let change { delivery = await self.notifySettingsChanged(change) }
            else { delivery = .runtimeNotStarted }
            await self.observeStartedRuntime()
            return (change != nil, delivery)
        }
    }

    public func replaceImportedVideoSources(
        videos importedVideos: [FilmVideoSource]?,
        deleted importedDeleted: [FilmSourceKey]?
    ) async throws {
        try await runMutation {
            try await self.replaceImportedVideoSourcesCore(videos: importedVideos, deleted: importedDeleted)
        }
    }

    private func exportSettingsCore() async throws -> (cat: ExportedFilmCatSettings, videoSources: ExportedFilmVideoSources) {
        let catRecord = try await settingsRepository.readCatSources().value ?? .empty
        let interception = try await settings.readPanInterception()
        var providersMap: [String: Bool] = [:]
        for (provider, enabled) in interception {
            providersMap[provider.rawValue] = enabled
        }
        let networkScripts = catRecord.scripts.compactMap { s -> ExportedFilmCatScript? in
            guard s.sourceType == "network", let url = s.sourceUrl, !url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return nil
            }
            return ExportedFilmCatScript(
                installationId: s.installationId,
                name: s.name,
                sourceUrl: url,
                enabled: s.enabled,
                inputRevision: max(1, s.inputRevision)
            )
        }
        let networkIDs = Set(networkScripts.map(\.installationId))
        let cat = ExportedFilmCatSettings(
            port: catRecord.port,
            providers: providersMap,
            mappings: catRecord.mappings.map { ExportedFilmCatMapping(provider: $0.provider, aliases: $0.aliases) },
            scripts: networkScripts
        )

        let (loaded, _) = try await repository.load()
        let videos = loaded.videos
            .filter { networkIDs.contains($0.key.installationId) }
            .sorted { $0.order < $1.order }
        let deleted = loaded.deleted.filter { networkIDs.contains($0.installationId) }
        return (cat, ExportedFilmVideoSources(videos: videos, deleted: deleted))
    }

    private func replaceImportedCatSettingsCore(
        port: Int?,
        providers: [String: Bool]?,
        mappings: [ExportedFilmCatMapping]?,
        scripts: [ExportedFilmCatScript]?
    ) async throws -> RuntimeSettingsChange? {
        let saved = try await settingsRepository.updateCatSources({ current in
            var next = current ?? .empty
            if let port, (0...65535).contains(port) {
                next.port = port
            }
            if let providers {
                var values = Dictionary(uniqueKeysWithValues: next.providers.map { ($0.provider, $0.enabled) })
                for (provider, enabled) in providers where PanProviderID(rawValue: provider) != nil {
                    values[provider] = enabled
                }
                next.providers = PanProviderID.allCases.map { id in FilmCatProviderRecord(provider: id.rawValue, enabled: values[id.rawValue] ?? true) }
            }
            if let mappings {
                var validMappings: [FilmCatMappingRecord] = []
                for m in mappings where PanProviderID(rawValue: m.provider) != nil {
                    var seen = Set<String>()
                    let aliases = m.aliases
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty && !Self.hasControl($0) && seen.insert($0).inserted }
                    validMappings.append(FilmCatMappingRecord(provider: m.provider, aliases: aliases))
                }
                next.mappings = validMappings
            }
            if let scripts {
                let localCats = (current?.scripts ?? []).filter { $0.sourceType == "local" }
                var seenIDs = Set(localCats.map { Data($0.installationId.utf8) })
                var normalized: [CatSourceConfiguration] = []
                for item in scripts {
                    let name = CatSourceSettings.trim(item.name)
                    let url = CatSourceSettings.trim(item.sourceUrl)
                    try CatSourceSettings.validateSource(name: name, type: "network", url: url)
                    let id: String
                    if Self.isValidCatID(item.installationId), seenIDs.insert(Data(item.installationId.utf8)).inserted {
                        id = item.installationId
                    } else {
                        let fresh = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
                        seenIDs.insert(Data(fresh.utf8))
                        id = fresh
                    }
                    let rev = (1...9_007_199_254_740_991).contains(item.inputRevision) ? item.inputRevision : 1
                    normalized.append(CatSourceConfiguration(
                        installationId: id,
                        name: name,
                        sourceType: "network",
                        sourceUrl: url,
                        localPath: nil,
                        localHash: nil,
                        enabled: item.enabled,
                        inputRevision: rev
                    ))
                }
                next.scripts = localCats + normalized
            }
            return next
        }, notify: false)
        let configured = saved.value.scripts
        cancelDetections()
        applyConfiguration(configured, received: snapshot.cats)
        return saved.change
    }

    private func replaceImportedVideoSourcesCore(
        videos importedVideos: [FilmVideoSource]?,
        deleted importedDeleted: [FilmSourceKey]?
    ) async throws {
        let configured = try await settings.read()
        let validIDs = Set(configured.map(\.installationId))
        let (loaded, _) = try await repository.load()
        let localIDs = Set(configured.filter { $0.sourceType == "local" }.map(\.installationId))
        let localVideos = loaded.videos.filter { localIDs.contains($0.key.installationId) }
        let localDeleted = Set(loaded.deleted.filter { localIDs.contains($0.installationId) })

        let deletedSet: Set<FilmSourceKey>
        if let importedDeleted {
            deletedSet = Set(importedDeleted.filter {
                validIDs.contains($0.installationId) && !localIDs.contains($0.installationId) &&
                    !$0.siteKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                    !Self.hasControl($0.siteKey)
            })
        } else {
            deletedSet = Set(loaded.deleted.filter { validIDs.contains($0.installationId) })
        }
        let finalDeleted = deletedSet.union(localDeleted)
        let keptLocalVideos = localVideos.filter { !finalDeleted.contains($0.key) }

        let nextCats = snapshot.cats

        let nextVideos: [FilmVideoSource]
        if let importedVideos {
            var seenKeys = Set(keptLocalVideos.map(\.key))
            var normalized: [FilmVideoSource] = []
            var hasAggregate = keptLocalVideos.contains { $0.options.aggregateImages && $0.options.enabled && $0.options.searchEnabled && !$0.isBuiltin && !$0.isConfigSite }
            for (idx, v) in importedVideos.enumerated() {
                guard !v.isBuiltin, validIDs.contains(v.key.installationId),
                      !localIDs.contains(v.key.installationId),
                      !finalDeleted.contains(v.key),
                      !v.key.siteKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      !Self.hasControl(v.key.siteKey),
                      !v.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      !v.api.isEmpty,
                      seenKeys.insert(v.key).inserted else {
                    continue
                }
                var opts = v.options
                if v.isConfigSite { opts.searchEnabled = false }
                if v.isBuiltin || v.isConfigSite || !opts.enabled || !opts.searchEnabled { opts.aggregateImages = false }
                if opts.aggregateImages && hasAggregate { opts.aggregateImages = false }
                if opts.aggregateImages { hasAggregate = true }
                var seenAct = Set<String>()
                let actions = v.actions.filter { !$0.isEmpty && seenAct.insert($0).inserted }
                let methods = v.methods.filter { !$0.key.isEmpty }
                let order = v.order >= 0 ? v.order : idx
                normalized.append(FilmVideoSource(
                    key: v.key,
                    name: v.name,
                    api: v.api,
                    actions: actions,
                    methods: methods,
                    options: opts,
                    order: order,
                    detection: v.detection
                ))
            }
            var selectedAggregate = false
            nextVideos = (keptLocalVideos + normalized).map { original in
                var video = original
                if video.isBuiltin || video.isConfigSite || !video.options.enabled || !video.options.searchEnabled { video.options.aggregateImages = false }
                if video.options.aggregateImages {
                    if selectedAggregate { video.options.aggregateImages = false }
                    else { selectedAggregate = true }
                }
                return video
            }.sorted { $0.order < $1.order }
        } else {
            var selectedAggregate = false
            nextVideos = snapshot.videos.filter { $0.isBuiltin || validIDs.contains($0.key.installationId) && !finalDeleted.contains($0.key) }.map { original in
                var video = original
                if video.isConfigSite { video.options.searchEnabled = false }
                if video.isBuiltin || video.isConfigSite || !video.options.enabled || !video.options.searchEnabled { video.options.aggregateImages = false }
                if video.options.aggregateImages {
                    if selectedAggregate { video.options.aggregateImages = false }
                    else { selectedAggregate = true }
                }
                return video
            }
        }

        cancelDetections()
        try await commit(cats: nextCats, videos: nextVideos, deleted: finalDeleted, videoAction: "sync")
        observeStartedRuntime()
    }

    private static func hasControl(_ value: String) -> Bool {
        value.unicodeScalars.contains { $0.value < 32 || $0.value == 127 }
    }

    private static func isValidCatID(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        func alphanumeric(_ byte: UInt8) -> Bool {
            (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
        }
        guard let first = bytes.first, bytes.count <= 128, alphanumeric(first) else { return false }
        return bytes.allSatisfy { alphanumeric($0) || [45, 46, 95].contains($0) }
    }
}

public struct ExportedFilmCatScript: Equatable, Sendable {
    public let installationId: String
    public let name: String
    public let sourceUrl: String
    public let enabled: Bool
    public let inputRevision: Int64

    public init(installationId: String, name: String, sourceUrl: String, enabled: Bool, inputRevision: Int64) {
        self.installationId = installationId
        self.name = name
        self.sourceUrl = sourceUrl
        self.enabled = enabled
        self.inputRevision = inputRevision
    }
}

public struct ExportedFilmCatMapping: Equatable, Sendable {
    public let provider: String
    public let aliases: [String]

    public init(provider: String, aliases: [String]) {
        self.provider = provider
        self.aliases = aliases
    }
}

public struct ExportedFilmCatSettings: Equatable, Sendable {
    public let port: Int
    public let providers: [String: Bool]
    public let mappings: [ExportedFilmCatMapping]
    public let scripts: [ExportedFilmCatScript]

    public init(port: Int, providers: [String: Bool], mappings: [ExportedFilmCatMapping], scripts: [ExportedFilmCatScript]) {
        self.port = port
        self.providers = providers
        self.mappings = mappings
        self.scripts = scripts
    }
}

public struct ExportedFilmVideoSources: Equatable, Sendable {
    public let videos: [FilmVideoSource]
    public let deleted: [FilmSourceKey]

    public init(videos: [FilmVideoSource], deleted: [FilmSourceKey]) {
        self.videos = videos
        self.deleted = deleted
    }
}

func parseFilmCat(_ value: RuntimeValue) throws -> FilmCatSource {
    do {
        var fields = try value.filmRequiredObject()
        for name in ["importedAt", "updatedAt"] where fields[name] != nil && fields[name] != .null && fields[name]?.filmInteger == nil {
            fields[name] = nil
        }
        let cat = try JSONDecoder().decode(FilmCatSource.self, from: RuntimeJSON.encode(.object(fields)))
        guard !cat.installationId.isEmpty, !cat.name.isEmpty, ["local", "network"].contains(cat.sourceType),
              cat.generation >= 0, cat.generation <= 9_007_199_254_740_991,
              cat.inputRevision > 0, cat.inputRevision <= 9_007_199_254_740_991,
              cat.sites.allSatisfy({ !$0.key.isEmpty }), Set(cat.sites.map { $0.identity(installationId: cat.installationId) }).count == cat.sites.count else {
            throw FilmSourceError(code: "INVALID_RESPONSE")
        }
        return cat
    } catch { throw FilmSourceError(code: "INVALID_RESPONSE") }
}

extension FilmSourceService {
    public func exportTransferFields() async throws -> (cat: [String: Any], videoSources: [String: Any]) {
        let (catSettings, videoSources) = try await exportSettings()
        let catMappings: [[String: Any]] = catSettings.mappings.map { m in
            ["provider": m.provider, "aliases": m.aliases]
        }
        let catScripts: [[String: Any]] = catSettings.scripts.map { s in
            [
                "installationId": s.installationId,
                "name": s.name,
                "sourceUrl": s.sourceUrl,
                "enabled": s.enabled,
                "inputRevision": s.inputRevision,
            ]
        }
        let videosJSON: [[String: Any]] = videoSources.videos.map { v in
            let detObj: Any
            if let det = v.detection {
                let steps: [[String: Any]] = det.steps.map { st in
                    [
                        "operation": st.operation,
                        "state": st.state,
                        "error": st.error as Any? ?? NSNull(),
                    ]
                }
                detObj = [
                    "result": det.result,
                    "checkedAt": det.checkedAt,
                    "playbackResolved": det.playbackResolved,
                    "steps": steps,
                ] as [String: Any]
            } else {
                detObj = NSNull()
            }
            return [
                "installationId": v.key.installationId,
                "siteKey": v.key.siteKey,
                "name": v.name,
                "api": v.api,
                "order": v.order,
                "enabled": v.options.enabled,
                "homeVisible": v.options.homeVisible,
                "searchEnabled": v.options.searchEnabled,
                "aggregateImages": v.options.aggregateImages,
                "actions": v.actions,
                "methods": v.methods,
                "detection": detObj,
            ]
        }
        let deletedJSON: [[String: Any]] = videoSources.deleted.map { d in
            ["installationId": d.installationId, "siteKey": d.siteKey]
        }

        return (["port": catSettings.port, "providers": catSettings.providers, "mappings": catMappings, "scripts": catScripts],
            ["videos": videosJSON, "deleted": deletedJSON])
    }
    public func importTransferFields(_ block: JSONObject.Fields) async throws -> SettingsTransferGroupResult {
        var invalid = 0
        var warnings: [String] = []
        var changed = false
        var applied = 0
        var removed = 0
        try await initialize()
        let currentCat = try await settingsRepository.readCatSources().value ?? .empty
        let existingScripts = currentCat.scripts.filter { $0.sourceType == "network" }.compactMap { row -> ExportedFilmCatScript? in
            guard let url = row.sourceUrl else { return nil }
            return ExportedFilmCatScript(installationId: row.installationId, name: row.name, sourceUrl: url, enabled: row.enabled, inputRevision: max(1, row.inputRevision))
        }
        let (loadedSources, _) = try await repository.load()
        let networkIDs = Set(existingScripts.map(\.installationId))
        let existingVideos = loadedSources.videos.filter { networkIDs.contains($0.key.installationId) }
        let existingDeleted = loadedSources.deleted.filter { networkIDs.contains($0.installationId) }
        if let catObj = JSONObject.dict(block["cat"]) {
            let port = JSONObject.int(catObj["port"]).flatMap { (0...65535).contains($0) ? $0 : nil }
            var providers: [String: Bool]?
            if let provObj = JSONObject.dict(catObj["providers"]) {
                var pMap: [String: Bool] = [:]
                for (k, v) in provObj {
                    if let flag = JSONObject.bool(v) { pMap[k] = flag }
                    else { invalid += 1 }
                }
                providers = pMap
            } else if catObj["providers"] != nil { invalid += 1 }
            var mappings: [ExportedFilmCatMapping]?
            if let mapArr = catObj["mappings"] as? [Any] {
                let parsed = mapArr.compactMap { item -> ExportedFilmCatMapping? in
                    guard let obj = JSONObject.dict(item), let prov = JSONObject.str(obj["provider"]), PanProviderID(rawValue: prov) != nil else { return nil }
                    return ExportedFilmCatMapping(provider: prov, aliases: JSONObject.strArray(obj["aliases"]) ?? [])
                }
                let rejected = mapArr.count - parsed.count
                invalid += rejected
                if mapArr.isEmpty { mappings = [] }
                else if parsed.isEmpty { mappings = nil }
                else if rejected > 0 {
                    var byProvider = Dictionary(uniqueKeysWithValues: currentCat.mappings.map { ($0.provider, ExportedFilmCatMapping(provider: $0.provider, aliases: $0.aliases)) })
                    for row in parsed { byProvider[row.provider] = row }
                    mappings = Array(byProvider.values)
                } else { mappings = parsed }
            } else if catObj["mappings"] != nil { invalid += 1 }
            var scripts: [ExportedFilmCatScript]?
            if let scrArr = catObj["scripts"] as? [Any] {
                let parsed = scrArr.compactMap { item -> ExportedFilmCatScript? in
                    guard let obj = JSONObject.dict(item) else { return nil }
                    let url = (JSONObject.str(obj["sourceUrl"]) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    guard let parsedURL = URL(string: url), ["http", "https"].contains(parsedURL.scheme?.lowercased() ?? ""),
                          parsedURL.host?.isEmpty == false, parsedURL.user == nil, parsedURL.password == nil,
                          !url.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
                    let id = JSONObject.str(obj["installationId"]) ?? ""
                    let prior = existingScripts.first { $0.installationId == id }
                    let name = JSONObject.str(obj["name"]).flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 } ?? prior?.name ?? url
                    let enabled: Bool
                    if let rawEnabled = obj["enabled"] {
                        if let validEnabled = JSONObject.bool(rawEnabled) { enabled = validEnabled }
                        else { invalid += 1; enabled = prior?.enabled ?? true }
                    } else { enabled = prior?.enabled ?? true }
                    let rev = JSONObject.int64(obj["inputRevision"]).flatMap { $0 >= 1 ? $0 : nil } ?? 1
                    return ExportedFilmCatScript(installationId: id, name: name, sourceUrl: url, enabled: enabled, inputRevision: rev)
                }
                let rejected = scrArr.count - parsed.count
                invalid += rejected
                if scrArr.isEmpty { scripts = [] }
                else if parsed.isEmpty { scripts = nil }
                else if rejected > 0 {
                    var byID = Dictionary(uniqueKeysWithValues: existingScripts.map { ($0.installationId, $0) })
                    for row in parsed { byID[row.installationId] = row }
                    scripts = Array(byID.values)
                } else { scripts = parsed }
            } else if catObj["scripts"] != nil { invalid += 1 }
            let outcome = try await replaceImportedCatSettings(
                port: port,
                providers: providers,
                mappings: mappings,
                scripts: scripts
            )
            if case .failed(let code) = outcome.delivery { warnings.append("RUNTIME_SETTINGS_NOT_APPLIED_\(code)") }
            changed = changed || outcome.changed
            if outcome.changed { applied += 1 }
            let afterCat = try await settingsRepository.readCatSources().value ?? .empty
            removed += max(0, existingScripts.count - afterCat.scripts.filter { $0.sourceType == "network" }.count)
            removed += max(0, currentCat.mappings.count - afterCat.mappings.count)
        } else if let rawCat = block["cat"], !(rawCat is NSNull) { invalid += 1 }

        if let vsObj = JSONObject.dict(block["videoSources"]) {
            var videos: [FilmVideoSource]?
            if let rawVideos = vsObj["videos"] {
                if let arr = rawVideos as? [Any] {
                var list: [FilmVideoSource] = []
                for (idx, item) in arr.enumerated() {
                    guard let obj = JSONObject.dict(item),
                          let id = JSONObject.str(obj["installationId"]),
                          let siteKey = JSONObject.str(obj["siteKey"]),
                          let name = JSONObject.str(obj["name"]),
                          let api = JSONObject.str(obj["api"]) else { continue }
                    let key = FilmSourceKey(installationId: id, siteKey: siteKey)
                    let prior = existingVideos.first { $0.key == key }
                    for field in ["enabled", "homeVisible", "searchEnabled", "aggregateImages"] where obj[field] != nil && JSONObject.bool(obj[field]) == nil {
                        invalid += 1
                    }
                    if obj["order"] != nil && JSONObject.int(obj["order"]).map({ $0 >= 0 }) != true { invalid += 1 }
                    let order = JSONObject.int(obj["order"]).flatMap { $0 >= 0 ? $0 : nil } ?? idx
                    let en = JSONObject.bool(obj["enabled"]) ?? prior?.options.enabled ?? true
                    let home = JSONObject.bool(obj["homeVisible"]) ?? prior?.options.homeVisible ?? true
                    let search = JSONObject.bool(obj["searchEnabled"]) ?? prior?.options.searchEnabled ?? true
                    let agg = JSONObject.bool(obj["aggregateImages"]) ?? prior?.options.aggregateImages ?? false
                    let actions = JSONObject.strArray(obj["actions"]) ?? []
                    let methods = JSONObject.strDict(obj["methods"])
                    var det: FilmSourceDetection?
                    if let detObj = JSONObject.dict(obj["detection"]),
                       let dRes = JSONObject.str(detObj["result"]),
                       let dChk = JSONObject.int64(detObj["checkedAt"]),
                       let dPlay = JSONObject.bool(detObj["playbackResolved"]) {
                        let steps: [FilmSourceProbeStep] = ((detObj["steps"] as? [Any]) ?? []).compactMap { stItem in
                            guard let stObj = JSONObject.dict(stItem),
                                  let op = JSONObject.str(stObj["operation"]),
                                  let stState = JSONObject.str(stObj["state"]) else { return nil }
                            return FilmSourceProbeStep(op, stState, JSONObject.str(stObj["error"]))
                        }
                        det = FilmSourceDetection(result: dRes, checkedAt: dChk, playbackResolved: dPlay, steps: steps)
                    }
                    list.append(FilmVideoSource(
                        key: key,
                        name: name,
                        api: api,
                        actions: actions,
                        methods: methods,
                        options: FilmVideoOptions(enabled: en, homeVisible: home, searchEnabled: search, aggregateImages: agg),
                        order: order,
                        detection: det
                    ))
                }
                let rejected = arr.count - list.count
                invalid += rejected
                if arr.isEmpty { videos = [] }
                else if list.isEmpty { videos = nil }
                else if rejected > 0 {
                    var byKey = Dictionary(uniqueKeysWithValues: existingVideos.map { ($0.key, $0) })
                    for item in list { byKey[item.key] = item }
                    videos = Array(byKey.values)
                } else { videos = list }
                } else if !(rawVideos is NSNull) { invalid += 1 }
            }

            var deleted: [FilmSourceKey]?
            if let rawDeleted = vsObj["deleted"] {
                if let arr = rawDeleted as? [Any] {
                let parsed = arr.compactMap { item -> FilmSourceKey? in
                    guard let obj = JSONObject.dict(item),
                          let id = JSONObject.str(obj["installationId"]),
                          let siteKey = JSONObject.str(obj["siteKey"]) else { return nil }
                    return FilmSourceKey(installationId: id, siteKey: siteKey)
                }
                let rejected = arr.count - parsed.count
                invalid += rejected
                if arr.isEmpty { deleted = [] }
                else if parsed.isEmpty { deleted = nil }
                else if rejected > 0 { deleted = Array(Set(existingDeleted).union(parsed)) }
                else { deleted = parsed }
                } else if !(rawDeleted is NSNull) { invalid += 1 }
            }

            try await replaceImportedVideoSources(
                videos: videos,
                deleted: deleted
            )
            let (afterSources, _) = try await repository.load()
            let videoChanged = loadedSources.videos != afterSources.videos || loadedSources.deleted != afterSources.deleted
            changed = changed || videoChanged
            if videoChanged { applied += 1 }
            removed += max(0, existingVideos.count - afterSources.videos.filter { networkIDs.contains($0.key.installationId) }.count)
            removed += max(0, existingDeleted.count - afterSources.deleted.filter { networkIDs.contains($0.installationId) }.count)
        } else if let rawVideoSources = block["videoSources"], !(rawVideoSources is NSNull) { invalid += 1 }
        return SettingsTransferGroupResult(domain: "film", group: "sources", applied: applied,
            removed: removed, unchanged: changed || invalid > 0 ? 0 : 1, unadopted: invalid,
            warnings: warnings, touched: changed)
    }
}
