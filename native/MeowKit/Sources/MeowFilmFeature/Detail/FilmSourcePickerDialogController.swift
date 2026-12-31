#if os(iOS)
import Combine
import UIKit
import MeowUI

struct FilmSourcePickerRow: Equatable {
    let option: FilmSelectionOption
    let detail: String
    let isErrorDetail: Bool
    let selected: Bool
    let probing: Bool
    let expanded: Bool
    let lines: [FilmSourceInspectLine]
    let activeLineID: String?
    let committingLineID: String?
}

@MainActor
public final class FilmSourcePickerDialogController: FloatingCardDialogController, UITableViewDelegate, UIScrollViewDelegate {
    private let model: FilmPlaybackModel?
    private let table = UITableView(frame: .zero, style: .plain)
    private let footer = LoadMoreTableFooterView()
    private var dataSource: UITableViewDiffableDataSource<Int, String>!
    private var projection = IndexedDiffableProjection<Int, String, FilmSourcePickerRow>()
    private(set) var rows: [FilmSourcePickerRow] = []
    private var cancellables = Set<AnyCancellable>()

    private var activePickerTask: Task<Void, Never>?
    private(set) var probingSourceID: String?
    private(set) var expandedSourceID: String?
    private var expandedLines: [FilmSourceInspectLine] = []
    private(set) var committingSourceID: String?
    private(set) var committingLineID: String?
    private(set) var inspectCacheBySourceID: [String: FilmSourceInspectResult] = [:]
    private var trackedSessionID: UUID?
    private var previousCanLoadMore = false
    private(set) var isClosing = false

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
                switch (lhs, rhs) {
                case (nil, nil): true
                case (let lhs?, let rhs?): lhs.hasSamePresentation(as: rhs)
                default: false
                }
            })
            .receive(on: RunLoop.main).sink { [weak self] _ in self?.render() }.store(in: &cancellables)
        model?.$snapshot
            .removeDuplicates(by: { lhs, rhs in
                switch (lhs, rhs) {
                case (nil, nil): true
                case (let lhs?, let rhs?): lhs.hasSamePresentation(as: rhs)
                default: false
                }
            })
            .receive(on: RunLoop.main).sink { [weak self] _ in self?.render() }.store(in: &cancellables)
        render()
    }

    private func buildBody() {
        table.delegate = self
        table.separatorStyle = .none
        table.backgroundColor = .clear
        table.rowHeight = UITableView.automaticDimension
        table.estimatedRowHeight = 60
        table.refreshControl = UIRefreshControl()
        table.refreshControl?.addTarget(self, action: #selector(refreshSources), for: .valueChanged)
        table.register(FilmSourcePickerCell.self, forCellReuseIdentifier: FilmSourcePickerCell.reuseIdentifier)
        table.translatesAutoresizingMaskIntoConstraints = false
        bodyContainer.addSubview(table)
        NSLayoutConstraint.activate([
            table.leadingAnchor.constraint(equalTo: bodyContainer.leadingAnchor),
            table.trailingAnchor.constraint(equalTo: bodyContainer.trailingAnchor),
            table.topAnchor.constraint(equalTo: bodyContainer.topAnchor),
            table.bottomAnchor.constraint(equalTo: bodyContainer.bottomAnchor),
        ])

        dataSource = UITableViewDiffableDataSource<Int, String>(tableView: table) { [weak self] table, indexPath, id in
            guard let self, let row = self.projection[id] else { return nil }
            let cell = table.dequeueReusableCell(
                withIdentifier: FilmSourcePickerCell.reuseIdentifier,
                for: indexPath
            ) as! FilmSourcePickerCell
            let capsuleWidth = max(120, table.bounds.width - 32 - 26)
            cell.configure(
                row: row,
                maxCapsuleWidth: capsuleWidth,
                theme: self.theme,
                onSelectLine: { [weak self] line in
                    _ = self?.commitLine(sourceID: row.option.id, line: line)
                }
            )
            return cell
        }

        footer.onLoadMore = { [weak self] in self?.loadMore(manual: true) }
        footer.frame = CGRect(x: 0, y: 0, width: table.bounds.width, height: 44)
        table.tableFooterView = footer
    }

    var currentSnapshot: FilmPlaybackSnapshot? { model?.presentation ?? model?.snapshot }

    private static func localizedDetail(for option: FilmSelectionOption) -> (text: String, isError: Bool) {
        var parts: [String] = []
        if !option.subtitle.isEmpty {
            parts.append(option.subtitle)
        }
        var isError = false
        switch option.state {
        case "idle", "ready", nil, "":
            break
        case "loading":
            parts.append("加载中…")
        case "error":
            isError = true
            if let code = option.error, !code.isEmpty {
                let err = FilmPlaybackError(code: code)
                parts.append(err.isCancellationError ? "加载失败" : err.localizedDescription)
            } else {
                parts.append("加载失败")
            }
        default:
            break
        }
        return (parts.joined(separator: " · "), isError)
    }

    private func clearTransientPickerState() {
        probingSourceID = nil
        expandedSourceID = nil
        expandedLines = []
        committingSourceID = nil
        committingLineID = nil
    }

    private func cancelActiveTask() {
        activePickerTask?.cancel()
        activePickerTask = nil
    }

    func render() {
        guard let snapshot = currentSnapshot else { return }

        if trackedSessionID != snapshot.sessionID {
            trackedSessionID = snapshot.sessionID
            cancelActiveTask()
            clearTransientPickerState()
            inspectCacheBySourceID.removeAll()
            previousCanLoadMore = false
        }

        let optionsByID = Dictionary(uniqueKeysWithValues: snapshot.sourceMenu.options.map { ($0.id, $0) })
        for cachedID in Array(inspectCacheBySourceID.keys) {
            guard let option = optionsByID[cachedID] else {
                inspectCacheBySourceID.removeValue(forKey: cachedID)
                continue
            }
            if option.state == "error" || option.state == "loading" {
                inspectCacheBySourceID.removeValue(forKey: cachedID)
            }
        }
        if let expandedID = expandedSourceID, optionsByID[expandedID] == nil {
            expandedSourceID = nil
            expandedLines = []
        }

        let selectedSourceID = snapshot.sourceMenu.selectedID
        let selectedLineID = snapshot.lineMenu.selectedID
        rows = snapshot.sourceMenu.options.map { option in
            let detail = Self.localizedDetail(for: option)
            let isProbing = (probingSourceID == option.id)
                || (committingSourceID == option.id && committingLineID == nil)
            let isExpanded = (expandedSourceID == option.id) && !expandedLines.isEmpty
            let activeLineID = (option.id == selectedSourceID) ? selectedLineID : nil
            let activeCommittingLineID = (committingSourceID == option.id) ? committingLineID : nil
            return FilmSourcePickerRow(
                option: option,
                detail: detail.text,
                isErrorDetail: detail.isError,
                selected: option.id == selectedSourceID,
                probing: isProbing,
                expanded: isExpanded,
                lines: isExpanded ? expandedLines : [],
                activeLineID: activeLineID,
                committingLineID: activeCommittingLineID
            )
        }

        let update = projection.update(section: 0, items: rows, id: { $0.option.id })
        let hasChanges = update.hasChanges
        dataSource?.applyIfNeeded(update, animatingDifferences: false) { [weak self] in
            guard let self, hasChanges, self.table.window != nil else { return }
            UIView.performWithoutAnimation {
                self.table.performBatchUpdates(nil)
            }
        }

        let menu = snapshot.sourceMenu
        let hasVideoSiteRows = rows.contains { $0.option.kind == "site" || $0.option.kind == "manual" }
        if !hasVideoSiteRows && snapshot.sourcesPending {
            footer.configure(
                hasMore: false,
                loading: true,
                exhaustedText: "正在加载站点源…",
                theme: theme
            )
        } else {
            footer.configure(
                hasMore: menu.canLoadMore,
                loading: menu.loadingMore,
                exhaustedText: rows.isEmpty ? "暂无可用站点数据源" : "暂无更多",
                theme: theme
            )
        }

        let becameLoadable = !previousCanLoadMore && menu.canLoadMore
        previousCanLoadMore = menu.canLoadMore
        if becameLoadable && !menu.loadingMore {
            let nearBottom = table.contentSize.height > 0
                && table.contentOffset.y + table.bounds.height >= table.contentSize.height - 80
            if !hasVideoSiteRows || nearBottom {
                loadMore(manual: false)
            }
        }
        applyTheme()
    }

    private func loadMore(manual: Bool) {
        guard let menu = currentSnapshot?.sourceMenu, menu.canLoadMore, !menu.loadingMore else { return }
        model?.command("search.more", parameters: ["manual": .bool(manual)])
    }

    @objc private func refreshSources() {
        cancelActiveTask()
        clearTransientPickerState()
        inspectCacheBySourceID.removeAll()
        model?.command("browse.refresh")
        table.refreshControl?.endRefreshing()
        render()
    }

    @discardableResult
    private func selectDirectMetadataOrSmart(_ option: FilmSelectionOption) -> Task<Void, Never> {
        cancelActiveTask()
        probingSourceID = nil
        expandedSourceID = nil
        expandedLines = []
        committingSourceID = option.id
        committingLineID = nil
        render()

        let task = Task { @MainActor [weak self] in
            guard let self, let model = self.model else { return }
            do {
                try await model.commitBrowseSource(sourceID: option.id)
                guard !Task.isCancelled, !self.isClosing else { return }
                self.clearTransientPickerState()
                self.requestDismiss()
            } catch {
                guard !Task.isCancelled, !self.isClosing else { return }
                if self.committingSourceID == option.id {
                    self.committingSourceID = nil
                    self.committingLineID = nil
                    self.render()
                }
                if !FilmPlaybackError.isCancelled(error) {
                    self.enqueueError(FilmPlaybackError.from(error).localizedDescription)
                }
            }
        }
        activePickerTask = task
        return task
    }

    @discardableResult
    private func selectConcreteSite(_ option: FilmSelectionOption) -> Task<Void, Never>? {
        if expandedSourceID == option.id {
            if committingSourceID == option.id && committingLineID != nil { return nil }
            expandedSourceID = nil
            expandedLines = []
            render()
            return nil
        }

        cancelActiveTask()
        probingSourceID = nil
        expandedSourceID = nil
        expandedLines = []
        committingSourceID = nil
        committingLineID = nil

        if let cached = inspectCacheBySourceID[option.id],
           cached.autoSelectLineID == nil,
           !cached.lines.isEmpty {
            expandedSourceID = option.id
            expandedLines = cached.lines
            render()
            return nil
        }

        probingSourceID = option.id
        render()

        let task = Task { @MainActor [weak self] in
            guard let self, let model = self.model else { return }
            do {
                let result = try await model.inspectSource(sourceID: option.id, refresh: false)
                guard !Task.isCancelled, !self.isClosing, self.probingSourceID == option.id else { return }
                if result.lines.isEmpty {
                    self.probingSourceID = nil
                    self.render()
                    self.enqueueError("该站点暂无可用线路")
                    return
                }
                if let autoLineID = result.autoSelectLineID {
                    self.probingSourceID = nil
                    self.committingSourceID = option.id
                    self.committingLineID = nil
                    self.render()
                    try await model.commitBrowseSource(sourceID: option.id, lineID: autoLineID)
                    guard !Task.isCancelled, !self.isClosing else { return }
                    self.clearTransientPickerState()
                    self.requestDismiss()
                    return
                }
                self.probingSourceID = nil
                self.inspectCacheBySourceID[option.id] = result
                self.expandedSourceID = option.id
                self.expandedLines = result.lines
                self.render()
            } catch {
                guard !Task.isCancelled, !self.isClosing else { return }
                if self.probingSourceID == option.id || self.committingSourceID == option.id {
                    self.probingSourceID = nil
                    self.committingSourceID = nil
                    self.committingLineID = nil
                    self.render()
                }
                if !FilmPlaybackError.isCancelled(error) {
                    self.enqueueError(FilmPlaybackError.from(error).localizedDescription)
                }
            }
        }
        activePickerTask = task
        return task
    }

    @discardableResult
    func commitLine(sourceID: String, line: FilmSourceInspectLine) -> Task<Void, Never>? {
        if committingSourceID == sourceID && committingLineID == line.id { return nil }
        cancelActiveTask()
        probingSourceID = nil
        committingSourceID = sourceID
        committingLineID = line.id
        render()

        let task = Task { @MainActor [weak self] in
            guard let self, let model = self.model else { return }
            do {
                try await model.commitBrowseSource(sourceID: sourceID, lineID: line.id)
                guard !Task.isCancelled, !self.isClosing else { return }
                self.clearTransientPickerState()
                self.requestDismiss()
            } catch {
                guard !Task.isCancelled, !self.isClosing else { return }
                if self.committingSourceID == sourceID && self.committingLineID == line.id {
                    self.committingSourceID = nil
                    self.committingLineID = nil
                    self.render()
                }
                if !FilmPlaybackError.isCancelled(error) {
                    self.enqueueError(FilmPlaybackError.from(error).localizedDescription)
                }
            }
        }
        activePickerTask = task
        return task
    }

    @discardableResult
    func handleRowSelection(at index: Int) -> Task<Void, Never>? {
        guard rows.indices.contains(index) else { return nil }
        let option = rows[index].option
        switch option.kind {
        case "tmdb", "douban", "smart":
            return selectDirectMetadataOrSmart(option)
        default:
            return selectConcreteSite(option)
        }
    }

    func scrollRowIntoViewIfNeeded(at index: Int) {
        guard isViewLoaded, table.numberOfSections > 0, index >= 0, index < table.numberOfRows(inSection: 0) else { return }
        table.layoutIfNeeded()
        table.scrollToRow(at: IndexPath(row: index, section: 0), at: .middle, animated: false)
    }

    public override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if footer.frame.width != table.bounds.width {
            footer.frame = CGRect(x: 0, y: 0, width: table.bounds.width, height: 44)
            table.tableFooterView = footer
        }
    }

    public func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: false)
        _ = handleRowSelection(at: indexPath.row)
    }

    public func tableView(_ tableView: UITableView, willDisplay cell: UITableViewCell, forRowAt indexPath: IndexPath) {
        if indexPath.row >= rows.count - 2 { loadMore(manual: false) }
    }

    public func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard scrollView.isDragging || scrollView.isDecelerating, scrollView.contentOffset.y > 0,
              scrollView.contentSize.height > 0 else { return }
        guard scrollView === table else { return }
        if scrollView.contentOffset.y + scrollView.bounds.height > scrollView.contentSize.height - 80 {
            loadMore(manual: false)
        }
    }

    public override func dialogWillClose() {
        isClosing = true
        cancelActiveTask()
        clearTransientPickerState()
        inspectCacheBySourceID.removeAll()
        cancellables.removeAll()
        super.dialogWillClose()
    }

    public override func applyTheme() {
        super.applyTheme()
        table.visibleCells.compactMap { $0 as? FilmSourcePickerCell }.forEach { $0.applyTheme(theme) }
        table.refreshControl?.tintColor = UIColor(theme.accent)
        footer.applyTheme(theme)
    }
}

@MainActor
private final class FilmSourcePickerCell: UITableViewCell, PageThemeable {
    static let reuseIdentifier = "FilmSourcePickerCell"

    private let card = UIView()
    private let accentBar = UIView()
    private let bodyStack = UIStackView()
    private let headerRow = UIView()
    private let labelStack = UIStackView()
    private let titleLabel = UILabel()
    private let detailLabel = UILabel()
    private let checkView = UIView()
    private let checkIcon = UIImageView(image: PageIcon.system(.checkmark, pointSize: 10))
    private let probingSpinner = UIActivityIndicatorView(style: .medium)
    private let capsuleWrap = FilmSourceCapsuleWrapView()

    private var currentTheme = PageTheme.light
    private var isRowSelected = false
    private var isErrorDetail = false
    private var isProbing = false

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        backgroundColor = .clear
        contentView.backgroundColor = .clear
        selectionStyle = .none

        card.layer.cornerRadius = 12
        card.clipsToBounds = true
        card.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(card)

        accentBar.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(accentBar)

        titleLabel.font = .systemFont(ofSize: 15, weight: .regular)
        titleLabel.numberOfLines = 1
        titleLabel.lineBreakMode = .byTruncatingTail

        detailLabel.font = .systemFont(ofSize: 12, weight: .regular)
        detailLabel.numberOfLines = 0

        labelStack.axis = .vertical
        labelStack.spacing = 3
        labelStack.addArrangedSubview(titleLabel)
        labelStack.addArrangedSubview(detailLabel)
        labelStack.translatesAutoresizingMaskIntoConstraints = false

        checkView.layer.cornerRadius = 9
        checkView.layer.borderWidth = 1
        checkView.translatesAutoresizingMaskIntoConstraints = false
        checkIcon.contentMode = .scaleAspectFit
        checkIcon.translatesAutoresizingMaskIntoConstraints = false
        checkView.addSubview(checkIcon)

        probingSpinner.hidesWhenStopped = true
        probingSpinner.translatesAutoresizingMaskIntoConstraints = false

        headerRow.translatesAutoresizingMaskIntoConstraints = false
        headerRow.addSubview(labelStack)
        headerRow.addSubview(checkView)
        headerRow.addSubview(probingSpinner)

        capsuleWrap.isHidden = true
        capsuleWrap.translatesAutoresizingMaskIntoConstraints = false

        bodyStack.axis = .vertical
        bodyStack.spacing = 10
        bodyStack.addArrangedSubview(headerRow)
        bodyStack.addArrangedSubview(capsuleWrap)
        bodyStack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(bodyStack)

        NSLayoutConstraint.activate([
            card.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 16),
            card.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -16),
            card.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 4),
            card.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -4),

            accentBar.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            accentBar.topAnchor.constraint(equalTo: card.topAnchor),
            accentBar.bottomAnchor.constraint(equalTo: card.bottomAnchor),
            accentBar.widthAnchor.constraint(equalToConstant: 3),

            bodyStack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 14),
            bodyStack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -12),
            bodyStack.topAnchor.constraint(equalTo: card.topAnchor, constant: 10),
            bodyStack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -10),

            headerRow.heightAnchor.constraint(greaterThanOrEqualToConstant: 32),

            labelStack.leadingAnchor.constraint(equalTo: headerRow.leadingAnchor),
            labelStack.trailingAnchor.constraint(equalTo: checkView.leadingAnchor, constant: -10),
            labelStack.topAnchor.constraint(greaterThanOrEqualTo: headerRow.topAnchor),
            labelStack.bottomAnchor.constraint(lessThanOrEqualTo: headerRow.bottomAnchor),
            labelStack.centerYAnchor.constraint(equalTo: headerRow.centerYAnchor),

            checkView.trailingAnchor.constraint(equalTo: headerRow.trailingAnchor),
            checkView.centerYAnchor.constraint(equalTo: headerRow.centerYAnchor),
            checkView.widthAnchor.constraint(equalToConstant: 18),
            checkView.heightAnchor.constraint(equalToConstant: 18),
            checkIcon.centerXAnchor.constraint(equalTo: checkView.centerXAnchor),
            checkIcon.centerYAnchor.constraint(equalTo: checkView.centerYAnchor),

            probingSpinner.centerXAnchor.constraint(equalTo: checkView.centerXAnchor),
            probingSpinner.centerYAnchor.constraint(equalTo: checkView.centerYAnchor),
        ])

        applyAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func prepareForReuse() {
        super.prepareForReuse()
        titleLabel.text = nil
        detailLabel.text = nil
        detailLabel.isHidden = false
        isRowSelected = false
        isErrorDetail = false
        isProbing = false
        probingSpinner.stopAnimating()
        checkView.isHidden = false
        capsuleWrap.isHidden = true
        capsuleWrap.reset()
        applyAppearance()
    }

    func configure(
        row: FilmSourcePickerRow,
        maxCapsuleWidth: CGFloat,
        theme: PageTheme,
        onSelectLine: @escaping @MainActor (FilmSourceInspectLine) -> Void
    ) {
        currentTheme = theme
        isRowSelected = row.selected
        isErrorDetail = row.isErrorDetail
        isProbing = row.probing

        titleLabel.text = row.option.label
        detailLabel.text = row.detail
        detailLabel.isHidden = row.detail.isEmpty

        if row.probing {
            checkView.isHidden = true
            probingSpinner.startAnimating()
        } else {
            probingSpinner.stopAnimating()
            checkView.isHidden = false
        }

        if row.expanded && !row.lines.isEmpty {
            capsuleWrap.isHidden = false
            capsuleWrap.configure(
                lines: row.lines,
                activeLineID: row.activeLineID,
                committingLineID: row.committingLineID,
                maxWidth: maxCapsuleWidth,
                theme: theme,
                onSelect: onSelectLine
            )
        } else {
            capsuleWrap.isHidden = true
            capsuleWrap.reset()
        }

        applyAppearance()
    }

    func applyTheme(_ theme: PageTheme) {
        currentTheme = theme
        applyAppearance()
        capsuleWrap.applyTheme(theme)
    }

    private func applyAppearance() {
        card.backgroundColor = isRowSelected
            ? UIColor(currentTheme.accent).withAlphaComponent(0.12)
            : UIColor(currentTheme.chip).withAlphaComponent(0.55)
        accentBar.backgroundColor = UIColor(currentTheme.accent)
        accentBar.isHidden = !isRowSelected
        titleLabel.textColor = UIColor(currentTheme.ink)
        detailLabel.textColor = UIColor(isErrorDetail ? currentTheme.settings.danger : currentTheme.muted)
        probingSpinner.color = UIColor(currentTheme.muted)
        if isRowSelected {
            checkView.backgroundColor = UIColor(currentTheme.accent)
            checkView.layer.borderWidth = 0
            checkView.layer.borderColor = UIColor(currentTheme.accent).cgColor
            checkIcon.isHidden = false
            checkIcon.tintColor = UIColor(currentTheme.onAccent)
        } else {
            checkView.backgroundColor = .clear
            checkView.layer.borderWidth = 1
            checkView.layer.borderColor = UIColor(currentTheme.border).cgColor
            checkIcon.isHidden = true
        }
    }
}

@MainActor
private final class FilmSourceCapsuleWrapView: UIView, PageThemeable {
    private static let horizontalSpacing: CGFloat = 8
    private static let verticalSpacing: CGFloat = 8
    private static let capsuleHeight: CGFloat = 30

    private var lines: [FilmSourceInspectLine] = []
    private var buttons: [UIButton] = []
    private var activeLineID: String?
    private var committingLineID: String?
    private var currentTheme = PageTheme.light
    private var onSelect: (@MainActor (FilmSourceInspectLine) -> Void)?
    private var capsuleWrapMaxWidth: CGFloat = 0
    private var heightConstraint: NSLayoutConstraint!

    override init(frame: CGRect) {
        super.init(frame: frame)
        heightConstraint = heightAnchor.constraint(equalToConstant: 0)
        heightConstraint.priority = UILayoutPriority(999)
        heightConstraint.isActive = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func reset() {
        lines = []
        activeLineID = nil
        committingLineID = nil
        onSelect = nil
        for button in buttons { button.removeFromSuperview() }
        buttons.removeAll()
        if heightConstraint.constant != 0 { heightConstraint.constant = 0 }
    }

    func configure(
        lines: [FilmSourceInspectLine],
        activeLineID: String?,
        committingLineID: String?,
        maxWidth: CGFloat,
        theme: PageTheme,
        onSelect: @escaping @MainActor (FilmSourceInspectLine) -> Void
    ) {
        self.currentTheme = theme
        self.activeLineID = activeLineID
        self.committingLineID = committingLineID
        self.onSelect = onSelect
        if maxWidth > 0 { self.capsuleWrapMaxWidth = maxWidth }

        if self.lines != lines {
            self.lines = lines
            for button in buttons { button.removeFromSuperview() }
            buttons = lines.map { line in
                let button = UIButton(type: .system)
                button.accessibilityIdentifier = "film.source.line.\(line.id)"
                button.addAction(UIAction { [weak self] _ in
                    self?.onSelect?(line)
                }, for: .touchUpInside)
                addSubview(button)
                return button
            }
        }

        updateButtonsAppearance()
        let width = bounds.width > 0 ? bounds.width : capsuleWrapMaxWidth
        let height = layoutCapsules(forWidth: width, applyFrames: bounds.width > 0)
        if abs(heightConstraint.constant - height) > 0.5 {
            heightConstraint.constant = height
        }
    }

    func applyTheme(_ theme: PageTheme) {
        currentTheme = theme
        updateButtonsAppearance()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard !buttons.isEmpty, bounds.width > 0 else { return }
        capsuleWrapMaxWidth = bounds.width
        let height = layoutCapsules(forWidth: bounds.width, applyFrames: true)
        if abs(heightConstraint.constant - height) > 0.5 {
            heightConstraint.constant = height
        }
    }

    private func updateButtonsAppearance() {
        let locked = committingLineID != nil
        for (line, button) in zip(lines, buttons) {
            let selected = line.id == activeLineID
            let loading = line.id == committingLineID
            var config = UIButton.Configuration.filled()
            config.title = line.label
            config.cornerStyle = .capsule
            config.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 12, bottom: 0, trailing: 12)
            config.showsActivityIndicator = loading
            config.imagePadding = 6
            config.titleLineBreakMode = .byTruncatingTail
            config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
                var updated = attributes
                updated.font = .systemFont(ofSize: 13, weight: .regular)
                return updated
            }
            if selected {
                config.baseBackgroundColor = UIColor(currentTheme.accent)
                config.baseForegroundColor = UIColor(currentTheme.onAccent)
                config.background.strokeWidth = 0
                config.background.strokeColor = .clear
            } else {
                config.baseBackgroundColor = UIColor(currentTheme.chip)
                config.baseForegroundColor = UIColor(currentTheme.ink)
                config.background.strokeWidth = 1
                config.background.strokeColor = UIColor(currentTheme.border)
            }
            button.configuration = config
            button.isUserInteractionEnabled = !locked
            button.alpha = locked && !loading ? 0.6 : 1
            button.accessibilityTraits = selected ? [.button, .selected] : .button
        }
    }

    private func layoutCapsules(forWidth availableWidth: CGFloat, applyFrames: Bool) -> CGFloat {
        guard !buttons.isEmpty else { return 0 }
        let maxWidth = max(120, availableWidth)
        var x: CGFloat = 0
        var y: CGFloat = 0
        for button in buttons {
            let fitting = button.sizeThatFits(CGSize(width: maxWidth, height: Self.capsuleHeight))
            let width = min(maxWidth, max(44, ceil(fitting.width)))
            if x > 0 && x + width > maxWidth {
                x = 0
                y += Self.capsuleHeight + Self.verticalSpacing
            }
            if applyFrames {
                button.frame = CGRect(x: x, y: y, width: width, height: Self.capsuleHeight)
            }
            x += width + Self.horizontalSpacing
        }
        return y + Self.capsuleHeight
    }
}
#endif
