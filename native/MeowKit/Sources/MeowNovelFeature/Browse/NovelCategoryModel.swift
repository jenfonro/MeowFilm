import Foundation
import Combine
import MeowRuntime

@MainActor
public final class NovelCategoryModel: ObservableObject {
    public let feature: NovelFeature
    public let source: NovelSource
    public let sectionID: String
    public let title: String
    public let options: [NovelDiscoveryItem]

    @Published public private(set) var selectedOptionID: String
    @Published public private(set) var books: [NovelBook] = []
    @Published public private(set) var isLoading = false
    @Published public private(set) var hasMore = true
    @Published public private(set) var error: String?

    private var page = 0
    private var hasLoadedInitial = false
    private var closed = false
    private var webOwner: UUID?
    private var active = false
    private var task: Task<Void, Never>?
    private var running: [UUID: Task<Void, Never>] = [:]
    private var currentTarget: LoadTarget?
    private struct LoadTarget: Equatable { let sourceID: String; let revision: Int; let sectionID: String; let url: String; let page: Int }
    private var sourceObservation: AnyCancellable?

    public init(
        feature: NovelFeature,
        source: NovelSource,
        section: NovelHomeSection,
        initialBooks: [NovelBook]? = nil
    ) {
        self.feature = feature
        self.source = source
        self.sectionID = section.id
        self.title = section.title
        self.options = section.options
        self.selectedOptionID = section.options.first?.id ?? ""
        if let initialBooks {
            self.books = initialBooks
            self.page = 1
            self.hasLoadedInitial = true
            self.hasMore = !initialBooks.isEmpty
        }
        sourceObservation = feature.$sources.dropFirst().sink { [weak self] sources in
            self?.sourcesChanged(sources)
        }
    }

    public var selectedOption: NovelDiscoveryItem? {
        options.first(where: { $0.id == selectedOptionID }) ?? options.first
    }

    public func setWebActive(_ active: Bool) {
        self.active = active
        if !active { releaseWebOwner() }
    }

    private func releaseWebOwner() {
        if let webOwner { feature.web.setActive(false, owner: webOwner) }
        webOwner = nil
    }

    @discardableResult
    public func loadIfNeeded() -> Task<Void, Never>? {
        guard !closed else { return nil }
        setWebActive(true)
        if let task { return task }
        guard !hasLoadedInitial, error == nil else { return nil }
        return loadPage(targetPage: 1, replacing: true)
    }

    @discardableResult
    public func selectOption(_ id: String) -> Task<Void, Never>? {
        guard !closed, selectedOptionID != id,
              options.contains(where: { $0.id == id }) else { return nil }
        selectedOptionID = id
        books = []
        page = 0
        hasLoadedInitial = false
        hasMore = true
        error = nil
        return loadPage(targetPage: 1, replacing: true)
    }

    @discardableResult
    public func refresh() -> Task<Void, Never>? {
        guard !closed else { return nil }
        return loadPage(targetPage: 1, replacing: true)
    }

    @discardableResult
    public func loadMore() -> Task<Void, Never>? {
        guard !closed, hasMore else { return nil }
        if let task { return task }
        let nextPage = page == 0 ? 1 : page + 1
        return loadPage(targetPage: nextPage, replacing: page == 0)
    }

    public func close() async {
        closed = true
        setWebActive(false)
        sourceObservation = nil
        task = nil; currentTarget = nil
        for load in Array(running.values) { await load.value }
    }

    private func acceptsSource() -> Bool {
        !feature.closed && feature.sources.contains {
            $0.id == source.id && $0.revision == source.revision && NovelDiscoverySession.canExplore($0)
        }
    }

    private func sourcesChanged(_ sources: [NovelSource]) {
        guard !closed else { return }
        let stillValid = sources.contains {
            $0.id == source.id && $0.revision == source.revision && NovelDiscoverySession.canExplore($0)
        }
        if !stillValid {
            releaseWebOwner()
            currentTarget = nil
            task = nil
            isLoading = false
            hasMore = false
            error = NovelError.noSource.localizedDescription
        }
    }

    private func loadPage(targetPage: Int, replacing: Bool) -> Task<Void, Never>? {
        guard active else { return nil }
        guard acceptsSource(), let option = selectedOption else {
            releaseWebOwner()
            hasMore = false
            error = NovelError.noSource.localizedDescription
            return nil
        }
        error = nil
        isLoading = true
        let taskID = UUID()
        let source = source
        let url = option.url
        let target = LoadTarget(sourceID: source.id, revision: source.revision, sectionID: sectionID, url: url, page: targetPage)
        if let task, currentTarget == target { return task }
        releaseWebOwner()
        webOwner = taskID
        feature.web.setActive(true, owner: taskID, installationIDs: [source.id])
        let loadTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.running[taskID] = nil
                if self.webOwner == taskID { self.releaseWebOwner() }
                if self.currentTarget == target { self.task = nil; self.currentTarget = nil; self.isLoading = false }
            }
            do {
                guard self.active, self.webOwner == taskID, self.acceptsSource() else { return }
                let incoming = try await NovelWebBroker.$currentOwner.withValue(taskID) {
                    try await self.feature.sourcesClient.explore(source, url: url, page: targetPage)
                }
                guard !self.closed, self.currentTarget == target, self.acceptsSource(), self.source.id == target.sourceID, self.source.revision == target.revision,
                      self.sectionID == target.sectionID, self.selectedOption?.url == target.url else { return }
                var seen = Set<String>()
                let uniqueIncoming = incoming.filter { seen.insert($0.installationId + "\n" + $0.bookUrl).inserted }
                if replacing {
                    self.books = uniqueIncoming
                    self.hasMore = !uniqueIncoming.isEmpty
                } else {
                    let existing = Set(self.books.map { $0.installationId + "\n" + $0.bookUrl })
                    let added = uniqueIncoming.filter { !existing.contains($0.installationId + "\n" + $0.bookUrl) }
                    self.books.append(contentsOf: added)
                    self.hasMore = !added.isEmpty
                }
                self.page = targetPage
                self.hasLoadedInitial = true
            } catch {
                guard !self.closed, self.currentTarget == target, self.acceptsSource() else { return }
                if !(NovelError.isCancelled(error)) {
                    if !NovelError.isCancelled(error) { self.error = NovelDiscoverySession.errorText(error) }
                }
            }
        }
        task = loadTask
        currentTarget = target
        running[taskID] = loadTask
        return loadTask
    }

}
