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
    private let more = UIButton(type: .system), cancelButton = UIButton(type: .system), sources = UIButton(type: .system)
    private let emptyLabel = UILabel()
    private let loadingIndicator = UIActivityIndicatorView(style: .medium)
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
        more.setTitle("加载更多", for: .normal); more.accessibilityIdentifier = "novel.search.more"
        cancelButton.setTitle("取消", for: .normal); sources.setTitle("书源", for: .normal); sources.showsMenuAsPrimaryAction = true
        more.addAction(UIAction { [weak self] _ in self?.active = true; self?.session.loadMore() }, for: .touchUpInside)
        cancelButton.addAction(UIAction { [weak self] _ in self?.cancel() }, for: .touchUpInside)
        emptyLabel.textAlignment = .center
        loadingIndicator.hidesWhenStopped = true
        let footer = UIStackView(arrangedSubviews: [sources, cancelButton, more]); footer.distribution = .fillEqually
        let stack = UIStackView(arrangedSubviews: [table, footer]); stack.axis = .vertical
        view.addSubview(stack); stack.pinEdges(to: view)
        footer.heightAnchor.constraint(equalToConstant: 48).isActive = true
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
        loadingIndicator.color = UIColor(theme.muted)
        for button in [sources, cancelButton, more] { button.tintColor = UIColor(theme.ink) }
        for cell in table.visibleCells { (cell as? NovelBookCell)?.applyTheme(theme) }
    }
    private func render() {
        applyRowsSnapshot(rows)
        more.isEnabled = !session.loading && session.canLoadMore; more.isHidden = !session.canLoadMore
        cancelButton.isHidden = !session.loading
        sources.isEnabled = !session.states.isEmpty
        if renderedStates != session.states {
            renderedStates = session.states
            sources.menu = session.states.isEmpty ? nil : UIMenu(children: session.states.map { item in
                let status: String
                switch item.status { case .idle: status = "未开始"; case .loading: status = "加载中"; case .loaded: status = "第\(item.page)页";
                case .exhausted: status = "已加载全部"; case .cancelled: status = "已取消"; case .failed(let error): status = error }
                return UIAction(title: item.source.name, subtitle: status) { [weak self] _ in self?.active = true; self?.session.loadMore() }
            })
        }
        if rows.isEmpty, session.loading {
            loadingIndicator.color = UIColor(theme.muted)
            loadingIndicator.startAnimating()
            table.backgroundView = loadingIndicator
        } else if rows.isEmpty {
            loadingIndicator.stopAnimating()
            emptyLabel.text = session.states.isEmpty ? "没有可搜索书源" :
                session.allSourcesFailed ? "搜索失败" :
                session.allSourcesCancelled ? "搜索已取消" : "未找到书籍"
            table.backgroundView = emptyLabel
        } else {
            loadingIndicator.stopAnimating()
            table.backgroundView = nil
        }
        if let error = session.error, presentError(error) { session.error = nil }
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
    public func tableView(_ tableView: UITableView, contextMenuConfigurationForRowAt indexPath: IndexPath, point: CGPoint) -> UIContextMenuConfiguration? {
        guard let rowID = dataSource.itemIdentifier(for: indexPath), let row = rowProjection[rowID], row.candidates.count > 1 else { return nil }
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
            UIMenu(children: row.candidates.map { candidate in
                UIAction(title: self?.session.feature.sources.first { $0.id == candidate.installationId }?.name ?? candidate.installationId) { [weak self] _ in self?.onSelect?(candidate) }
            })
        }
    }
    public func tableView(_ tableView: UITableView, didEndDisplaying cell: UITableViewCell, forRowAt indexPath: IndexPath) {
    }
    deinit { let session = session; Task { await session.close() } }
}
#endif
