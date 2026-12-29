#if os(iOS)
import Combine
import UIKit
import MeowUI

private struct Row: Equatable {
    let option: FilmSelectionOption
    let selected: Bool
}

@MainActor
public final class FilmSourcePickerDialogController: FloatingCardDialogController, UITableViewDelegate, UIScrollViewDelegate {
    private let model: FilmPlaybackModel?
    private let table = UITableView(frame: .zero, style: .plain)
    private let lineScroll = UIScrollView()
    private let lineStack = UIStackView()
    private let footer = LoadMoreTableFooterView()
    private var dataSource: UITableViewDiffableDataSource<Int, String>!
    private var projection = IndexedDiffableProjection<Int, String, Row>()
    private var rows: [Row] = []
    private var cancellables = Set<AnyCancellable>()
    private var lineSignature: [String] = []

    public override var showsCloseButton: Bool { true }
    public override var dismissesOnBackdropTap: Bool { true }
    public override var showsHeaderDivider: Bool { false }
    public override var showsFooter: Bool { false }
    public override var usesCustomBodyContainer: Bool { true }
    public override var fixedCardHeightRatio: CGFloat? { 0.68 }
    public override var fixedCardMaxHeight: CGFloat { 540 }

    public init(model: FilmPlaybackModel?, themeProvider: any PageThemeProviding) {
        self.model = model
        super.init(title: "切换站点数据源", themeProvider: themeProvider)
    }

    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        buildBody()
        model?.$presentation
            .removeDuplicates(by: { lhs, rhs in
                switch (lhs, rhs) { case (nil, nil): true; case (let lhs?, let rhs?): lhs.hasSamePresentation(as: rhs); default: false }
            })
            .receive(on: RunLoop.main).sink { [weak self] _ in self?.render() }.store(in: &cancellables)
        model?.$snapshot
            .removeDuplicates(by: { lhs, rhs in
                switch (lhs, rhs) { case (nil, nil): true; case (let lhs?, let rhs?): lhs.hasSamePresentation(as: rhs); default: false }
            })
            .receive(on: RunLoop.main).sink { [weak self] _ in self?.render() }.store(in: &cancellables)
        render()
    }

    private func buildBody() {
        lineScroll.showsHorizontalScrollIndicator = false
        lineScroll.translatesAutoresizingMaskIntoConstraints = false
        lineStack.axis = .horizontal
        lineStack.spacing = 8
        lineStack.translatesAutoresizingMaskIntoConstraints = false
        lineScroll.addSubview(lineStack)

        table.delegate = self
        table.separatorStyle = .none
        table.backgroundColor = .clear
        table.rowHeight = UITableView.automaticDimension
        table.estimatedRowHeight = 58
        table.refreshControl = UIRefreshControl()
        table.refreshControl?.addTarget(self, action: #selector(refreshSources), for: .valueChanged)
        table.register(SelectionCardTableCell.self, forCellReuseIdentifier: SelectionCardTableCell.reuseIdentifier)

        let stack = UIStackView(arrangedSubviews: [lineScroll, table])
        stack.axis = .vertical
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        bodyContainer.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: bodyContainer.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: bodyContainer.trailingAnchor),
            stack.topAnchor.constraint(equalTo: bodyContainer.topAnchor),
            stack.bottomAnchor.constraint(equalTo: bodyContainer.bottomAnchor),
            lineScroll.heightAnchor.constraint(equalToConstant: 36),
            lineStack.leadingAnchor.constraint(equalTo: lineScroll.contentLayoutGuide.leadingAnchor, constant: 16),
            lineStack.trailingAnchor.constraint(equalTo: lineScroll.contentLayoutGuide.trailingAnchor, constant: -16),
            lineStack.topAnchor.constraint(equalTo: lineScroll.contentLayoutGuide.topAnchor),
            lineStack.bottomAnchor.constraint(equalTo: lineScroll.contentLayoutGuide.bottomAnchor),
            lineStack.heightAnchor.constraint(equalTo: lineScroll.frameLayoutGuide.heightAnchor),
        ])

        dataSource = UITableViewDiffableDataSource<Int, String>(tableView: table) { [weak self] table, indexPath, id in
            guard let self, let row = self.projection[id] else { return nil }
            let cell = table.dequeueReusableCell(
                withIdentifier: SelectionCardTableCell.reuseIdentifier,
                for: indexPath
            ) as! SelectionCardTableCell
            let detail = [row.option.subtitle, row.option.state, row.option.error].compactMap { $0 }
                .filter { !$0.isEmpty }
                .joined(separator: " · ")
            cell.configure(title: row.option.label, detail: detail, selected: row.selected, theme: self.theme)
            return cell
        }

        footer.onLoadMore = { [weak self] in self?.loadMore(manual: true) }
        footer.frame = CGRect(x: 0, y: 0, width: table.bounds.width, height: 44)
        table.tableFooterView = footer
    }

    private var currentSnapshot: FilmPlaybackSnapshot? { model?.presentation ?? model?.snapshot }

    private func render() {
        guard let snapshot = currentSnapshot else { return }
        rows = snapshot.sourceMenu.options.map { option in
            Row(option: option, selected: option.id == snapshot.sourceMenu.selectedID)
        }
        dataSource?.applyIfNeeded(projection.update(section: 0, items: rows, id: { $0.option.id }))
        let lineOptions = snapshot.lineMenu.visible && snapshot.lineMenu.options.count > 1
            ? snapshot.lineMenu.options
            : []
        let signature = lineOptions.map { "\($0.id)|\($0.displayTitle)|\($0.id == snapshot.lineMenu.selectedID)" }
        if signature != lineSignature {
            lineSignature = signature
            lineStack.arrangedSubviews.forEach {
                lineStack.removeArrangedSubview($0)
                $0.removeFromSuperview()
            }
            for option in lineOptions {
                var config = UIButton.Configuration.filled()
                config.title = option.displayTitle
                config.cornerStyle = .capsule
                config.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 12, bottom: 0, trailing: 12)
                config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer {
                    var attributes = $0
                    attributes.font = .systemFont(ofSize: 13, weight: .regular)
                    return attributes
                }
                let button = UIButton(configuration: config)
                button.addAction(UIAction { [weak self] _ in
                    self?.model?.command("browse.line", parameters: ["lineId": .string(option.id)])
                }, for: .touchUpInside)
                lineStack.addArrangedSubview(button)
            }
        }
        lineScroll.isHidden = lineOptions.isEmpty
        let menu = snapshot.sourceMenu
        footer.configure(
            hasMore: menu.canLoadMore,
            loading: menu.loadingMore,
            exhaustedText: rows.isEmpty ? "暂无可用站点数据源" : "暂无更多",
            theme: theme
        )
        applyTheme()
    }

    private func loadMore(manual: Bool) {
        guard let menu = currentSnapshot?.sourceMenu, menu.canLoadMore, !menu.loadingMore else { return }
        model?.command("search.more", parameters: ["manual": .bool(manual)])
    }

    @objc private func refreshSources() {
        model?.command("browse.refresh")
        table.refreshControl?.endRefreshing()
    }

    public override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if footer.frame.width != table.bounds.width {
            footer.frame = CGRect(x: 0, y: 0, width: table.bounds.width, height: 44)
            table.tableFooterView = footer
        }
    }

    public func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        guard indexPath.row < rows.count else { return }
        model?.command("browse.source", parameters: ["sourceId": .string(rows[indexPath.row].option.id)])
        requestDismiss()
    }

    public func tableView(_ tableView: UITableView, willDisplay cell: UITableViewCell, forRowAt indexPath: IndexPath) {
        if indexPath.row >= rows.count - 2 { loadMore(manual: false) }
    }

    public func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard scrollView.isDragging || scrollView.isDecelerating, scrollView.contentOffset.y > 0,
              scrollView.contentSize.height > 0 else { return }
        guard scrollView === table else { return }
        if scrollView.contentOffset.y + scrollView.bounds.height > scrollView.contentSize.height - 80 { loadMore(manual: false) }
    }

    public override func dialogWillClose() {
        cancellables.removeAll()
        super.dialogWillClose()
    }

    public override func applyTheme() {
        super.applyTheme()
        let snapshot = currentSnapshot
        lineStack.arrangedSubviews.enumerated().forEach { index, view in
            guard let button = view as? UIButton,
                  let option = snapshot?.lineMenu.options[safe: index] else { return }
            let selected = snapshot?.lineMenu.selectedID == option.id
            button.configuration?.baseBackgroundColor = UIColor(selected ? theme.accent : theme.chip)
            button.configuration?.baseForegroundColor = UIColor(selected ? theme.onAccent : theme.ink)
        }
        table.visibleCells.compactMap { $0 as? SelectionCardTableCell }.forEach { $0.applyTheme(theme) }
        table.refreshControl?.tintColor = UIColor(theme.accent)
        footer.applyTheme(theme)
    }
}

private extension Array {
    subscript(safe index: Index) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
#endif
