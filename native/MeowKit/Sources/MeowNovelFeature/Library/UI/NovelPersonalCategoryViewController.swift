#if os(iOS)
import Combine
import UIKit
import MeowDebug
import MeowUI

@MainActor
public final class NovelPersonalCategoryViewController: PosterCategoryViewController {
    public var onSelectBook: ((NovelBook) -> Void)?

    public let sectionKind: NovelPersonalSectionKind
    public let feature: NovelFeature
    private lazy var clearButton = PageHeaderTextButton(title: "清空") { [weak self] in
        self?.requestClearHistory()
    }
    var renderedEntries: [NovelLibraryEntry] = []

    public init(
        kind: NovelPersonalSectionKind,
        feature: NovelFeature,
        themeProvider: any PageThemeProviding
    ) {
        self.sectionKind = kind
        self.feature = feature
        super.init(
            configuration: PosterCategoryConfiguration(
                pageAccessibilityID: "library.novel.\(kind.rawValue)",
                collectionAccessibilityID: "library.novel.\(kind.rawValue).grid",
                filterIdentifierPrefix: "library.novel.\(kind.rawValue)",
                moreButtonAccessibilityID: "library.novel.\(kind.rawValue).more",
                loadingAccessibilityID: "library.novel.\(kind.rawValue).loading",
                emptyText: kind.emptyText
            ),
            themeProvider: themeProvider
        )
        pageTitle = kind.title
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        clearButton.accessibilityIdentifier = "library.novel.history.clear"
        let changes = Publishers.Merge(
            feature.$local.dropFirst().map { _ -> Void in },
            feature.$sources.dropFirst().map { _ -> Void in }
        ).eraseToAnyPublisher()
        observe(changes, whenVisible: true) { [weak self] in self?.render() }
        render()
    }

    public override func pageDidBecomeVisible() {
        render()
        super.pageDidBecomeVisible()
    }

    public override func didSelectCard(cardID: String, index: Int) {
        let entry: NovelLibraryEntry?
        if renderedEntries.indices.contains(index),
           NovelHomeViewController.cardID(for: renderedEntries[index].book) == cardID {
            entry = renderedEntries[index]
        } else {
            entry = renderedEntries.first { NovelHomeViewController.cardID(for: $0.book) == cardID }
        }
        guard let entry else { return }
        onSelectBook?(entry.book)
    }

    public override func didRequestRefresh() {
        let feature = self.feature
        runPageTask(key: "novel.category.reload") { [weak self] in
            do {
                try await feature.reloadLocal()
                self?.render()
            } catch { self?.enqueueError(error.localizedDescription) }
        }
    }

    func requestClearHistory() {
        guard sectionKind == .history, canPresentPageAlert, !renderedEntries.isEmpty else { return }
        presentPageConfirmation(
            title: "清空小说历史记录？",
            confirmTitle: "清空",
            destructive: true,
            onConfirm: { [weak self] in
                guard let self else { return }
                let feature = self.feature
                self.runPageTask { [weak self] in
                    do {
                        try await feature.clearHistory()
                    } catch {
                        self?.enqueueError(error.localizedDescription)
                    }
                }
            }
        )
    }

    private func render() {
        guard isViewLoaded else { return }
        let allEntries = feature.local.entries
        let isHistory = sectionKind == .history
        renderedEntries = isHistory
            ? NovelPersonalLibraryViewController.orderedHistoryEntries(allEntries)
            : NovelPersonalLibraryViewController.orderedShelfEntries(allEntries)
        pageHeader.setTrailing(isHistory && !renderedEntries.isEmpty ? [clearButton] : [])
        let sourceNames = Dictionary(uniqueKeysWithValues: feature.sources.map { ($0.id, $0.name) })
        let cards = renderedEntries.map {
            NovelPersonalLibraryViewController.makeEntryCard(
                $0,
                isHistory: isHistory,
                sourceNames: sourceNames,
                feature: feature
            )
        }
        applyCategoryState(
            filterRows: [],
            cards: cards,
            isLoading: false,
            hasMore: false,
            hasError: false
        )
    }
}
#endif
