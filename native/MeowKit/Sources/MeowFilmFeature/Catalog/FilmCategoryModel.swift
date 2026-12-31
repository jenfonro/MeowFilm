import Combine
import Foundation
import MeowDebug

@MainActor
public final class FilmCategoryModel: ObservableObject {
    public let category: FilmCategory?
    public var id: String {
        switch source {
        case .douban(let category, _): category.rawValue
        case .cat(let descriptor, _): descriptor.id
        }
    }
    public var title: String {
        switch source {
        case .douban(let category, _): category.title
        case .cat(let descriptor, _): descriptor.title
        }
    }
    @Published public private(set) var filters: [String: String]
    @Published public private(set) var items: [FilmItem] = []
    @Published public private(set) var isLoading = false
    @Published public private(set) var error: FilmHomeError?
    @Published public private(set) var hasMore = true
    var filterRows: [FilmCategoryFilter] {
        switch source {
        case .douban(let category, _): category.filterRows(for: filters)
        case .cat(let descriptor, _): descriptor.filterRows
        }
    }

    private enum Source {
        case douban(FilmCategory, DoubanFilmSource)
        case cat(CatFilmCategoryDescriptor, CatFilmHomeSource)

        var firstOffset: Int {
            switch self {
            case .douban: 0
            case .cat: 1
            }
        }
    }

    private let source: Source
    private var offset: Int
    private var closed = false
    private var hasLoadedInitial = false
    private enum LoadKind: Equatable { case replace(refresh: Bool), append }
    private var activeRequest: (id: UUID, filters: [String: String], kind: LoadKind, task: Task<Void, Never>)?

    public init(category: FilmCategory, source: DoubanFilmSource) {
        self.category = category
        self.source = .douban(category, source)
        offset = 0
        filters = category.defaultFilters
    }

    init(descriptor: CatFilmCategoryDescriptor, source: CatFilmHomeSource) {
        category = nil
        self.source = .cat(descriptor, source)
        offset = 1
        filters = [:]
    }

    @discardableResult
    public func loadIfNeeded() -> Task<Void, Never>? {
        guard !closed else { return nil }
        if let activeRequest { return activeRequest.task }
        guard !hasLoadedInitial, error == nil else { return nil }
        return loadPage(offset: source.firstOffset, replacing: true, refresh: false)
    }

    @discardableResult
    public func selectFilter(_ id: String, value: String) -> Task<Void, Never>? {
        guard !closed, filters[id] != value,
              filterRows.first(where: { $0.id == id })?.options.contains(where: { $0.id == value }) == true
        else { return nil }
        filters[id] = value
        items = []
        offset = source.firstOffset
        hasMore = true
        hasLoadedInitial = false
        return loadPage(offset: offset, replacing: true, refresh: false)
    }

    @discardableResult
    public func refresh() -> Task<Void, Never>? {
        guard !closed else { return nil }
        return loadPage(offset: source.firstOffset, replacing: true, refresh: true)
    }

    @discardableResult
    public func loadMore() -> Task<Void, Never>? {
        guard !closed, hasMore else { return nil }
        if let activeRequest { return activeRequest.task }
        return loadPage(offset: offset, replacing: false, refresh: false)
    }

    private func loadPage(offset: Int, replacing: Bool, refresh: Bool) -> Task<Void, Never> {
        error = nil
        isLoading = true
        let currentFilters = filters
        if replacing, let activeRequest, activeRequest.kind == .replace(refresh: refresh),
           activeRequest.filters == currentFilters { return activeRequest.task }
        let requestID = UUID()
        let source = source, id = id, filters = currentFilters
        DebugRuntime.log(.filmCatalog, sub: "category", event: "load.start", level: .debug, data: .object([
            "category": .string(id),
            "offset": .int(offset),
            "replacing": .bool(replacing),
            "refresh": .bool(refresh)
        ]))
        let task = Task { [weak self] in
            defer {
                if self?.activeRequest?.id == requestID { self?.activeRequest = nil }
            }
            do {
                let page: FilmCategoryPage
                switch source {
                case .douban(let category, let provider):
                    page = try await provider.loadCategory(category, filters: filters, offset: offset, refresh: refresh)
                case .cat(let descriptor, let provider):
                    page = try await provider.loadCategory(descriptor, filters: filters, page: offset)
                }
                guard let self, !self.closed, self.activeRequest?.id == requestID, self.filters == filters else { return }
                if let next = page.nextOffset, next <= offset { throw FilmHomeError.invalidResponse }
                var seen = Set<FilmItemIdentity>()
                let items = page.items.filter { seen.insert($0.identity).inserted }
                let cacheError = page.cache?.errorCode.map { FilmHomeError.runtime(code: $0) }
                if replacing {
                    self.items = items
                } else {
                    let existing = Set(self.items.map(\.identity))
                    self.items.append(contentsOf: items.filter { !existing.contains($0.identity) })
                }
                self.hasMore = page.nextOffset != nil
                self.offset = page.nextOffset ?? offset
                if replacing { self.hasLoadedInitial = true }
                self.error = cacheError
                DebugRuntime.log(.filmCatalog, sub: "category", event: "load.ok", level: .debug, data: .object([
                    "category": .string(id),
                    "itemCount": .int(self.items.count),
                    "hasMore": .bool(self.hasMore)
                ]))
                self.isLoading = false
            } catch {
                guard let self, !self.closed, self.activeRequest?.id == requestID, self.filters == filters else { return }
                if !(error is CancellationError) && !Task.isCancelled && (error as? URLError)?.code != .cancelled {
                    let failure = FilmHomeError.from(error)
                if !failure.isCancellationError { self.error = failure }
                    DebugRuntime.logError(.filmCatalog, sub: "category", event: "load.error", error: error, data: .object([
                        "category": .string(id),
                        "offset": .int(offset)
                    ]))
                }
                self.isLoading = false
            }
        }
        activeRequest = (requestID, currentFilters, replacing ? .replace(refresh: refresh) : .append, task)
        return task
    }

    public func close() {
        closed = true
    }

}
