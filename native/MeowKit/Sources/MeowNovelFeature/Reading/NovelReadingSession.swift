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

@MainActor
public final class NovelReadingSession: ObservableObject {
    private struct ProcessingInput: Equatable {
        let rules: [NovelRule]
        let conversion: String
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
    @Published public private(set) var chapterIndex = -1
    @Published public private(set) var anchor: NovelAnchor?
    @Published public private(set) var loading = false
    @Published public var error: String?
    @Published public var automatic = false
    @Published public private(set) var sourceSelection: (book: NovelBook, chapters: [NovelChapter], source: NovelSource)?
    @Published public private(set) var sourceConfirmation: NovelBook?
    public private(set) var closed = false
    private var original: NovelContent?
    private var bookIdentity: String?
    private var initialLoad: InitialLoad?
    private var paidContext: PaidContext?
    private var activeSource: NovelSource?
    private var activeLoadingSource: NovelSource?
    private enum SourceInvalidationError: Error { case invalidated }
    private var appliedInput: ProcessingInput?
    private var suspended = false
    private var processingInput: ProcessingInput { .init(rules: feature.local.rules, conversion: feature.local.settings.conversion) }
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
            var hasHistory = NovelLibrary.find(in: session.feature.local.entries, book: session.book, identity: identity)?.anchor != nil
            do { try await session.open(session.book, hasHistory: &hasHistory) }
            catch {
                try session.check()
                guard !hasHistory, session.feature.preferences.autoSwitchSource else { throw error }
                guard Self.isSwitchableSourceFailure(error) else { throw error }
                let initialFailure = error
                if let match = try await session.findAlternative() {
                    try session.check(source: match.source)
                    session.activeLoadingSource = match.source
                    try await session.adopt(match.catalog, source: match.source, hasHistory: &hasHistory)
                    return
                }
                throw initialFailure
            }
        }
    }
    private static func isSwitchableSourceFailure(_ error: Error) -> Bool {
        switch error {
        case is RuntimeHTTPError, is URLError, NovelError.noSource, NovelError.noChapter, NovelError.invalidResponse:
            return true
        case is CancellationError, NovelError.closed, NovelError.runtimeClosed, NovelError.invalidInput,
             NovelError.invalidRule, NovelError.corruptStorage, NovelError.ruleExecution:
            return false
        default:
            return false
        }
    }
    func sourceCandidates() async throws -> [NovelBook] {
        let search = try await feature.searchSession(forQuery: book.name)
        search.attach()
        defer { search.detach() }
        await search.waitForResults()
        try Task.checkCancellation()
        if let error = search.error { throw NovelError.invalidInput(error) }
        return try await search.candidates(for: book)
    }
    private struct Alternative: Sendable {
        let source: NovelSource
        let catalog: NovelCatalog
    }
    private var alternativeResults: AsyncStream<Alternative>.Continuation?

    /// The race owns scheduling only. Already issued source reads stay in running until settlement.
    private func findAlternative() async throws -> Alternative? {
        let search = try await feature.searchSession(forQuery: book.name)
        try check()
        search.attach()
        let (stream, results) = AsyncStream<Alternative>.makeStream()
        let (updates, observer) = AsyncStream<[NovelSearchCard]>.makeStream()
        search.observeCards(observer)
        alternativeResults = results
        let deadline = Task {
            do { try await Task.sleep(for: .seconds(15)) } catch { return }
            results.finish()
        }
        let id = UUID()
        running[id] = Task {
            defer { running[id] = nil; results.finish() }
            var attempted = Set<String>()
            do {
                for await cards in updates {
                    try check()
                    guard alternativeResults != nil else { return }
                    let candidates = try await search.candidates(from: cards, for: book)
                    let fresh = candidates.filter {
                        $0.installationId != book.installationId && attempted.insert($0.installationId + "\n" + $0.bookUrl).inserted
                    }
                    for start in stride(from: 0, to: fresh.count, by: 3) {
                        try check()
                        guard alternativeResults != nil else { return }
                        let batch = Array(fresh[start..<min(fresh.count, start + 3)])
                        let found = await withTaskGroup(of: Bool.self) { group in
                            for candidate in batch {
                                group.addTask { @MainActor [weak self] in
                                    guard let self, self.alternativeResults != nil else { return false }
                                    do {
                                        try self.check()
                                        let source = try self.feature.source(for: candidate)
                                        let catalog = try await self.fetchCatalog(candidate, source: source, alternative: true)
                                        try self.check(source: source)
                                        results.yield(.init(source: source, catalog: catalog))
                                        return true
                                    } catch {
                                        if !NovelError.isCancelled(error) {
                                            DebugRuntime.logError(.novel, sub: "reader", event: "candidate.failed", error: error)
                                        }
                                        return false
                                    }
                                }
                            }
                            for await success in group where success { return true }
                            return false
                        }
                        if found { return }
                    }
                }
            } catch {
                if !NovelError.isCancelled(error) {
                    DebugRuntime.logError(.novel, sub: "reader", event: "alternative.search", error: error)
                }
            }
        }
        defer {
            deadline.cancel()
            observer.finish()
            search.detach()
            results.finish()
            if webOwner == NovelWebBroker.currentOwner { alternativeResults = nil }
        }
        var iterator = stream.makeAsyncIterator()
        return await iterator.next()
    }

    private func open(_ candidate: NovelBook, hasHistory: inout Bool) async throws {
        let source = try feature.source(for: candidate)
        activeLoadingSource = source
        let catalog = try await fetchCatalog(candidate, source: source, alternative: false)
        try await adopt(catalog, source: source, hasHistory: &hasHistory)
    }
    private func fetchCatalog(_ candidate: NovelBook, source: NovelSource, alternative: Bool) async throws -> NovelCatalog {
        var enriched = candidate.withoutTransientTocHTML()
        if source.actions.contains("bookInfo") { enriched = try await feature.sourcesClient.detail(candidate, source: source) }
        try check(source: source)
        if alternative {
            guard alternativeResults != nil else { throw CancellationError() }
            let matches = try await feature.rules.sourceCandidatesBatch([enriched], for: book)
            try check(source: source)
            guard matches.candidates.contains(where: { $0.sameBook && !$0.needsConfirmation }) else { throw NovelError.differentBook }
            enriched.id = book.id
            guard alternativeResults != nil else { throw CancellationError() }
        }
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
    private func showIntro(_ target: NovelBook, source: NovelSource, chapters: [NovelChapter], identity: String) async throws {
        automatic = false
        try await finishPositionSave()
        try check(source: source)
        #if os(iOS)
        retainImages(for: nil, book: target, source: source)
        #endif
        initialLoad = nil; original = nil; content = nil; chapterIndex = -1
        activeSource = source; bookIdentity = identity; book = target; self.chapters = chapters
        placement = .start; anchor = nil; lastDisplayedAnchor = nil
    }
    public func jump(_ index: Int, ratio: Double = 0, placement: ChapterPlacement = .start, continuingAutomatic: Bool = false) {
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
                      chapters: [NovelChapter], restore: NovelAnchor?) async throws {
        guard chapters.indices.contains(index) else { throw NovelError.noChapter }
        let chapter = chapters[index]
        let response = try await feature.sourcesClient.content(readingBook, source: source, chapter: chapter,
            nextChapterURL: chapters.indices.contains(index + 1) ? chapters[index + 1].chapterUrl : nil)
        let raw = response.content
        try check(source: source)
        var updated = chapters, target = readingBook
        let resolvedChapter = response.chapter
        updated[index] = resolvedChapter
        if response.chapter.variable != .null { target.variable = response.chapter.variable }
        if var paid = acceptedPurchase(for: target, source: source) {
            paid.book = target
            if paid.matches(chapterUrl: chapter.chapterUrl) { paid.chapter = response.chapter }
            else if response.chapter.variable != .null { paid.chapter.variable = response.chapter.variable }
            paidContext = paid
        }
        let result = try await transformLatest(raw, book: target, source: source)
        try await finishPositionSave()
        let processed = result.content
        let input: ProcessingInput? = result.input
        try check(source: source)
        let sameChapter = anchor?.chapterUrl == chapter.chapterUrl || anchor?.chapterUrl == resolvedChapter.chapterUrl
        let previous = activeSource?.id == source.id && sameChapter ? content : nil
        if let paid = acceptedPurchase(for: target, source: source),
           paid.matches(chapterUrl: response.chapter.chapterUrl) || paid.matches(chapterUrl: chapter.chapterUrl),
           input != nil {
            paidContext = nil
            DebugRuntime.log(.novel, sub: "reader", event: "purchase.state", level: .info, data: .object([
                "phase": .string("refresh_done"),
                "sourceId": .string(source.id),
                "chapterUrl": .string(response.chapter.chapterUrl)
            ]))
        }
        bookIdentity = identity; book = target
        self.chapters = updated; chapterIndex = index
        #if os(iOS)
        retainImages(for: processed, book: target, source: source)
        #endif
        activeSource = source; original = raw; content = processed
        appliedInput = input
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
        initialLoad = nil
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
    private func finishPositionSave() async throws {
        await flush()
        if positionDirty { DebugRuntime.log(.novel, sub: "reader", event: "positionSave.pending", level: .warn) }
    }
    public func refreshCatalog() {
        initialLoad = nil
        run(kind: .catalog) { session in
            let source = try session.feature.source(for: session.book)
            session.activeLoadingSource = source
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
        initialLoad = nil
        sourceConfirmation = nil
        run(kind: .source, targetBook: candidate) { session in
            let source = try session.feature.source(for: candidate)
            session.activeLoadingSource = source
            var target = try await session.feature.sourcesClient.detail(candidate, source: source)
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
            if !confirmedUnknown, match.needsConfirmation {
                session.sourceConfirmation = target; return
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
    private func retainImages(for content: NovelContent?, book: NovelBook, source: NovelSource) {
        imageKeys = Set((content?.blocks ?? []).compactMap { block in
            guard block.type == "image", let url = block.src else { return nil }
            return NovelImageStore.Key(source: source, bookUrl: book.bookUrl, url: url, kind: "content")
        })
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
            session.content = result.content; session.appliedInput = result.input
        }
    }
    func sourcesChanged() {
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
            operationTarget = nil; pending = nil; loading = false; releaseWebOwner(); automatic = false; error = "当前书源已更新或停用，请重新载入"
        }
    }
    public func flush() async {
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
        if succeeded && !book.id.isEmpty {
            await feature.library.releasePendingProgressOutbox(bookID: book.id)
        }
    }
    public func pauseAutomatic() { automatic = false; savePosition() }
    public func suspend() {
        suspended = true; pauseAutomatic(); releaseWebOwner()
        operationTarget = nil; pending = nil; loading = false; activeLoadingSource = nil
    }
    public func resume() {
        guard !closed else { return }
        suspended = false
        if let initialLoad {
            guard !loading else { return }
            switch initialLoad {
            case .start: start()
            case let .chapter(book, source, chapters, index): loadSelectedChapter(book, source: source, chapters: chapters, index: index)
            }
        } else { reprocess() }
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
        pauseAutomatic(); suspended = false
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
                    operationTarget = nil; pending = nil; loading = false; activeLoadingSource = nil; automatic = resumeAutomatic && succeeded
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
                    self.error = "当前书源已更新或停用，请重新载入"
                }
            }
            catch {
                if !closed, webOwner == taskID, !Task.isCancelled {
                    initialLoad = nil
                    if !NovelError.isCancelled(error) { self.error = NovelDiscoverySession.errorText(error) }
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
        alternativeResults?.finish(); alternativeResults = nil
        if let webOwner { feature.web.setActive(false, owner: webOwner) }
        webOwner = nil
    }
    private func cancel() {
        operationTarget = nil; pending = nil
        for task in running.values { task.cancel() }
        releaseWebOwner()
    }
    public func leave() async {
        closed = true; imageAdmissionOpen = false; initialLoad = nil; operationTarget = nil; pending = nil; releaseWebOwner()
        await flush()
        let runningTasks = Array(running.values)
        saveDelay?.cancel(); saveDelay = nil
        var childTasks = runningTasks
#if os(iOS)
        let imageTasks = Array(taskState.imageTasks.values)
        childTasks.append(contentsOf: imageTasks)
#endif
        await flushSettings()
        let drains = childTasks
        closeTask = Task {
            for task in drains { await task.value }
            feature.releaseReader(self)
        }
#if os(iOS)
        imageCache.removeAll()
#endif
        content = nil; original = nil; paidContext = nil
    }
    func cancelPendingPositionSave() {
        saveDelay?.cancel(); saveDelay = nil; positionDirty = false
    }
    public func close() async {
        if let closeTask { await closeTask.value; return }
        suspend(); closed = true; imageAdmissionOpen = false; initialLoad = nil; cancel()
        await flush()
        await flushSettings()
        var tasks = Array(running.values)
#if os(iOS)
        let images = Array(taskState.imageTasks.values)
        for task in images { task.cancel() }
        tasks.append(contentsOf: images)
#endif
        let task = Task { for item in tasks { await item.value } }
        closeTask = task; await task.value
        running.removeAll()
#if os(iOS)
        taskState.imageTasks.removeAll(); imageCache.removeAll()
#endif
        content = nil; original = nil; paidContext = nil; feature.releaseReader(self)
    }
}
