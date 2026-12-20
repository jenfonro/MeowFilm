#if os(iOS)
import Combine
import MeowContracts
import MeowMusicNativeService
import MeowMusicPlatform
import MeowPlayback
import MeowUI
import UIKit

@MainActor
final class MusicSourcesViewController: FloatingCardDialogController, UITableViewDelegate, UIScrollViewDelegate {
    override var showsCloseButton: Bool { true }
    override var dismissesOnBackdropTap: Bool { true }
    override var showsHeaderDivider: Bool { false }
    override var showsFooter: Bool { false }
    override var usesCustomBodyContainer: Bool { true }
    override var fixedCardHeightRatio: CGFloat? { 0.68 }
    override var fixedCardMaxHeight: CGFloat { 540 }

    let resolver: MusicSourceResolver
    let exclusions: MusicExclusionService
    let sourceSession: MusicSourceSessionController
    let queue: MusicQueueController
    let accounts: MusicAccountAccessStore
    let tracks: [MusicSong]
    private let originIsCurrent: @MainActor () -> Bool
    private let occurrence: String?
    private let inspectingCurrent: Bool
    private let access: [MusicAccountPlatform: MusicAccountSnapshot]
    private let table = UITableView(frame: .zero, style: .plain)
    private let refresh = UIRefreshControl()
    private let currentCard = UIView()
    private let currentCardContainer = UIView()
    private let currentTitle = UILabel()
    private let currentBadge = UILabel()
    private let currentQuality = UILabel()
    private let currentSource = UILabel()
    private let footer = UIView()
    private let more = UIButton(type: .system)
    private let moreSpinner = UIActivityIndicatorView(style: .medium)
    private let footerLabel = UILabel()
    private var session: MusicSourceSession?
    private var snapshot: MusicResolvedSourcesSnapshot?
    private var loading = false
    private var changing = false
    private var ownsInspection = false
    private var readError: String?
    private var actionError: String?
    private var isDialogActive = false
    private var hasStartedInspection = false
    private var observations: Set<AnyCancellable> = []
    private var observationTask: Task<Void, Never>?
    private var dataSource: UITableViewDiffableDataSource<Int, String>!
    private struct Row { let source: MusicResolvedSource; let isCurrent: Bool }
    private var rowProjection = IndexedDiffableProjection<Int, String, Row>()

    init(resolver: MusicSourceResolver, exclusions: MusicExclusionService,
         sourceSession: MusicSourceSessionController, queue: MusicQueueController,
         accounts: MusicAccountAccessStore, tracks: [MusicSong],
         appearance: MusicAppearancePreferencesStore, themeProvider: any PageThemeProviding,
         originIsCurrent: @escaping @MainActor () -> Bool = { true }) {
        self.resolver = resolver; self.exclusions = exclusions; self.sourceSession = sourceSession
        self.queue = queue; self.accounts = accounts; self.tracks = tracks; self.originIsCurrent = originIsCurrent
        occurrence = queue.current?.id
        inspectingCurrent = tracks.contains { $0.songID == queue.current?.songID }
        access = accounts.snapshots
        super.init(title: "音源选择", themeProvider: themeProvider)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        currentCard.layer.cornerRadius = 12
        currentCardContainer.translatesAutoresizingMaskIntoConstraints = false
        currentCardContainer.addSubview(currentCard)
        currentCard.translatesAutoresizingMaskIntoConstraints = false
        let contentStack = UIStackView(arrangedSubviews: [currentCardContainer, table])
        contentStack.axis = .vertical
        contentStack.spacing = 10
        contentStack.translatesAutoresizingMaskIntoConstraints = false
        bodyContainer.addSubview(contentStack)
        currentTitle.text = "当前播放"
        currentTitle.font = .systemFont(ofSize: 12, weight: .regular)
        currentBadge.textAlignment = .center
        currentBadge.font = .systemFont(ofSize: 11, weight: .regular)
        currentBadge.layer.cornerRadius = 13
        currentBadge.clipsToBounds = true
        currentBadge.translatesAutoresizingMaskIntoConstraints = false
        currentQuality.font = .systemFont(ofSize: 15, weight: .regular)
        currentSource.font = .systemFont(ofSize: 12, weight: .regular)
        let currentText = UIStackView(arrangedSubviews: [currentQuality, currentSource])
        currentText.axis = .vertical; currentText.spacing = 2
        let summary = UIStackView(arrangedSubviews: [currentBadge, currentText])
        summary.axis = .horizontal; summary.alignment = .center; summary.spacing = 10
        let summaryStack = UIStackView(arrangedSubviews: [currentTitle, summary])
        summaryStack.axis = .vertical; summaryStack.spacing = 8
        summaryStack.translatesAutoresizingMaskIntoConstraints = false
        currentCard.addSubview(summaryStack)
        NSLayoutConstraint.activate([
            currentBadge.widthAnchor.constraint(equalToConstant: 26), currentBadge.heightAnchor.constraint(equalToConstant: 26),
            summaryStack.leadingAnchor.constraint(equalTo: currentCard.leadingAnchor, constant: 12),
            summaryStack.trailingAnchor.constraint(equalTo: currentCard.trailingAnchor, constant: -12),
            summaryStack.topAnchor.constraint(equalTo: currentCard.topAnchor, constant: 12),
            summaryStack.bottomAnchor.constraint(equalTo: currentCard.bottomAnchor, constant: -12)
        ])
        table.backgroundColor = .clear; table.separatorStyle = .none; table.delegate = self
        table.rowHeight = UITableView.automaticDimension; table.estimatedRowHeight = 58
        table.register(MusicSourceRowCell.self, forCellReuseIdentifier: MusicSourceRowCell.reuseIdentifier)
        table.translatesAutoresizingMaskIntoConstraints = false
        contentStack.addArrangedSubview(table)
        NSLayoutConstraint.activate([
            contentStack.topAnchor.constraint(equalTo: bodyContainer.topAnchor, constant: 8),
            contentStack.leadingAnchor.constraint(equalTo: bodyContainer.leadingAnchor),
            contentStack.trailingAnchor.constraint(equalTo: bodyContainer.trailingAnchor),
            contentStack.bottomAnchor.constraint(equalTo: bodyContainer.bottomAnchor),
            currentCard.leadingAnchor.constraint(equalTo: currentCardContainer.leadingAnchor, constant: 16),
            currentCard.trailingAnchor.constraint(equalTo: currentCardContainer.trailingAnchor, constant: -16),
            currentCard.topAnchor.constraint(equalTo: currentCardContainer.topAnchor),
            currentCard.bottomAnchor.constraint(equalTo: currentCardContainer.bottomAnchor)
        ])
        dataSource = UITableViewDiffableDataSource<Int, String>(tableView: table) { [weak self] table, path, id in
            guard let self, let row = self.rowProjection[id] else { return nil }
            let cell = table.dequeueReusableCell(withIdentifier: MusicSourceRowCell.reuseIdentifier, for: path) as! MusicSourceRowCell
            cell.configure(source: row.source, isCurrent: row.isCurrent, theme: self.theme)
            return cell
        }
        refresh.addTarget(self, action: #selector(refreshSources), for: .valueChanged)
        table.refreshControl = refresh
        more.setTitle("加载更多", for: .normal)
        more.titleLabel?.font = .systemFont(ofSize: 13, weight: .regular)
        more.contentEdgeInsets = UIEdgeInsets(top: 0, left: 18, bottom: 0, right: 18)
        more.layer.cornerRadius = 17
        more.clipsToBounds = true
        more.addAction(UIAction { [weak self] _ in self?.loadMore() }, for: .touchUpInside)
        moreSpinner.hidesWhenStopped = true
        moreSpinner.isUserInteractionEnabled = false
        more.addSubview(moreSpinner)
        footerLabel.font = .systemFont(ofSize: 13, weight: .regular)
        footerLabel.textAlignment = .center
        footer.frame = CGRect(x: 0, y: 0, width: table.bounds.width, height: 44)
        table.tableFooterView = footer
        footer.addSubview(more); footer.addSubview(footerLabel)
        moreSpinner.translatesAutoresizingMaskIntoConstraints = false; more.translatesAutoresizingMaskIntoConstraints = false
        footerLabel.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            moreSpinner.centerXAnchor.constraint(equalTo: more.centerXAnchor), moreSpinner.centerYAnchor.constraint(equalTo: more.centerYAnchor),
            more.centerXAnchor.constraint(equalTo: footer.centerXAnchor), more.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
            more.heightAnchor.constraint(equalToConstant: 34),
            footerLabel.centerXAnchor.constraint(equalTo: footer.centerXAnchor), footerLabel.centerYAnchor.constraint(equalTo: footer.centerYAnchor)
        ])
        queue.$queueState.removeDuplicates().receive(on: RunLoop.main).sink { [weak self] _ in self?.reconcileAccess() }.store(in: &observations)
        accounts.$snapshots.removeDuplicates().receive(on: RunLoop.main).sink { [weak self] _ in self?.reconcileAccess() }.store(in: &observations)
        sourceSession.activeAttemptPublisher.removeDuplicates().receive(on: RunLoop.main).sink { [weak self] _ in self?.render() }.store(in: &observations)
        sourceSession.$activeAudioDelivery.removeDuplicates().receive(on: RunLoop.main).sink { [weak self] _ in self?.render() }.store(in: &observations)
        sourceSession.$activeSourceTitle.removeDuplicates().receive(on: RunLoop.main).sink { [weak self] _ in self?.render() }.store(in: &observations)
        render()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        isDialogActive = true
        if !hasStartedInspection { hasStartedInspection = true; startInspection() }
        render()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if footer.frame.width != table.bounds.width {
            footer.frame = CGRect(x: 0, y: 0, width: table.bounds.width, height: 44)
            table.tableFooterView = footer
        }
    }

    override func dialogWillClose() {
        isDialogActive = false
        observations.removeAll()
        observationTask?.cancel(); observationTask = nil
        if ownsInspection, let session { Task { await session.close() } }
    }

    private var admitted: Bool {
        isDialogActive && originIsCurrent() && (!inspectingCurrent || queue.current?.id == occurrence) && accounts.snapshots == access
    }
    private var canSelect: Bool {
        tracks.contains { $0.songID == queue.current?.songID } && !sourceSession.isResolving
    }
    private func reconcileAccess() {
        guard isDialogActive, !admitted else { return }
        requestDismiss()
    }
    private func startInspection() {
        guard admitted, session == nil,
              let song = tracks.first(where: { $0.songID == queue.current?.songID }) ?? tracks.first else { return }
        let revision = queue.queueState.revision
        runDialogTask(key: "inspect") { [weak self] in
            guard let self else { return }
            do {
                let value: MusicSourceSession
                let owns: Bool
                if self.inspectingCurrent, let occurrence = self.occurrence {
                    value = try await self.resolver.sourceSession(occurrenceID: occurrence, expectedQueueRevision: revision); owns = false
                } else { value = try await self.resolver.inspectSources(for: song); owns = true }
                guard self.admitted else { if owns { await value.close() }; return }
                self.session = value; self.ownsInspection = owns
                let updates = await value.updates()
                self.loadMore()
                self.observationTask = Task { [weak self] in
                    guard let self else { return }
                    do {
                        for try await value in updates {
                            guard self.admitted, !Task.isCancelled else { return }
                            self.snapshot = value; self.render()
                        }
                    } catch {
                        guard self.admitted, !Task.isCancelled, MusicServiceError.sanitized(error) != .cancelled else { return }
                        self.readError = MusicServiceError.sanitized(error).localizedDescription; self.render()
                    }
                }
            } catch {
                guard self.admitted, MusicServiceError.sanitized(error) != .cancelled else { return }
                self.readError = MusicServiceError.sanitized(error).localizedDescription; self.render()
            }
        }
    }
    @objc private func refreshSources() { loadMore() }
    private func loadMore() {
        guard admitted, !loading, !changing else { return }
        guard let session else { startInspection(); return }
        loading = true; readError = nil; actionError = nil; render()
        runDialogTask(key: "load-more") { [weak self] in
            guard let self else { return }
            defer { self.loading = false; self.refresh.endRefreshing(); self.render() }
            do {
                let value = try await session.loadMore()
                guard self.admitted, !Task.isCancelled else { return }
                self.snapshot = value
            } catch {
                if self.admitted, !Task.isCancelled, MusicServiceError.sanitized(error) != .cancelled { self.readError = MusicServiceError.sanitized(error).localizedDescription }
            }
        }
    }
    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard readError == nil, !rowProjection.items.isEmpty, snapshot?.hasMore == true, !loading,
              scrollView.contentOffset.y + scrollView.bounds.height >= scrollView.contentSize.height - 120 else { return }
        loadMore()
    }
    func tableView(_ tableView: UITableView, willDisplay cell: UITableViewCell, forRowAt indexPath: IndexPath) {
        guard readError == nil, !rowProjection.items.isEmpty, snapshot?.hasMore == true, !loading,
              indexPath.row >= max(0, tableView.numberOfRows(inSection: 0) - 3) else { return }
        loadMore()
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard admitted, canSelect, !changing, let session, let id = dataSource.itemIdentifier(for: indexPath) else { return }
        changing = true
        actionError = nil
        runDialogTask(key: "choose") { [weak self] in
            guard let self else { return }
            defer { self.changing = false; self.render() }
            do { try await self.sourceSession.choose(sourceID: id, from: session); if self.admitted { self.requestDismiss() } }
            catch {
                guard MusicServiceError.sanitized(error) != .cancelled else { return }
                self.actionError = (error as? PlaybackNetworkError)?.localizedDescription ?? (error as? NativePlaybackError)?.localizedDescription ?? MusicServiceError.sanitized(error).localizedDescription
            }
        }
    }
    func tableView(_ tableView: UITableView, trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        guard admitted, !changing, let session, let id = dataSource.itemIdentifier(for: indexPath),
              let source = rowProjection[id]?.source, let song = snapshot?.song ?? tracks.first,
              song.sources.count > 1 || song.sources.first?.sourceKey != source.selection.sourceKey else { return nil }
        let action = UIContextualAction(style: .destructive, title: "不是这首歌") { [weak self] _, _, finish in
            guard let self, self.admitted else { finish(false); return }
            self.changing = true
            self.actionError = nil
            self.runDialogTask(key: "exclude") { [weak self] in
                guard let self else { return }
                defer { self.changing = false; self.render() }
                do {
                    if self.canSelect { try await self.sourceSession.excludeRecording(source) }
                    else {
                        try await self.exclusions.excludeRecordingSource(songID: song.songID, sourceKey: source.selection.sourceKey)
                        try await session.reject(sourceKey: source.selection.sourceKey)
                    }
                } catch { if !Task.isCancelled, MusicServiceError.sanitized(error) != .cancelled { self.actionError = MusicServiceError.sanitized(error).localizedDescription } }
            }
            finish(true)
        }
        let result = UISwipeActionsConfiguration(actions: [action]); result.performsFirstActionWithFullSwipe = false; return result
    }

    override func applyTheme() {
        super.applyTheme()
        guard isViewLoaded else { return }
        currentCard.backgroundColor = UIColor(theme.chip)
        currentTitle.textColor = UIColor(theme.muted)
        currentBadge.backgroundColor = UIColor(theme.accent).withAlphaComponent(0.14)
        currentBadge.textColor = UIColor(theme.accent)
        currentQuality.textColor = UIColor(theme.ink); currentSource.textColor = UIColor(theme.muted)
        refresh.tintColor = UIColor(theme.accent)
        moreSpinner.color = UIColor(theme.muted)
        more.backgroundColor = UIColor(theme.chip)
        more.layer.borderColor = UIColor(theme.border).cgColor
        more.layer.borderWidth = 1
        let moreTitleColor = isLoadingMore ? UIColor.clear : UIColor(theme.muted)
        more.setTitleColor(moreTitleColor, for: .normal)
        more.setTitleColor(moreTitleColor, for: .disabled)
        footerLabel.textColor = UIColor(theme.muted)
        for cell in table.visibleCells { (cell as? MusicSourceRowCell)?.applyTheme(theme) }
    }

    private var isLoadingMore: Bool { loading || snapshot?.isLoading == true }
    /// The active playback identity may come from the transparent file cache with a
    /// zero generation; the row match therefore keys on the stable source identity.
    private static func matches(_ source: MusicResolvedSource, _ selection: MusicPlaybackSelection) -> Bool {
        guard source.selection.installationId == selection.installationId,
              source.selection.siteId == selection.siteId,
              source.selection.sourceKey == selection.sourceKey else { return false }
        if source.selection.quality == selection.quality { return true }
        let measured = source.delivery?.quality ?? ""
        return !measured.isEmpty && measured == selection.quality
    }
    private func render() {
        guard dataSource != nil else { return }
        let activeDelivery = sourceSession.activeAudioDelivery
        let current = sourceSession.activeSelection
        let activeSource = current.flatMap { selection in
            (snapshot?.sources ?? []).first { Self.matches($0, selection) }
        }
        let showCurrent = inspectingCurrent && queue.current?.songID == tracks.first(where: { $0.songID == queue.current?.songID })?.songID && activeDelivery != nil
        currentCardContainer.isHidden = !showCurrent
        if let delivery = activeDelivery {
            currentBadge.text = MusicQualityLabel.badge(delivery.quality)
            currentQuality.text = MusicQualityLabel.name(delivery.quality)
            currentSource.text = activeSource?.title ?? sourceSession.activeSourceTitle ?? ""
        }
        let selectedID: String? = current.flatMap { selection in
            (snapshot?.sources ?? []).first { Self.matches($0, selection) }?.id
        }
        let rows = (snapshot?.sources ?? []).map { source -> Row in
            let selected = activeDelivery != nil && source.id == selectedID
            let projected = selected
                ? MusicResolvedSource(id: source.id, selection: source.selection, title: source.title, delivery: activeDelivery)
                : source
            return Row(source: projected, isCurrent: selected)
        }
        let update = rowProjection.update(section: 0, items: rows, id: { $0.source.id },
            isChanged: { $0.source.title != $1.source.title || $0.source.selection != $1.source.selection || $0.source.delivery != $1.source.delivery || $0.isCurrent != $1.isCurrent })
        dataSource.applyIfNeeded(update, animatingDifferences: false)
        let isLoading = isLoadingMore
        let hasMore = snapshot?.hasMore ?? true
        if isLoading { moreSpinner.startAnimating() } else { moreSpinner.stopAnimating() }
        more.isHidden = !hasMore
        more.isEnabled = admitted && !changing && !isLoading
        footerLabel.isHidden = isLoading || hasMore
        footerLabel.text = rows.isEmpty ? "暂无已确认可切换音源" : "暂无更多"
        table.backgroundColor = .clear
        setErrorMessage(admitted ? actionError ?? readError : nil)
        applyTheme()
    }
}

@MainActor
private final class MusicSourceRowCell: UITableViewCell {
    static let reuseIdentifier = "music.source.row"
    private let card = UIView()
    private let accent = UIView()
    private let badge = UILabel()
    private let title = UILabel()
    private let detail = UILabel()
    private let indicator = UIView()
    private let check = UIImageView(image: UIImage(systemName: "checkmark", withConfiguration: UIImage.SymbolConfiguration(pointSize: 10, weight: .regular)))
    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        backgroundColor = .clear; contentView.backgroundColor = .clear; selectionStyle = .none
        card.layer.cornerRadius = 12; card.clipsToBounds = true; card.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(card)
        accent.translatesAutoresizingMaskIntoConstraints = false
        badge.layer.cornerRadius = 13; badge.clipsToBounds = true; badge.textAlignment = .center
        let stack = UIStackView(arrangedSubviews: [title, detail]); stack.axis = .vertical; stack.spacing = 3
        title.font = .systemFont(ofSize: 15, weight: .regular); detail.font = .systemFont(ofSize: 12, weight: .regular)
        badge.font = .systemFont(ofSize: 11, weight: .regular)
        badge.translatesAutoresizingMaskIntoConstraints = false; stack.translatesAutoresizingMaskIntoConstraints = false
        indicator.layer.cornerRadius = 9; indicator.layer.borderWidth = 1; indicator.translatesAutoresizingMaskIntoConstraints = false
        check.translatesAutoresizingMaskIntoConstraints = false; check.contentMode = .scaleAspectFit; indicator.addSubview(check)
        card.addSubview(accent); card.addSubview(badge); card.addSubview(stack); card.addSubview(indicator)
        NSLayoutConstraint.activate([
            card.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 16), card.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -16),
            card.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 4), card.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -4),
            card.heightAnchor.constraint(greaterThanOrEqualToConstant: 52),
            accent.leadingAnchor.constraint(equalTo: card.leadingAnchor), accent.topAnchor.constraint(equalTo: card.topAnchor), accent.bottomAnchor.constraint(equalTo: card.bottomAnchor), accent.widthAnchor.constraint(equalToConstant: 3),
            badge.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 12), badge.centerYAnchor.constraint(equalTo: card.centerYAnchor), badge.widthAnchor.constraint(equalToConstant: 26), badge.heightAnchor.constraint(equalToConstant: 26),
            stack.leadingAnchor.constraint(equalTo: badge.trailingAnchor, constant: 12), stack.centerYAnchor.constraint(equalTo: card.centerYAnchor), stack.trailingAnchor.constraint(lessThanOrEqualTo: indicator.leadingAnchor, constant: -8),
            indicator.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -12), indicator.centerYAnchor.constraint(equalTo: card.centerYAnchor), indicator.widthAnchor.constraint(equalToConstant: 18), indicator.heightAnchor.constraint(equalToConstant: 18),
            check.centerXAnchor.constraint(equalTo: indicator.centerXAnchor), check.centerYAnchor.constraint(equalTo: indicator.centerYAnchor)
        ])
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func prepareForReuse() {
        super.prepareForReuse()
        badge.text = nil
        title.text = nil
        detail.text = nil
        applyTheme(PageTheme(), current: false)
    }
    func configure(source: MusicResolvedSource, isCurrent: Bool, theme: PageTheme) {
        title.text = MusicQualityLabel.name(source.delivery?.quality ?? source.selection.quality)
        detail.text = source.title
        badge.text = MusicQualityLabel.badge(source.delivery?.quality ?? source.selection.quality)
        applyTheme(theme, current: isCurrent)
    }
    func applyTheme(_ theme: PageTheme, current: Bool? = nil) {
        let selected = current ?? (accent.isHidden == false)
        card.backgroundColor = UIColor(theme.accent).withAlphaComponent(selected ? 0.12 : 0.001)
        accent.backgroundColor = UIColor(theme.accent); accent.isHidden = !selected
        badge.backgroundColor = UIColor(theme.chip); badge.textColor = UIColor(theme.ink)
        title.textColor = UIColor(theme.ink); detail.textColor = UIColor(theme.muted)
        indicator.layer.borderColor = UIColor(theme.muted).withAlphaComponent(0.45).cgColor
        indicator.backgroundColor = selected ? UIColor(theme.accent) : .clear
        check.tintColor = UIColor(theme.onAccent); check.isHidden = !selected
    }
}
#endif
