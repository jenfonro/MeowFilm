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
    private let footer = UIView()
    private let moreSpinner = UIActivityIndicatorView(style: .medium)
    private let moreButton = UIButton(type: .system)
    private let footerLabel = UILabel()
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
        table.register(FilmSourcePickerRowCell.self, forCellReuseIdentifier: FilmSourcePickerRowCell.reuseIdentifier)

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
                withIdentifier: FilmSourcePickerRowCell.reuseIdentifier,
                for: indexPath
            ) as! FilmSourcePickerRowCell
            cell.configure(row: row, theme: self.theme)
            return cell
        }

        footer.addSubview(moreSpinner)
        footer.addSubview(moreButton)
        footer.addSubview(footerLabel)
        moreButton.setTitle("加载更多", for: .normal)
        moreButton.titleLabel?.font = .systemFont(ofSize: 13, weight: .regular)
        moreButton.layer.cornerRadius = 16
        moreButton.layer.borderWidth = 1
        moreButton.contentEdgeInsets = UIEdgeInsets(top: 0, left: 18, bottom: 0, right: 18)
        moreButton.heightAnchor.constraint(equalToConstant: 32).isActive = true
        moreSpinner.hidesWhenStopped = true
        moreSpinner.isUserInteractionEnabled = false
        moreButton.addSubview(moreSpinner)
        moreButton.addAction(UIAction { [weak self] _ in self?.loadMore() }, for: .touchUpInside)
        footerLabel.textAlignment = .center
        [moreSpinner, moreButton, footerLabel].forEach { $0.translatesAutoresizingMaskIntoConstraints = false }
        NSLayoutConstraint.activate([
            moreButton.centerXAnchor.constraint(equalTo: footer.centerXAnchor),
            moreButton.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
            moreSpinner.centerXAnchor.constraint(equalTo: moreButton.centerXAnchor),
            moreSpinner.centerYAnchor.constraint(equalTo: moreButton.centerYAnchor),
            footerLabel.centerXAnchor.constraint(equalTo: footer.centerXAnchor),
            footerLabel.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
        ])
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
                let button = UIButton(type: .system)
                button.setTitle(option.displayTitle, for: .normal)
                button.titleLabel?.font = .systemFont(ofSize: 13, weight: .regular)
                button.layer.cornerRadius = 15
                button.contentEdgeInsets = UIEdgeInsets(top: 0, left: 12, bottom: 0, right: 12)
                button.addAction(UIAction { [weak self] _ in
                    self?.model?.command("browse.line", parameters: ["lineId": .string(option.id)])
                }, for: .touchUpInside)
                lineStack.addArrangedSubview(button)
            }
        }
        lineScroll.isHidden = lineOptions.isEmpty
        updateFooter(snapshot.sourceMenu)
        applyTheme()
    }

    private func updateFooter(_ menu: FilmPlaybackSnapshot.SourceMenu) {
        moreButton.isHidden = !menu.canLoadMore && !menu.loadingMore
        moreButton.isEnabled = menu.canLoadMore && !menu.loadingMore
        if menu.loadingMore { moreSpinner.startAnimating() } else { moreSpinner.stopAnimating() }
        footerLabel.isHidden = menu.loadingMore || menu.canLoadMore
        footerLabel.text = rows.isEmpty ? "暂无可用站点数据源" : "暂无更多"
        styleMoreButton(loading: menu.loadingMore)
    }

    private func loadMore() {
        guard let menu = currentSnapshot?.sourceMenu, menu.canLoadMore, !menu.loadingMore else { return }
        model?.command("search.more")
    }

    private func styleMoreButton(loading: Bool) {
        moreButton.backgroundColor = UIColor(theme.chip)
        moreButton.layer.borderColor = UIColor(theme.border).cgColor
        moreButton.setTitleColor(loading ? .clear : UIColor(theme.accent), for: .normal)
        moreButton.setTitleColor(loading ? .clear : UIColor(theme.accent).withAlphaComponent(0.45), for: .disabled)
        moreSpinner.color = UIColor(theme.muted)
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
        if indexPath.row >= rows.count - 2 { loadMore() }
    }

    public func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard scrollView === table else { return }
        if scrollView.contentOffset.y + scrollView.bounds.height > scrollView.contentSize.height - 80 { loadMore() }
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
            button.backgroundColor = selected ? UIColor(theme.accent) : UIColor(theme.chip)
            button.setTitleColor(selected ? UIColor(theme.onAccent) : UIColor(theme.ink), for: .normal)
        }
        table.visibleCells.compactMap { $0 as? FilmSourcePickerRowCell }.forEach { $0.applyTheme(theme) }
        table.refreshControl?.tintColor = UIColor(theme.accent)
        styleMoreButton(loading: currentSnapshot?.sourceMenu.loadingMore ?? false)
        footerLabel.textColor = UIColor(theme.muted)
    }
}

private final class FilmSourcePickerRowCell: UITableViewCell {
    static let reuseIdentifier = "film.source.picker.row"
    private let card = UIView()
    private let accentBar = UIView()
    private let titleLabel = UILabel()
    private let detailLabel = UILabel()
    private let indicator = UIView()
    private let checkmark = UIImageView(
        image: UIImage(systemName: "checkmark",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 10, weight: .regular))
    )
    private var row: Row?

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        selectionStyle = .none
        backgroundColor = .clear
        contentView.backgroundColor = .clear
        card.layer.cornerRadius = 12
        card.clipsToBounds = true
        card.translatesAutoresizingMaskIntoConstraints = false
        accentBar.translatesAutoresizingMaskIntoConstraints = false
        indicator.translatesAutoresizingMaskIntoConstraints = false
        checkmark.translatesAutoresizingMaskIntoConstraints = false
        let labels = UIStackView(arrangedSubviews: [titleLabel, detailLabel])
        labels.axis = .vertical
        labels.spacing = 3
        labels.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(accentBar)
        card.addSubview(labels)
        card.addSubview(indicator)
        indicator.addSubview(checkmark)
        contentView.addSubview(card)
        NSLayoutConstraint.activate([
            card.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 16),
            card.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -16),
            card.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 4),
            card.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -4),
            card.heightAnchor.constraint(greaterThanOrEqualToConstant: 52),
            accentBar.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            accentBar.topAnchor.constraint(equalTo: card.topAnchor),
            accentBar.bottomAnchor.constraint(equalTo: card.bottomAnchor),
            accentBar.widthAnchor.constraint(equalToConstant: 3),
            labels.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 16),
            labels.trailingAnchor.constraint(equalTo: indicator.leadingAnchor, constant: -12),
            labels.centerYAnchor.constraint(equalTo: card.centerYAnchor),
            indicator.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -14),
            indicator.centerYAnchor.constraint(equalTo: card.centerYAnchor),
            indicator.widthAnchor.constraint(equalToConstant: 18),
            indicator.heightAnchor.constraint(equalToConstant: 18),
            checkmark.centerXAnchor.constraint(equalTo: indicator.centerXAnchor),
            checkmark.centerYAnchor.constraint(equalTo: indicator.centerYAnchor),
        ])
        titleLabel.font = .systemFont(ofSize: 15, weight: .regular)
        detailLabel.font = .systemFont(ofSize: 12, weight: .regular)
        detailLabel.numberOfLines = 0
        checkmark.tintColor = .white
        checkmark.isHidden = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func prepareForReuse() {
        super.prepareForReuse()
        titleLabel.text = nil
        detailLabel.text = nil
        row = nil
    }

    func configure(row: Row, theme: PageTheme) {
        self.row = row
        titleLabel.text = row.option.label
        let detail = [row.option.subtitle, row.option.state, row.option.error].compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
        detailLabel.text = detail
        detailLabel.isHidden = detail.isEmpty
        applyTheme(theme)
    }

    func applyTheme(_ theme: PageTheme) {
        let selected = row?.selected == true
        titleLabel.textColor = UIColor(theme.ink)
        detailLabel.textColor = UIColor(theme.muted)
        card.backgroundColor = selected
            ? UIColor(theme.accent).withAlphaComponent(0.12)
            : UIColor(theme.chip).withAlphaComponent(0.55)
        accentBar.backgroundColor = selected ? UIColor(theme.accent) : .clear
        indicator.backgroundColor = selected ? UIColor(theme.accent) : .clear
        indicator.layer.cornerRadius = 9
        indicator.layer.borderWidth = selected ? 0 : 1
        indicator.layer.borderColor = UIColor(theme.border).cgColor
        checkmark.isHidden = !selected
    }
}

private extension Array {
    subscript(safe index: Index) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
#endif
