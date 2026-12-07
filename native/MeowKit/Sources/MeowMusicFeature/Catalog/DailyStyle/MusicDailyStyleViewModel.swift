#if os(iOS) || os(macOS)
import MeowMusicPlatform
import MeowMusicNativeService
import MeowContracts
import MeowUI
import Foundation
import Combine

@MainActor
final class MusicDailyStyleViewModel: ObservableObject {
    public struct ContentState: Equatable {
        public var categories: [MusicDailyStyleCategory] = []
        public var choices: [String: Set<String>] = [:]
        public static func == (lhs: Self, rhs: Self) -> Bool {
            (lhs.categories == rhs.categories) &&
            (lhs.choices == rhs.choices)
        }
    }
    @Published private(set) var contentState = ContentState()
    public struct SelectionState: Equatable {
        public var category: String = ""
        public var requestID: UUID? = nil
        public static func == (lhs: Self, rhs: Self) -> Bool {
            (lhs.category == rhs.category) &&
            (lhs.requestID == rhs.requestID)
        }
    }
    @Published private(set) var selectionState = SelectionState()
    public struct FeedbackState: Equatable {
        public var error: String? = nil
        public var saved: Bool = false
        public static func == (lhs: Self, rhs: Self) -> Bool {
            (lhs.error == rhs.error) &&
            (lhs.saved == rhs.saved)
        }
    }
    @Published private(set) var feedbackState = FeedbackState()

    private(set) var categories: [MusicDailyStyleCategory] {
        get { contentState.categories }
        set { contentState.categories = newValue }
    }
    private(set) var category: String {
        get { selectionState.category }
        set { selectionState.category = newValue }
    }
    private(set) var choices: [String: Set<String>] {
        get { contentState.choices }
        set { contentState.choices = newValue }
    }
    private(set) var requestID: UUID? {
        get { selectionState.requestID }
        set { selectionState.requestID = newValue }
    }
    private(set) var error: String? {
        get { feedbackState.error }
        set { feedbackState.error = newValue }
    }
    private(set) var saved: Bool {
        get { feedbackState.saved }
        set { feedbackState.saved = newValue }
    }
    private let page: MusicPublicBrowseViewModel
    private let source: MusicRemoteQueueSource
    private var sourceObservation: AnyCancellable?
    private var revocations: Task<Void, Never>?
    private var work: Task<Void, Never>?
    private var requested = false
    private var closed = false

    init(page: MusicPublicBrowseViewModel, source: MusicRemoteQueueSource) {
        self.page = page
        self.source = source
        sourceObservation = page.$selectionState.map(\.remoteSource).map { $0?.id }.removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] id in
                guard let self, !self.closed, id != self.source.id else { return }
                self.invalidate()
                self.error = MusicServiceError.staleAccess.localizedDescription
            }
    }

    var available: Bool {
        !closed && page.remoteSource?.id == source.id && source.authorization.isActive
    }
    var selectedCategory: MusicDailyStyleCategory? { categories.first { $0.id == category } }
    var selected: Set<String> { choices[category, default: []] }
    var working: Bool { requestID != nil }
    var canSave: Bool { available && !working && !selected.isEmpty }
    var canRetry: Bool { available && requested && !working && categories.isEmpty && source.dailyStyle != nil }

    func loadIfNeeded() {
        guard !requested, available else { return }
        if revocations == nil {
            let events = source.authorization.revocations()
            revocations = Task { [weak self] in
                for await _ in events {
                    guard !Task.isCancelled, let self, !self.closed else { return }
                    self.invalidate()
                    self.error = MusicServiceError.staleAccess.localizedDescription
                    return
                }
            }
        }
        load()
    }

    func retry() {
        guard canRetry else { return }
        load()
    }

    private func load() {
        guard available, work == nil else { return }
        requested = true
        guard let editor = source.dailyStyle else {
            error = MusicServiceError.unsupported.localizedDescription
            return
        }
        let id = UUID()
        requestID = id
        error = nil
        work = Task { [weak self] in
            guard let self else { return }
            defer { finish() }
            guard current else { return }
            do {
                try await source.validate()
                let values = try await editor.categories()
                let selection = try await source.page(cursor: nil).dailyStyle
                guard current else { return }
                categories = values
                category = values.first { $0.id == selection?.category }?.id ?? values.first?.id ?? ""
                if let selection {
                    choices = [selection.category: Set(selection.tags.map(\.id))]
                }
            } catch {
                if current { self.error = MusicServiceError.sanitized(error).localizedDescription }
            }
        }
    }

    func selectCategory(_ id: String) {
        guard available, !working, categories.contains(where: { $0.id == id }) else { return }
        category = id
    }

    func selectTag(_ id: String) {
        guard available, !working, let selectedCategory,
              selectedCategory.tags.contains(where: { $0.id == id }) else { return }
        var values = selected
        if values.contains(id) {
            values.remove(id)
        } else {
            values.insert(id)
        }
        choices[category] = values
    }

    func save() {
        guard canSave, work == nil, let selectedCategory else { return }
        let selection = MusicDailyStyleSelection(
            category: category,
            tags: selectedCategory.tags.filter { selected.contains($0.id) }
        )
        let id = UUID()
        requestID = id
        error = nil
        work = Task { [weak self] in
            guard let self else { return }
            defer { finish() }
            guard current else { return }
            do {
                try selection.validate(in: categories)
                try await source.validate()
                guard current else { return }
                let result = try await page.saveDailyStyle(selection)
                guard current else { return }
                if let actual = page.dailyStyle {
                    category = actual.category
                    choices = [actual.category: Set(actual.tags.map(\.id))]
                }
                guard !result.selectionChanged else {
                    error = "推荐风格与提交不一致，已显示当前生效选择"
                    return
                }
                saved = true
            } catch {
                if current {
                    let failure = error as? MusicServiceError ?? MusicServiceError.sanitized(error)
                    self.error = failure.localizedDescription
                }
            }
        }
    }

    func dismissError(_ value: String) {
        if error == value { error = nil }
    }

    func acknowledgeSave() { saved = false }
    func finishPending() async { while let task = work { await task.value } }

    func close() {
        closed = true
        sourceObservation = nil
        revocations?.cancel()
        revocations = nil
        invalidate()
    }

    private var current: Bool {
        available && !Task.isCancelled
    }

    private func finish() {
        requestID = nil
        work = nil
    }

    private func invalidate() {
        requestID = nil
        categories = []
        category = ""
        choices = [:]
        saved = false
        error = nil
    }

    deinit { revocations?.cancel() }
}
#endif
