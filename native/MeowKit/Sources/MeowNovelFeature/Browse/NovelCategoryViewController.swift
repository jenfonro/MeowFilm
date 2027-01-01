#if os(iOS)
import UIKit
import Combine
import MeowDebug
import MeowUI

@MainActor
public final class NovelCategoryViewController: PosterCategoryViewController {
    public var onSelectItem: ((NovelBook) -> Void)?
    public let model: NovelCategoryModel
    private let feature: NovelFeature
    private let retainedCovers = RetainedImageStore<NovelImageStore.Key>()
    var renderedBooks: [NovelBook] = []

    public init(model: NovelCategoryModel, feature: NovelFeature, themeProvider: any PageThemeProviding) {
        self.model = model
        self.feature = feature
        super.init(
            configuration: PosterCategoryConfiguration(
                pageAccessibilityID: "novel.category.\(model.sectionID)",
                collectionAccessibilityID: "novel.category.grid",
                filterIdentifierPrefix: "novel.category",
                moreButtonAccessibilityID: "novel.category.more",
                loadingAccessibilityID: "novel.category.loading",
                emptyText: "暂无书籍"
            ),
            themeProvider: themeProvider
        )
        pageTitle = model.title
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        observeDistinct(model.$books.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }
        observeDistinct(model.$isLoading.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }
        observeDistinct(model.$selectedOptionID.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }
        observeDistinct(model.$error.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }
        observe(feature.$error.dropFirst().map { _ in }.eraseToAnyPublisher(), whenVisible: true) { [weak self] in
            self?.presentErrors()
        }
        render()
    }

    public override func pageDidBecomeVisible() {
        model.loadIfNeeded()
        render()
        super.pageDidBecomeVisible()
    }

    public override func pageDidBecomeHidden() {
        guard !isCoveredByOwnedNovelWeb(feature) else { return }
        model.setWebActive(false)
        super.pageDidBecomeHidden()
    }

    public override func pageDidBecomeInactive() {
        model.setWebActive(false)
        super.pageDidBecomeInactive()
        let model = model
        Task { await model.close() }
    }

    public override func didSelectCard(cardID: String, index: Int) {
        let book: NovelBook?
        if renderedBooks.indices.contains(index),
           NovelHomeViewController.cardID(for: renderedBooks[index]) == cardID {
            book = renderedBooks[index]
        } else {
            book = renderedBooks.first { NovelHomeViewController.cardID(for: $0) == cardID }
        }
        guard let book else { return }
        onSelectItem?(book)
    }

    public override func didSelectFilter(rowID: String, value: String) {
        model.selectOption(value)
    }

    public override func didRequestRefresh() {
        model.refresh()
    }

    public override func didRequestLoadMore() {
        model.loadMore()
    }

    private func render() {
        guard isViewLoaded else { return }
        renderedBooks = model.books
        retainedCovers.retain(Set(renderedBooks.compactMap { book in
            guard let source = try? feature.source(for: book), !book.coverUrl.isEmpty else { return nil }
            return NovelImageStore.Key(source: source, bookUrl: book.bookUrl, url: book.coverUrl, kind: "cover")
        }))
        let filterRows: [PosterCategoryFilterRowModel] = if model.options.count > 1 {
            [
                PosterCategoryFilterRowModel(
                    id: "category",
                    title: "分类",
                    selectedID: model.selectedOptionID,
                    options: model.options.map { FilterTag(id: $0.id, title: $0.title) }
                )
            ]
        } else {
            []
        }
        let cards = renderedBooks.map { NovelHomeViewController.makePosterCard($0, feature: feature, retainedCovers: retainedCovers) }
        applyCategoryState(
            filterRows: filterRows,
            cards: cards,
            isLoading: model.isLoading,
            hasMore: model.hasMore,
            hasError: model.error != nil,
            errorText: model.error
        )
        presentErrors()
    }

    private func presentErrors() {
        guard isPageVisible else { return }
        if let error = feature.error {
            feature.error = nil
            enqueueError(error)
        }
    }

    deinit {
        let model = model
        Task { await model.close() }
    }
}
#endif
