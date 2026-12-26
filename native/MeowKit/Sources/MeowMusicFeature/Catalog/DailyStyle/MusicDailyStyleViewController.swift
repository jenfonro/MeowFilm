#if os(iOS)
import MeowMusicPlatform
import MeowMusicNativeService
import MeowContracts
import UIKit
import Combine
import MeowUI

/// Pure UIKit daily style editor reusing `FilterTagRows` wrapping geometry.
@MainActor
public final class MusicDailyStyleViewController: PageViewController {
    private var done: PageHeaderTextButton?
    let model: MusicDailyStyleViewModel
    private let scrollView = UIScrollView()
    private let contentStack = UIStackView()
    private let categoryWrap = WrappingFilterTagsView()
    private let tagWrap = WrappingFilterTagsView()

    public init(
        page: MusicPublicBrowseViewModel,
        catalog: MusicCatalogService,
        accounts: MusicAccountAccessStore,
        themeProvider: any PageThemeProviding
    ) {
        model = MusicDailyStyleViewModel(page: page, catalog: catalog, accounts: accounts)
        super.init(themeProvider: themeProvider)
        pageTitle = "选择推荐风格"
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        let done = PageHeaderTextButton(title: "完成") { [weak self] in self?.save() }
        self.done = done
        pageHeader.setLeading(PageHeaderButton(
            image: PageIcon.image(.close, size: 18), accessibilityLabel: "关闭"
        ) { [weak self] in self?.close() })
        pageHeader.setTrailing([done])

        scrollView.backgroundColor = .clear
        scrollView.alwaysBounceVertical = true
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(scrollView)
        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: contentTopAnchor),
            scrollView.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])

        contentStack.axis = .vertical
        contentStack.alignment = .fill
        contentStack.spacing = 20
        contentStack.isLayoutMarginsRelativeArrangement = true
        contentStack.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 16, leading: 16, bottom: 24, trailing: 16)
        contentStack.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(contentStack)
        NSLayoutConstraint.activate([
            contentStack.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor),
            contentStack.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor),
            contentStack.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor),
            contentStack.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor),
            contentStack.widthAnchor.constraint(equalTo: scrollView.frameLayoutGuide.widthAnchor),
        ])

        contentStack.addArrangedSubview(categoryWrap)
        contentStack.addArrangedSubview(tagWrap)

        observeDistinct(model.$categories.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }
        observeDistinct(model.$choices.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }
        observeDistinct(model.$category.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }
        observeDistinct(model.$working.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }
        observeDistinct(model.$error.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }
        observeDistinct(model.$saved.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }

        render()
    }

    public override func pageDidBecomeActive() { model.loadIfNeeded() }
    public override func pageDidBecomeVisible() { render() }
    public override func pageDidBecomeInactive() { model.close() }

    public override func applyTheme() {
        super.applyTheme()
        guard isViewLoaded else { return }
        categoryWrap.applyTheme(theme)
        tagWrap.applyTheme(theme)
    }

    private func render() {
        guard isViewLoaded else { return }
        let categories = model.available ? model.categories : []
        let enabled = model.available && !model.working
        done?.isBusy = model.working

        categoryWrap.isHidden = categories.isEmpty
        categoryWrap.configure(filters: categories.map { FilterTag(id: $0.id, title: $0.name) }, selectedID: model.category, theme: theme) { [weak model] id in
            model?.selectCategory(id)
        }

        if let activeCategory = categories.first(where: { $0.id == model.category }) {
            tagWrap.isHidden = false
            tagWrap.configure(filters: activeCategory.tags.map { FilterTag(id: $0.id, title: $0.name) },
                selectedID: model.selected.first ?? "", theme: theme) { [weak model] id in model?.selectTag(id) }
        } else {
            tagWrap.isHidden = true
            tagWrap.configure(filters: [], selectedID: "", theme: theme) { _ in }
        }

        done?.isEnabled = model.canSave
        if let error = model.error {
            syncErrorSource("dailyStyle", message: error, acknowledged: { [weak self, weak model] in
                self?.clearErrorSource("dailyStyle")
                model?.dismissError(error)
            })
        } else {
            clearErrorSource("dailyStyle")
        }
        if isPageVisible, model.saved {
            model.acknowledgeSave()
            (navigationController ?? self).dismissSelf(animated: true)
        }
    }

    private func save() { model.save() }
    private func close() { (navigationController ?? self).dismissSelf(animated: true) }
}

#endif
