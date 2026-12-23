#if os(iOS)
import Foundation
import Combine

/// UI lifetime belongs to App composition, independently of music and Node.
@MainActor
public final class FilmSettingsModel: ObservableObject {
    public let rules: FilmRulesDraft
    public let sources: FilmSourceService
    public let tmdb: FilmTMDBService
    public let douban: FilmDoubanSettingsService
    public let onTMDBChanged: @MainActor () -> Void
    public let pan: PanAccountsModel
    public let playback: FilmPlaybackSettingsModel?
    public let player: FilmPlayerPreferencesStore
    @Published public private(set) var snapshot: FilmSourceSnapshot?
    @Published public private(set) var loadError: String?
    @Published public private(set) var rulesError: String?
    @Published public private(set) var sourcesError: String?
    public private(set) var cachedTMDBSettings: FilmTMDBSettings?
    public private(set) var cachedDoubanSettings: FilmDoubanSettings?
    var cachedPanInterception: [PanProviderID: Bool]?
    private var observation: Task<Void, Never>?
    private var loading: Task<Void, Never>?

    public init(rules: FilmRuleService, sources: FilmSourceService, tmdb: FilmTMDBService,
                douban: FilmDoubanSettingsService, onTMDBChanged: @escaping @MainActor () -> Void, pan: PanAccountsModel,
                playback: FilmPlaybackSettingsModel? = nil, player: FilmPlayerPreferencesStore? = nil) {
        self.rules = FilmRulesDraft(service: rules); self.sources = sources
        self.onTMDBChanged = onTMDBChanged; self.tmdb = tmdb; self.douban = douban; self.pan = pan; self.playback = playback
        self.player = player ?? FilmPlayerPreferencesStore()
    }

    public func updateCachedTMDB(_ value: FilmTMDBSettings) { cachedTMDBSettings = value }
    public func updateCachedDouban(_ value: FilmDoubanSettings) { cachedDoubanSettings = value }

    public func preloadLocal() async {
        loadError = nil
        async let ruleLoad: Void = loadRules()
        async let sourceLoad: Void = loadSourcesAndInterception()
        async let preferences: Void = loadPlayback()
        async let tmdbLoad: Void = loadTMDB()
        async let doubanLoad: Void = loadDouban()
        async let accounts: Void = pan.preloadLocal()
        _ = await (ruleLoad, sourceLoad, preferences, tmdbLoad, doubanLoad, accounts)
        observeSources()
    }

    private func loadRules() async {
        do {
            try await rules.service.initialize()
            try await rules.load()
            rulesError = nil
        } catch {
            rulesError = error.localizedDescription
            loadError = error.localizedDescription
        }
    }

    private func loadSourcesAndInterception() async {
        do {
            // readPanInterception runs the service's local source load without starting runtime observation.
            cachedPanInterception = try await sources.readPanInterception()
            snapshot = await sources.snapshot
            sourcesError = nil
        } catch {
            sourcesError = error.localizedDescription
            loadError = error.localizedDescription
        }
    }

    private func loadPlayback() async {
        do { try await playback?.loadPreferences() }
        catch { loadError = error.localizedDescription }
    }

    private func loadTMDB() async {
        do { cachedTMDBSettings = try await tmdb.settings() }
        catch { loadError = error.localizedDescription }
    }

    private func loadDouban() async {
        do { cachedDoubanSettings = try await douban.settings() }
        catch { loadError = error.localizedDescription }
    }

    private func observeSources() {
        guard observation == nil else { return }
        observation = Task { [weak self, sources] in
            for await snapshot in await sources.snapshots() {
                guard let self, !Task.isCancelled else { return }
                if !snapshot.videos.isEmpty, self.snapshot != snapshot { self.snapshot = snapshot }
            }
        }
    }

    public func start(loadError: String? = nil) {
        guard loading == nil else { return }
        observeSources()
        if let loadError { self.loadError = loadError }
        guard rules.draft == nil || snapshot == nil else { return }
        loading = Task { [weak self] in
            guard let self else { return }
            defer { loading = nil }
            if rules.draft == nil { await loadRules() }
            if snapshot == nil { await loadSourcesAndInterception() }
        }
    }

    public func close() async {
        let load = loading
        let observe = observation
        loading = nil; observation = nil
        observe?.cancel()
        await pan.close()
        await load?.value
        await observe?.value
    }
    public func reloadAfterImport() async throws {
        try await rules.service.initialize()
        try await rules.reloadAfterImport()
        cachedTMDBSettings = try await tmdb.settings()
        cachedDoubanSettings = try await douban.settings()
        cachedPanInterception = try await sources.readPanInterception()
        snapshot = await sources.snapshot
        onTMDBChanged()
        try await playback?.reloadAfterImport()
        await player.reload()
        pan.reload()
    }
    deinit { loading?.cancel(); observation?.cancel() }
}
#endif
