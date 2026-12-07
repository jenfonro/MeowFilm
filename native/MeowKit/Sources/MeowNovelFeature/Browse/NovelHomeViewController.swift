#if os(iOS)
import UIKit
import Combine
import MeowDebug
import MeowUI

@MainActor
public final class NovelHomeViewController: PageViewController {
    public var onSelect: ((NovelBook) -> Void)?
    public var onSelectCategory: ((NovelCategoryModel) -> Void)?
    private let feature: NovelFeature
    public var discovery: NovelDiscoverySession { feature.discovery }
    private let sourceButton = UIButton(type: .system)
    private let sourceBar = UIView()
    private lazy var content = NovelDiscoveryContentViewController(owner: self, themeProvider: themeProvider)

    public init(feature: NovelFeature, themeProvider: any PageThemeProviding) {
        self.feature = feature
        super.init(themeProvider: themeProvider)
        pageTitle = "小说"
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        sourceButton.showsMenuAsPrimaryAction = true
        sourceButton.accessibilityIdentifier = "novel.home.source"
        sourceButton.titleLabel?.font = .systemFont(ofSize: 17, weight: .regular)
        view.accessibilityIdentifier = "novel.home"
        sourceBar.addSubview(sourceButton)
        view.addSubview(sourceBar)
        addChild(content); view.addSubview(content.view); content.didMove(toParent: self)
        for child in [sourceBar, sourceButton, content.view!] { child.translatesAutoresizingMaskIntoConstraints = false }
        NSLayoutConstraint.activate([sourceBar.topAnchor.constraint(equalTo: contentTopAnchor), sourceBar.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor), sourceBar.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor), sourceBar.heightAnchor.constraint(equalToConstant: 48), sourceButton.leadingAnchor.constraint(equalTo: sourceBar.leadingAnchor, constant: 16), sourceButton.trailingAnchor.constraint(lessThanOrEqualTo: sourceBar.trailingAnchor, constant: -16), sourceButton.centerYAnchor.constraint(equalTo: sourceBar.centerYAnchor), sourceButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 44), content.view.topAnchor.constraint(equalTo: sourceBar.bottomAnchor), content.view.leadingAnchor.constraint(equalTo: view.leadingAnchor), content.view.trailingAnchor.constraint(equalTo: view.trailingAnchor), content.view.bottomAnchor.constraint(equalTo: view.bottomAnchor)])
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
        content.noticeHost = noticeHost
        discovery.activate()
        render()
        super.pageDidBecomeVisible()
    }

    public override func pageDidBecomeHidden() {
        discovery.deactivate()
        super.pageDidBecomeHidden()
    }

    public override func pageDidBecomeInactive() {
        discovery.deactivate()
        super.pageDidBecomeInactive()
    }

    public func didRequestRefresh() {
        clearErrorSource("discovery")
        discovery.refresh()
    }

    public func didDisplaySection(sectionID: String) {
        discovery.admitSection(id: sectionID)
    }

    public func didTapSectionMore(sectionID: String) {
        guard let category = discovery.categoryModel(sectionID: sectionID) else { return }
        onSelectCategory?(category)
    }

    public func didSelectCard(inSection sectionID: String, cardID: String, index: Int) {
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
            placeholderSymbol: "book.closed",
            cached: { [weak feature] in
                guard let feature, let source, !book.coverUrl.isEmpty else { return nil }
                return feature.images.cached(source: source, bookUrl: book.bookUrl, url: book.coverUrl, kind: "cover")
            },
            load: { [weak feature] in
                guard let feature, let source, !book.coverUrl.isEmpty, feature.accepts(source) else { return nil }
                do {
                    let image = try await feature.images.read(source: source, book: book, url: book.coverUrl, kind: "cover")
                    guard !Task.isCancelled, feature.accepts(source) else { return nil }
                    return image
                } catch {
                    if (error as? NovelError) == .imageReleaseFailed {
                        feature.error = error.localizedDescription
                    }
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
        guard isViewLoaded else { return }
        sourceBar.backgroundColor = UIColor(theme.surface)
        sourceButton.tintColor = UIColor(theme.ink)
        content.applyTheme()
    }

    private func render() {
        guard isViewLoaded else { return }
        sourceButton.setTitle(discovery.selectedSource?.name ?? "书源", for: .normal)
        sourceButton.tintColor = UIColor(theme.ink)
        sourceButton.menu = UIMenu(children: discovery.availableSources.map { source in
            UIAction(title: source.name, state: source.id == discovery.selectedSource?.id ? .on : .off) { [weak self] _ in self?.discovery.selectSource(id: source.id) }
        })
        let feature = self.feature
        let projected = discovery.sections.map { section in
            PosterCatalogSection(
                id: section.id,
                title: section.title,
                hasMore: !section.options.isEmpty,
                isLoading: section.state == .pending || section.state == .loading,
                statusText: section.statusText,
                items: section.books.map { Self.makePosterCard($0, feature: feature) }
            )
        }
        let emptyText = discovery.selectedSource == nil ? "没有可发现书源" : "暂无可用分类"
        content.applyHomeState(
            sourceID: discovery.selectedSource.map { "\($0.id)\u{1F}\($0.revision)" },
            sections: projected,
            isLoading: discovery.loading,
            hasError: discovery.error != nil,
            emptyText: emptyText
        )
        presentErrors()
    }

    private func presentErrors() {
        guard isPageVisible else { return }
        syncErrorSource("discovery", message: discovery.error, retry: { [weak self] in
            self?.discovery.retry()
        })
        if let error = discovery.feature.error {
            discovery.feature.error = nil
            enqueueError(error)
        }
    }
}
#endif
