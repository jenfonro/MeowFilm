#if os(iOS)
import UIKit
import Combine
import MeowUI

@MainActor
public final class FilmHomeViewController: PosterHomeViewController {
    public var onSelectCategory: ((FilmCategoryModel) -> Void)?
    public var onSelectPlaybackItem: ((FilmItem, FilmCategory?) -> Void)?
    let model: FilmHomeModel
    private let images: ArtworkImages
    private let listImages = ArtworkListImages()
    var sections: [FilmHomeSection] = []

    public init(model: FilmHomeModel, images: ArtworkImages, themeProvider: any PageThemeProviding) {
        self.model = model
        self.images = images
        super.init(
            configuration: PosterHomeConfiguration(
                pageAccessibilityID: "film.home",
                collectionAccessibilityID: "film.home.sections",
                moreIdentifierPrefix: "film.home.more"
            ),
            themeProvider: themeProvider
        )
        pageTitle = "影视"
        model.isPageVisible = { [weak self] in self?.isPageVisible == true }
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        observeDistinct(model.$hasLoadedSources.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }
        observeDistinct(model.$selectedSourceID.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }
        observeDistinct(model.$homeVideos.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }
        observeDistinct(model.$sections.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }
        observeDistinct(model.$isLoading.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }
        observeDistinct(model.$error.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }
        render()
    }

    public override func pageDidBecomeVisible() {
        model.loadIfNeeded()
        render()
        super.pageDidBecomeVisible()
    }

    public func presentSourceMenu(from anchor: UIView) {
        var items: [PageReorderableMenuItem] = []
        for video in model.homeVideos {
            let id = FilmHomeModel.sourceID(for: video.key)
            items.append(PageReorderableMenuItem(
                id: id, title: video.name, isSelected: !video.isConfigSite && model.selectedSourceID == id,
                isReorderable: true, accessibilityIdentifier: "film.source.\(video.key.siteKey)"
            ))
        }
        PagePopupMenu.showReorderable(
            title: "视频源", items: items, from: anchor, theme: theme, maxHeight: 380,
            onSelect: { [weak self] id in _ = self?.openSourceSelection(id: id) },
            onReorder: { [weak self] ids in self?.handleSourceReorder(ids) }
        )
    }


    @discardableResult
    func openSourceSelection(id: String) -> Bool {
        guard let video = model.videoSource(forSourceID: id) else { return false }
        if video.isConfigSite {
            let cat = model.catSource(for: video.key.installationId)
            return FilmCatConfigWebViewController.present(from: self, cat: cat, title: cat?.name ?? video.name, themeProvider: themeProvider)
        }
        _ = model.selectSource(id: id)
        return true
    }

    private func handleSourceReorder(_ ids: [String]) {
        let videos = model.homeVideos
        let keys = ids.compactMap { id in
            videos.first { FilmHomeModel.sourceID(for: $0.key).utf8.elementsEqual(id.utf8) }?.key
        }
        Task {
            do { try await model.reorderVideos(keys) }
            catch { enqueueError(error.localizedDescription) }
        }
    }

    public override func didRequestRefresh() {
        clearErrorSource("home")
        if model.refresh() == nil { render() }
    }

    public override func retryIfInitialNetworkFailed() {
        guard isPageVisible, model.sections.isEmpty, !model.isLoading else { return }
        guard model.error == .network || model.error == .timeout else { return }
        clearErrorSource("home")
        model.refresh()
    }

    public override func didTapSectionMore(sectionID: String) {
        guard let category = model.categoryModel(sectionID: sectionID) else { return }
        onSelectCategory?(category)
    }

    public override func didSelectCard(inSection sectionID: String, cardID: String, index: Int) {
        guard let section = sections.first(where: { $0.id == sectionID }) else { return }
        let item: FilmItem?
        if section.items.indices.contains(index),
           Self.cardID(for: section.items[index]) == cardID {
            item = section.items[index]
        } else {
            item = section.items.first { Self.cardID(for: $0) == cardID }
        }
        guard let item else { return }
        onSelectPlaybackItem?(item, model.categoryModel(sectionID: sectionID)?.category)
    }

    static func makePosterCard(_ item: FilmItem, images: ArtworkImages, listImages: ArtworkListImages? = nil, textBadge: String = "", label: String = "") -> PosterCatalogCard {
        PosterCatalogCard(
            id: cardID(for: item),
            title: item.title,
            textBadge: textBadge,
            label: label,
            accessibilityIdentifier: "film.poster.\(item.sourceID).\(item.id)",
            artwork: .urls(item.posterURLs, images: images, listImages: listImages)
        )
    }

    static func cardID(for item: FilmItem) -> String {
        if let site = item.entry?.siteEntry {
            let detailID: String
            switch site.detailId {
            case .string(let value): detailID = "s:" + value
            case .number(let value): detailID = "n:" + String(value)
            }
            return ["site", site.sourceKey, site.installationId ?? "", site.siteKey ?? "", detailID]
                .map { "\($0.utf8.count):\($0)" }.joined(separator: "|")
        }
        if let targetID = item.targetID, !targetID.isEmpty {
            return targetID
        }
        return "\(item.sourceID)\u{1F}\(item.id)\u{1F}\(item.kind?.rawValue ?? "")"
    }

    private func render() {
        guard isViewLoaded else { return }
        sections = model.sections
        listImages.retain(Set(sections.flatMap { $0.items }.flatMap(\.posterURLs)))
        let projected = sections.map { section in
            PosterCatalogSection(
                id: section.id,
                title: section.title,
                hasMore: model.supportsCategory(sectionID: section.id),
                statusText: "暂无影片",
                items: section.items.map { Self.makePosterCard($0, images: images, listImages: listImages, textBadge: $0.entry?.textBadge ?? "") }
            )
        }
        applyHomeState(
            sourceID: model.selectedSourceID,
            sections: projected,
            isLoading: model.isLoading,
            hasError: model.error != nil,
            emptyText: model.hasLoadedSources ? "暂无影片" : ""
        )
        syncErrorSource(
            "home",
            message: model.error?.localizedDescription,
            token: model.error.map { AnyHashable(String(describing: $0)) }
        )
    }
}
#endif
