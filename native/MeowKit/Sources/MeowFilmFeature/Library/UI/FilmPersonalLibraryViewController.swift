#if os(iOS)
import Combine
import UIKit
import MeowContracts
import MeowDebug
import MeowUI

public enum PersonalLibrarySectionKind: String, Sendable {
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
public final class FilmPersonalLibraryViewController: PosterHomeViewController {
    public var onSelectItem: ((FilmItem) -> Void)?
    public var onSelectSection: ((PersonalLibrarySectionKind) -> Void)?

    public let library: FilmLibrary
    public let history: FilmHistoryModel
    private let images: ArtworkImages
    private let listImages = ArtworkListImages()
    var renderedFavorites: [FilmItem] = []
    var renderedHistory: [FilmItem] = []
    public override var usesPageHeader: Bool { false }

    public init(
        library: FilmLibrary,
        history: FilmHistoryModel,
        images: ArtworkImages,
        themeProvider: any PageThemeProviding
    ) {
        self.library = library
        self.history = history
        self.images = images
        super.init(
            configuration: PosterHomeConfiguration(
                pageAccessibilityID: "library.film",
                collectionAccessibilityID: "library.film.sections",
                moreIdentifierPrefix: "library.film.more",
                showsCardLabels: true
            ),
            themeProvider: themeProvider
        )
        pageTitle = "影视"
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        observeDistinct(library.$favoriteItems.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }
        observeDistinct(library.$loadError.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }
        observeDistinct(history.$items.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }
        observeDistinct(history.$isLoading.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }
        observeDistinct(history.$error.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }
        render()
    }

    public override func pageDidBecomeVisible() {
        history.reload()
        render()
        super.pageDidBecomeVisible()
    }

    public override func didRequestRefresh() {
        clearErrorSource("film.history")
        if history.isLoading { render(); return }
        history.reload()
    }

    public override func didTapSectionMore(sectionID: String) {
        guard let kind = PersonalLibrarySectionKind(rawValue: sectionID) else { return }
        onSelectSection?(kind)
    }

    public override func didTapSectionAction(sectionID: String) {
        guard sectionID == PersonalLibrarySectionKind.history.rawValue else { return }
        requestClearHistory()
    }

    public override func didSelectCard(inSection sectionID: String, cardID: String, index: Int) {
        let source = sectionID == PersonalLibrarySectionKind.favorites.rawValue ? renderedFavorites : renderedHistory
        let item: FilmItem?
        if source.indices.contains(index), FilmHomeViewController.cardID(for: source[index]) == cardID {
            item = source[index]
        } else {
            item = source.first { FilmHomeViewController.cardID(for: $0) == cardID }
        }
        guard let item else { return }
        onSelectItem?(item)
    }

    public func requestClearHistory() {
        guard canPresentPageAlert, !history.items.isEmpty else { return }
        presentPageConfirmation(
            title: "清空影视历史记录？",
            confirmTitle: "清空",
            destructive: true,
            onConfirm: { [weak self] in
                guard let self else { return }
                let history = self.history
                self.runPageTask { [weak self] in
                    do {
                        try await history.clearAll()
                    } catch {
                        if error is CancellationError || (error as? CancellationErrorRepresentable)?.isCancellationError == true || !((self?.isPageActive) ?? false) { return }
                        self?.enqueueError(error.localizedDescription)
                    }
                }
            }
        )
    }

    static func makeFavoriteCard(_ item: FilmItem, images: ArtworkImages, listImages: ArtworkListImages? = nil) -> PosterCatalogCard {
        let badge = item.score.isEmpty ? (item.entry?.textBadge ?? "") : item.score
        return FilmHomeViewController.makePosterCard(item, images: images, listImages: listImages, textBadge: badge, label: item.subtitle)
    }

    static func makeHistoryCard(_ item: FilmItem, images: ArtworkImages, listImages: ArtworkListImages? = nil) -> PosterCatalogCard {
        let badge = item.entry?.textBadge ?? ""
        let label = item.entry?.siteLabel ?? item.subtitle
        return FilmHomeViewController.makePosterCard(item, images: images, listImages: listImages, textBadge: badge, label: label)
    }

    private func render() {
        guard isViewLoaded else { return }
        renderedFavorites = library.favoriteItems
        renderedHistory = history.items
        listImages.retain(Set((renderedFavorites + renderedHistory).flatMap(\.posterURLs)))
        let sections = (renderedFavorites.isEmpty ? [] : [
            PosterCatalogSection(
                id: PersonalLibrarySectionKind.favorites.rawValue,
                title: PersonalLibrarySectionKind.favorites.title,
                hasMore: true,
                statusText: PersonalLibrarySectionKind.favorites.emptyText,
                items: renderedFavorites.map { Self.makeFavoriteCard($0, images: images, listImages: listImages) }
            )
        ]) + [
            PosterCatalogSection(
                id: PersonalLibrarySectionKind.history.rawValue,
                title: PersonalLibrarySectionKind.history.title,
                hasMore: true,
                actionTitle: renderedHistory.isEmpty ? nil : "清空",
                statusText: PersonalLibrarySectionKind.history.emptyText,
                items: renderedHistory.map { Self.makeHistoryCard($0, images: images, listImages: listImages) }
            )
        ]
        applyHomeState(
            sourceID: "library.film",
            sections: sections,
            isLoading: history.isLoading,
            hasError: history.error != nil || library.loadError != nil,
            emptyText: "暂无记录"
        )
        syncErrorSource(
            "film.history",
            message: history.error?.localizedDescription ?? library.loadError?.localizedDescription
        )
    }
}

@MainActor
public final class FilmPersonalCategoryViewController: PosterCategoryViewController {
    public var onSelectItem: ((FilmItem) -> Void)?

    public let sectionKind: PersonalLibrarySectionKind
    public let library: FilmLibrary
    public let history: FilmHistoryModel
    private let images: ArtworkImages
    private let listImages = ArtworkListImages()
    private lazy var clearButton = PageHeaderTextButton(title: "清空") { [weak self] in
        self?.requestClearHistory()
    }
    var renderedItems: [FilmItem] = []

    public init(
        kind: PersonalLibrarySectionKind,
        library: FilmLibrary,
        history: FilmHistoryModel,
        images: ArtworkImages,
        themeProvider: any PageThemeProviding
    ) {
        self.sectionKind = kind
        self.library = library
        self.history = history
        self.images = images
        super.init(
            configuration: PosterCategoryConfiguration(
                pageAccessibilityID: "library.film.\(kind.rawValue)",
                collectionAccessibilityID: "library.film.\(kind.rawValue).grid",
                filterIdentifierPrefix: "library.film.\(kind.rawValue)",
                moreButtonAccessibilityID: "library.film.\(kind.rawValue).more",
                loadingAccessibilityID: "library.film.\(kind.rawValue).loading",
                emptyText: kind.emptyText,
                showsCardLabels: true
            ),
            themeProvider: themeProvider
        )
        pageTitle = kind.title
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        clearButton.accessibilityIdentifier = "library.film.history.clear"
        if sectionKind == .favorites {
            observeDistinct(library.$favoriteItems.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }
        } else {
            observeDistinct(history.$items.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }
            observeDistinct(history.$isLoading.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }
            observeDistinct(history.$hasMore.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }
            observeDistinct(history.$error.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }
        }
        render()
    }

    public override func pageDidBecomeVisible() {
        if sectionKind == .history {
            history.loadIfNeeded()
        }
        render()
        super.pageDidBecomeVisible()
    }

    public override func didSelectCard(cardID: String, index: Int) {
        let item: FilmItem?
        if renderedItems.indices.contains(index), FilmHomeViewController.cardID(for: renderedItems[index]) == cardID {
            item = renderedItems[index]
        } else {
            item = renderedItems.first { FilmHomeViewController.cardID(for: $0) == cardID }
        }
        guard let item else { return }
        onSelectItem?(item)
    }

    public override func didRequestRefresh() {
        if sectionKind == .history {
            clearErrorSource("film.history.category")
            if history.isLoading { render(); return }
            history.reload()
        } else {
            render()
        }
    }

    public override func didRequestLoadMore() {
        if sectionKind == .history {
            clearErrorSource("film.history.category")
            history.loadMore()
        }
    }

    private func requestClearHistory() {
        guard sectionKind == .history, canPresentPageAlert, !history.items.isEmpty else { return }
        presentPageConfirmation(
            title: "清空影视历史记录？",
            confirmTitle: "清空",
            destructive: true,
            onConfirm: { [weak self] in
                guard let self else { return }
                let history = self.history
                self.runPageTask { [weak self] in
                    do {
                        try await history.clearAll()
                    } catch {
                        if error is CancellationError || (error as? CancellationErrorRepresentable)?.isCancellationError == true || !((self?.isPageActive) ?? false) { return }
                        self?.enqueueError(error.localizedDescription)
                    }
                }
            }
        )
    }

    private func render() {
        guard isViewLoaded else { return }
        switch sectionKind {
        case .favorites:
            renderedItems = library.favoriteItems
            listImages.retain(Set(renderedItems.flatMap(\.posterURLs)))
            pageHeader.setTrailing([])
            applyCategoryState(
                filterRows: [],
                cards: renderedItems.map { FilmPersonalLibraryViewController.makeFavoriteCard($0, images: images, listImages: listImages) },
                isLoading: false,
                hasMore: false,
                hasError: library.loadError != nil
            )
            syncErrorSource("film.history.category", message: library.loadError?.localizedDescription)

        case .history:
            renderedItems = history.items
            listImages.retain(Set(renderedItems.flatMap(\.posterURLs)))
            pageHeader.setTrailing(renderedItems.isEmpty ? [] : [clearButton])
            applyCategoryState(
                filterRows: [],
                cards: renderedItems.map { FilmPersonalLibraryViewController.makeHistoryCard($0, images: images, listImages: listImages) },
                isLoading: history.isLoading,
                hasMore: history.hasMore,
                hasError: history.error != nil
            )
            syncErrorSource(
                "film.history.category",
                message: history.error?.localizedDescription
            )
        }
    }
}

#endif
