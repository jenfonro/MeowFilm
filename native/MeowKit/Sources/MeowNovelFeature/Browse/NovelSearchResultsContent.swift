#if os(iOS)
import UIKit
import Combine
import MeowDebug
import MeowUI

@MainActor
public final class NovelSearchResultsContent: PageViewController, SearchResultContent, UITableViewDelegate {
    public override var usesPageHeader: Bool { false }
    public var controller: UIViewController { self }
    public var onSelect: ((NovelBook) -> Void)?
    public let session: NovelSearchSession
    private let table = UITableView(frame: .zero, style: .plain)
    private var dataSource: UITableViewDiffableDataSource<Int, String>!
    private let sources = UIButton(type: .system)
    private let emptyLabel = UILabel()
    private let emptyIndicator = UIActivityIndicatorView(style: .medium)
    private let footerIndicator = UIActivityIndicatorView(style: .medium)
    private let footer = UIView(frame: .zero)
    private var subscription: AnyCancellable?
    private var active = false
    private var renderedStates: [NovelSearchSourceState]?
    private var rowProjection = IndexedDiffableProjection<Int, String, NovelSearchBook>()
    var rows: [NovelSearchBook] { session.books }
    public convenience init(feature: NovelFeature, themeProvider: any PageThemeProviding) {
        self.init(feature: feature, themeProvider: themeProvider, matchingBook: nil)
    }
    init(feature: NovelFeature, themeProvider: any PageThemeProviding, matchingBook: NovelBook?) {
        session = NovelSearchSession(feature: feature, matchingBook: matchingBook)
        super.init(themeProvider: themeProvider)
    }
    public override func viewDidLoad() {
        super.viewDidLoad(); view.accessibilityIdentifier = "novel.search.results"; view.backgroundColor = .clear
        table.backgroundColor = .clear; table.delegate = self; table.rowHeight = UITableView.automaticDimension; table.estimatedRowHeight = 130; table.separatorStyle = .none
        table.accessibilityIdentifier = "novel.search.books"
        table.register(NovelBookCell.self, forCellReuseIdentifier: NovelBookCell.reuseIdentifier)
        dataSource = UITableViewDiffableDataSource<Int, String>(tableView: table) { [weak self] tableView, indexPath, rowID in
            let cell = tableView.dequeueReusableCell(withIdentifier: NovelBookCell.reuseIdentifier, for: indexPath) as! NovelBookCell
            if let self, let row = self.rowProjection[rowID] {
                let isCurrent = self.session.matchingBook?.installationId == row.book.installationId
                cell.configure(row.book, sourceCount: row.candidates.count, isCurrentSource: isCurrent, feature: self.session.feature,
                               theme: self.theme, loadCover: self.active && self.view.window != nil)
            }
            return cell
        }
        dataSource.defaultRowAnimation = .none
        sources.setTitle("书源", for: .normal)
        emptyLabel.textAlignment = .center
        emptyIndicator.hidesWhenStopped = true
        footerIndicator.hidesWhenStopped = true
        footer.addSubview(footerIndicator)
        footerIndicator.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            footerIndicator.centerXAnchor.constraint(equalTo: footer.centerXAnchor),
            footerIndicator.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
        ])
        view.addSubview(table); table.pinEdges(to: view)
        view.addSubview(sources); sources.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([sources.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -16), sources.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8)])
        table.setPageLongPressMenu { [weak self] point in
            guard let self, let indexPath = table.indexPathForRow(at: point), let rowID = dataSource.itemIdentifier(for: indexPath),
                  let row = rowProjection[rowID], row.candidates.count > 1 else { return nil }
            return PageMenu(items: row.candidates.map { candidate in
                PageMenuItem(title: self.session.feature.sources.first { $0.id == candidate.installationId }?.name ?? candidate.installationId) { [weak self] in self?.onSelect?(candidate) }
            })
        }
        let sessionChanges = Publishers.MergeMany([
            session.$books.dropFirst().map { _ -> Void in }.eraseToAnyPublisher(),
            session.$states.dropFirst().removeDuplicates().map { _ -> Void in }.eraseToAnyPublisher(),
            session.$loading.dropFirst().removeDuplicates().map { _ -> Void in }.eraseToAnyPublisher(),
            session.$error.dropFirst().removeDuplicates().map { _ -> Void in }.eraseToAnyPublisher(),
        ])
        subscription = sessionChanges.receive(on: RunLoop.main).sink { [weak self] in
            guard let self, self.isViewLoaded, self.view.window != nil else { return }
            self.render()
        }
        applyTheme(theme)
        render()
    }
    public func submit(_ query: String) {
        DebugRuntime.log(.search, sub: "novel", event: "submit", level: .debug, data: .object([
            "query": .string(query)
        ]))
        active = true; session.submit(query); if isViewLoaded { render() }
    }
    public override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if !session.query.isEmpty { submit(session.query) }
        else { render() }
    }
    public override func pageDidBecomeHidden() { guard !isCoveredByOwnedNovelWeb(session.feature) else { return }; cancel() }
    public override func viewDidDisappear(_ animated: Bool) { super.viewDidDisappear(animated); guard !isCoveredByOwnedNovelWeb(session.feature) else { return }; cancel() }
    public func cancel() { active = false; session.cancel() }
    public func close() {
        cancel()
        Task { [session] in await session.close() }
    }
    public override func applyTheme() {
        super.applyTheme(); applyTheme(theme)
    }
    public func applyTheme(_ theme: PageTheme) {
        guard isViewLoaded else { return }
        emptyLabel.textColor = UIColor(theme.muted)
        emptyIndicator.color = UIColor(theme.muted)
        footerIndicator.color = UIColor(theme.muted)
        sources.tintColor = UIColor(theme.ink)
        for cell in table.visibleCells { (cell as? NovelBookCell)?.applyTheme(theme) }
    }
    private func render() {
        applyRowsSnapshot(rows)
        sources.isEnabled = !session.states.isEmpty
        if renderedStates != session.states {
            renderedStates = session.states
            sources.setPageMenu(session.states.isEmpty ? nil : PageMenu(items: session.states.map { item in
                let status: String
                switch item.status { case .idle: status = "未开始"; case .loading: status = "加载中"; case .loaded: status = "第\(item.page)页";
                case .exhausted: status = "已加载全部"; case .cancelled: status = "已取消"; case .failed(let error): status = error }
                return PageMenuItem(title: item.source.name, subtitle: status) { [weak self] in self?.active = true; self?.session.loadMore() }
            }))
        }
        if rows.isEmpty, session.loading {
            emptyIndicator.startAnimating()
            table.backgroundView = emptyIndicator
        } else if rows.isEmpty {
            emptyIndicator.stopAnimating()
            emptyLabel.text = session.states.isEmpty ? "没有可搜索书源" :
                session.allSourcesFailed ? "搜索失败" :
                session.allSourcesCancelled ? "搜索已取消" : "未找到书籍"
            table.backgroundView = emptyLabel
        } else {
            emptyIndicator.stopAnimating()
            table.backgroundView = nil
        }
        updateFooter()
        if let error = session.error, presentError(error) { session.error = nil }
    }
    private func updateFooter() {
        let loadingMore = !rows.isEmpty && session.loading
        if loadingMore {
            footer.frame = CGRect(x: 0, y: 0, width: table.bounds.width, height: 44)
            footerIndicator.startAnimating()
            if table.tableFooterView !== footer { table.tableFooterView = footer }
        } else {
            footerIndicator.stopAnimating()
            if table.tableFooterView != nil { table.tableFooterView = nil }
        }
    }
    public override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if table.tableFooterView === footer, footer.frame.width != table.bounds.width {
            footer.frame = CGRect(x: 0, y: 0, width: table.bounds.width, height: 44)
            table.tableFooterView = footer
        }
    }
    private func presentError(_ error: String) -> Bool {
        var ancestor = parent
        while let page = ancestor {
            if let page = page as? PageViewController {
                page.enqueueError(error)
                return true
            }
            ancestor = page.parent
        }
        return false
    }
    private func searchRowID(_ row: NovelSearchBook) -> String {
        "\(row.book.installationId)\u{1F}\(row.book.bookUrl)"
    }

    private func applyRowsSnapshot(_ items: [NovelSearchBook]) {
        let update = rowProjection.update(
            section: 0,
            items: items,
            id: searchRowID,
            isChanged: { prev, next in
                prev.book != next.book || prev.candidates.count != next.candidates.count
            }
        )
        dataSource.applyIfNeeded(update, animatingDifferences: false)
    }

    public func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard let rowID = dataSource.itemIdentifier(for: indexPath), let row = rowProjection[rowID] else { return }
        onSelect?(row.book)
    }
    public func scrollViewDidScroll(_ scrollView: UIScrollView) { guard !rows.isEmpty, scrollView.contentSize.height > 0, scrollView.contentOffset.y + scrollView.bounds.height >= scrollView.contentSize.height - 240, !session.loading, session.canLoadMore else { return }; active = true; session.loadMore() }
    public func tableView(_ tableView: UITableView, didEndDisplaying cell: UITableViewCell, forRowAt indexPath: IndexPath) {
    }
    deinit { let session = session; Task { await session.close() } }
}
#endif
