#if os(iOS)
import Combine
import Foundation
import MeowMusicPlatform
import MeowMusicNativeService

@MainActor
final class MusicDailyStyleViewModel: ObservableObject {
    @Published private(set) var categories: [MusicDailyStyleCategory] = []
    @Published private(set) var category = ""
    @Published private(set) var choices: [String: Set<String>] = [:]
    @Published private(set) var error: String?
    @Published private(set) var saved = false
    @Published private(set) var working = false
    private let page: MusicPublicBrowseViewModel
    private let catalog: MusicCatalogService
    private let accounts: MusicAccountAccessStore
    private let request: MusicPublicBrowseRequest
    private let access: [MusicAccountPlatform: MusicAccountSnapshot]
    private var subscriptions: Set<AnyCancellable> = []
    private var work: Task<Void, Never>?
    private var requested = false
    private var closed = false

    init(page: MusicPublicBrowseViewModel, catalog: MusicCatalogService, accounts: MusicAccountAccessStore) {
        self.page = page
        self.catalog = catalog
        self.accounts = accounts
        request = page.request
        access = accounts.snapshots
        accounts.$snapshots.dropFirst().sink { [weak self] _ in self?.reconcile() }.store(in: &subscriptions)
        page.$request.dropFirst().sink { [weak self] _ in self?.reconcile() }.store(in: &subscriptions)
    }

    var available: Bool { !closed && page.request == request && accounts.snapshots == access }
    var selectedCategory: MusicDailyStyleCategory? { categories.first { $0.id == category } }
    var selected: Set<String> { choices[category, default: []] }
    var canSave: Bool { available && !working && !selected.isEmpty }
    var canRetry: Bool { available && requested && !working && categories.isEmpty }

    func loadIfNeeded() {
        guard !requested, available else { return }
        load()
    }
    func retry() { if canRetry { load() } }
    private func load() {
        guard available, !working, let platform = request.dailyPlatform else { return }
        requested = true
        working = true
        error = nil
        work = Task { [weak self] in
            guard let self else { return }
            defer { working = false; work = nil }
            do {
                let values = try await catalog.dailyStyleCategories(platform: platform)
                guard available else { return }
                categories = values
                let selection = page.dailyStyle
                category = values.first { $0.id == selection?.category }?.id ?? values.first?.id ?? ""
                if let selection { choices = [selection.category: Set(selection.tags.map(\.id))] }
            } catch {
                if available { self.error = MusicServiceError.sanitized(error).localizedDescription }
            }
        }
    }
    func selectCategory(_ id: String) {
        if available, !working, categories.contains(where: { $0.id == id }) { category = id }
    }
    func selectTag(_ id: String) {
        guard available, !working, categories.first(where: { $0.id == category })?.tags.contains(where: { $0.id == id }) == true else { return }
        var values = selected
        if values.contains(id) { values.remove(id) }
        else { values.insert(id) }
        choices[category] = values
    }
    func save() {
        guard canSave, let platform = request.dailyPlatform,
              let selectedCategory = categories.first(where: { $0.id == category }) else { return }
        let selection = MusicDailyStyleSelection(category: category,
            tags: selectedCategory.tags.filter { selected.contains($0.id) })
        working = true
        error = nil
        work = Task { [weak self] in
            guard let self else { return }
            defer { working = false; work = nil }
            do {
                let result = try await catalog.saveDailyStyle(platform: platform, selection: selection)
                guard available else { return }
                await page.refresh()
                guard available else { return }
                if let actual = result.page.dailyStyle {
                    category = actual.category
                    choices = [actual.category: Set(actual.tags.map(\.id))]
                }
                if result.selectionChanged { error = "推荐风格与提交不一致，已显示当前生效选择" }
                else if result.saveConfirmed { saved = true }
                else { error = MusicServiceError.upstreamInvalid.localizedDescription }
            } catch {
                if available { self.error = MusicServiceError.sanitized(error).localizedDescription }
            }
        }
    }
    func dismissError(_ value: String) { if error == value { error = nil } }
    func acknowledgeSave() { saved = false }
    func finishPending() async { await work?.value }
    func close() { closed = true; subscriptions = [] }
    private func reconcile() {
        guard !available, !closed else { return }
        closed = true
        categories = []
        choices = [:]
        saved = false
        error = MusicServiceError.staleAccess.localizedDescription
    }
}
#endif
