#if os(iOS)
import UIKit

public struct PosterCategoryFilterRowModel: Equatable, Sendable {
    public let id: String
    public let title: String
    public let selectedID: String
    public let options: [FilterTag]

    public init(id: String, title: String, selectedID: String, options: [FilterTag]) {
        self.id = id
        self.title = title
        self.selectedID = selectedID
        self.options = options
    }
}

public struct PosterCategoryConfiguration: Sendable {
    public let pageAccessibilityID: String
    public let collectionAccessibilityID: String
    public let filterIdentifierPrefix: String
    public let moreButtonAccessibilityID: String
    public let loadingAccessibilityID: String
    public let emptyText: String

    public let showsCardLabels: Bool

    public init(
        pageAccessibilityID: String,
        collectionAccessibilityID: String,
        filterIdentifierPrefix: String,
        moreButtonAccessibilityID: String,
        loadingAccessibilityID: String,
        emptyText: String,
        showsCardLabels: Bool = false
    ) {
        self.pageAccessibilityID = pageAccessibilityID
        self.collectionAccessibilityID = collectionAccessibilityID
        self.filterIdentifierPrefix = filterIdentifierPrefix
        self.moreButtonAccessibilityID = moreButtonAccessibilityID
        self.loadingAccessibilityID = loadingAccessibilityID
        self.emptyText = emptyText
        self.showsCardLabels = showsCardLabels
    }
}

@MainActor
open class PosterCategoryViewController: PageViewController, UICollectionViewDelegate {
    private let configuration: PosterCategoryConfiguration
    private let filtersSection = FilterSectionView()
    private let filtersClipContainer = UIView()
    private lazy var filtersClipHeight = filtersClipContainer.heightAnchor.constraint(equalToConstant: 0)
    private let filters = UIStackView()
    private let collapseToggle = FilterCollapseToggleButton(type: .system)
    private lazy var collapseToggleHeight = collapseToggle.heightAnchor.constraint(equalToConstant: 0)
    private let filtersFadeMask = CAGradientLayer()
    private var filterLayoutWidth: CGFloat = -1
    private var filterViews: [String: PosterCategoryFilterRow] = [:]
    private var filterHeights: [String: NSLayoutConstraint] = [:]
    private var isFiltersExpanded = false
    private var visibleFilterRowIDs: [String] = []
    private var currentLabelColumnWidth = PosterCategoryFilterRow.minimumColumnWidth
    private var collapseAnimator: UIViewPropertyAnimator?
    private let empty = UILabel()

    private var renderedFilterRows: [PosterCategoryFilterRowModel] = []
    private var isCategoryLoading = false
    private var categoryHasMore = true
    private var categoryHasError = false
    private var themeables = ThemeableRegistry()

    private var projection = IndexedDiffableProjection<Int, String, PosterCatalogCard>()
    private var dataSource: UICollectionViewDiffableDataSource<Int, String>!
    private lazy var collection = UICollectionView(frame: .zero, collectionViewLayout: makeLayout())

    public init(configuration: PosterCategoryConfiguration, themeProvider: any PageThemeProviding) {
        self.configuration = configuration
        super.init(themeProvider: themeProvider)
    }

    open override func viewDidLoad() {
        super.viewDidLoad()
        view.accessibilityIdentifier = configuration.pageAccessibilityID
        filters.axis = .vertical
        filtersClipContainer.clipsToBounds = true
        filtersFadeMask.colors = [UIColor.black.cgColor, UIColor.black.cgColor, UIColor.clear.cgColor]
        filtersFadeMask.startPoint = CGPoint(x: 0.5, y: 0)
        filtersFadeMask.endPoint = CGPoint(x: 0.5, y: 1)
        collapseToggle.setImage(PageIcon.image(.down, size: 16), for: .normal)
        collapseToggle.tintColor = UIColor(theme.muted)
        collapseToggle.accessibilityIdentifier = "\(configuration.filterIdentifierPrefix).filters.toggle"
        collapseToggle.isHidden = true
        collapseToggle.addAction(UIAction { [weak self] _ in self?.toggleFiltersExpanded() }, for: .touchUpInside)
        filtersSection.toggle = collapseToggle
        collection.backgroundColor = .clear
        collection.alwaysBounceVertical = true
        collection.delaysContentTouches = false
        collection.delegate = self
        collection.accessibilityIdentifier = configuration.collectionAccessibilityID
        collection.register(PosterCatalogCell.self, forCellWithReuseIdentifier: PosterCatalogCell.reuseIdentifier)
        collection.register(
            PosterCategoryFooterView.self,
            forSupplementaryViewOfKind: UICollectionView.elementKindSectionFooter,
            withReuseIdentifier: PosterCategoryFooterView.reuseIdentifier
        )
        dataSource = UICollectionViewDiffableDataSource(collectionView: collection) { [weak self] view, path, id in
            guard let self, let card = self.projection[id] else { return nil }
            let cell = view.dequeueReusableCell(withReuseIdentifier: PosterCatalogCell.reuseIdentifier, for: path)
            if let poster = cell as? PosterCatalogCell {
                poster.configure(card: card, theme: self.theme, loadArtwork: self.isPageVisible)
                self.themeables.register(poster)
            }
            return cell
        }
        dataSource.supplementaryViewProvider = { [weak self] view, kind, path in
            guard let self, kind == UICollectionView.elementKindSectionFooter else { return nil }
            let footer = view.dequeueReusableSupplementaryView(
                ofKind: kind,
                withReuseIdentifier: PosterCategoryFooterView.reuseIdentifier,
                for: path
            )
            if let footer = footer as? PosterCategoryFooterView {
                self.configureFooter(footer)
                self.themeables.register(footer)
            }
            return footer
        }
        collection.refreshControl = UIRefreshControl()
        collection.refreshControl?.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            guard self.isPageVisible else {
                self.collection.refreshControl?.endRefreshing()
                return
            }
            self.didRequestRefresh()
        }, for: .valueChanged)

        empty.font = .systemFont(ofSize: 15)
        empty.textAlignment = .center
        empty.text = configuration.emptyText
        collection.backgroundView = empty

        view.addSubview(collection)
        view.addSubview(filtersSection)
        filtersSection.addSubview(filtersClipContainer)
        filtersSection.addSubview(collapseToggle)
        filtersClipContainer.addSubview(filters)
        for child in [collection, filtersSection, filtersClipContainer, collapseToggle, filters] {
            child.translatesAutoresizingMaskIntoConstraints = false
        }
        NSLayoutConstraint.activate([
            filtersSection.topAnchor.constraint(equalTo: contentTopAnchor),
            filtersSection.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            filtersSection.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
            filtersClipContainer.topAnchor.constraint(equalTo: filtersSection.topAnchor),
            filtersClipContainer.leadingAnchor.constraint(equalTo: filtersSection.leadingAnchor),
            filtersClipContainer.trailingAnchor.constraint(equalTo: filtersSection.trailingAnchor),
            filtersClipHeight,
            filters.widthAnchor.constraint(equalTo: filtersClipContainer.widthAnchor),
            filters.topAnchor.constraint(equalTo: filtersClipContainer.topAnchor),
            filters.leadingAnchor.constraint(equalTo: filtersClipContainer.leadingAnchor),
            filters.trailingAnchor.constraint(equalTo: filtersClipContainer.trailingAnchor),
            collapseToggle.topAnchor.constraint(equalTo: filtersClipContainer.bottomAnchor),
            collapseToggle.bottomAnchor.constraint(equalTo: filtersSection.bottomAnchor),
            collapseToggle.centerXAnchor.constraint(equalTo: filtersSection.centerXAnchor),
            collapseToggle.widthAnchor.constraint(equalToConstant: 64),
            collapseToggleHeight,
            collection.topAnchor.constraint(equalTo: filtersSection.bottomAnchor),
            collection.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            collection.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
            collection.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
    }

    open override func pageDidBecomeVisible() {
        super.pageDidBecomeVisible()
        resumeVisibleArtworks()
    }

    open override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if filterLayoutWidth != filtersClipContainer.bounds.width {
            updateFilterLayout(animated: false)
        }
    }

    open override func pageDidBecomeHidden() {
        collection.refreshControl?.endRefreshing()
        resetPressFeedback()
        super.pageDidBecomeHidden()
    }

    open override func viewWillTransition(to size: CGSize, with coordinator: any UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        coordinator.animate(alongsideTransition: { _ in
            self.updateFilterLayout(animated: false)
        })
    }

    open override func applyTheme() {
        super.applyTheme()
        guard isViewLoaded, dataSource != nil else { return }
        empty.textColor = UIColor(theme.muted)
        collection.refreshControl?.tintColor = UIColor(theme.accent)
        collapseToggle.tintColor = UIColor(theme.muted)
        themeables.apply(theme)
        for model in renderedFilterRows {
            if let rowView = filterViews[model.id] {
                configureFilter(rowView, model: model)
            }
        }
        updateFilterLayout(animated: false)
    }

    public func applyCategoryState(
        filterRows: [PosterCategoryFilterRowModel],
        cards: [PosterCatalogCard],
        isLoading: Bool,
        hasMore: Bool,
        hasError: Bool,
        errorText: String? = nil
    ) {
        guard isViewLoaded, dataSource != nil else { return }
        isCategoryLoading = isLoading
        categoryHasMore = hasMore
        categoryHasError = hasError
        if renderedFilterRows != filterRows {
            renderedFilterRows = filterRows
            renderFilters(rows: filterRows)
        }
        if projection.items != cards || dataSource.snapshot().sectionIdentifiers.isEmpty {
            let reset = !projection.items.isEmpty && cards.isEmpty
            let update = projection.update(section: 0, items: cards, id: { $0.id })
            dataSource.applyIfNeeded(update, animatingDifferences: false)
            if reset { collection.setContentOffset(.zero, animated: false) }
        }
        empty.text = hasError ? errorText : configuration.emptyText
        empty.isHidden = !cards.isEmpty || isLoading || (hasError && errorText == nil)
        if !isLoading { collection.refreshControl?.endRefreshing() }
        updateVisibleFooters()
    }

    open func didSelectCard(cardID: String, index: Int) {}
    open func didSelectFilter(rowID: String, value: String) {}
    open func didRequestRefresh() {}
    open func didRequestLoadMore() {}

    private func configureFooter(_ footer: PosterCategoryFooterView) {
        footer.configure(
            moreAccessibilityID: configuration.moreButtonAccessibilityID,
            loadingAccessibilityID: configuration.loadingAccessibilityID,
            isLoading: isCategoryLoading,
            hasItems: !projection.items.isEmpty,
            hasMore: categoryHasMore,
            hasError: categoryHasError,
            theme: theme,
            onLoadMore: { [weak self] in self?.didRequestLoadMore() }
        )
    }

    private func updateVisibleFooters() {
        for path in collection.indexPathsForVisibleSupplementaryElements(ofKind: UICollectionView.elementKindSectionFooter) {
            if let footer = collection.supplementaryView(
                forElementKind: UICollectionView.elementKindSectionFooter,
                at: path
            ) as? PosterCategoryFooterView {
                configureFooter(footer)
            }
        }
    }

    private func renderFilters(rows: [PosterCategoryFilterRowModel]) {
        for id in Array(filterViews.keys) where !rows.contains(where: { $0.id == id }) {
            filterViews.removeValue(forKey: id)?.removeFromSuperview()
            filterHeights.removeValue(forKey: id)
        }
        for (index, row) in rows.enumerated() {
            let rowView: PosterCategoryFilterRow
            if let existing = filterViews[row.id] {
                rowView = existing
                if rowView.label.text != row.title {
                    rowView.label.text = row.title
                    rowView.setNeedsLayout()
                }
                if filters.arrangedSubviews[index] !== rowView {
                    filters.removeArrangedSubview(rowView)
                    filters.insertArrangedSubview(rowView, at: index)
                }
            } else {
                rowView = PosterCategoryFilterRow(
                    title: row.title,
                    identifier: "\(configuration.filterIdentifierPrefix).\(row.id)",
                    themeProvider: themeProvider
                )
                filterViews[row.id] = rowView
                rowView.applyTheme(theme)
                themeables.register(rowView)
                filters.insertArrangedSubview(rowView, at: index)
                let height = rowView.heightAnchor.constraint(equalToConstant: rowView.tags.collapsedHeight)
                height.isActive = true
                filterHeights[row.id] = height
                rowView.tags.onExpansionChanged = { [weak self] in self?.updateFilterLayout(animated: false) }
            }
            configureFilter(rowView, model: row)
        }
        updateFilterLayout(animated: false)
    }

    private func configureFilter(_ rowView: PosterCategoryFilterRow, model: PosterCategoryFilterRowModel) {
        rowView.tags.configure(filters: model.options, selectedID: model.selectedID, theme: theme) { [weak self] value in
            guard let self else { return }
            self.didSelectFilter(rowID: model.id, value: value)
            self.collection.setContentOffset(.zero, animated: false)
        }
    }

    private func toggleFiltersExpanded() {
        view.layoutIfNeeded()
        isFiltersExpanded.toggle()
        updateFilterLayout(animated: true)
    }

    private func computeLabelColumnWidth(
        for visibleRows: [PosterCategoryFilterRowModel], availableWidth: CGFloat
    ) -> CGFloat {
        let font = UIFont.systemFont(ofSize: 13)
        let textWidth = ceil(visibleRows.map { ($0.title as NSString).size(withAttributes: [.font: font]).width }.max() ?? 0)
        let raw = PosterCategoryFilterRow.leadingInset + textWidth + PosterCategoryFilterRow.labelTrailingGap
        let maximum = PosterCategoryFilterRow.maximumColumnWidth
        let cap = availableWidth > 0 ? min(maximum, floor(availableWidth * PosterCategoryFilterRow.maximumWidthRatio)) : maximum
        return max(PosterCategoryFilterRow.minimumColumnWidth, min(cap, raw))
    }

    private func updateFilterLayout(animated: Bool) {
        let visibleRows = renderedFilterRows.filter { $0.options.count > 1 }
        let rowIDs = visibleRows.map(\.id)
        let structureChanged = visibleFilterRowIDs != rowIDs
        if structureChanged {
            visibleFilterRowIDs = rowIDs
            isFiltersExpanded = false
        }

        let width = filtersClipContainer.bounds.width
        if width <= 0 {
            filtersSection.setNeedsLayout()
            return
        }

        let showsToggle = visibleRows.count > 3
        let isCollapsed = showsToggle && !isFiltersExpanded
        let clippedRows = isCollapsed ? Set(rowIDs.dropFirst(3)) : []
        filterLayoutWidth = width
        currentLabelColumnWidth = computeLabelColumnWidth(for: visibleRows, availableWidth: width)
        let tagWidth = max(0, width - currentLabelColumnWidth)
        for (id, row) in filterViews {
            let clipped = clippedRows.contains(id)
            if clipped { row.tags.collapse(notify: false) }
            row.isUserInteractionEnabled = !clipped
            row.accessibilityElementsHidden = clipped
            row.columnWidth = currentLabelColumnWidth
            row.tags.updateLayout(width: tagWidth)
            let height = row.tags.preferredHeight(for: tagWidth)
            if filterHeights[id]?.constant != height { filterHeights[id]?.constant = height }
        }

        let displayedRows = isCollapsed ? visibleRows.prefix(3) : visibleRows[...]
        let rowsHeight = displayedRows.reduce(CGFloat.zero) { $0 + filterHeights[$1.id]!.constant }
        let peek = isCollapsed ? ceil(filterViews[visibleRows[3].id]!.tags.collapsedHeight * 0.5) : 0
        let targetClipHeight = rowsHeight + peek
        let toggleHeight: CGFloat = showsToggle ? 28 : 0
        let transform = isFiltersExpanded ? CGAffineTransform(rotationAngle: .pi) : .identity

        collapseToggle.isHidden = !showsToggle
        collapseToggle.accessibilityLabel = isFiltersExpanded ? "收起筛选" : "展开更多筛选"
        collapseToggle.accessibilityValue = isFiltersExpanded ? "已展开" : "已收起"

        if !isCollapsed { filtersClipContainer.layer.mask = nil }
        collapseAnimator?.stopAnimation(true)
        collapseAnimator = nil
        if collapseToggleHeight.constant != toggleHeight { collapseToggleHeight.constant = toggleHeight }
        if filtersClipHeight.constant != targetClipHeight { filtersClipHeight.constant = targetClipHeight }

        guard animated, !structureChanged, !UIAccessibility.isReduceMotionEnabled, view.window != nil else {
            collapseToggle.transform = transform
            if isCollapsed && targetClipHeight > 0 { updateFiltersFadeMask(clipHeight: targetClipHeight, peekHeight: peek) }
            return
        }

        filtersClipContainer.layer.mask = nil
        let animator = UIViewPropertyAnimator(duration: 0.28, dampingRatio: 0.92) { [weak self] in
            guard let self else { return }
            self.collapseToggle.transform = transform
            self.view.layoutIfNeeded()
        }
        animator.addCompletion { [weak self, weak animator] position in
            guard let self, self.collapseAnimator === animator else { return }
            self.collapseAnimator = nil
            guard position == .end, !self.isFiltersExpanded, self.visibleFilterRowIDs.count > 3 else { return }
            self.updateFiltersFadeMask(clipHeight: targetClipHeight, peekHeight: peek)
        }
        collapseAnimator = animator
        animator.startAnimation()
    }

    private func updateFiltersFadeMask(clipHeight: CGFloat, peekHeight: CGFloat) {
        let fadeHeight = max(peekHeight * 1.15, 22)
        let solidEnd = max(0, (clipHeight - fadeHeight) / clipHeight)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        filtersFadeMask.frame = CGRect(x: 0, y: 0, width: filtersClipContainer.bounds.width, height: clipHeight)
        filtersFadeMask.locations = [0, NSNumber(value: Double(solidEnd)), 1]
        filtersClipContainer.layer.mask = filtersFadeMask
    }

    private func makeLayout() -> UICollectionViewLayout {
        UICollectionViewCompositionalLayout { [weak self] _, environment in
            let width = max(1, (environment.container.effectiveContentSize.width - 32 - 20) / 3)
            let item = NSCollectionLayoutItem(layoutSize: .init(widthDimension: .absolute(width),
                                                               heightDimension: .fractionalHeight(1)))
            let group = NSCollectionLayoutGroup.horizontal(layoutSize: .init(
                widthDimension: .fractionalWidth(1), heightDimension: .absolute(width * 1.5 + ((self?.configuration.showsCardLabels ?? false) ? 59 : 39))),
                repeatingSubitem: item, count: 3)
            group.interItemSpacing = .fixed(PosterCatalogMetrics.spacing)
            let section = NSCollectionLayoutSection(group: group)
            section.interGroupSpacing = 16
            section.contentInsets = .init(top: 4, leading: PosterCatalogMetrics.inset, bottom: 12,
                                          trailing: PosterCatalogMetrics.inset)
            let footer = NSCollectionLayoutBoundarySupplementaryItem(
                layoutSize: .init(widthDimension: .fractionalWidth(1), heightDimension: .absolute(52)),
                elementKind: UICollectionView.elementKindSectionFooter,
                alignment: .bottom
            )
            section.boundarySupplementaryItems = [footer]
            return section
        }
    }

    public func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        collectionView.deselectItem(at: indexPath, animated: false)
        guard let id = dataSource.itemIdentifier(for: indexPath) else { return }
        didSelectCard(cardID: id, index: indexPath.item)
    }

    public func collectionView(
        _ collectionView: UICollectionView,
        willDisplay cell: UICollectionViewCell,
        forItemAt indexPath: IndexPath
    ) {
        if isPageVisible {
            (cell as? PosterCatalogCell)?.resumePendingLoad()
        }
    }

    public func collectionView(
        _ collectionView: UICollectionView,
        didEndDisplaying cell: UICollectionViewCell,
        forItemAt indexPath: IndexPath
    ) {
        guard let poster = cell as? PosterCatalogCell else { return }
        poster.resetPressFeedback()
    }

    public func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard scrollView === collection, scrollView.contentOffset.y > 0,
              scrollView.isDragging || scrollView.isDecelerating,
              !categoryHasError, !isCategoryLoading, categoryHasMore,
              scrollView.contentOffset.y + scrollView.bounds.height > scrollView.contentSize.height - 200 else { return }
        didRequestLoadMore()
    }

    public func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        resetPressFeedback()
    }

    private func resetPressFeedback() {
        for cell in collection.visibleCells.compactMap({ $0 as? PosterCatalogCell }) {
            cell.resetPressFeedback()
        }
    }

    private func resumeVisibleArtworks() {
        for cell in collection.visibleCells.compactMap({ $0 as? PosterCatalogCell }) {
            cell.resumePendingLoad()
        }
    }
}

@MainActor
private final class PosterCategoryFooterView: UICollectionReusableView, PageThemeable {
    static let reuseIdentifier = "PosterCategoryFooterView"
    private let more = UIButton(type: .system)
    private let activity = UIActivityIndicatorView(style: .medium)
    private var onLoadMore: (() -> Void)?

    func applyTheme(_ theme: PageTheme) {
        activity.color = UIColor(theme.muted)
        more.tintColor = UIColor(theme.accent)
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        more.titleLabel?.font = .systemFont(ofSize: 13)
        more.addAction(UIAction { [weak self] _ in self?.onLoadMore?() }, for: .touchUpInside)
        activity.hidesWhenStopped = true
        for child in [more, activity] {
            addSubview(child)
            child.translatesAutoresizingMaskIntoConstraints = false
        }
        NSLayoutConstraint.activate([
            more.topAnchor.constraint(equalTo: topAnchor),
            more.bottomAnchor.constraint(equalTo: bottomAnchor),
            more.leadingAnchor.constraint(equalTo: leadingAnchor),
            more.trailingAnchor.constraint(equalTo: trailingAnchor),
            activity.centerXAnchor.constraint(equalTo: centerXAnchor),
            activity.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func prepareForReuse() {
        super.prepareForReuse()
        onLoadMore = nil
        activity.stopAnimating()
    }

    func configure(
        moreAccessibilityID: String,
        loadingAccessibilityID: String,
        isLoading: Bool,
        hasItems: Bool,
        hasMore: Bool,
        hasError: Bool,
        theme: PageTheme,
        onLoadMore: @escaping () -> Void
    ) {
        self.onLoadMore = onLoadMore
        more.accessibilityIdentifier = moreAccessibilityID
        activity.accessibilityIdentifier = loadingAccessibilityID
        activity.color = UIColor(theme.muted)
        more.tintColor = UIColor(theme.accent)
        if isLoading {
            more.setTitle(nil, for: .normal)
            more.isEnabled = false
            more.isHidden = false
            activity.startAnimating()
        } else {
            activity.stopAnimating()
            more.isHidden = !hasItems
            more.setTitle(hasMore ? "加载更多" : "没有更多了", for: .normal)
            more.isEnabled = hasItems && !hasError && hasMore
        }
    }
}

@MainActor
private final class FilterSectionView: UIView {
    weak var toggle: FilterCollapseToggleButton?

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        if super.point(inside: point, with: event) { return true }
        // The toggle's 44pt touch target extends below the section into the grid.
        guard let toggle, !toggle.isHidden else { return false }
        return toggle.point(inside: convert(point, to: toggle), with: event)
    }
}

@MainActor
private final class FilterCollapseToggleButton: UIButton {
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        let vertical = max(0, (PageIconMetrics.hitTarget - bounds.height) / 2)
        return bounds.insetBy(dx: 0, dy: -vertical).contains(point)
    }
}

@MainActor
private final class PosterCategoryFilterRow: UIView, PageThemeable {
    static let leadingInset: CGFloat = 16
    static let labelTrailingGap: CGFloat = 10
    static let minimumColumnWidth: CGFloat = 52
    static let maximumColumnWidth: CGFloat = 120
    static let maximumWidthRatio: CGFloat = 0.34
    let label = UILabel()
    let tags: FilterTagsView
    var columnWidth = minimumColumnWidth {
        didSet { if columnWidth != oldValue { setNeedsLayout() } }
    }

    func applyTheme(_ theme: PageTheme) {
        label.textColor = UIColor(theme.muted)
    }

    init(title: String, identifier: String, themeProvider: any PageThemeProviding) {
        tags = FilterTagsView(
            themeProvider: themeProvider, identifier: identifier,
            compact: true, showsExpandedBackground: true, leadingInset: 0
        )
        super.init(frame: .zero)
        label.text = title
        label.font = .systemFont(ofSize: 13)
        label.lineBreakMode = .byTruncatingTail
        label.numberOfLines = 1
        addSubview(label)
        addSubview(tags)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard tags.collapsedHeight > 0 else {
            label.frame = .zero
            tags.frame = .zero
            return
        }
        label.frame = CGRect(x: Self.leadingInset, y: 4,
                             width: max(0, columnWidth - Self.leadingInset - Self.labelTrailingGap), height: 30)
        tags.frame = CGRect(x: columnWidth, y: 0, width: max(0, bounds.width - columnWidth), height: bounds.height)
    }
}
#endif
