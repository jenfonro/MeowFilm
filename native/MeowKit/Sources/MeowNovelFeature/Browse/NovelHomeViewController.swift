#if os(iOS)
import UIKit
import Combine
import MeowDebug
import MeowUI

@MainActor
public final class NovelHomeViewController: PosterHomeViewController {
    public var onSelect: ((NovelBook) -> Void)?
    public var onSelectCategory: ((NovelCategoryModel) -> Void)?
    private let feature: NovelFeature
    private let retainedCovers = RetainedImageStore<NovelImageStore.Key>()
    public var discovery: NovelDiscoverySession { feature.discovery }

    public init(feature: NovelFeature, themeProvider: any PageThemeProviding) {
        self.feature = feature
        super.init(configuration: PosterHomeConfiguration(pageAccessibilityID: "novel.home", collectionAccessibilityID: "novel.home.sections", moreIdentifierPrefix: "novel.home.more"), themeProvider: themeProvider)
        pageTitle = "小说"
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        observeDistinct(feature.$sources.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }
        let discoveryChanges = Publishers.MergeMany([
            discovery.$selectedSource.dropFirst().map { _ -> Void in }.eraseToAnyPublisher(),
            discovery.$sections.dropFirst().map { _ -> Void in }.eraseToAnyPublisher(),
            discovery.$loading.removeDuplicates().dropFirst().map { _ -> Void in }.eraseToAnyPublisher(),
            discovery.$error.removeDuplicates().dropFirst().map { _ -> Void in }.eraseToAnyPublisher(),
        ]).eraseToAnyPublisher()
        observe(discoveryChanges, whenVisible: true) { [weak self] in self?.render() }
        observe(discovery.feature.$error.dropFirst().map { _ in }.eraseToAnyPublisher(), whenVisible: true) { [weak self] in
            self?.presentErrors()
        }
        render()
    }

    public override func pageDidBecomeVisible() {
        discovery.activate()
        render()
        super.pageDidBecomeVisible()
    }

    public override func pageDidBecomeHidden() {
        guard !isCoveredByOwnedNovelWeb(feature) else { return }
        discovery.deactivate()
        super.pageDidBecomeHidden()
    }

    public override func pageDidBecomeInactive() {
        discovery.deactivate()
        super.pageDidBecomeInactive()
    }

    public override func didRequestRefresh() {
        discovery.refresh()
    }

    public func presentSourceMenu(from anchor: UIView) {
        let items = discovery.availableSources.map { source in
            PageReorderableMenuItem(id: source.id, title: source.name, isSelected: source.id == discovery.selectedSource?.id, isReorderable: true, accessibilityIdentifier: "novel.source.\(source.id)")
        }
        guard !items.isEmpty else { enqueueNotice(title: "没有可发现书源"); return }
        PagePopupMenu.showReorderable(title: "书源", items: items, from: anchor, theme: theme, maxHeight: 380,
            onSelect: { [weak self] id in self?.discovery.selectSource(id: id) },
            onReorder: { [weak self] ids in self?.persistSourceOrder(ids) })
    }

    private func persistSourceOrder(_ orderedIDs: [String]) {
        let discoverable = Set(discovery.availableSources.map(\.id))
        var ordered = orderedIDs.makeIterator()
        let next = feature.sources.map { source -> NovelSource in
            guard discoverable.contains(source.id), let id = ordered.next() else { return source }
            return feature.sources.first(where: { $0.id == id }) ?? source
        }
        Task {
            do {
                try await feature.sourcesConfig.updateBatch(next.enumerated().map { ($0.element, ["order": .number(Double($0.offset))]) })
                try await feature.refreshSources()
            } catch { enqueueError(error.localizedDescription) }
        }
    }

    public override func didTapSectionMore(sectionID: String) {
        guard let category = discovery.categoryModel(sectionID: sectionID) else { return }
        onSelectCategory?(category)
    }

    public override func didSelectCard(inSection sectionID: String, cardID: String, index: Int) {
        guard let section = discovery.sections.first(where: { $0.id == sectionID }) else { return }
        let book: NovelBook?
        if section.books.indices.contains(index),
           Self.cardID(for: section.books[index]) == cardID {
            book = section.books[index]
        } else {
            book = section.books.first { Self.cardID(for: $0) == cardID }
        }
        guard let book else { return }
        onSelect?(book)
    }

    static func cardID(for book: NovelBook) -> String {
        "\(book.installationId)\u{1F}\(book.bookUrl)"
    }

    static func makePosterCard(
        _ book: NovelBook,
        feature: NovelFeature,
        retainedCovers: RetainedImageStore<NovelImageStore.Key>? = nil,
        textBadge: String = "",
        label: String = ""
    ) -> PosterCatalogCard {
        let source = try? feature.source(for: book)
        let coverKey: NovelImageStore.Key? = if let source, !book.coverUrl.isEmpty {
            NovelImageStore.Key(source: source, bookUrl: book.bookUrl, url: book.coverUrl, kind: "cover")
        } else {
            nil
        }
        let artwork = PosterCatalogArtwork(
            id: coverKey.map { AnyHashable($0) },
            placeholderSymbol: .bookClosed,
            cached: { [weak feature] in
                guard let feature, let source, !book.coverUrl.isEmpty else { return nil }
                if let coverKey, let retained = retainedCovers?.cached(coverKey) { return retained }
                let cached = feature.images.cached(source: source, bookUrl: book.bookUrl, url: book.coverUrl, kind: "cover")
                if let cached, let coverKey { retainedCovers?.keep(cached, for: coverKey) }
                return cached
            },
            load: { [weak feature] in
                guard let feature, let source, !book.coverUrl.isEmpty, feature.accepts(source) else { return nil }
                do {
                    let image = try await feature.images.read(source: source, book: book, url: book.coverUrl, kind: "cover")
                    guard !Task.isCancelled, feature.accepts(source) else { return nil }
                    if let coverKey { retainedCovers?.keep(image, for: coverKey) }
                    return image
                } catch {
                    if !(error is CancellationError) && !Task.isCancelled {
                        DebugRuntime.logError(.novel, sub: "cover", event: "load.failed", error: error, data: .object([
                            "sourceId": .string(source.id),
                            "coverUrl": .string(book.coverUrl)
                        ]), level: .warn)
                    }
                    return nil
                }
            }
        )
        return PosterCatalogCard(
            id: cardID(for: book),
            title: book.name,
            textBadge: textBadge,
            label: label,
            accessibilityIdentifier: "novel.poster.\(book.id)",
            artwork: artwork
        )
    }

    public override func applyTheme() {
        super.applyTheme()
    }

    private func render() {
        guard isViewLoaded else { return }
        let feature = self.feature
        retainedCovers.retain(Set(discovery.sections.flatMap(\.books).compactMap { book in
            guard let source = try? feature.source(for: book), !book.coverUrl.isEmpty else { return nil }
            return NovelImageStore.Key(source: source, bookUrl: book.bookUrl, url: book.coverUrl, kind: "cover")
        }))
        let projected = discovery.sections.map { section in
            PosterCatalogSection(
                id: section.id,
                title: section.title,
                hasMore: !section.options.isEmpty,
                isLoading: section.state == .pending || section.state == .loading,
                statusText: section.statusText,
                items: section.books.map { Self.makePosterCard($0, feature: feature, retainedCovers: retainedCovers) }
            )
        }
        let emptyText = discovery.selectedSource == nil ? "没有可发现书源" : "暂无可用分类"
        applyHomeState(
            sourceID: discovery.selectedSource?.id,
            sections: projected,
            isLoading: discovery.loading,
            hasError: discovery.error != nil,
            emptyText: emptyText,
            errorText: discovery.error
        )
        presentErrors()
    }

    private func presentErrors() {
        guard isPageVisible else { return }
        if let error = discovery.feature.error {
            discovery.feature.error = nil
            enqueueError(error)
        }
    }
}
#endif
