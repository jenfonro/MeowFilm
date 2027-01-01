#if os(iOS)
import Combine
import UIKit
import MeowDebug
import MeowUI

public enum NovelPersonalSectionKind: String, Sendable {
    case favorites
    case history

    public var title: String {
        switch self {
        case .favorites: return "我的收藏"
        case .history: return "历史记录"
        }
    }

    public var emptyText: String {
        switch self {
        case .favorites: return "暂无收藏"
        case .history: return "暂无历史记录"
        }
    }
}

@MainActor
public final class NovelPersonalLibraryViewController: PosterHomeViewController {
    public var onSelectBook: ((NovelBook) -> Void)?
    public var onSelectSection: ((NovelPersonalSectionKind) -> Void)?

    public let feature: NovelFeature
    private let retainedCovers = RetainedImageStore<NovelImageStore.Key>()
    var renderedFavorites: [NovelLibraryEntry] = []
    var renderedHistory: [NovelLibraryEntry] = []
    public override var usesPageHeader: Bool { false }

    public init(feature: NovelFeature, themeProvider: any PageThemeProviding) {
        self.feature = feature
        super.init(
            configuration: PosterHomeConfiguration(
                pageAccessibilityID: "library.novel",
                collectionAccessibilityID: "library.novel.sections",
                moreIdentifierPrefix: "library.novel.more",
                showsCardLabels: true
            ),
            themeProvider: themeProvider
        )
        pageTitle = "小说"
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        let changes = Publishers.MergeMany([
            feature.$local.dropFirst().map { _ -> Void in }.eraseToAnyPublisher(),
            feature.$sources.dropFirst().map { _ -> Void in }.eraseToAnyPublisher(),
            feature.$error.dropFirst().map { _ -> Void in }.eraseToAnyPublisher(),
        ]).eraseToAnyPublisher()
        observe(changes, whenVisible: true) { [weak self] in self?.render() }
        render()
    }

    public override func pageDidBecomeVisible() {
        let feature = self.feature
        runPageTask(key: "novel.library.reload") { [weak self] in
            try await feature.reloadLocal()
            self?.render()
        }
        render()
        super.pageDidBecomeVisible()
    }

    public override func didRequestRefresh() {
        let feature = self.feature
        runPageTask(key: "novel.library.reload", onFinally: { [weak self] in self?.render() }) {
            try await feature.reloadLocal()
        }
    }

    public override func didTapSectionMore(sectionID: String) {
        guard let kind = NovelPersonalSectionKind(rawValue: sectionID) else { return }
        onSelectSection?(kind)
    }

    public override func didTapSectionAction(sectionID: String) {
        guard sectionID == NovelPersonalSectionKind.history.rawValue else { return }
        requestClearHistory()
    }

    public override func didSelectCard(inSection sectionID: String, cardID: String, index: Int) {
        let entries = sectionID == NovelPersonalSectionKind.favorites.rawValue ? renderedFavorites : renderedHistory
        let picked: NovelLibraryEntry?
        if entries.indices.contains(index), NovelHomeViewController.cardID(for: entries[index].book) == cardID {
            picked = entries[index]
        } else {
            picked = entries.first { NovelHomeViewController.cardID(for: $0.book) == cardID }
        }
        guard let picked else { return }
        onSelectBook?(picked.book)
    }

    public func requestClearHistory() {
        guard canPresentPageAlert, !renderedHistory.isEmpty else { return }
        presentPageConfirmation(
            title: "清空小说历史记录？",
            confirmTitle: "清空",
            destructive: true,
            onConfirm: { [weak self] in
                guard let self else { return }
                let feature = self.feature
                self.runPageTask {
                    try await feature.clearHistory()
                }
            }
        )
    }

    static func orderedShelfEntries(_ entries: [NovelLibraryEntry]) -> [NovelLibraryEntry] {
        entries.filter(\.onShelf).sorted { lhs, rhs in
            let lPin = lhs.pinnedAt != nil
            let rPin = rhs.pinnedAt != nil
            if lPin != rPin { return lPin }
            if let lp = lhs.pinnedAt, let rp = rhs.pinnedAt, lp != rp { return lp > rp }
            let lTime = lhs.readAt ?? lhs.addedAt
            let rTime = rhs.readAt ?? rhs.addedAt
            if lTime != rTime { return lTime > rTime }
            return lhs.book.name.localizedStandardCompare(rhs.book.name) == .orderedAscending
        }
    }

    static func orderedHistoryEntries(_ entries: [NovelLibraryEntry]) -> [NovelLibraryEntry] {
        entries.filter { $0.readAt != nil }.sorted { lhs, rhs in
            let lr = lhs.readAt ?? .distantPast
            let rr = rhs.readAt ?? .distantPast
            if lr != rr { return lr > rr }
            return lhs.id < rhs.id
        }
    }

    static func makeEntryCard(
        _ entry: NovelLibraryEntry,
        isHistory: Bool,
        sourceNames: [String: String],
        feature: NovelFeature,
        retainedCovers: RetainedImageStore<NovelImageStore.Key>? = nil
    ) -> PosterCatalogCard {
        let badge: String
        if isHistory {
            badge = entry.anchor?.chapterTitle ?? ""
        } else if entry.pinnedAt != nil {
            badge = "置顶"
        } else {
            badge = entry.anchor?.chapterTitle ?? ""
        }
        let sourceName = sourceNames[entry.book.installationId] ?? ""
        let label = !sourceName.isEmpty ? sourceName : entry.book.author
        return NovelHomeViewController.makePosterCard(
            entry.book,
            feature: feature,
            retainedCovers: retainedCovers,
            textBadge: badge,
            label: label
        )
    }

    private func buildSections() -> [PosterCatalogSection] {
        let allEntries = feature.local.entries
        renderedFavorites = Self.orderedShelfEntries(allEntries)
        renderedHistory = Self.orderedHistoryEntries(allEntries)
        let sourceNames = Dictionary(uniqueKeysWithValues: feature.sources.map { ($0.id, $0.name) })
        retainedCovers.retain(Set((renderedFavorites + renderedHistory).compactMap { entry in
            guard let source = try? feature.source(for: entry.book), !entry.book.coverUrl.isEmpty else { return nil }
            return NovelImageStore.Key(source: source, bookUrl: entry.book.bookUrl, url: entry.book.coverUrl, kind: "cover")
        }))
        return (renderedFavorites.isEmpty ? [] : [
            PosterCatalogSection(
                id: NovelPersonalSectionKind.favorites.rawValue,
                title: NovelPersonalSectionKind.favorites.title,
                hasMore: true,
                statusText: NovelPersonalSectionKind.favorites.emptyText,
                items: renderedFavorites.map { Self.makeEntryCard($0, isHistory: false, sourceNames: sourceNames, feature: feature, retainedCovers: retainedCovers) }
            )
        ]) + [
            PosterCatalogSection(
                id: NovelPersonalSectionKind.history.rawValue,
                title: NovelPersonalSectionKind.history.title,
                hasMore: true,
                actionTitle: renderedHistory.isEmpty ? nil : "清空",
                statusText: NovelPersonalSectionKind.history.emptyText,
                items: renderedHistory.map { Self.makeEntryCard($0, isHistory: true, sourceNames: sourceNames, feature: feature, retainedCovers: retainedCovers) }
            )
        ]
    }

    private func render() {
        guard isViewLoaded else { return }
        applyHomeState(
            sourceID: "library.novel",
            sections: buildSections(),
            isLoading: false,
            hasError: false,
            emptyText: "暂无记录"
        )
        if isPageVisible, let error = feature.error {
            feature.error = nil
            enqueueError(error)
        }
    }
}
#endif
