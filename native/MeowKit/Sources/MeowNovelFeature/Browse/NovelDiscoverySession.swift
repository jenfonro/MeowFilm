import Foundation
import Combine
import MeowDebug
import MeowRuntime

public struct NovelDiscoveryItem: Identifiable, Equatable, Sendable {
    public var id: String
    public var title: String
    public var url: String
    public init(id: String, title: String, url: String) {
        self.id = id; self.title = title; self.url = url
    }
}

public struct NovelHomeSection: Identifiable, Equatable, Sendable {
    public enum State: Equatable, Sendable {
        case pending
        case loading
        case ready
        case failed(String)
    }

    public var id: String
    public var title: String
    public var options: [NovelDiscoveryItem]
    public var books: [NovelBook]
    public var state: State

    public init(
        id: String,
        title: String,
        options: [NovelDiscoveryItem],
        books: [NovelBook] = [],
        state: State = .pending
    ) {
        self.id = id
        self.title = title
        self.options = options
        self.books = books
        self.state = state
    }

    public var statusText: String {
        switch state {
        case .pending, .loading: return ""
        case .ready: return "暂无书籍"
        case .failed(let message): return message.isEmpty ? "栏目加载失败" : message
        }
    }

    static func make(_ kinds: [NovelExploreKind]) -> [Self] {
        var sections: [Self] = []
        var heading: (id: String, title: String)?
        for (index, kind) in kinds.enumerated() {
            let title = kind.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let url = kind.url.trimmingCharacters(in: .whitespacesAndNewlines)
            if url.isEmpty {
                if !title.isEmpty { heading = ("group-\(index)", title) }
                continue
            }
            let item = NovelDiscoveryItem(id: "item-\(index)", title: title.isEmpty ? "未命名" : title, url: url)
            if let heading {
                if sections.last?.id != heading.id {
                    sections.append(.init(id: heading.id, title: heading.title, options: []))
                }
                sections[sections.count - 1].options.append(item)
            } else {
                sections.append(.init(id: item.id, title: item.title, options: [item]))
            }
        }
        return sections
    }
}

@MainActor
public final class NovelDiscoverySession: ObservableObject {
    public private(set) unowned var feature: NovelFeature!
    @Published public private(set) var selectedSource: NovelSource?
    private var webOwner = UUID()
    @Published public private(set) var sections: [NovelHomeSection] = []
    @Published public private(set) var loading = false
    @Published public var error: String?

    private var initialized = false
    private var active = false
    private var closed = false
    private var needsKindsReload = true
    private var kindsFailed = false
    private struct SourceTarget: Hashable { let id: String; let revision: Int }
    private struct SectionTarget: Hashable { let source: SourceTarget; let id: String; let url: String }
    private var preparation: Task<Void, Never>?
    private var kindsTasks: [SourceTarget: Task<Void, Never>] = [:]
    private var sectionTasks: [SectionTarget: Task<Void, Never>] = [:]
    private var sourceObservation: AnyCancellable?
    private var settlementWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    public var isActivelyLoading: Bool { !closed && active && loading }
    public func waitForBackgroundWorkSettlement() async {
        guard isActivelyLoading else { return }; let id = UUID()
        await withTaskCancellationHandler { await withCheckedContinuation { continuation in if !isActivelyLoading { continuation.resume() } else { settlementWaiters[id] = continuation } } } onCancel: { Task { @MainActor [weak self] in self?.settlementWaiters.removeValue(forKey: id)?.resume() } }
    }
    private func wakeSettlementWaiters() { guard !isActivelyLoading else { return }; let values = settlementWaiters.values; settlementWaiters.removeAll(); for value in values { value.resume() } }
    deinit { for value in settlementWaiters.values { value.resume() } }

    init() {}
    func attach(feature: NovelFeature) {
        self.feature = feature
        sourceObservation = feature.$sources.dropFirst().sink { [weak self] sources in
            self?.sourcesChanged(sources)
        }
    }

    public var availableSources: [NovelSource] { feature.sources.filter(Self.canExplore) }

    public var allLoadedBooks: [NovelBook] {
        sections.flatMap(\.books)
    }

    public func activate() {
        guard !closed, !feature.closed else { return }
        active = true
        feature.web.setActive(true, owner: webOwner, installationIDs: Set(availableSources.map(\.id)))
        feature.start()
        if needsKindsReload && !kindsFailed {
            beginKindsLoad()
        } else {
            scheduleSections()
        }
    }

    public func deactivate() {
        active = false
        wakeSettlementWaiters()
        feature.web.setActive(false, owner: webOwner)
        webOwner = UUID()
    }

    public func selectSource(id: String) {
        guard !closed, let source = availableSources.first(where: { $0.id == id }) else { return }
        guard selectedSource?.id != source.id || selectedSource?.revision != source.revision else { return }
        invalidate()
        selectedSource = source
        clearSections()
        needsKindsReload = true
        kindsFailed = false
        if active { beginKindsLoad() }
    }

    public func refresh() {
        guard !closed else { return }
        DebugRuntime.log(.novel, sub: "discovery", event: "refresh", level: .debug)
        invalidate()
        needsKindsReload = true
        kindsFailed = false
        if active { beginKindsLoad() }
    }

    public func retry() {
        guard !closed, active else { return }
        if needsKindsReload || sections.isEmpty {
            kindsFailed = false
            beginKindsLoad()
        } else {
            for index in sections.indices {
                if case .failed = sections[index].state { sections[index].state = .pending }
            }
            error = nil
            scheduleSections()
        }
    }

    public func categoryModel(sectionID: String) -> NovelCategoryModel? {
        guard !closed,
              let source = selectedSource,
              accepts(source),
              let section = sections.first(where: { $0.id == sectionID }),
              !section.options.isEmpty else { return nil }
        let seeded: [NovelBook]? = (section.state == .ready) ? section.books : nil
        return NovelCategoryModel(feature: feature, source: source, section: section, initialBooks: seeded)
    }

    static func canExplore(_ source: NovelSource) -> Bool {
        source.enabled && source.enabledExplore && source.actions.contains("exploreKinds") && source.actions.contains("explore")
    }

    private func accepts(_ source: NovelSource) -> Bool {
        !feature.closed && availableSources.contains { $0.id == source.id && $0.revision == source.revision }
    }

    private func sourcesChanged(_ sources: [NovelSource]) {
        guard !closed else { return }
        objectWillChange.send()
        guard initialized else { return }
        guard let previous = selectedSource else {
            guard let source = sources.first(where: Self.canExplore) else { return }
            selectedSource = source
            needsKindsReload = true
            kindsFailed = false
            if active { beginKindsLoad() }
            return
        }
        guard let current = sources.first(where: { $0.id == previous.id }), Self.canExplore(current) else {
            invalidate()
            // Retain the selected identity. A disappearing source never selects
            // another source on the user's behalf.
            if let current = sources.first(where: { $0.id == previous.id }) { selectedSource = current }
            clearSections()
            needsKindsReload = false
            kindsFailed = false
            error = NovelError.noSource.localizedDescription
            return
        }
        selectedSource = current
        if previous.revision != current.revision || !Self.canExplore(previous) {
            invalidate()
            clearSections()
            needsKindsReload = true
            kindsFailed = false
        }
        if active {
            if needsKindsReload && !kindsFailed {
                beginKindsLoad()
            } else {
                scheduleSections()
            }
        }
    }

    private func clearSections() {
        sections = []
        error = nil
    }

    private func invalidate() {
        for index in sections.indices where sections[index].state == .loading {
            sections[index].state = .pending
        }
        syncLoadingFlag()
        feature.web.setActive(false, owner: webOwner)
        webOwner = UUID()
    }

    private func syncLoadingFlag() {
        let target = selectedSource.map { SourceTarget(id: $0.id, revision: $0.revision) }
        let next = preparation != nil || target.map { kindsTasks[$0] != nil } == true ||
            sectionTasks.keys.contains { $0.source == target }
        if loading != next { loading = next; wakeSettlementWaiters() }
    }

    private static func mergeSections(_ fresh: [NovelHomeSection], preserving previous: [NovelHomeSection]) -> [NovelHomeSection] {
        guard !previous.isEmpty else { return fresh }
        var used = Set<Int>()
        return fresh.map { next in
            let firstURL = next.options.first?.url
            let exact = previous.indices.first { index in
                !used.contains(index) && previous[index].id == next.id && previous[index].options.first?.url == firstURL
            }
            let shifted: Int?
            if let firstURL {
                let candidates = previous.indices.filter { index in
                    !used.contains(index) && previous[index].options.first?.url == firstURL
                }
                shifted = candidates.first { previous[$0].title == next.title } ?? candidates.first
            } else {
                shifted = nil
            }
            guard let index = exact ?? shifted else { return next }
            used.insert(index)
            var merged = next
            merged.books = previous[index].books
            merged.state = .pending
            return merged
        }
    }

    private func beginKindsLoad() {
        guard active, !closed else { return }
        feature.web.setActive(true, owner: webOwner, installationIDs: Set(availableSources.map(\.id)))
        if !initialized {
            guard preparation == nil else { return }
            preparation = Task { [weak self] in
                guard let self else { return }
                defer { self.preparation = nil; self.syncLoadingFlag() }
                do {
                    try await self.feature.refreshSources()
                    guard !self.closed else { return }
                    self.initialized = true
                    if self.selectedSource == nil { self.selectedSource = self.availableSources.first }
                    self.beginKindsLoad()
                } catch {
                    guard !self.closed else { return }
                    self.kindsFailed = true
                    if !NovelError.isCancelled(error) { self.error = Self.errorText(error) }
                }
            }
            syncLoadingFlag()
            return
        }
        guard let source = selectedSource, accepts(source) else {
            needsKindsReload = false
            error = NovelError.noSource.localizedDescription
            syncLoadingFlag()
            return
        }
        let target = SourceTarget(id: source.id, revision: source.revision)
        guard kindsTasks[target] == nil else { syncLoadingFlag(); return }
        kindsFailed = false
        error = nil
        let requestOwner = webOwner
        kindsTasks[target] = Task { [weak self] in
            guard let self else { return }
            defer {
                self.kindsTasks[target] = nil
                self.syncLoadingFlag()
                if self.active && self.needsKindsReload && !self.kindsFailed && self.webOwner != requestOwner {
                    self.beginKindsLoad()
                }
            }
            do {
                guard self.active, self.isCurrent(source: source) else { return }
                let rawKinds = try await NovelWebBroker.$currentOwner.withValue(requestOwner) {
                    try await self.feature.sourcesClient.kinds(source)
                }
                guard self.webOwner == requestOwner, self.isCurrent(source: source) else { return }
                self.sections = Self.mergeSections(NovelHomeSection.make(rawKinds), preserving: self.sections)
                self.needsKindsReload = false
                self.scheduleSections()
            } catch {
                guard self.webOwner == requestOwner, self.isCurrent(source: source) else { return }
                if NovelError.isCancelled(error) { return }
                self.kindsFailed = true
                self.error = Self.errorText(error)
            }
        }
        syncLoadingFlag()
    }

    private func scheduleSections() {
        guard active, !closed, !needsKindsReload,
              let source = selectedSource, accepts(source) else {
            syncLoadingFlag()
            return
        }
        let sourceTarget = SourceTarget(id: source.id, revision: source.revision)
        for index in sections.indices {
            let section = sections[index]
            guard section.state == .pending else { continue }
            guard let option = section.options.first else { sections[index].state = .ready; continue }
            let target = SectionTarget(source: sourceTarget, id: section.id, url: option.url)
            sections[index].state = .loading
            guard sectionTasks[target] == nil else { continue }
            let requestOwner = webOwner
            sectionTasks[target] = Task { [weak self] in
                guard let self else { return }
                defer {
                    self.sectionTasks[target] = nil
                    self.syncLoadingFlag()
                    self.scheduleSections()
                }
                do {
                    guard self.isCurrent(source: source) else { return }
                    guard self.active else {
                        if let index = self.sections.firstIndex(where: { $0.id == target.id }) { self.sections[index].state = .pending }
                        return
                    }
                    let incoming = try await NovelWebBroker.$currentOwner.withValue(requestOwner) {
                        try await self.feature.sourcesClient.explore(source, url: target.url, page: 1)
                    }
                    guard self.isCurrent(source: source),
                          let index = self.sections.firstIndex(where: { $0.id == target.id && $0.options.first?.url == target.url }) else { return }
                    guard self.webOwner == requestOwner else {
                        if self.sections[index].state == .loading { self.sections[index].state = .pending }
                        return
                    }
                    var seen = Set<String>()
                    self.sections[index].books = incoming.filter { seen.insert($0.installationId + "\n" + $0.bookUrl).inserted }
                    self.sections[index].state = .ready
                } catch {
                    guard self.isCurrent(source: source),
                          let index = self.sections.firstIndex(where: { $0.id == target.id && $0.options.first?.url == target.url }) else { return }
                    if NovelError.isCancelled(error) {
                        if !self.active || self.webOwner != requestOwner {
                            if self.sections[index].state == .loading { self.sections[index].state = .pending }
                        }
                        return
                    }
                    guard self.webOwner == requestOwner else {
                        if self.sections[index].state == .loading { self.sections[index].state = .pending }
                        return
                    }
                    let message = Self.errorText(error)
                    self.sections[index].state = .failed(message)
                    if self.error == nil { self.error = message }
                }
            }
        }
        syncLoadingFlag()
    }

    private func isCurrent(source: NovelSource) -> Bool {
        !closed && selectedSource?.id == source.id && selectedSource?.revision == source.revision && accepts(source)
    }

    static func errorText(_ error: Error) -> String {
        let code: String?
        if let runtime = error as? RuntimeHTTPError, case .remote(let value) = runtime { code = value }
        else if let novel = error as? NovelError, case .ruleExecution(let value) = novel { code = value }
        else { code = nil }
        if let code {
            DebugRuntime.log(.novel, sub: "source", event: "request.failed", level: .warn,
                             data: .object(["code": .string(code)]))
        }
        if error is URLError || (error as? NovelError) == .invalidResponse { return "请求书源失败" }
        switch error as? RuntimeHTTPError {
        case .remote("WEB_INTERACTION_REQUIRED"): return "书源需要网页验证"
        case .remote(let code) where code.hasPrefix("UPSTREAM_") || ["SOURCE_FAILURE", "NETWORK_ERROR", "INVALID_RESPONSE"].contains(code):
            return "请求书源失败"
        case .timeout, .invalidResponse: return "请求书源失败"
        default: return error.localizedDescription
        }
    }

    public func close() async {
        closed = true
        active = false; wakeSettlementWaiters()
        sourceObservation = nil
        invalidate()
        let tasks = Array(kindsTasks.values) + Array(sectionTasks.values) + (preparation.map { [$0] } ?? [])
        for task in tasks { task.cancel() }
        for task in tasks { await task.value }
    }
}
