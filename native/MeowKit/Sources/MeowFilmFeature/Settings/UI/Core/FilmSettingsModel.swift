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
    private var observation: Task<Void, Never>?
    private var loading: Task<Void, Never>?

    public init(rules: FilmRuleService, sources: FilmSourceService, tmdb: FilmTMDBService,
                douban: FilmDoubanSettingsService, onTMDBChanged: @escaping @MainActor () -> Void, pan: PanAccountsModel,
                playback: FilmPlaybackSettingsModel? = nil, player: FilmPlayerPreferencesStore? = nil) {
        self.rules = FilmRulesDraft(service: rules); self.sources = sources
        self.onTMDBChanged = onTMDBChanged; self.tmdb = tmdb; self.douban = douban; self.pan = pan; self.playback = playback
        self.player = player ?? FilmPlayerPreferencesStore()
    }
    public func start(loadError: String? = nil) {
        if observation != nil, self.loadError == nil, rulesError == nil, sourcesError == nil { return }
        if self.loadError != nil || rulesError != nil || sourcesError != nil {
            observation?.cancel(); observation = nil
        }
        self.loadError = loadError
        rulesError = nil; sourcesError = nil
        if loading == nil {
            loading = Task { [weak self, rules] in
                defer { self?.loading = nil }
                do {
                    try await rules.service.initialize()
                    try await rules.load()
                    self?.rulesError = nil
                }
                catch {
                    guard let self, !Task.isCancelled else { return }
                    self.rulesError = error.localizedDescription
                    self.loadError = error.localizedDescription
                }
            }
        }
        observation = Task { [weak self, sources] in
            do {
                try await sources.initialize()
                guard !Task.isCancelled else { return }
                self?.sourcesError = nil
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.sourcesError = error.localizedDescription
                self.loadError = error.localizedDescription
            }
            for await snapshot in await sources.snapshots() {
                guard let self, !Task.isCancelled else { return }
                self.snapshot = snapshot
            }
        }
    }
    public func close() async {
        let load = loading
        let observe = observation
        loading = nil; observation = nil
        observe?.cancel()
        pan.close()
        await load?.value
        await observe?.value
        await pan.closing?.value
    }
    public func reloadAfterImport() async throws {
        try await rules.service.initialize()
        try await rules.reloadAfterImport()
        onTMDBChanged()
        try await playback?.reloadAfterImport()
        await player.reload()
        pan.start()
    }
    deinit { loading?.cancel(); observation?.cancel() }
}
#endif
