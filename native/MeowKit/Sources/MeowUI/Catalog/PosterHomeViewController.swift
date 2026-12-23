#if os(iOS)
import UIKit
import MeowDebug

public struct PosterHomeConfiguration: Sendable {
    public let pageAccessibilityID: String
    public let collectionAccessibilityID: String
    public let moreIdentifierPrefix: String

    public let showsCardLabels: Bool

    public init(
        pageAccessibilityID: String,
        collectionAccessibilityID: String,
        moreIdentifierPrefix: String,
        showsCardLabels: Bool = false
    ) {
        self.pageAccessibilityID = pageAccessibilityID
        self.collectionAccessibilityID = collectionAccessibilityID
        self.moreIdentifierPrefix = moreIdentifierPrefix
        self.showsCardLabels = showsCardLabels
    }
}

@MainActor
open class PosterHomeViewController: PageViewController, UICollectionViewDelegate {
    private struct Row: Hashable, Sendable {
        let section: String
        let item: String?
    }
    private struct RowEntry: Equatable {
        let row: Row
        let card: PosterCatalogCard?
        let isLoading: Bool
        let emptyStatusText: String
    }

    private let configuration: PosterHomeConfiguration
    private let activity = UIActivityIndicatorView(style: .medium)
    private let status = UILabel()
    private let stateView = UIStackView()
    private var sectionsByID: [String: PosterCatalogSection] = [:]
    private var currentSourceID: String?
    private var themeables = ThemeableRegistry()
    private var projection = IndexedDiffableProjection<String, Row, RowEntry>()
    private var dataSource: UICollectionViewDiffableDataSource<String, Row>!
    private lazy var collection = UICollectionView(frame: .zero, collectionViewLayout: makeLayout())

    public init(configuration: PosterHomeConfiguration, themeProvider: any PageThemeProviding) {
        self.configuration = configuration
        super.init(themeProvider: themeProvider)
    }

    open override func viewDidLoad() {
        super.viewDidLoad()
        view.accessibilityIdentifier = configuration.pageAccessibilityID
        collection.backgroundColor = .clear
        collection.accessibilityIdentifier = configuration.collectionAccessibilityID
        collection.delegate = self
        collection.alwaysBounceVertical = true
        collection.delaysContentTouches = false
        collection.register(PosterCatalogCell.self, forCellWithReuseIdentifier: PosterCatalogCell.reuseIdentifier)
        collection.register(PosterEmptyCell.self, forCellWithReuseIdentifier: PosterEmptyCell.reuseIdentifier)
        collection.register(
            PosterSectionHeaderView.self,
            forSupplementaryViewOfKind: UICollectionView.elementKindSectionHeader,
            withReuseIdentifier: PosterSectionHeaderView.reuseIdentifier
        )
        dataSource = UICollectionViewDiffableDataSource(collectionView: collection) { [weak self] view, path, row in
            guard let self, let entry = self.projection[row] else { return nil }
            guard let card = entry.card else {
                let cell = view.dequeueReusableCell(withReuseIdentifier: PosterEmptyCell.reuseIdentifier, for: path)
                if let cell = cell as? PosterEmptyCell {
                    cell.label.text = entry.isLoading ? nil : entry.emptyStatusText
                    cell.applyTheme(self.theme)
                    self.themeables.register(cell)
                    if entry.isLoading { cell.activity.startAnimating() } else { cell.activity.stopAnimating() }
                }
                return cell
            }
            let cell = view.dequeueReusableCell(withReuseIdentifier: PosterCatalogCell.reuseIdentifier, for: path)
            if let poster = cell as? PosterCatalogCell {
                poster.configure(card: card, theme: self.theme, loadArtwork: self.isPageVisible)
                self.themeables.register(poster)
            }
            return cell
        }
        dataSource.supplementaryViewProvider = { [weak self] view, kind, path in
            guard let self, let section = self.section(at: path.section) else { return nil }
            let header = view.dequeueReusableSupplementaryView(
                ofKind: kind,
                withReuseIdentifier: PosterSectionHeaderView.reuseIdentifier,
                for: path
            )
            self.configureHeader(header, section: section)
            return header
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

        view.addSubview(collection)
        collection.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            collection.topAnchor.constraint(equalTo: contentTopAnchor),
            collection.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            collection.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
            collection.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])

        stateView.axis = .vertical
        stateView.alignment = .center
        stateView.spacing = 12
        status.font = .systemFont(ofSize: 15)
        for item in [activity, status] { stateView.addArrangedSubview(item) }
        view.addSubview(stateView)
        stateView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            stateView.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            stateView.centerYAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerYAnchor),
        ])
    }

    open override func pageDidBecomeVisible() {
        super.pageDidBecomeVisible()
        resumeVisibleArtworks()
    }

    open override func pageDidBecomeInactive() {
        super.pageDidBecomeInactive()
    }

    open override func pageDidBecomeHidden() {
        collection.refreshControl?.endRefreshing()
        resetPressFeedback()
        super.pageDidBecomeHidden()
    }

    open override func applyTheme() {
        super.applyTheme()
        guard isViewLoaded else { return }
        status.textColor = UIColor(theme.muted)
        activity.color = UIColor(theme.muted)
        collection.refreshControl?.tintColor = UIColor(theme.accent)
        themeables.apply(theme)
    }

    public func applyHomeState(
        sourceID: String?,
        sections: [PosterCatalogSection],
        isLoading: Bool,
        hasError: Bool,
        emptyText: String,
        errorText: String? = nil
    ) {
        guard isViewLoaded, dataSource != nil else { return }
        let switchedSource = currentSourceID != sourceID
        currentSourceID = sourceID
        sectionsByID = Dictionary(uniqueKeysWithValues: sections.map { ($0.id, $0) })
        let projectedSections = sections.map { section -> (id: String, items: [RowEntry]) in
            let entries = section.items.map {
                RowEntry(row: Row(section: section.id, item: $0.id), card: $0, isLoading: false, emptyStatusText: "")
            }
            let normalized = entries.isEmpty
                ? [RowEntry(row: Row(section: section.id, item: nil), card: nil,
                            isLoading: section.isLoading, emptyStatusText: section.statusText)]
                : entries
            return (id: section.id, items: normalized)
        }
        let update = projection.update(sections: projectedSections, id: { $0.row })
        dataSource.applyIfNeeded(update, animatingDifferences: false) { [weak self] in
            self?.updateVisibleHeaders()
        }
        if switchedSource {
            collection.setContentOffset(.zero, animated: false)
        }
        stateView.isHidden = !sections.isEmpty
        stateView.isUserInteractionEnabled = false
        let showEmptyLabel = !isLoading && (!hasError || errorText != nil)
        status.text = showEmptyLabel ? (hasError ? errorText : emptyText) : nil
        status.isHidden = !showEmptyLabel
        if isLoading && sections.isEmpty {
            activity.startAnimating()
        } else {
            activity.stopAnimating()
        }
        if !isLoading {
            collection.refreshControl?.endRefreshing()
        }
    }

    open func didRequestRefresh() {}
    open func didTapSectionMore(sectionID: String) {}
    open func didTapSectionAction(sectionID: String) {}
    open func didSelectCard(inSection sectionID: String, cardID: String, index: Int) {}

    private func updateVisibleHeaders() {
        let identifiers = dataSource.snapshot().sectionIdentifiers
        for path in collection.indexPathsForVisibleSupplementaryElements(ofKind: UICollectionView.elementKindSectionHeader) {
            guard identifiers.indices.contains(path.section),
                  let section = sectionsByID[identifiers[path.section]],
                  let header = collection.supplementaryView(
                      forElementKind: UICollectionView.elementKindSectionHeader,
                      at: path
                  ) else { continue }
            configureHeader(header, section: section)
        }
    }

    private func configureHeader(_ header: UICollectionReusableView, section: PosterCatalogSection) {
        let sectionID = section.id
        let action: (() -> Void)? = section.hasMore ? { [weak self] in
            self?.didTapSectionMore(sectionID: sectionID)
        } : nil
        let trailingAction: (() -> Void)? = section.actionTitle != nil ? { [weak self] in
            self?.didTapSectionAction(sectionID: sectionID)
        } : nil
        if let header = header as? PosterSectionHeaderView {
            header.configure(
                title: section.title,
                theme: theme,
                moreAccessibilityID: "\(configuration.moreIdentifierPrefix).\(section.id)",
                onMore: action,
                actionTitle: section.actionTitle,
                onAction: trailingAction
            )
            themeables.register(header)
        }
    }

    private func section(at index: Int) -> PosterCatalogSection? {
        guard let dataSource else { return nil }
        let identifiers = dataSource.snapshot().sectionIdentifiers
        guard identifiers.indices.contains(index) else { return nil }
        return sectionsByID[identifiers[index]]
    }

    private func makeLayout() -> UICollectionViewLayout {
        UICollectionViewCompositionalLayout { [weak self] index, environment in
            let empty = self?.section(at: index)?.items.isEmpty ?? true
            let metrics = PosterCatalogMetrics(viewportWidth: environment.container.effectiveContentSize.width)
            let item = NSCollectionLayoutItem(layoutSize: .init(widthDimension: .fractionalWidth(1),
                                                               heightDimension: .fractionalHeight(1)))
            let group = NSCollectionLayoutGroup.horizontal(layoutSize: .init(
                widthDimension: empty ? .fractionalWidth(1) : .absolute(metrics.width),
                heightDimension: .absolute(metrics.height(showsLabel: self?.configuration.showsCardLabels ?? false))), subitems: [item])
            let section = NSCollectionLayoutSection(group: group)
            section.orthogonalScrollingBehavior = empty ? .none : .continuous
            section.interGroupSpacing = PosterCatalogMetrics.spacing
            section.contentInsets = .init(top: 2, leading: PosterCatalogMetrics.inset, bottom: 20,
                                          trailing: PosterCatalogMetrics.inset)
            let heading = NSCollectionLayoutBoundarySupplementaryItem(layoutSize: .init(
                widthDimension: .fractionalWidth(1), heightDimension: .absolute(44)),
                elementKind: UICollectionView.elementKindSectionHeader, alignment: .top)
            section.boundarySupplementaryItems = [heading]
            return section
        }
    }

    public func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        collectionView.deselectItem(at: indexPath, animated: false)
        guard let row = dataSource.itemIdentifier(for: indexPath),
              let card = projection[row]?.card else { return }
        didSelectCard(inSection: row.section, cardID: card.id, index: indexPath.item)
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
        willDisplaySupplementaryView view: UICollectionReusableView,
        forElementKind elementKind: String,
        at indexPath: IndexPath
    ) {
    }

    public func collectionView(
        _ collectionView: UICollectionView,
        didEndDisplaying cell: UICollectionViewCell,
        forItemAt indexPath: IndexPath
    ) {
        guard let poster = cell as? PosterCatalogCell else { return }
        poster.resetPressFeedback()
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

/// Shared projection and dispatch; domains retain ownership of entries and section identities.
@MainActor
public enum DebugPersonalLibrary {
    public static func makeRailsSnapshot<Element>(
        target: String, kind: String, favorites: [Element], history: [Element], maxItems: Int,
        loading: Bool = false, error: String? = nil,
        favoritesTitle: String = "我的收藏", historyTitle: String = "历史记录",
        makeItem: (Bool, Int, Element) -> DebugContentItem
    ) -> DebugContentSnapshot {
        let sections = DebugContentSection.projectBudgeted([false, true], maxItems: maxItems,
            items: { isHistory in (isHistory ? history : favorites).map { (isHistory, $0) } },
            makeItem: { index, entry in makeItem(entry.0, index, entry.1) },
            makeSection: { index, isHistory, projected, count in
                DebugContentSection(index: index, id: isHistory ? "history" : "favorites",
                    title: isHistory ? historyTitle : favoritesTitle, kind: kind, layout: "rail", hasMore: true,
                    itemCount: count, items: projected)
            })
        return DebugContentSnapshot(target: target, kind: "sections", loading: loading, error: error, sections: sections)
    }

    public static func resolveSectionKind<Section>(_ params: [String: DebugJSONValue], favorites: Section, history: Section,
                                                   favoritesTitle: String = "我的收藏", historyTitle: String = "历史记录") throws -> Section {
        if let id = params["sectionId"]?.stringValue {
            if id == "favorites" || id == favoritesTitle { return favorites }
            if id == "history" || id == historyTitle { return history }
            throw DebugAPIError.notFound("Section not found: \(id)")
        }
        let index = params["sectionIndex"]?.intValue ?? 0
        switch index {
        case 0: return favorites
        case 1: return history
        default: throw DebugAPIError.invalidArgument("sectionIndex \(index) out of range (0...1)")
        }
    }

    public static func performRailAction<Element>(
        _ request: DebugActionRequest, favorites: [Element], history: [Element], pageName: String,
        itemLabel: String, emptyLabel: String,
        matches: (Element, String) -> Bool, openSection: (Bool) -> Void,
        openItem: (Element) -> DebugJSONValue, clearHistory: () async throws -> Void,
        requestClearHistory: @escaping () -> Void
    ) async throws -> DebugJSONValue {
        switch request.action {
        case "section.more", "section.item.invoke":
            let isHistory = try resolveSectionKind(request.params, favorites: false, history: true)
            if request.action == "section.more" {
                openSection(isHistory)
                return .object(["openedSection": .string(isHistory ? "history" : "favorites")])
            }
            return try openItem(resolveItem(request.params, in: isHistory ? history : favorites,
                                           label: itemLabel, emptyLabel: emptyLabel, matches: matches))
        case "setting.action":
            return try await performSettingAction(request, pageName: pageName, allowClear: true,
                                                   clearHistory: clearHistory, requestClearHistory: requestClearHistory)
        default: throw DebugAPIError.invalidArgument("Unsupported action '\(request.action)' on \(pageName)")
        }
    }

    public static func makeCategorySnapshot<Element>(
        target: String, kind: String, sectionId: String, title: String, items: [Element], maxItems: Int,
        loading: Bool = false, error: String? = nil, hasMore: Bool = false,
        makeItem: (Int, Element) -> DebugContentItem
    ) -> DebugContentSnapshot {
        DebugContentSnapshot(target: target, kind: "sections", loading: loading, error: error,
            sections: [DebugContentSection(index: 0, id: sectionId, title: title, kind: kind, layout: "grid",
                hasMore: hasMore, itemCount: items.count, items: items.prefix(max(0, maxItems)).enumerated().map(makeItem))],
            hasMore: hasMore)
    }

    public static func performCategoryAction<Element>(
        _ request: DebugActionRequest, items: [Element], isHistory: Bool, pageName: String,
        itemLabel: String, emptyLabel: String, matches: (Element, String) -> Bool,
        openItem: (Element) -> DebugJSONValue, loadMore: (() -> Void)? = nil,
        clearHistory: () async throws -> Void
    ) async throws -> DebugJSONValue {
        switch request.action {
        case "section.item.invoke", "list.item.invoke":
            return try openItem(resolveItem(request.params, in: items, label: itemLabel, emptyLabel: emptyLabel, matches: matches))
        case "list.load_more" where loadMore != nil:
            if isHistory { loadMore?() }
            return .object(["triggered": .bool(isHistory)])
        case "setting.action":
            return try await performSettingAction(request, pageName: nil, allowClear: isHistory,
                                                   clearHistory: clearHistory, requestClearHistory: nil)
        default: throw DebugAPIError.invalidArgument("Unsupported action '\(request.action)' on \(pageName)")
        }
    }

    private static func resolveItem<Element>(_ params: [String: DebugJSONValue], in items: [Element],
                                             label: String, emptyLabel: String, matches: (Element, String) -> Bool) throws -> Element {
        guard !items.isEmpty else { throw DebugAPIError.invalidState("Target \(emptyLabel) section is empty") }
        if let index = (params["itemIndex"] ?? params["index"])?.intValue {
            guard items.indices.contains(index) else { throw DebugAPIError.invalidArgument("itemIndex \(index) out of range") }
            return items[index]
        }
        if let id = (params["itemId"] ?? params["id"])?.stringValue {
            guard let item = items.first(where: { matches($0, id) }) else { throw DebugAPIError.notFound("\(label) not found: \(id)") }
            return item
        }
        return items[0]
    }

    private static func performSettingAction(_ request: DebugActionRequest, pageName: String?, allowClear: Bool,
                                              clearHistory: () async throws -> Void, requestClearHistory: (() -> Void)?) async throws -> DebugJSONValue {
        let command = request.params["command"]?.stringValue
        if allowClear, command == "clear_history" {
            try await clearHistory()
            return .object(["executed": .bool(true), "command": .string("clear_history")])
        }
        if command == "request_clear_history", let requestClearHistory {
            requestClearHistory()
            return .object(["requested": .bool(true), "command": .string("request_clear_history")])
        }
        throw DebugAPIError.invalidArgument("Unsupported setting.action" + (pageName.map { " on \($0)" } ?? ""))
    }
}
#endif
