import Foundation
import Combine
import MeowDebug
import MeowRuntime
#if os(iOS)
import UIKit
struct NovelReaderImageIdentity: Hashable, Sendable {
    let key: NovelImageStore.Key
    let chapterUrl: String
    let blockIndex: Int
}
#endif

public struct NovelStreamChapter: Equatable, Sendable {
    public let index: Int
    public let chapter: NovelChapter?
    public let content: NovelContent?
    public let contentID: UUID?
    public let rawContent: NovelContent?
    public let appliedInput: NovelReadingSession.ProcessingInput?
    public let source: NovelSource
    public let bookUrl: String
    public var isIntro: Bool { index == -1 }
    public init(index: Int, chapter: NovelChapter?, content: NovelContent?, rawContent: NovelContent?,
                appliedInput: NovelReadingSession.ProcessingInput?, source: NovelSource, bookUrl: String,
                contentID: UUID? = nil) {
        self.index = index
        self.chapter = chapter
        self.content = content
        self.contentID = content == nil ? nil : (contentID ?? UUID())
        self.rawContent = rawContent
        self.appliedInput = appliedInput
        self.source = source
        self.bookUrl = bookUrl
    }
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.index == rhs.index &&
            lhs.chapter == rhs.chapter &&
            lhs.content == rhs.content &&
            lhs.rawContent == rhs.rawContent &&
            lhs.appliedInput == rhs.appliedInput &&
            lhs.source == rhs.source &&
            lhs.bookUrl == rhs.bookUrl
    }
}

@MainActor
public final class NovelReadingSession: ObservableObject {
    public struct ProcessingInput: Equatable, Sendable {
        public let rules: [NovelRule]
        public let conversion: String
        public init(rules: [NovelRule], conversion: String) {
            self.rules = rules
            self.conversion = conversion
        }
    }
    private enum InitialLoad {
        case start
        case chapter(book: NovelBook, source: NovelSource, chapters: [NovelChapter], index: Int)
    }
    private struct PaidContext {
        var book: NovelBook
        var chapter: NovelChapter
        let originalChapterUrl: String
        let source: NovelSource
        func matches(chapterUrl: String) -> Bool {
            chapterUrl == chapter.chapterUrl || chapterUrl == originalChapterUrl
        }
    }
    public let id = UUID()
    public let feature: NovelFeature
    private var webOwner: UUID?
    @Published public private(set) var book: NovelBook
    @Published public private(set) var chapters: [NovelChapter] = []
    @Published public private(set) var content: NovelContent?
    private(set) var contentID: UUID?
    @Published public private(set) var chapterIndex = -1
    @Published public private(set) var anchor: NovelAnchor?
    @Published public private(set) var loading = false
    @Published public private(set) var initialLoadFailed = false
    @Published public private(set) var introNoAvailableSource = false
    @Published public private(set) var nextChapterNoSourceIndex: Int?
    @Published public private(set) var isAutoSwitchingNextChapter = false
    @Published public var error: String?
    @Published public var automatic = false
    @Published public private(set) var streamChapters: [NovelStreamChapter] = []
    @Published public private(set) var prefetchingIndices: Set<Int> = []
    @Published public private(set) var sourceSelection: (book: NovelBook, chapters: [NovelChapter], source: NovelSource)?
    @Published public private(set) var sourceConfirmation: NovelBook?
    public private(set) var closed = false
    private var original: NovelContent?
    private var bookIdentity: String?
    private var restoredAnchor: NovelAnchor?
    private var initialLoad: InitialLoad?
    private var paidContext: PaidContext?
    private var activeSource: NovelSource?
    private var activeLoadingSource: NovelSource?
    private enum SourceInvalidationError: Error { case invalidated }
    private var appliedInput: ProcessingInput?
    private var suspended = false
    private var processingInput: ProcessingInput { .init(rules: feature.local.rules, conversion: feature.local.settings.conversion) }
    private var cachedChapters: [Int: NovelStreamChapter] = [:]
    private var cachedSourceKey: (id: String, revision: Int)?
    private var prefetchTasks: [Int: Task<NovelStreamChapter, Error>] = [:]
    private var prefetchOwners: [Int: UUID] = [:]
    private var drainingPrefetches: [UUID: Task<Void, Never>] = [:]
    private var prefetchFailures: Set<Int> = []
    private var prefetchFailureErrors: [Int: Error] = [:]
    private var reportedPrefetchFailureIndices = Set<Int>()
    private struct PendingAutoSwitchedNext {
        let item: NovelStreamChapter
        let book: NovelBook
        let chapters: [NovelChapter]
        let matchedIndex: Int
    }
    private var pendingAutoSwitchedNext: PendingAutoSwitchedNext?
    var hasPendingAutoSwitchedNext: Bool { pendingAutoSwitchedNext != nil }
    private var bottomAutoSwitchTask: Task<Void, Never>?
    private var prefetchAdmissionOpen = true
    private struct OperationTarget: Equatable, Sendable {
        enum Kind: Equatable, Sendable { case start, chapter, catalog, source, sourceChapter, purchase, process }
        let kind: Kind
        let bookURL: String
        let sourceID: String
        let revision: Int
        let chapterURL: String
    }
    @TaskLocal private static var executingTarget: OperationTarget?
    private var operationTarget: OperationTarget?
    private var pending: Task<Void, Never>?
    private var running: [UUID: Task<Void, Never>] = [:]
    struct NovelReadingSessionTaskState {
        var settingsSave: Task<Void, Never>?
        #if os(iOS)
        var imageTasks: [NovelReaderImageIdentity: Task<Void, Never>] = [:]
        #endif
    }
    private(set) var taskState = NovelReadingSessionTaskState()
    private var pendingSettings: NovelReadingSettings?
    public enum ChapterPlacement { case start, end }
    private(set) var placement: ChapterPlacement = .start
    func consumePlacement() -> ChapterPlacement {
        defer { placement = .start }
        return placement
    }
    var shelfRetained: Bool {
        NovelLibrary.find(in: feature.local.entries, book: book, identity: bookIdentity ?? "")?.onShelf == true
    }
    func waitUntilLoaded() async {
        while let operation = pending { await operation.value }
    }
    private var saveDelay: Task<Void, Never>?
    private var closeTask: Task<Void, Never>?
    private var imageAdmissionOpen = true
#if os(iOS)
    private var imageKeys = Set<NovelImageStore.Key>()
    private var imageCache: [NovelImageStore.Key: UIImage] = [:]
#endif
    private var lastDisplayedAnchor: NovelAnchor?
    private var positionDirty = false
    private var positionSave: Task<Bool, Never>?
    private var settlementWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    public var hasPendingFlush: Bool { positionDirty || positionSave != nil }
    public var hasActiveWork: Bool { !closed && !suspended && (loading || isAutoSwitchingNextChapter) }
    public func waitForBackgroundWorkSettlement() async {
        guard hasActiveWork else { return }; let id = UUID()
        await withTaskCancellationHandler { await withCheckedContinuation { continuation in if !hasActiveWork { continuation.resume() } else { settlementWaiters[id] = continuation } } } onCancel: { Task { @MainActor [weak self] in self?.settlementWaiters.removeValue(forKey: id)?.resume() } }
    }
    private func wakeSettlementWaiters() { guard !hasActiveWork else { return }; let values = settlementWaiters.values; settlementWaiters.removeAll(); for value in values { value.resume() } }
    deinit { for value in settlementWaiters.values { value.resume() } }
    let fallbackCoverBook: NovelBook?
    var contentSource: NovelSource? { activeSource ?? activeLoadingSource ?? (try? feature.source(for: book)) }
    var fallbackCover: (book: NovelBook, source: NovelSource)? {
        guard let fallbackCoverBook, let source = try? feature.source(for: fallbackCoverBook) else { return nil }
        return (fallbackCoverBook, source)
    }
    var needsPositioning: Bool { content != nil && lastDisplayedAnchor == nil }
    init(feature: NovelFeature, book: NovelBook, fallbackCoverBook: NovelBook? = nil) {
        self.feature = feature; self.book = book; self.fallbackCoverBook = fallbackCoverBook
    }
    public func start() {
        guard !closed else { return }
        initialLoad = .start
        run(kind: .start) { session in
            let identity = try await session.feature.rules.identity(session.book)
            try session.check()
            session.restoredAnchor = NovelLibrary.find(in: session.feature.local.entries, book: session.book, identity: identity)?.anchor
            var hasHistory = session.restoredAnchor != nil
            do { try await session.open(session.book, hasHistory: &hasHistory) }
            catch {
                try session.check()
                guard Self.isSwitchableSourceFailure(error), session.feature.preferences.autoSwitchSource else { throw error }
                if hasHistory, let restored = session.restoredAnchor {
                    if let match = try await session.runAutoSwitch(.historyCurrentChapter(restored)) {
                        try session.check(source: match.source)
                        session.activeLoadingSource = match.source
                        try await session.load(match.index, book: match.book, identity: identity, source: match.source,
                            chapters: match.chapters, restore: restored, prefetched: match.item)
                        return
                    }
                    session.chapterIndex = restored.chapterIndex
                    session.anchor = restored
                    session.content = nil
                    session.contentID = nil
                    session.nextChapterNoSourceIndex = restored.chapterIndex + 1
                    session.error = nil
                    return
                }
                let initialFailure = error
                if let match = try await session.runAutoSwitch(.initialFirstChapter) {
                    try session.check(source: match.source)
                    let identity = try await session.feature.rules.identity(match.book)
                    try session.check(source: match.source)
                    try await session.showIntro(match.book, source: match.source, chapters: match.chapters, identity: identity,
                        prefetchedFirst: match.item)
                    session.introNoAvailableSource = false
                    #if os(iOS)
                    session.retainImagesForStream()
                    #endif
                    return
                }
                session.chapters = []
                session.chapterIndex = -1
                if let source = session.activeLoadingSource ?? session.activeSource ?? session.feature.sources.first {
                    session.streamChapters = [session.introStreamChapter(source: source)]
                }
                session.introNoAvailableSource = true
                session.error = nil
                return
            }
        }
    }
    private static func isSwitchableSourceFailure(_ error: Error) -> Bool {
        if let error = error as? URLError { return error.code != .cancelled }
        if let error = error as? RuntimeHTTPError {
            switch error {
            case .timeout, .invalidResponse: return true
            case .remote(let code):
                return !["CANCELLED", "CLOSED", "STORAGE_ERROR", "CORRUPT_STORAGE", "STORAGE_CONFLICT", "STALE_SOURCE"].contains(code)
            default: return false
            }
        }
        switch error as? NovelError {
        case .noSource, .noChapter, .emptyContent, .invalidResponse: return true
        case .closed, .runtimeClosed, .invalidInput, .invalidRule, .corruptStorage, .ruleExecution,
             .differentBook, .imageReleaseFailed, .importFailures, .runtimeConnectionFailed,
             .runtimeLaunchFailed: return false
        default: return false
        }
    }
    func sourceCandidates() async throws -> [NovelBook] {
        let search = try await feature.searchSession(forQuery: book.name)
        let owner = NSObject()
        search.setConsumerActive(true, owner: owner)
        defer { search.detach(owner) }
        await search.waitForResults()
        try Task.checkCancellation()
        if let error = search.error { throw NovelError.invalidInput(error) }
        return try await search.candidates(for: book)
    }
    private struct Alternative: Sendable {
        let book: NovelBook
        let source: NovelSource
        let chapters: [NovelChapter]
        let index: Int
        let item: NovelStreamChapter
    }

    private enum AutoSwitchTarget: Sendable {
        case initialFirstChapter
        case historyCurrentChapter(NovelAnchor)
        case nextChapter(index: Int, anchor: NovelAnchor)
    }
    @MainActor private final class AutoSwitchRun: NSObject {
        let target: AutoSwitchTarget
        var settled = false
        var completion: CheckedContinuation<Alternative?, Never>?
        var search: NovelSearchSession?
        var webOwner = UUID()
        var observations: [AnyCancellable] = []
        init(target: AutoSwitchTarget) { self.target = target }
    }
    private var activeAutoSwitchRun: AutoSwitchRun?

    private func runAutoSwitch(_ target: AutoSwitchTarget = .initialFirstChapter) async throws -> Alternative? {
        cancelActiveAutoSwitchRun()
        let run = AutoSwitchRun(target: target)
        activeAutoSwitchRun = run
        defer { if activeAutoSwitchRun === run { activeAutoSwitchRun = nil } }
        let search = try await feature.searchSession(forQuery: book.name)
        guard !closed, !suspended else { throw CancellationError() }
        search.setConsumerActive(true, owner: run)
        run.search = search
        let maxConcurrency = max(1, feature.preferences.autoSwitchConcurrency)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                run.completion = continuation
                var candidates: [NovelBook] = []
                var seen = Set<String>()
                var nextCandidate = 0
                var inFlight = 0
                var pendingCandidateChecks = 0
                var settled = false
                @MainActor func enqueue(_ books: [NovelBook]) {
                    for candidate in books where candidate.installationId != self.book.installationId {
                        let key = candidate.installationId + "\n" + candidate.bookUrl
                        guard seen.insert(key).inserted,
                              let source = self.feature.sources.first(where: { $0.id == candidate.installationId }),
                              source.isSearchable, self.feature.acceptsForSearch(source) else { continue }
                        candidates.append(candidate)
                    }
                }
                @MainActor func settle(_ result: Alternative?) {
                    guard !settled, !run.settled, self.activeAutoSwitchRun === run else { return }
                    settled = true
                    run.settled = true
                    for obs in run.observations { obs.cancel() }
                    run.observations.removeAll()
                    search.detach(run)
                    run.completion = nil
                    continuation.resume(returning: result)
                }
                @MainActor func launchAvailable() {
                    while !settled, !run.settled, self.activeAutoSwitchRun === run,
                          inFlight < maxConcurrency, nextCandidate < candidates.count {
                        let candidate = candidates[nextCandidate]
                        nextCandidate += 1
                        inFlight += 1
                        let taskID = UUID()
                        let task = Task { @MainActor in
                            let match = await self.probeAlternative(candidate, target: target)
                            inFlight -= 1
                            if !settled, !run.settled, self.activeAutoSwitchRun === run,
                               let match, self.feature.acceptsForSearch(match.source) {
                                settle(match)
                            } else if !settled, !run.settled, self.activeAutoSwitchRun === run {
                                launchAvailable()
                                if search.isWaveExhausted && pendingCandidateChecks == 0 && inFlight == 0 && nextCandidate >= candidates.count { settle(nil) }
                            }
                            self.drainingPrefetches[taskID] = nil
                        }
                        self.drainingPrefetches[taskID] = task
                    }
                    if !settled, search.isWaveExhausted && pendingCandidateChecks == 0 && inFlight == 0 && nextCandidate >= candidates.count { settle(nil) }
                }
                let cardsObservation = search.$cards
                    .removeDuplicates()
                    .receive(on: RunLoop.main)
                    .sink { cards in
                        MainActor.assumeIsolated {
                            guard !settled, !run.settled, self.activeAutoSwitchRun === run else { return }
                            if cards.isEmpty {
                                launchAvailable()
                                return
                            }
                            pendingCandidateChecks += 1
                            Task { @MainActor in
                                defer {
                                    pendingCandidateChecks -= 1
                                    launchAvailable()
                                }
                                guard !settled, !run.settled, self.activeAutoSwitchRun === run else { return }
                                do { enqueue(try await search.candidates(from: cards, for: self.book)) }
                                catch { DebugRuntime.logError(.novel, sub: "reader", event: "candidate.search.failed", error: error) }
                            }
                        }
                    }
                let progressObservation = Publishers.Merge(
                    search.$states.dropFirst().map { _ in () },
                    search.$loading.dropFirst().map { _ in () }
                )
                    .receive(on: RunLoop.main)
                    .sink { _ in
                        MainActor.assumeIsolated {
                            guard !settled, !run.settled, self.activeAutoSwitchRun === run else { return }
                            launchAvailable()
                        }
                    }
                run.observations = [cardsObservation, progressObservation]
            }
        } onCancel: {
            Task { @MainActor [weak self, weak run] in
                guard let self, let run, self.activeAutoSwitchRun === run else { return }
                self.cancelActiveAutoSwitchRun()
            }
        }
    }

    @MainActor private func cancelActiveAutoSwitchRun() {
        guard let run = activeAutoSwitchRun else { return }
        run.settled = true
        feature.web.setActive(false, owner: run.webOwner)
        for obs in run.observations { obs.cancel() }
        run.observations.removeAll()
        run.search?.detach(run); run.search = nil
        run.completion?.resume(returning: nil)
        run.completion = nil
        activeAutoSwitchRun = nil
        wakeSettlementWaiters()
    }

    private func probeAlternative(_ candidate: NovelBook, target: AutoSwitchTarget) async -> Alternative? {
        guard let source = feature.sources.first(where: { $0.id == candidate.installationId }),
              source.isSearchable, self.feature.acceptsForSearch(source) else { return nil }
        let owner = UUID()
        feature.web.setActive(true, owner: owner, installationIDs: [source.id], allowInteractive: false)
        defer { feature.web.setActive(false, owner: owner) }
        do {
            return try await NovelWebBroker.$currentOwner.withValue(owner) {
            var enriched = candidate.withoutTransientTocHTML()
            if source.actions.contains("bookInfo") { enriched = try await self.feature.sourcesClient.detail(candidate, source: source) }
            guard self.feature.acceptsForSearch(source) else { return nil }
            let matches = try await self.feature.rules.sourceCandidatesBatch([enriched], for: self.book)
            guard matches.candidates.contains(where: { $0.sameBook && !$0.needsConfirmation }) else { return nil }
            enriched.id = self.book.id
            let catalog = try await self.feature.sourcesClient.chapters(enriched, source: source)
            guard !catalog.chapters.isEmpty else { throw NovelError.noChapter }
            let index: Int
            switch target {
            case .initialFirstChapter: index = 0
            case .historyCurrentChapter(let anchor), .nextChapter(_, let anchor):
                guard let matched = try await self.feature.rules.match(catalog.chapters, anchor: anchor) else { return nil }
                index = matched
            }
            guard catalog.chapters.indices.contains(index) else { return nil }
            let chapter = catalog.chapters[index]
            let response = try await self.feature.sourcesClient.content(catalog.book, source: source, chapter: chapter,
                nextChapterURL: catalog.chapters.indices.contains(index + 1) ? catalog.chapters[index + 1].chapterUrl : nil)
            guard response.content.hasValidContent else { throw NovelError.emptyContent }
            guard self.feature.acceptsForSearch(source) else { return nil }
            var targetBook = catalog.book
            targetBook.id = self.book.id
            if response.chapter.variable != .null { targetBook.variable = response.chapter.variable }
            let input = self.processingInput
            let transformedContent = try await self.feature.rules.transform(response.content, book: targetBook, source: source,
                rules: input.rules, conversion: input.conversion)
            guard input == self.processingInput, self.feature.acceptsForSearch(source) else { return nil }
            let item = NovelStreamChapter(index: index, chapter: response.chapter, content: transformedContent,
                rawContent: response.content, appliedInput: input, source: source, bookUrl: targetBook.bookUrl)
            return .init(book: targetBook, source: source, chapters: catalog.chapters, index: index, item: item)
            }
        } catch {
            if !NovelError.isCancelled(error) {
                DebugRuntime.logError(.novel, sub: "reader", event: "candidate.failed", error: error)
            }
            return nil
        }
    }

    private func open(_ candidate: NovelBook, hasHistory: inout Bool) async throws {
        let source = try feature.source(for: candidate)
        activeLoadingSource = source
        let catalog = try await fetchCatalog(candidate, source: source)
        try await adopt(catalog, source: source, hasHistory: &hasHistory)
    }
    private func fetchCatalog(_ candidate: NovelBook, source: NovelSource) async throws -> NovelCatalog {
        var enriched = candidate.withoutTransientTocHTML()
        if source.actions.contains("bookInfo") { enriched = try await feature.sourcesClient.detail(candidate, source: source) }
        try check(source: source)
        let catalog = try await feature.sourcesClient.chapters(enriched, source: source)
        try check(source: source)
        guard !catalog.chapters.isEmpty else { throw NovelError.noChapter }
        return catalog
    }
    private func adopt(_ catalog: NovelCatalog, source: NovelSource, hasHistory: inout Bool) async throws {
        try check(source: source)
        let identity = try await feature.rules.identity(catalog.book)
        try check(source: source)
        let existing = NovelLibrary.find(in: feature.local.entries, book: catalog.book, identity: identity)
        var target = catalog.book
        if let existing {
            hasHistory = hasHistory || existing.anchor != nil
            target.id = existing.id
            if target.variable == .null { target.variable = existing.book.variable }
        }
        else if UUID(uuidString: target.id) == nil { target.id = UUID().uuidString.lowercased() }
        restoredAnchor = existing?.anchor
        guard let restored = existing?.anchor else {
            try await showIntro(target, source: source, chapters: catalog.chapters, identity: identity)
            return
        }
        let matched = try await feature.rules.match(catalog.chapters, anchor: restored)
        try check(source: source)
        guard let matched else {
            try await showIntro(target, source: source, chapters: catalog.chapters, identity: identity)
            anchor = restored; sourceSelection = (target, catalog.chapters, source)
            return
        }
        try await load(matched, book: target, identity: identity, source: source, chapters: catalog.chapters, restore: restored)
    }
    private func showIntro(_ target: NovelBook, source: NovelSource, chapters: [NovelChapter], identity: String,
                           prefetchedFirst: NovelStreamChapter? = nil) async throws {
        automatic = false
        try await finishPositionSave()
        try check(source: source)
        let sourceChanged = cachedSourceKey?.id != source.id || cachedSourceKey?.revision != source.revision || book.bookUrl != target.bookUrl
        if sourceChanged {
            stopAllPrefetches(cancelTasks: true, clearCache: true)
            cachedSourceKey = (source.id, source.revision)
        }
        initialLoad = nil; initialLoadFailed = false; original = nil; content = nil; contentID = nil; chapterIndex = -1
        introNoAvailableSource = false; nextChapterNoSourceIndex = nil; pendingAutoSwitchedNext = nil
        activeSource = source; bookIdentity = identity; book = target; self.chapters = chapters
        placement = .start; anchor = nil; lastDisplayedAnchor = nil
        var nextStream = [introStreamChapter(source: source)]
        if chapters.indices.contains(0) {
            if let prefetchedFirst, prefetchedFirst.chapter?.chapterUrl == chapters[0].chapterUrl {
                cachedChapters[0] = prefetchedFirst
                nextStream.append(prefetchedFirst)
            } else if let cachedFirst = validCachedChapter(at: 0, source: source), cachedFirst.chapter?.chapterUrl == chapters[0].chapterUrl {
                nextStream.append(cachedFirst)
            } else {
                let owner = UUID()
                prefetchOwners[0] = owner
                feature.web.setActive(true, owner: owner, installationIDs: [source.id], allowInteractive: false)
                defer {
                    feature.web.setActive(false, owner: owner)
                    if prefetchOwners[0] == owner { prefetchOwners[0] = nil }
                }
                let response = try await NovelWebBroker.$currentOwner.withValue(owner) {
                    try await feature.sourcesClient.content(target, source: source, chapter: chapters[0],
                        nextChapterURL: chapters.indices.contains(1) ? chapters[1].chapterUrl : nil)
                }
                guard response.content.hasValidContent else { throw NovelError.emptyContent }
                var enriched = target
                if response.chapter.variable != .null { enriched.variable = response.chapter.variable }
                let input = processingInput
                let transformed = try await feature.rules.transform(response.content, book: enriched, source: source,
                    rules: input.rules, conversion: input.conversion)
                let item = NovelStreamChapter(index: 0, chapter: response.chapter, content: transformed,
                    rawContent: response.content, appliedInput: input, source: source, bookUrl: enriched.bookUrl)
                cachedChapters[0] = item
                nextStream.append(item)
                if self.chapters.indices.contains(0) { self.chapters[0] = response.chapter }
                book = enriched
            }
        }
        streamChapters = nextStream
        #if os(iOS)
        retainImagesForStream()
        #endif
    }
    public func hasPrefetchFailed(for index: Int) -> Bool {
        prefetchFailures.contains(index)
    }
    public func reportPrefetchFailure(for index: Int, force: Bool = false) {
        guard force || reportedPrefetchFailureIndices.insert(index).inserted,
              let failure = prefetchFailureErrors[index] else { return }
        if force { reportedPrefetchFailureIndices.insert(index) }
        error = NovelError.describe(failure)
    }
    public func cachedChapter(at index: Int) -> NovelStreamChapter? {
        guard let source = activeSource, feature.accepts(source) else { return nil }
        return validCachedChapter(at: index, source: source)
    }
    @discardableResult
    public func preloadChapter(_ index: Int) -> Task<NovelStreamChapter, Error>? {
        guard !closed, !suspended, prefetchAdmissionOpen,
              chapters.indices.contains(index),
              let source = activeSource, feature.accepts(source) else { return nil }
        if cachedSourceKey?.id != source.id || cachedSourceKey?.revision != source.revision {
            stopAllPrefetches(cancelTasks: true, clearCache: true)
            cachedSourceKey = (source.id, source.revision)
        }
        if let cached = validCachedChapter(at: index, source: source),
           cached.chapter?.chapterUrl == chapters[index].chapterUrl {
            mountStreamChapterIfEligible(cached)
            return nil
        }
        if let existing = prefetchTasks[index] { return existing }
        if prefetchFailures.contains(index) { return nil }
        let chapter = chapters[index]
        let nextChapterURL = chapters.indices.contains(index + 1) ? chapters[index + 1].chapterUrl : nil
        let targetBook = book
        let ownerID = UUID()
        let drainID = UUID()
        prefetchOwners[index] = ownerID
        prefetchingIndices.insert(index)
        feature.web.setActive(true, owner: ownerID, installationIDs: [source.id], allowInteractive: false)
        let web = feature.web
        let task = Task<NovelStreamChapter, Error> { @MainActor [weak self, web] in
            defer {
                web.setActive(false, owner: ownerID)
                if let self {
                    if self.prefetchOwners[index] == ownerID { self.prefetchOwners[index] = nil }
                    self.prefetchingIndices.remove(index)
                }
            }
            guard let self else { throw CancellationError() }
            do {
                return try await NovelWebBroker.$currentOwner.withValue(ownerID) {
                    try self.checkPrefetch(source: source, index: index, expectedUrl: chapter.chapterUrl)
                    let response = try await self.feature.sourcesClient.content(targetBook, source: source, chapter: chapter,
                                                                                nextChapterURL: nextChapterURL)
                    guard response.content.hasValidContent else { throw NovelError.emptyContent }
                    try self.checkPrefetch(source: source, index: index, expectedUrl: chapter.chapterUrl)
                    var enrichedBook = targetBook
                    if response.chapter.variable != .null { enrichedBook.variable = response.chapter.variable }
                    let transformed = try await self.transformLatestForPrefetch(response.content, book: enrichedBook, source: source,
                                                                                index: index, expectedUrl: chapter.chapterUrl)
                    try self.checkPrefetch(source: source, index: index, expectedUrl: chapter.chapterUrl)
                    let item = NovelStreamChapter(index: index, chapter: response.chapter, content: transformed.content,
                                                  rawContent: response.content, appliedInput: transformed.input, source: source, bookUrl: enrichedBook.bookUrl)
                    if self.chapters.indices.contains(index), self.chapters[index].chapterUrl == chapter.chapterUrl {
                        self.chapters[index] = response.chapter
                    }
                    self.cachedChapters[index] = item
                    self.prefetchFailures.remove(index)
                    self.prefetchFailureErrors[index] = nil
                    self.reportedPrefetchFailureIndices.remove(index)
                    if self.nextChapterNoSourceIndex == index { self.nextChapterNoSourceIndex = nil }
                    self.mountStreamChapterIfEligible(item)
                    DebugRuntime.log(.novel, sub: "reader", event: "prefetch.ready", level: .debug, data: .object([
                        "index": .int(index),
                        "title": .string(response.chapter.name)
                    ]))
                    return item
                }
            } catch {
                if !self.closed, !NovelError.isCancelled(error), !(error is SourceInvalidationError) {
                    self.prefetchFailures.insert(index)
                    self.prefetchFailureErrors[index] = error
                    if Self.isSwitchableSourceFailure(error), self.feature.preferences.autoSwitchSource {
                        self.error = nil
                    }
                    DebugRuntime.logError(.novel, sub: "reader", event: "prefetch.failed", error: error, data: .object([
                        "index": .int(index)
                    ]), level: .warn)
                }
                throw error
            }
        }
        prefetchTasks[index] = task
        let drain = Task { @MainActor [weak self] in
            _ = await task.result
            guard let self else { return }
            if self.prefetchTasks[index] == task { self.prefetchTasks[index] = nil }
            self.drainingPrefetches[drainID] = nil
        }
        drainingPrefetches[drainID] = drain
        return task
    }
    @discardableResult
    public func commitChapter(_ index: Int, placement: ChapterPlacement = .start, continuingAutomatic: Bool = false) -> Bool {
        guard !closed else { return false }
        if index == -1 {
            guard let source = activeSource else { return false }
            automatic = false
            savePosition()
            initialLoad = nil; original = nil; content = nil; contentID = nil; chapterIndex = -1
            self.placement = .start; anchor = nil; lastDisplayedAnchor = nil
            mountIntroInStream(source: source)
            #if os(iOS)
            retainImagesForStream()
            #endif
            return true
        }
        guard chapters.indices.contains(index) || pendingAutoSwitchedNext?.item.index == index else { return false }
        if pendingAutoSwitchedNext?.item.index == index {
            activateStreamChapter(index)
            self.placement = placement
            return chapterIndex >= 0
        }
        prefetchFailures.remove(index)
        let chapter = chapters[index]
        if let source = activeSource, feature.accepts(source),
           acceptedPurchase(for: book, source: source)?.matches(chapterUrl: chapter.chapterUrl) != true,
           let item = validCachedChapter(at: index, source: source),
           let itemContent = item.content,
           let itemChapter = item.chapter,
           itemChapter.chapterUrl == chapter.chapterUrl {
            savePosition()
            initialLoad = nil; initialLoadFailed = false
            if itemChapter.variable != .null { book.variable = itemChapter.variable }
            chapterIndex = index
            activeSource = item.source
            original = item.rawContent
            content = itemContent
            contentID = item.contentID
            appliedInput = item.appliedInput
            let resolved = NovelAnchor(chapterUrl: itemChapter.chapterUrl, chapterTitle: itemChapter.name, chapterIndex: index,
                                       blockIndex: 0, ratio: placement == .end ? 1 : 0, inTitleZone: placement == .start)
            self.placement = placement
            anchor = resolved
            lastDisplayedAnchor = nil
            positionDirty = false
            automatic = continuingAutomatic ? automatic : false
            syncStreamAround(index: index, activeItem: item)
            ensureAdjacentPreloaded(for: index, direction: 1)
            return true
        }
        if let inFlight = prefetchTasks[index], let identity = bookIdentity {
            initialLoad = nil
            run(kind: .chapter, chapterURL: chapter.chapterUrl, resumeAutomatic: continuingAutomatic) { session in
                let source = try session.feature.source(for: session.book)
                session.activeLoadingSource = source
                if let paid = session.acceptedPurchase(for: session.book, source: source),
                   paid.matches(chapterUrl: chapter.chapterUrl) {
                    try await session.refreshPurchasedChapter(paid, restore: NovelAnchor(
                        chapterUrl: chapter.chapterUrl, chapterTitle: chapter.name, chapterIndex: index,
                        blockIndex: placement == .end ? -1 : 0, ratio: placement == .end ? 1 : 0, inTitleZone: placement == .start))
                    session.placement = placement
                    return
                }
                if case .success(let item) = await inFlight.result,
                   item.source.id == source.id, item.source.revision == source.revision,
                   item.appliedInput == session.processingInput,
                   let itemContent = item.content, let itemChapter = item.chapter,
                   itemChapter.chapterUrl == chapter.chapterUrl {
                    try await session.finishPositionSave()
                    try session.check(source: source)
                    var target = session.book
                    if itemChapter.variable != .null { target.variable = itemChapter.variable }
                    session.bookIdentity = identity
                    session.book = target
                    session.chapterIndex = index
                    session.activeSource = item.source
                    session.original = item.rawContent
                    session.content = itemContent
                    session.contentID = item.contentID
                    session.appliedInput = item.appliedInput
                    let resolved = NovelAnchor(chapterUrl: itemChapter.chapterUrl, chapterTitle: itemChapter.name, chapterIndex: index,
                                               blockIndex: 0, ratio: placement == .end ? 1 : 0, inTitleZone: placement == .start)
                    session.placement = placement
                    session.anchor = resolved
                    session.lastDisplayedAnchor = nil
                    session.positionDirty = false
                    session.initialLoad = nil
                    session.initialLoadFailed = false
                    session.syncStreamAround(index: index, activeItem: item)
                    session.ensureAdjacentPreloaded(for: index, direction: 1)
                    return
                }
                try session.check(source: source)
                let fallbackAnchor = NovelAnchor(chapterUrl: chapter.chapterUrl, chapterTitle: chapter.name, chapterIndex: index,
                                                 blockIndex: placement == .end ? -1 : 0, ratio: placement == .end ? 1 : 0,
                                                 inTitleZone: placement == .start)
                try await session.load(index, book: session.book, identity: identity, source: source,
                                       chapters: session.chapters, restore: fallbackAnchor)
                session.placement = placement
            }
            return true
        }
        jump(index, placement: placement, continuingAutomatic: continuingAutomatic)
        return true
    }
    public func loadNextChapterForBottom(after index: Int) {
        let nextIndex = index + 1
        guard !closed, !suspended, chapters.indices.contains(nextIndex), !isAutoSwitchingNextChapter,
              nextChapterNoSourceIndex != nextIndex else { return }
        guard prefetchFailures.contains(nextIndex), feature.preferences.autoSwitchSource else { return }
        let next = chapters[nextIndex]
        let nextAnchor = NovelAnchor(chapterUrl: next.chapterUrl, chapterTitle: next.name, chapterIndex: nextIndex)
        error = nil
        isAutoSwitchingNextChapter = true
        nextChapterNoSourceIndex = nil
        bottomAutoSwitchTask = Task { [weak self] in
            guard let self else { return }
            defer {
                isAutoSwitchingNextChapter = false
                bottomAutoSwitchTask = nil
                wakeSettlementWaiters()
            }
            do {
                let match = try await runAutoSwitch(.nextChapter(index: nextIndex, anchor: nextAnchor))
                guard !Task.isCancelled, !closed, !suspended else { return }
                guard let match else {
                    nextChapterNoSourceIndex = nextIndex
                    prefetchFailures.insert(nextIndex)
                    return
                }
                let logicalItem = NovelStreamChapter(index: nextIndex, chapter: match.item.chapter, content: match.item.content,
                    rawContent: match.item.rawContent, appliedInput: match.item.appliedInput, source: match.source, bookUrl: match.book.bookUrl,
                    contentID: match.item.contentID)
                pendingAutoSwitchedNext = PendingAutoSwitchedNext(item: logicalItem, book: match.book,
                    chapters: match.chapters, matchedIndex: match.index)
                cachedChapters[nextIndex] = logicalItem
                var items = streamChapters.filter { $0.index != nextIndex }
                items.append(logicalItem)
                items.sort { $0.index < $1.index }
                streamChapters = items
                #if os(iOS)
                retainImagesForStream()
                #endif
            } catch {
                if !NovelError.isCancelled(error), !closed {
                    nextChapterNoSourceIndex = nextIndex
                    prefetchFailures.insert(nextIndex)
                }
            }
        }
    }

    public func ensureAdjacentPreloaded(for index: Int, direction: Int) {
        guard !closed, !suspended, prefetchAdmissionOpen,
              let source = activeSource, feature.accepts(source) else { return }
        if direction == 0 {
            ensureAdjacentPreloaded(for: index, direction: 1)
            ensureAdjacentPreloaded(for: index, direction: -1)
            return
        }
        let target = index + direction
        if target == -1 {
            mountIntroInStream(source: source)
            return
        }
        guard chapters.indices.contains(target) else { return }
        preloadChapter(target)
    }
    public func activateStreamChapter(_ index: Int, initialAnchor: NovelAnchor? = nil) {
        guard !closed, index != chapterIndex else { return }
        if index == -1 {
            savePosition()
            chapterIndex = -1
            content = nil
            contentID = nil
            original = nil
            anchor = nil
            lastDisplayedAnchor = nil
            return
        }
        guard let item = streamChapters.first(where: { $0.index == index }) ?? cachedChapters[index],
              let itemContent = item.content,
              let itemChapter = item.chapter else { return }
        if let pending = pendingAutoSwitchedNext, pending.item.index == index {
            savePosition()
            book = pending.book
            chapters = pending.chapters
            activeSource = pending.item.source
            chapterIndex = pending.matchedIndex
            let committedItem = NovelStreamChapter(index: pending.matchedIndex, chapter: itemChapter, content: itemContent,
                rawContent: item.rawContent, appliedInput: item.appliedInput, source: item.source, bookUrl: pending.book.bookUrl,
                contentID: item.contentID)
            cachedChapters[pending.matchedIndex] = committedItem
            pendingAutoSwitchedNext = nil
            nextChapterNoSourceIndex = nil
            let resolved = NovelAnchor(chapterUrl: itemChapter.chapterUrl, chapterTitle: itemChapter.name,
                chapterIndex: pending.matchedIndex, blockIndex: 0, ratio: 0, inTitleZone: true)
            streamChapters = [committedItem]
            #if os(iOS)
            retainImagesForStream()
            #endif
            content = itemContent
            contentID = committedItem.contentID
            original = item.rawContent
            appliedInput = item.appliedInput
            anchor = resolved
            lastDisplayedAnchor = nil
            display(resolved)
            ensureAdjacentPreloaded(for: pending.matchedIndex, direction: 1)
            return
        }
        savePosition()
        chapterIndex = index
        content = itemContent
        contentID = item.contentID
        original = item.rawContent
        appliedInput = item.appliedInput
        activeSource = item.source
        let resolved = initialAnchor ?? NovelAnchor(chapterUrl: itemChapter.chapterUrl, chapterTitle: itemChapter.name,
                                                    chapterIndex: index, blockIndex: 0, ratio: 0, inTitleZone: true)
        anchor = resolved
        lastDisplayedAnchor = nil
        display(resolved)
        ensureAdjacentPreloaded(for: index, direction: 1)
    }
    public func pruneStreamWindow(around index: Int) {
        let lower = index <= 0 ? -1 : max(0, index - 1)
        let upper = max(0, index) + 2
        let pruned = streamChapters.filter { $0.index == index || (lower...upper).contains($0.index) || $0.index == pendingAutoSwitchedNext?.item.index }
        if pruned != streamChapters {
            streamChapters = pruned
        }
        let cacheLower = max(0, index - 2)
        let cacheUpper = max(0, index) + 3
        cachedChapters = cachedChapters.filter { key, _ in key == index || (cacheLower...cacheUpper).contains(key) }
        #if os(iOS)
        retainImagesForStream()
        #endif
    }
    private func introStreamChapter(source: NovelSource) -> NovelStreamChapter {
        NovelStreamChapter(index: -1, chapter: nil, content: nil, rawContent: nil, appliedInput: nil, source: source, bookUrl: book.bookUrl)
    }
    private func validCachedChapter(at index: Int, source: NovelSource) -> NovelStreamChapter? {
        guard let item = cachedChapters[index],
              item.source.id == source.id,
              item.source.revision == source.revision,
              item.appliedInput == processingInput else { return nil }
        return item
    }
    private func mountIntroInStream(source: NovelSource) {
        let introItem = introStreamChapter(source: source)
        if let existingIdx = streamChapters.firstIndex(where: { $0.index == -1 }) {
            if streamChapters[existingIdx] != introItem {
                var next = streamChapters
                next[existingIdx] = introItem
                streamChapters = next
            }
            return
        }
        var next = streamChapters
        next.insert(introItem, at: 0)
        next.sort { $0.index < $1.index }
        streamChapters = next
    }
    private func mountStreamChapterIfEligible(_ item: NovelStreamChapter) {
        if let existingIdx = streamChapters.firstIndex(where: { $0.index == item.index }) {
            if streamChapters[existingIdx] != item {
                var next = streamChapters
                next[existingIdx] = item
                streamChapters = next
                #if os(iOS)
                retainImagesForStream()
                #endif
            }
            return
        }
        let minIdx = streamChapters.map(\.index).min()
        let maxIdx = streamChapters.map(\.index).max()
        let eligible: Bool
        if chapterIndex == -1 && item.index == 0 {
            eligible = true
        } else if let minIdx, let maxIdx, item.index == maxIdx + 1 || item.index == minIdx - 1 {
            eligible = true
        } else if abs(item.index - chapterIndex) <= 1 {
            eligible = true
        } else {
            eligible = false
        }
        guard eligible else { return }
        var next = streamChapters
        next.append(item)
        next.sort { $0.index < $1.index }
        streamChapters = next
        #if os(iOS)
        retainImagesForStream()
        #endif
    }
    private func syncStreamAround(index: Int, activeItem: NovelStreamChapter) {
        var byIndex: [Int: NovelStreamChapter] = [:]
        for existing in streamChapters where (existing.source.id == activeItem.source.id && existing.source.revision == activeItem.source.revision) || existing.index == pendingAutoSwitchedNext?.item.index {
            if existing.index == -1 || existing.appliedInput == processingInput {
                byIndex[existing.index] = existing
            }
        }
        byIndex[index] = activeItem
        if index == 0 {
            byIndex[-1] = introStreamChapter(source: activeItem.source)
        }
        if index > 0, let prev = validCachedChapter(at: index - 1, source: activeItem.source) {
            byIndex[index - 1] = prev
        }
        if let next = validCachedChapter(at: index + 1, source: activeItem.source) {
            byIndex[index + 1] = next
        }
        // Keep only the contiguous run containing `index` so scrolling never skips chapters.
        var contiguous: [NovelStreamChapter] = [activeItem]
        var cursor = index - 1
        while let prev = byIndex[cursor] {
            contiguous.insert(prev, at: 0)
            cursor -= 1
        }
        cursor = index + 1
        while let next = byIndex[cursor] {
            contiguous.append(next)
            cursor += 1
        }
        streamChapters = contiguous
        pruneStreamWindow(around: index)
    }
    private func checkPrefetch(source: NovelSource, index: Int, expectedUrl: String) throws {
        try Task.checkCancellation()
        guard !closed, !suspended, prefetchAdmissionOpen,
              activeSource?.id == source.id, activeSource?.revision == source.revision,
              chapters.indices.contains(index), chapters[index].chapterUrl == expectedUrl else {
            throw CancellationError()
        }
        guard feature.accepts(source) else { throw SourceInvalidationError.invalidated }
    }
    private func transformLatestForPrefetch(_ raw: NovelContent, book: NovelBook, source: NovelSource,
                                            index: Int, expectedUrl: String) async throws -> (content: NovelContent, input: ProcessingInput) {
        while true {
            try checkPrefetch(source: source, index: index, expectedUrl: expectedUrl)
            let input = processingInput
            do {
                let content = try await feature.rules.transform(raw, book: book, source: source, rules: input.rules, conversion: input.conversion)
                try checkPrefetch(source: source, index: index, expectedUrl: expectedUrl)
                if input == processingInput { return (content, input) }
            } catch {
                try checkPrefetch(source: source, index: index, expectedUrl: expectedUrl)
                if input == processingInput { throw error }
            }
        }
    }
    private func releaseAllPrefetchOwners() {
        for owner in prefetchOwners.values {
            feature.web.setActive(false, owner: owner)
        }
        prefetchOwners.removeAll()
    }
    private func stopAllPrefetches(cancelTasks: Bool, clearCache: Bool) {
        if cancelTasks {
            for task in prefetchTasks.values { task.cancel() }
        }
        releaseAllPrefetchOwners()
        prefetchingIndices.removeAll()
        if clearCache {
            cachedChapters.removeAll()
            prefetchFailures.removeAll()
        }
    }
    public func jump(_ index: Int, ratio: Double = 0, placement: ChapterPlacement = .start, continuingAutomatic: Bool = false) {
        cancelActiveAutoSwitchRun()
        introNoAvailableSource = false
        nextChapterNoSourceIndex = nil
        pendingAutoSwitchedNext = nil
        bottomAutoSwitchTask?.cancel(); bottomAutoSwitchTask = nil
        isAutoSwitchingNextChapter = false
        DebugRuntime.log(.novel, sub: "reader", event: "chapter.jump", level: .debug, data: .object([
            "book": .string(book.name),
            "index": .int(index),
            "ratio": .number(ratio)
        ]))
        guard let identity = bookIdentity else { return }
        if index == -1, let source = activeSource {
            run(kind: .chapter, chapterURL: "") { session in
                try await session.showIntro(session.book, source: source, chapters: session.chapters, identity: identity)
            }
            return
        }
        guard chapters.indices.contains(index) else { return }
        initialLoad = nil
        run(kind: .chapter, chapterURL: chapters[index].chapterUrl, resumeAutomatic: continuingAutomatic) { session in
            let chapter = session.chapters[index]
            let anchor = NovelAnchor(chapterUrl: chapter.chapterUrl, chapterTitle: chapter.name, chapterIndex: index,
                                     blockIndex: ratio == 0 ? 0 : -1, ratio: ratio, inTitleZone: ratio == 0)
            let source = try session.feature.source(for: session.book)
            session.activeLoadingSource = source
            var target = session.book, targetIdentity = identity
            if let paid = session.acceptedPurchase(for: target, source: source) {
                if paid.matches(chapterUrl: chapter.chapterUrl) {
                    try await session.refreshPurchasedChapter(paid, restore: anchor)
                    session.placement = placement
                    return
                }
                target = paid.book
                targetIdentity = try await session.feature.rules.identity(target)
                try session.check(source: source)
            }
            try await session.load(index, book: target, identity: targetIdentity, source: source,
                                   chapters: session.chapters, restore: anchor)
            session.placement = placement
        }
    }
    private func load(_ index: Int, book readingBook: NovelBook, identity: String, source: NovelSource,
                      chapters: [NovelChapter], restore: NovelAnchor?, prefetched: NovelStreamChapter? = nil) async throws {
        guard chapters.indices.contains(index) else { throw NovelError.noChapter }
        let chapter = chapters[index]
        let raw: NovelContent
        let resolvedChapter: NovelChapter
        let processed: NovelContent
        let input: ProcessingInput?
        let prefetchedContentID: UUID?
        var updated = chapters, target = readingBook
        if let prefetched,
           let prefetchedContent = prefetched.content,
           let prefetchedRaw = prefetched.rawContent,
           let prefetchedChapter = prefetched.chapter,
           prefetched.source.id == source.id,
           prefetched.source.revision == source.revision,
           prefetchedChapter.chapterUrl == chapter.chapterUrl {
            raw = prefetchedRaw
            resolvedChapter = prefetchedChapter
            updated[index] = resolvedChapter
            if resolvedChapter.variable != .null { target.variable = resolvedChapter.variable }
            if prefetched.appliedInput == processingInput {
                processed = prefetchedContent
                input = prefetched.appliedInput
                prefetchedContentID = prefetched.contentID
            } else {
                let result = try await transformLatest(raw, book: target, source: source)
                processed = result.content
                input = result.input
                prefetchedContentID = nil
            }
        } else {
            let response = try await feature.sourcesClient.content(readingBook, source: source, chapter: chapter,
                nextChapterURL: chapters.indices.contains(index + 1) ? chapters[index + 1].chapterUrl : nil)
            raw = response.content
            guard raw.hasValidContent else { throw NovelError.emptyContent }
            try check(source: source)
            resolvedChapter = response.chapter
            updated[index] = resolvedChapter
            if response.chapter.variable != .null { target.variable = response.chapter.variable }
            if var paid = acceptedPurchase(for: target, source: source) {
                paid.book = target
                if paid.matches(chapterUrl: chapter.chapterUrl) { paid.chapter = response.chapter }
                else if response.chapter.variable != .null { paid.chapter.variable = response.chapter.variable }
                paidContext = paid
            }
            let result = try await transformLatest(raw, book: target, source: source)
            processed = result.content
            input = result.input
            prefetchedContentID = nil
        }
        try await finishPositionSave()
        try check(source: source)
        let sameChapter = anchor?.chapterUrl == chapter.chapterUrl || anchor?.chapterUrl == resolvedChapter.chapterUrl
        let previous = activeSource?.id == source.id && sameChapter ? content : nil
        if let paid = acceptedPurchase(for: target, source: source),
           paid.matches(chapterUrl: resolvedChapter.chapterUrl) || paid.matches(chapterUrl: chapter.chapterUrl),
           input != nil {
            paidContext = nil
            DebugRuntime.log(.novel, sub: "reader", event: "purchase.state", level: .info, data: .object([
                "phase": .string("refresh_done"),
                "sourceId": .string(source.id),
                "chapterUrl": .string(resolvedChapter.chapterUrl)
            ]))
        }
        let sourceChanged = cachedSourceKey?.id != source.id || cachedSourceKey?.revision != source.revision || book.bookUrl != target.bookUrl
        if sourceChanged {
            stopAllPrefetches(cancelTasks: true, clearCache: true)
            cachedSourceKey = (source.id, source.revision)
        }
        bookIdentity = identity; book = target
        self.chapters = updated; chapterIndex = index
        activeSource = source; original = raw; content = processed
        appliedInput = input
        let loadedItem = NovelStreamChapter(index: index, chapter: resolvedChapter, content: processed,
                                            rawContent: raw, appliedInput: input, source: source, bookUrl: target.bookUrl,
                                            contentID: prefetchedContentID)
        contentID = loadedItem.contentID
        cachedChapters[index] = loadedItem
        prefetchFailures.remove(index)
        if nextChapterNoSourceIndex == index { nextChapterNoSourceIndex = nil }
        introNoAvailableSource = false
        syncStreamAround(index: index, activeItem: loadedItem)
        var resolved = restore ?? .init(chapterUrl: resolvedChapter.chapterUrl, chapterTitle: resolvedChapter.name, chapterIndex: index)
        // A shortened catalog must finish restoring against the actual chapter.
        if resolved.chapterUrl != chapter.chapterUrl && resolved.chapterUrl != resolvedChapter.chapterUrl {
            resolved.blockIndex = -1; resolved.utf16Offset = 0
        }
        let resolution = NovelAnchorResolver.resolveWithStrategy(resolved, previous: previous, next: processed)
        resolved = resolution?.anchor ?? resolved
        resolved.chapterUrl = resolvedChapter.chapterUrl; resolved.chapterTitle = resolvedChapter.name; resolved.chapterIndex = index
        DebugRuntime.log(.novel, sub: "reader", event: "anchor.resolve", level: .debug, data: .object([
            "context": .string("load"),
            "strategy": .string(resolution?.strategy ?? "none"),
            "chapterIndex": .int(index),
            "blockIndex": .int(resolved.blockIndex),
            "utf16Offset": .int(resolved.utf16Offset),
            "ratio": .number(resolved.ratio)
        ]))
        placement = .start; anchor = resolved; lastDisplayedAnchor = nil; positionDirty = false
        initialLoad = nil; initialLoadFailed = false
        ensureAdjacentPreloaded(for: index, direction: 1)
    }
    public func display(_ value: NovelAnchor) {
        guard !closed, let content, chapters.indices.contains(chapterIndex),
              lastDisplayedAnchor != nil || content.blocks.contains(where: { $0.type == "image" || !($0.text ?? "").isEmpty }),
              value.chapterUrl == chapters[chapterIndex].chapterUrl, lastDisplayedAnchor != value else { return }
        anchor = value; lastDisplayedAnchor = value; positionDirty = true
        if automatic, saveDelay != nil { return }
        saveDelay?.cancel()
        let delay = automatic ? 2500 : 220
        saveDelay = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
            self?.savePosition()
        }
    }
    func savePosition() {
        saveDelay?.cancel(); saveDelay = nil
        guard positionSave == nil, positionDirty, let anchor, let bookIdentity else { return }
        let book = self.book
        let write = feature.enqueueProgressSave(book, identity: bookIdentity, anchor: anchor)
        positionSave = Task { [weak self] in
            let result = await write.result
            guard let self else { return false }
            positionSave = nil
            switch result {
            case .success(let id):
                if self.book.id != id { self.book.id = id }
                if self.anchor == anchor { positionDirty = false }
                else if saveDelay == nil { savePosition() }
                return true
            case .failure:
                // The anchor remains dirty unless shared history was explicitly cleared.
                return false
            }
        }
    }
    @discardableResult
    private func drainPositionSave() async -> Bool {
        var succeeded = true
        while positionDirty || positionSave != nil {
            if positionSave == nil {
                savePosition()
            }
            guard let task = positionSave else { break }
            let ok = await task.value
            if !ok {
                succeeded = false
                break
            }
        }
        return succeeded
    }
    private func finishPositionSave() async throws {
        _ = await drainPositionSave()
        if positionDirty { DebugRuntime.log(.novel, sub: "reader", event: "positionSave.pending", level: .warn) }
    }
    public func refreshCatalog() {
        cancelActiveAutoSwitchRun()
        introNoAvailableSource = false; nextChapterNoSourceIndex = nil; pendingAutoSwitchedNext = nil
        bottomAutoSwitchTask?.cancel(); bottomAutoSwitchTask = nil; isAutoSwitchingNextChapter = false
        initialLoad = nil
        run(kind: .catalog) { session in
            let source = try session.feature.source(for: session.book)
            session.activeLoadingSource = source
            let hadPaidContext = session.acceptedPurchase(for: session.book, source: source) != nil
            let catalog: NovelCatalog
            if let paid = session.acceptedPurchase(for: session.book, source: source) {
                let refreshed = try await session.refreshPurchaseCatalog(paid)
                catalog = refreshed.catalog
            } else {
                catalog = try await session.feature.sourcesClient.chapters(session.book.withoutTransientTocHTML(), source: source)
            }
            let chapters = catalog.chapters
            try session.check(source: source)
            guard !chapters.isEmpty else { throw NovelError.noChapter }
            let target: Int
            if let anchor = session.anchor {
                let matched = try await session.feature.rules.match(chapters, anchor: anchor)
                try session.check(source: source)
                guard let matched else { session.sourceSelection = (catalog.book, chapters, source); return }
                target = matched
            } else {
                let identity = try await session.feature.rules.identity(catalog.book)
                try session.check(source: source)
                try await session.showIntro(catalog.book, source: source, chapters: chapters, identity: identity)
                return
            }
            if let currentContent = session.content,
               let currentAnchor = session.anchor,
               !hadPaidContext,
               session.acceptedPurchase(for: session.book, source: source) == nil,
               session.activeSource?.id == source.id,
               session.activeSource?.revision == source.revision,
               chapters[target].chapterUrl == currentAnchor.chapterUrl {
                let oldIndex = session.chapterIndex
                let currentItem = session.cachedChapters[oldIndex]
                    ?? session.streamChapters.first(where: { $0.index == oldIndex })
                session.stopAllPrefetches(cancelTasks: true, clearCache: false)
                session.prefetchFailures.removeAll()
                session.prefetchFailureErrors.removeAll()
                session.reportedPrefetchFailureIndices.removeAll()
                let remappedItem = NovelStreamChapter(
                    index: target,
                    chapter: chapters[target],
                    content: currentContent,
                    rawContent: session.original,
                    appliedInput: session.appliedInput,
                    source: source,
                    bookUrl: catalog.book.bookUrl,
                    contentID: currentItem?.contentID ?? session.contentID
                )
                session.contentID = remappedItem.contentID
                session.cachedChapters = [target: remappedItem]
                session.book = catalog.book
                session.chapters = chapters
                session.chapterIndex = target
                var nextAnchor = currentAnchor
                nextAnchor.chapterIndex = target
                nextAnchor.chapterTitle = chapters[target].name
                session.anchor = nextAnchor
                if target == oldIndex {
                    if session.lastDisplayedAnchor != nil { session.lastDisplayedAnchor = nextAnchor }
                } else {
                    session.lastDisplayedAnchor = nil
                }
                var nextStream: [NovelStreamChapter] = []
                if target == 0 {
                    nextStream.append(session.introStreamChapter(source: source))
                }
                nextStream.append(remappedItem)
                session.streamChapters = nextStream
                #if os(iOS)
                session.retainImagesForStream()
                #endif
                session.ensureAdjacentPreloaded(for: target, direction: 1)
                return
            }
            let identity = try await session.feature.rules.identity(catalog.book)
            try session.check(source: source)
            try await session.load(target, book: catalog.book, identity: identity, source: source,
                                   chapters: chapters, restore: session.anchor)
        }
    }
    public func switchSource(_ candidate: NovelBook) {
        switchSource(candidate, confirmedUnknown: false)
    }
    public func cancelSourceConfirmation() { sourceConfirmation = nil }
    public func confirmUnknownSource() {
        guard let candidate = sourceConfirmation else { return }
        sourceConfirmation = nil; switchSource(candidate, confirmedUnknown: true)
    }
    private func switchSource(_ candidate: NovelBook, confirmedUnknown: Bool) {
        cancelActiveAutoSwitchRun()
        introNoAvailableSource = false; nextChapterNoSourceIndex = nil; pendingAutoSwitchedNext = nil
        bottomAutoSwitchTask?.cancel(); bottomAutoSwitchTask = nil; isAutoSwitchingNextChapter = false
        initialLoad = nil
        sourceConfirmation = nil
        run(kind: .source, targetBook: candidate) { session in
            let source = try session.feature.source(for: candidate)
            session.activeLoadingSource = source
            var target: NovelBook
            if confirmedUnknown {
                target = candidate
            } else {
                target = candidate.withoutTransientTocHTML()
                if source.actions.contains("bookInfo") {
                    target = try await session.feature.sourcesClient.detail(candidate, source: source)
                }
                let batch = try await session.feature.rules.sourceCandidatesBatch([target], for: session.book)
                try session.check(source: source)
                let match = batch.candidates.first(where: { $0.sameBook })
                DebugRuntime.log(.novel, sub: "reader", event: "switch_source.identity", level: .info, data: .object([
                    "book": .string(session.book.name),
                    "candidateSourceId": .string(source.id),
                    "sameBook": .bool(match != nil),
                    "sameSource": .bool(match?.sameSource ?? false),
                    "needsConfirmation": .bool(match?.needsConfirmation ?? false),
                    "confirmedUnknown": .bool(confirmedUnknown)
                ]))
                guard let match else { throw NovelError.differentBook }
                if match.needsConfirmation {
                    session.sourceConfirmation = target; return
                }
            }
            target.id = session.book.id
            let catalog = try await session.feature.sourcesClient.chapters(target, source: source)
            target = catalog.book
            let chapters = catalog.chapters
            try session.check(source: source)
            guard !chapters.isEmpty else { throw NovelError.noChapter }
            guard let current = session.anchor else {
                let identity = try await session.feature.rules.identity(target)
                try session.check(source: source)
                try await session.showIntro(target, source: source, chapters: chapters, identity: identity)
                return
            }
            let matchedIndex = try await session.feature.rules.match(chapters, anchor: current)
            DebugRuntime.log(.novel, sub: "reader", event: "chapter.match", level: .info, data: .object([
                "context": .string("switch_source"),
                "sourceId": .string(source.id),
                "anchorChapterUrl": .string(current.chapterUrl),
                "matchedIndex": matchedIndex.map(DebugJSONValue.int) ?? .null,
                "requiresSelection": .bool(matchedIndex == nil)
            ]))
            if let index = matchedIndex {
                try await session.commitSource(target, source: source, chapters: chapters, index: index)
            } else {
                try session.check(source: source)
                session.sourceSelection = (target, chapters, source)
            }
        }
    }
    public func selectSourceChapter(_ index: Int) {
        guard let selection = sourceSelection, selection.chapters.indices.contains(index) else { return }
        sourceSelection = nil
        guard feature.accepts(selection.source) else {
            error = "当前书源已更新或停用，请重新载入"; return
        }
        loadSelectedChapter(selection.book, source: selection.source, chapters: selection.chapters, index: index)
    }
    private func loadSelectedChapter(_ book: NovelBook, source: NovelSource, chapters: [NovelChapter], index: Int) {
        if original == nil { initialLoad = .chapter(book: book, source: source, chapters: chapters, index: index) }
        run(kind: .sourceChapter, targetBook: book, chapterURL: chapters[index].chapterUrl) { session in
            try await session.commitSource(book, source: source, chapters: chapters, index: index)
        }
    }
    public func cancelSourceSelection() {
        sourceSelection = nil
        if chapterIndex == -1 { anchor = nil }
    }
    #if os(iOS)
    private func retainImagesForStream() {
        var keys = Set<NovelImageStore.Key>()
        for item in streamChapters {
            guard let itemContent = item.content else { continue }
            for block in itemContent.blocks where block.type == "image" {
                guard let url = block.src else { continue }
                keys.insert(NovelImageStore.Key(source: item.source, bookUrl: item.bookUrl, url: url, kind: "content"))
            }
        }
        if let content, let source = activeSource {
            for block in content.blocks where block.type == "image" {
                guard let url = block.src else { continue }
                keys.insert(NovelImageStore.Key(source: source, bookUrl: book.bookUrl, url: url, kind: "content"))
            }
        }
        imageKeys = keys
        imageCache = imageCache.filter { imageKeys.contains($0.key) }
    }
    func image(for key: NovelImageStore.Key) -> UIImage? { imageCache[key] }
    func requestImage(identity: NovelReaderImageIdentity, source: NovelSource, book: NovelBook, url: String,
                      completion: @escaping @MainActor (NovelReaderImageIdentity, UIImage?, Error?) -> Void) {
        guard !closed, imageAdmissionOpen, feature.accepts(source), imageKeys.contains(identity.key), imageCache[identity.key] == nil,
              taskState.imageTasks[identity] == nil else { return }
        let imageStore = feature.images
        let sourceValue = source
        let bookValue = book
        let resourceURL = url
        let task = Task { [weak self, imageStore, sourceValue, bookValue, resourceURL, identity] in
            do {
                let image = try await imageStore.read(source: sourceValue, book: bookValue, url: resourceURL, kind: identity.key.kind)
                await MainActor.run {
                    self?.taskState.imageTasks[identity] = nil
                    guard let self, !self.closed, self.imageKeys.contains(identity.key) else { return }
                    self.imageCache[identity.key] = image
                    completion(identity, image, nil)
                }
            } catch {
                await MainActor.run {
                    self?.taskState.imageTasks[identity] = nil
                    guard let self, !self.closed else { return }
                    completion(identity, nil, error)
                }
            }
        }
        taskState.imageTasks[identity] = task
    }
    #endif
    func settingsChanged(_ value: NovelReadingSettings) {
        pendingSettings = value
        taskState.settingsSave?.cancel()
        taskState.settingsSave = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(150)) }
            catch { return }
            self?.taskState.settingsSave = nil
            await self?.flushSettings()
        }
    }
    func flushSettings() async {
        taskState.settingsSave?.cancel(); taskState.settingsSave = nil
        guard let value = pendingSettings else { return }
        pendingSettings = nil
        do { try await feature.saveSettings(value) }
        catch is CancellationError {}
        catch { feature.error = error.localizedDescription }
    }

    private func commitSource(_ target: NovelBook, source: NovelSource, chapters: [NovelChapter], index: Int) async throws {
        activeLoadingSource = source
        try check(source: source)
        if original == nil { initialLoad = .chapter(book: target, source: source, chapters: chapters, index: index) }
        let identity = try await feature.rules.identity(target)
        try check(source: source)
        let restore = NovelAnchor(chapterUrl: chapters[index].chapterUrl, chapterTitle: chapters[index].name,
            chapterIndex: index, blockIndex: -1, ratio: anchor?.ratio ?? 0,
            sublineRatio: anchor?.sublineRatio ?? 0, inTitleZone: anchor?.inTitleZone ?? true)
        try await load(index, book: target, identity: identity, source: source, chapters: chapters,
                       restore: restore)
    }
    public var purchasableChapter: NovelChapter? {
        guard chapters.indices.contains(chapterIndex), let source = activeSource, source.actions.contains("payAction") else { return nil }
        let chapter = chapters[chapterIndex]; return chapter.isVip && !chapter.isPay ? chapter : nil
    }
    /// Called only by the concrete book/chapter confirmation action in UIKit.
    public func confirmPurchase(chapter: NovelChapter, bookID: String) {
        guard book.id == bookID, purchasableChapter == chapter else { return }
        run(kind: .purchase, chapterURL: chapter.chapterUrl) { session in
            let source = try session.feature.source(for: session.book)
            session.activeLoadingSource = source
            if let paid = session.acceptedPurchase(for: session.book, source: source), paid.matches(chapterUrl: chapter.chapterUrl) {
                DebugRuntime.log(.novel, sub: "reader", event: "purchase.state", level: .info, data: .object([
                    "phase": .string("reused_receipt"),
                    "sourceId": .string(source.id),
                    "chapterUrl": .string(chapter.chapterUrl)
                ]))
                try await session.refreshPurchasedChapter(paid, restore: session.anchor)
                return
            }
            DebugRuntime.log(.novel, sub: "reader", event: "purchase.state", level: .info, data: .object([
                "phase": .string("pay_start"),
                "sourceId": .string(source.id),
                "chapterUrl": .string(chapter.chapterUrl)
            ]))
            let purchasingBook = session.book
            let payment = try await session.feature.sourcesClient.invoke(source, action: "payAction", payload: session.feature.sourcesClient.payload(purchasingBook, chapter: chapter))
            // An accepted payment cannot be rolled back with a late cancellation
            // or failed body. Persist its context BEFORE check(source:)
            // so backgrounding right as payment completes never drops the receipt.
            var paidChapter = chapter, paidBook = purchasingBook
            if !session.closed, session.feature.accepts(source) {
                session.paidContext = PaidContext(book: paidBook, chapter: paidChapter, originalChapterUrl: chapter.chapterUrl, source: source)
            }
            if payment["chapter"] != .null {
                paidChapter = try NovelChapter.parse(payment["chapter"], index: session.chapterIndex, fallback: chapter)
                if paidChapter.variable != .null { paidBook.variable = paidChapter.variable }
            }
            let paid = PaidContext(book: paidBook, chapter: paidChapter, originalChapterUrl: chapter.chapterUrl, source: source)
            if !session.closed, session.feature.accepts(source) {
                session.paidContext = paid
            }
            DebugRuntime.log(.novel, sub: "reader", event: "purchase.state", level: .info, data: .object([
                "phase": .string("pay_accepted"),
                "sourceId": .string(source.id),
                "chapterUrl": .string(paidChapter.chapterUrl)
            ]))
            try session.check(source: source)
            try await session.refreshPurchasedChapter(paid, restore: session.anchor)
        }
    }
    private func acceptedPurchase(for book: NovelBook, source: NovelSource) -> PaidContext? {
        guard let paidContext, paidContext.source.id == source.id, paidContext.source.revision == source.revision,
              paidContext.book.id == book.id, paidContext.book.bookUrl == book.bookUrl else { return nil }
        return paidContext
    }
    private func refreshPurchasedChapter(_ paid: PaidContext, restore: NovelAnchor?) async throws {
        let (catalog, index) = try await refreshPurchaseCatalog(paid)
        let identity = try await feature.rules.identity(catalog.book)
        try check(source: paid.source)
        try await load(index, book: catalog.book, identity: identity, source: paid.source,
                       chapters: catalog.chapters, restore: restore)
    }
    private func refreshPurchaseCatalog(_ paid: PaidContext) async throws -> (catalog: NovelCatalog, index: Int) {
        let catalog = try await feature.sourcesClient.chapters(paid.book.withoutTransientTocHTML(), source: paid.source)
        var updated = catalog.chapters
        try check(source: paid.source)
        let index: Int
        if let exact = updated.firstIndex(where: { $0.chapterUrl == paid.chapter.chapterUrl })
            ?? updated.firstIndex(where: { $0.chapterUrl == paid.originalChapterUrl }) {
            index = exact
        } else {
            let fallbackAnchor = NovelAnchor(chapterUrl: paid.chapter.chapterUrl, chapterTitle: paid.chapter.name, chapterIndex: paid.chapter.index)
            guard let matched = try await feature.rules.match(updated, anchor: fallbackAnchor) else { throw NovelError.noChapter }
            try check(source: paid.source)
            index = matched
        }
        var refreshed = updated[index]
        if paid.matches(chapterUrl: refreshed.chapterUrl) {
            // Fresh catalog metadata/paid flags win; missing content/pay fields
            // survive, and the paid context's latest variable wins over toc.
            refreshed = try NovelChapter.parse(refreshed.wire, index: index, fallback: paid.chapter)
            if paid.chapter.variable != .null { refreshed.variable = paid.chapter.variable }
            updated[index] = refreshed
        }
        var target = catalog.book
        if paid.chapter.variable != .null { target.variable = paid.chapter.variable }
        paidContext = PaidContext(book: target, chapter: refreshed, originalChapterUrl: paid.originalChapterUrl, source: paid.source)
        return (.init(book: target, chapters: updated), index)
    }
    private func transformLatest(_ raw: NovelContent, book: NovelBook, source: NovelSource) async throws -> (content: NovelContent, input: ProcessingInput) {
        while true {
            try check(source: source)
            let input = processingInput
            do {
                let content = try await feature.rules.transform(raw, book: book, source: source, rules: input.rules, conversion: input.conversion)
                try check(source: source)
                if input == processingInput { return (content, input) }
            } catch {
                try check(source: source)
                if input == processingInput { throw error }
            }
            // Only a newer input triggers another pass, always from raw.
        }
    }
    func reprocess() {
        guard !suspended, !loading, appliedInput != processingInput,
              let raw = original, let source = activeSource, feature.accepts(source) else { return }
        let restore = anchor
        run(kind: .process, reprocessOnCompletion: false) { session in
            session.activeLoadingSource = source
            let result = try await session.transformLatest(raw, book: session.book, source: source)
            try session.check(source: source)
            let resolution = NovelAnchorResolver.resolveWithStrategy(restore, previous: session.content, next: result.content)
            session.anchor = resolution?.anchor; session.lastDisplayedAnchor = nil
            if let resolution {
                DebugRuntime.log(.novel, sub: "reader", event: "anchor.resolve", level: .debug, data: .object([
                    "context": .string("reprocess"),
                    "strategy": .string(resolution.strategy),
                    "blockIndex": .int(resolution.anchor.blockIndex),
                    "utf16Offset": .int(resolution.anchor.utf16Offset),
                    "ratio": .number(resolution.anchor.ratio)
                ]))
            }
            let nextContentID = UUID()
            session.content = result.content; session.contentID = nextContentID; session.appliedInput = result.input
            let currentInput = result.input
            session.cachedChapters = session.cachedChapters.filter { $0.value.appliedInput == currentInput }
            if session.chapters.indices.contains(session.chapterIndex) {
                let updatedItem = NovelStreamChapter(index: session.chapterIndex, chapter: session.chapters[session.chapterIndex],
                                                     content: result.content, rawContent: raw, appliedInput: result.input, source: source, bookUrl: session.book.bookUrl,
                                                     contentID: nextContentID)
                session.cachedChapters[session.chapterIndex] = updatedItem
                session.streamChapters = session.streamChapters.compactMap { entry in
                    if entry.index == -1 { return entry }
                    if entry.index == session.chapterIndex { return updatedItem }
                    return entry.index == session.pendingAutoSwitchedNext?.item.index || entry.appliedInput == currentInput ? entry : nil
                }
                #if os(iOS)
                session.retainImagesForStream()
                #endif
            }
        }
    }
    func sourcesChanged() {
        cancelActiveAutoSwitchRun()
        introNoAvailableSource = false; nextChapterNoSourceIndex = nil; pendingAutoSwitchedNext = nil
        bottomAutoSwitchTask?.cancel(); bottomAutoSwitchTask = nil; isAutoSwitchingNextChapter = false
        if let paidContext, !feature.accepts(paidContext.source) { self.paidContext = nil }
        var source = activeSource ?? activeLoadingSource
        if let initialLoad, case let .chapter(_, initialSource, _, _) = initialLoad { source = initialSource }
        if let selection = sourceSelection, !feature.accepts(selection.source) {
            sourceSelection = nil; source = selection.source
        }
        let initialStartInvalidated: Bool
        if case .start = initialLoad {
            initialStartInvalidated = (try? feature.source(for: book)) == nil
        } else {
            initialStartInvalidated = false
        }
        if (source != nil && !feature.accepts(source!)) || initialStartInvalidated {
            initialLoad = nil
            stopAllPrefetches(cancelTasks: true, clearCache: true)
            streamChapters.removeAll()
            cachedSourceKey = nil
            #if os(iOS)
            retainImagesForStream()
            #endif
            operationTarget = nil; pending = nil; loading = false; wakeSettlementWaiters(); releaseWebOwner(); automatic = false; error = "当前书源已更新或停用，请重新载入"
        }
    }
    public func flush() async {
        let succeeded = await drainPositionSave()
        if succeeded && !book.id.isEmpty {
            await feature.library.releasePendingProgressOutbox(bookID: book.id)
        }
    }
    public func pauseAutomatic() { automatic = false; savePosition() }
    public func suspend() {
        suspended = true; prefetchAdmissionOpen = false; pauseAutomatic(); releaseWebOwner(); releaseAllPrefetchOwners()
        pendingAutoSwitchedNext = nil
        bottomAutoSwitchTask?.cancel(); bottomAutoSwitchTask = nil; isAutoSwitchingNextChapter = false
        cancelActiveAutoSwitchRun()
        operationTarget = nil; pending = nil; loading = false; activeLoadingSource = nil; wakeSettlementWaiters()
    }
    public func resume() {
        guard !closed else { return }
        suspended = false; prefetchAdmissionOpen = true
        if let initialLoad {
            guard !loading else { return }
            switch initialLoad {
            case .start: start()
            case let .chapter(book, source, chapters, index): loadSelectedChapter(book, source: source, chapters: chapters, index: index)
            }
        } else {
            reprocess()
            if chapterIndex == -1, chapters.indices.contains(0), activeSource != nil, cachedChapter(at: 0) == nil {
                preloadChapter(0)
            }
        }
    }
    private func run(kind: OperationTarget.Kind, targetBook: NovelBook? = nil, chapterURL: String? = nil,
                     resumeAutomatic: Bool = false, reprocessOnCompletion: Bool = true,
                     _ operation: @escaping @MainActor (NovelReadingSession) async throws -> Void) {
        guard !closed else { return }
        let targetBook = targetBook ?? book
        let source = feature.sources.first { $0.id == targetBook.installationId }
        let target = OperationTarget(kind: kind, bookURL: targetBook.bookUrl, sourceID: targetBook.installationId,
            revision: source?.revision ?? 0, chapterURL: chapterURL ?? anchor?.chapterUrl ?? "")
        if pending != nil, operationTarget == target { return }
        releaseWebOwner()
        operationTarget = target
        if !resumeAutomatic { pauseAutomatic() }
        suspended = false; prefetchAdmissionOpen = true; initialLoadFailed = false
        let taskID = UUID(); loading = true
        webOwner = taskID
        feature.web.setActive(true, owner: taskID, installationIDs: [targetBook.installationId])
        pending = Task { [weak self] in
            guard let self else { return }
            var succeeded = false
            defer {
                running[taskID] = nil
                if webOwner == taskID {
                    releaseWebOwner()
                    operationTarget = nil; pending = nil; loading = false; activeLoadingSource = nil; wakeSettlementWaiters(); automatic = automatic && resumeAutomatic && succeeded
                    // Confirmation, ambiguity or a failed source operation may
                    // leave the old body retained while settings have changed.
                    if reprocessOnCompletion, appliedInput != processingInput { reprocess() }
                }
            }
            do {
                try await NovelWebBroker.$currentOwner.withValue(taskID) {
                    try await Self.$executingTarget.withValue(target) {
                        try self.check()
                        try await operation(self)
                        try self.check()
                    }
                }
                succeeded = true
            }
            catch is CancellationError { }
            catch is SourceInvalidationError {
                if !closed, webOwner == taskID, !Task.isCancelled {
                    initialLoad = nil
                    initialLoadFailed = chapters.isEmpty
                    self.error = "当前书源已更新或停用，请重新载入"
                }
            }
            catch {
                if !closed, webOwner == taskID, !Task.isCancelled {
                    initialLoad = nil
                    if !NovelError.isCancelled(error) {
                        initialLoadFailed = chapters.isEmpty
                        self.error = NovelError.describe(error)
                    }
                }
            }
        }
        running[taskID] = pending
    }
    private func check(source: NovelSource? = nil) throws {
        try Task.checkCancellation()
        guard !closed, !suspended, NovelWebBroker.currentOwner == webOwner, Self.executingTarget == operationTarget else { throw CancellationError() }
        if let source, !feature.accepts(source) { throw SourceInvalidationError.invalidated }
    }
    private func releaseWebOwner() {
        if let webOwner { feature.web.setActive(false, owner: webOwner) }
        webOwner = nil
    }
    private func cancel() {
        operationTarget = nil; pending = nil
        for task in running.values { task.cancel() }
        releaseWebOwner()
    }
    public func leave() async {
        cancelActiveAutoSwitchRun()
        if let activeAutoSwitchRun {
            activeAutoSwitchRun.settled = true
            activeAutoSwitchRun.completion?.resume(returning: nil)
            activeAutoSwitchRun.completion = nil
        }
        activeAutoSwitchRun = nil
        closed = true; wakeSettlementWaiters(); imageAdmissionOpen = false; prefetchAdmissionOpen = false
        initialLoad = nil; operationTarget = nil; pending = nil
        let bottomDrain = bottomAutoSwitchTask
        bottomAutoSwitchTask?.cancel(); bottomAutoSwitchTask = nil
        releaseWebOwner(); releaseAllPrefetchOwners()
        await flush()
        let runningTasks = Array(running.values)
        let prefetchDrains = Array(drainingPrefetches.values)
        let activePrefetches = Array(prefetchTasks.values)
        saveDelay?.cancel(); saveDelay = nil
        var childTasks = runningTasks
        childTasks.append(contentsOf: prefetchDrains)
        if let bottomDrain { childTasks.append(bottomDrain) }
#if os(iOS)
        let imageTasks = Array(taskState.imageTasks.values)
        childTasks.append(contentsOf: imageTasks)
#endif
        await flushSettings()
        let drains = childTasks
        closeTask = Task {
            for task in drains { await task.value }
            for task in activePrefetches { _ = await task.result }
            feature.releaseReader(self)
        }
#if os(iOS)
        imageCache.removeAll()
#endif
        cachedChapters.removeAll(); streamChapters.removeAll(); prefetchingIndices.removeAll(); prefetchFailures.removeAll()
        content = nil; contentID = nil; original = nil; paidContext = nil
    }
    func cancelPendingPositionSave() {
        saveDelay?.cancel(); saveDelay = nil; positionDirty = false
    }
    public func close() async {
        if let closeTask { await closeTask.value; return }
        let bottomDrain = bottomAutoSwitchTask
        suspend(); closed = true; wakeSettlementWaiters(); imageAdmissionOpen = false; prefetchAdmissionOpen = false
        initialLoad = nil; bottomAutoSwitchTask?.cancel(); bottomAutoSwitchTask = nil; cancel()
        let activePrefetches = Array(prefetchTasks.values)
        let prefetchDrains = Array(drainingPrefetches.values)
        stopAllPrefetches(cancelTasks: true, clearCache: true)
        await flush()
        await flushSettings()
        var tasks = Array(running.values)
        tasks.append(contentsOf: prefetchDrains)
        if let bottomDrain { tasks.append(bottomDrain) }
#if os(iOS)
        let images = Array(taskState.imageTasks.values)
        for task in images { task.cancel() }
        tasks.append(contentsOf: images)
#endif
        let task = Task {
            for item in tasks { await item.value }
            for item in activePrefetches { _ = await item.result }
        }
        closeTask = task; await task.value
        running.removeAll(); prefetchTasks.removeAll(); drainingPrefetches.removeAll()
        streamChapters.removeAll()
#if os(iOS)
        taskState.imageTasks.removeAll(); imageCache.removeAll()
#endif
        content = nil; contentID = nil; original = nil; paidContext = nil; feature.releaseReader(self)
    }
}
