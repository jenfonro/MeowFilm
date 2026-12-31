import Combine
import Foundation
import MeowDebug
import MeowRuntime

@MainActor
public final class FilmHomeModel: ObservableObject {
    public var sources: [FilmSourceDescriptor] {
        homeVideos.map {
            FilmSourceDescriptor(id: Self.sourceID(for: $0.key), title: $0.name)
        }
    }
    @Published public private(set) var homeVideos: [FilmVideoSource] = []
    @Published public private(set) var hasLoadedSources = false
    @Published public private(set) var selectedSourceID: String?
    @Published public private(set) var sections: [FilmHomeSection] = []
    @Published public private(set) var isLoading = false
    @Published public private(set) var error: FilmHomeError?

    private enum Source: Hashable {
        case douban(String)
        case cat(FilmSourceKey, generation: Int64, api: String, ready: Bool)
    }

    private struct Snapshot {
        let sections: [FilmHomeSection]
        let categories: [CatFilmCategoryDescriptor]
        let error: FilmHomeError?
    }

    private let doubanSources: [DoubanFilmSource]
    private var sourceService: FilmSourceService?
    private var catHomeSource: CatFilmHomeSource?
    private var catsByID: [String: FilmCatSource] = [:]
    private var observation: Task<Void, Never>?
    private var snapshots: [Source: Snapshot] = [:]
    private var loads: [Source: Task<Void, Never>] = [:]
    private var isClosed = false
    var isPageVisible: () -> Bool = { false }

    public init(sources: [DoubanFilmSource]) {
        doubanSources = sources
        selectedSourceID = nil
    }

    static func sourceID(for key: FilmSourceKey) -> String {
        if key == FilmVideoSource.builtinDoubanKey { return "builtin:douban" }
        return "cat:\(key.installationId):\(key.siteKey)"
    }

    public func attach(sourceService: FilmSourceService,
                       connection: @escaping @Sendable () async throws -> RuntimeHTTPClient) {
        guard !isClosed, observation == nil else { return }
        self.sourceService = sourceService
        catHomeSource = CatFilmHomeSource(connection: connection)
        observation = Task { [weak self] in
            do {
                try await sourceService.initialize()
            } catch {
                guard let self, !self.isClosed else { return }
                let failure = FilmHomeError.from(error)
                if !failure.isCancellationError { self.error = failure }
                return
            }
            for await snapshot in await sourceService.snapshots() {
                guard let self, !self.isClosed else { return }
                guard !snapshot.videos.isEmpty else { continue }
                self.apply(snapshot)
            }
        }
    }

    public func reorderVideos(_ orderedKeys: [FilmSourceKey]) async throws {
        try await sourceService?.reorderHomeVideos(orderedKeys)
    }

    private func source(for video: FilmVideoSource) -> Source {
        if video.isBuiltin { return .douban(video.key.siteKey) }
        let cat = catsByID[video.key.installationId]
        return .cat(video.key, generation: cat?.generation ?? 0, api: video.api, ready: cat?.canDetect == true)
    }

    private var selectedSource: Source? {
        guard let selectedSourceID else { return nil }
        return homeVideos.first { Self.sourceID(for: $0.key).utf8.elementsEqual(selectedSourceID.utf8) }.map(source(for:))
    }

    private func apply(_ snapshot: FilmSourceSnapshot) {
        let previous = selectedSource
        catsByID = Dictionary(uniqueKeysWithValues: snapshot.cats.map { ($0.installationId, $0) })
        let videos = snapshot.homeVideos
        if homeVideos != videos { homeVideos = videos }
        let available = Set(videos.map(source(for:)))
        snapshots = snapshots.filter { key, _ in
            if case .douban = key { return true }
            return available.contains(key)
        }
        let selectedVideo = selectedSourceID.flatMap { selectedID in
            homeVideos.first { Self.sourceID(for: $0.key).utf8.elementsEqual(selectedID.utf8) }
        }
        if selectedSource == nil || selectedVideo?.isConfigSite == true {
            selectedSourceID = homeVideos.first(where: { !$0.isConfigSite }).map { Self.sourceID(for: $0.key) }
        }
        if !hasLoadedSources { hasLoadedSources = true }
        if previous == selectedSource {
            if let source = selectedSource,
               case .cat(let key, _, _, _) = source,
               let updated = snapshots[source] {
                let remapped = Dictionary(uniqueKeysWithValues: updated.categories.compactMap { old -> (String, CatFilmCategoryDescriptor)? in
                    guard let current = videos.first(where: { $0.key == key }),
                          let cat = catsByID[key.installationId] else { return nil }
                    return (old.id, CatFilmCategoryDescriptor(id: old.id, title: old.title,
                        filterRows: old.filterRows, cat: cat, video: current))
                })
                let categories = updated.categories.map { descriptor in
                    remapped[descriptor.id] ?? descriptor
                }
                snapshots[source] = Snapshot(sections: updated.sections, categories: categories, error: updated.error)
            }
            return
        }
        restoreSnapshot()
        if isPageVisible() { loadIfNeeded() }
    }

    private func catCategory(sectionID: String) -> CatFilmCategoryDescriptor? {
        guard let source = selectedSource else { return nil }
        return snapshots[source]?.categories.first { $0.id == sectionID }
    }

    public func categoryModel(sectionID: String) -> FilmCategoryModel? {
        if case .douban(let id) = selectedSource,
           let source = doubanSources.first(where: { $0.descriptor.id == id }),
           let category = source.categories.first(where: { $0.rawValue == sectionID }) {
            return FilmCategoryModel(category: category, source: source)
        }
        guard let descriptor = catCategory(sectionID: sectionID), let catHomeSource else { return nil }
        return FilmCategoryModel(descriptor: descriptor, source: catHomeSource)
    }

    func supportsCategory(sectionID: String) -> Bool {
        if case .douban(let id) = selectedSource,
           let source = doubanSources.first(where: { $0.descriptor.id == id }) {
            return source.categories.contains { $0.rawValue == sectionID }
        }
        return catCategory(sectionID: sectionID) != nil
    }

    @discardableResult
    public func loadIfNeeded() -> Task<Void, Never>? {
        guard !isClosed, let source = selectedSource else { return nil }
        if let task = loads[source] { return task }
        if snapshots[source] != nil { return nil }
        return startLoad(refresh: false)
    }

    @discardableResult
    public func refresh() -> Task<Void, Never>? {
        guard !isClosed else { return nil }
        return startLoad(refresh: true)
    }

    public func videoSource(forSourceID id: String) -> FilmVideoSource? { homeVideos.first { Self.sourceID(for: $0.key).utf8.elementsEqual(id.utf8) } }
    public func catSource(for installationId: String) -> FilmCatSource? { catsByID[installationId] }

    @discardableResult
    public func selectSource(id: String) -> Task<Void, Never>? {
        guard !isClosed, sources.contains(where: { $0.id.utf8.elementsEqual(id.utf8) }), videoSource(forSourceID: id)?.isConfigSite != true else { return nil }
        if selectedSourceID?.utf8.elementsEqual(id.utf8) != true {
            selectedSourceID = id
            restoreSnapshot()
        }
        return loadIfNeeded()
    }

    public func close() async {
        isClosed = true
        observation?.cancel()
        await observation?.value
        for task in Array(loads.values) { await task.value }
    }

    private func startLoad(refresh: Bool) -> Task<Void, Never>? {
        guard let source = selectedSource, let selectedSourceID else { return nil }
        if let task = loads[source] { return task }
        error = nil
        isLoading = true
        DebugRuntime.log(.filmCatalog, sub: "home", event: "load.start", level: .debug, data: .object([
            "sourceId": .string(selectedSourceID), "refresh": .bool(refresh)
        ]))
        let task = Task<Void, Never> { [weak self] in
            guard let self else { return }
            defer {
                self.loads[source] = nil
                if self.selectedSource == source { self.isLoading = false }
            }
            guard self.canLoad(source) else { return }
            do {
                let snapshot = try await self.load(source, refresh: refresh)
                guard self.canLoad(source) else { return }
                self.snapshots[source] = snapshot
                self.sections = snapshot.sections
                self.error = snapshot.error
                DebugRuntime.log(.filmCatalog, sub: "home", event: "load.ok", level: .debug, data: .object([
                    "sourceId": .string(selectedSourceID), "sections": .int(snapshot.sections.count),
                    "items": .int(snapshot.sections.reduce(0) { $0 + $1.items.count })
                ]))
            } catch {
                guard self.canLoad(source), !(error is CancellationError), !Task.isCancelled,
                      (error as? URLError)?.code != .cancelled else { return }
                let failure = FilmHomeError.from(error)
                if !failure.isCancellationError { self.error = failure }
                DebugRuntime.logError(.filmCatalog, sub: "home", event: "load.error", error: error, data: .object([
                    "sourceId": .string(selectedSourceID)
                ]))
            }
        }
        loads[source] = task
        return task
    }

    private func canLoad(_ source: Source) -> Bool {
        !isClosed && selectedSource == source && isPageVisible()
    }

    private func load(_ source: Source, refresh: Bool) async throws -> Snapshot {
        switch source {
        case .douban(let id):
            guard let provider = doubanSources.first(where: { $0.descriptor.id == id }) else { throw FilmHomeError.invalidRequest }
            let sections = try await provider.loadHome(refresh: refresh)
            let error = sections.compactMap { $0.cache?.errorCode }.first.map { FilmHomeError.runtime(code: $0) }
            return Snapshot(sections: sections, categories: [], error: error)
        case .cat(let key, _, _, _):
            guard let catHomeSource, let cat = catsByID[key.installationId], let video = homeVideos.first(where: { $0.key == key })
            else { throw FilmHomeError.runtime(code: "NOT_READY") }
            let home = try await catHomeSource.loadHome(cat: cat, video: video) { [weak self] in
                self?.canLoad(source) == true
            }
            return Snapshot(sections: home.sections, categories: home.categories, error: home.error)
        }
    }

    private func restoreSnapshot() {
        let source = selectedSource
        let snapshot = source.flatMap { snapshots[$0] }
        sections = snapshot?.sections ?? []
        error = snapshot?.error
        isLoading = source.flatMap { loads[$0] } != nil
    }
}
