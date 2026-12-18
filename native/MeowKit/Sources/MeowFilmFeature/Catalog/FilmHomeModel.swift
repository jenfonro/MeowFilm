import Combine
import Foundation
import MeowDebug

@MainActor
public final class FilmHomeModel: ObservableObject {
    public let sources: [FilmSourceDescriptor]
    @Published public private(set) var selectedSourceID: String?
    @Published public private(set) var sections: [FilmHomeSection] = []
    @Published public private(set) var isLoading = false
    @Published public private(set) var error: FilmHomeError?

    private struct Snapshot {
        let sections: [FilmHomeSection]
        let error: FilmHomeError?
    }

    private let sourceByID: [String: DoubanFilmSource]
    private var snapshots: [String: Snapshot] = [:]
    private var loads: [String: Task<Void, Never>] = [:]
    private var loadTask: Task<Void, Never>? { selectedSourceID.flatMap { loads[$0] } }
    private var isClosed = false

    public init(sources: [DoubanFilmSource]) {
        let descriptors = sources.map(\.descriptor)
        self.sources = descriptors
        self.selectedSourceID = descriptors.first?.id
        self.sourceByID = Dictionary(uniqueKeysWithValues: zip(descriptors.map(\.id), sources))
    }

    public func categoryModel(sectionID: String) -> FilmCategoryModel? {
        guard let selectedSourceID,
              let source = sourceByID[selectedSourceID],
              let category = source.categories.first(where: { $0.rawValue == sectionID }) else { return nil }
        return FilmCategoryModel(category: category, source: source)
    }

    func supportsCategory(sectionID: String) -> Bool {
        guard let selectedSourceID, let source = sourceByID[selectedSourceID] else { return false }
        return source.categories.contains { $0.rawValue == sectionID }
    }

    @discardableResult
    public func loadIfNeeded() -> Task<Void, Never>? {
        guard !isClosed else { return nil }
        if let loadTask { return loadTask }
        return startLoad()
    }

    @discardableResult
    public func refresh() -> Task<Void, Never>? {
        guard !isClosed else { return nil }
        return startLoad(refresh: true)
    }

    @discardableResult
    public func selectSource(id: String) -> Task<Void, Never>? {
        guard !isClosed, sourceByID[id] != nil else { return nil }
        if selectedSourceID == id { return loadIfNeeded() }
        selectedSourceID = id
        restoreSnapshot()
        return loadIfNeeded()
    }

    public func close() async {
        isClosed = true
        for task in Array(loads.values) { await task.value }
    }

    private func startLoad(refresh: Bool = false) -> Task<Void, Never>? {
        guard let selectedSourceID, let source = sourceByID[selectedSourceID] else { return nil }
        if let loadTask { return loadTask }
        error = nil
        isLoading = true
        DebugRuntime.log(.filmCatalog, sub: "home", event: "load.start", level: .debug, data: .object([
            "sourceId": .string(selectedSourceID),
            "refresh": .bool(refresh)
        ]))
        let task = Task<Void, Never> { [weak self] in
            do {
                let sections = try await source.loadHome(refresh: refresh)
                self?.finish(.success(sections), sourceID: selectedSourceID)
            } catch {
                if error is CancellationError || Task.isCancelled || (error as? URLError)?.code == .cancelled {
                    self?.loads[selectedSourceID] = nil
                    if self?.selectedSourceID == selectedSourceID { self?.isLoading = false }
                } else {
                    self?.finish(.failure(FilmHomeError.from(error)),
                                 sourceID: selectedSourceID)
                }
            }
        }
        loads[selectedSourceID] = task
        return task
    }

    private func finish(_ result: Result<[FilmHomeSection], FilmHomeError>,
                        sourceID: String) {
        loads[sourceID] = nil
        guard !isClosed else { return }
        let loaded: Snapshot
        switch result {
        case .success(let sections):
            loaded = Snapshot(sections: sections, error: sections.compactMap { $0.cache?.errorCode }.first.map { .runtime(code: $0) })
        case .failure(let error):
            loaded = Snapshot(sections: snapshots[sourceID]?.sections ?? [], error: error)
        }
        snapshots[sourceID] = loaded
        guard selectedSourceID == sourceID else { return }
        switch result {
        case .success(let sections):
            self.sections = sections
            error = sections.compactMap { $0.cache?.errorCode }.first.map { .runtime(code: $0) }
            DebugRuntime.log(.filmCatalog, sub: "home", event: "load.ok", level: .debug, data: .object([
                "sourceId": .string(sourceID),
                "sections": .int(sections.count),
                "items": .int(sections.reduce(0) { $0 + $1.items.count })
            ]))
        case .failure(let error):
            self.error = error
            DebugRuntime.logError(.filmCatalog, sub: "home", event: "load.error", error: error, data: .object([
                "sourceId": .string(sourceID)
            ]))
        }
        isLoading = false
    }

    private func restoreSnapshot() {
        let snapshot = selectedSourceID.flatMap { snapshots[$0] }
        sections = snapshot?.sections ?? []
        error = snapshot?.error
        isLoading = loadTask != nil
    }

}
