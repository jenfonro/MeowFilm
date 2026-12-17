#if os(iOS)
import MeowContracts
import MeowMusicNativeService
import MeowMusicPlatform
import MeowPlayback
import UIKit
import MeowUI

/// Playback retains its source session; other songs use a page-owned inspection.
@MainActor
final class MusicSourcesViewController: MusicPageViewController, UITableViewDelegate {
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
    private let more = UIButton(type: .system)
    private let emptyLabel = UILabel()
    private var session: MusicSourceSession?
    private var snapshot: MusicResolvedSourcesSnapshot?
    private var loading = false
    private var changing = false
    private var ownsInspection = false
    private var readError: String?
    private var dataSource: UITableViewDiffableDataSource<Int, String>!
    private struct Row { let source: MusicResolvedSource; let isCurrent: Bool }
    private var rowProjection = IndexedDiffableProjection<Int, String, Row>()

    init(resolver: MusicSourceResolver, exclusions: MusicExclusionService,
         sourceSession: MusicSourceSessionController, queue: MusicQueueController,
         accounts: MusicAccountAccessStore, tracks: [MusicSong],
         appearance: MusicAppearancePreferencesStore, themeProvider: any PageThemeProviding,
         originIsCurrent: @escaping @MainActor () -> Bool = { true }) {
        self.resolver = resolver
        self.exclusions = exclusions
        self.sourceSession = sourceSession
        self.queue = queue
        self.accounts = accounts
        self.tracks = tracks
        self.originIsCurrent = originIsCurrent
        occurrence = queue.current?.id
        inspectingCurrent = tracks.contains { $0.songID == queue.current?.songID }
        access = accounts.snapshots
        super.init(appearance: appearance, themeProvider: themeProvider)
        pageTitle = "选择音源"
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        pageHeader.setLeading(PageHeaderButton(
            image: PageIcon.image(.close, size: 18), accessibilityLabel: "关闭"
        ) { [weak self] in self?.dismissSelf(animated: true) })
        table.backgroundColor = .clear
        table.separatorStyle = .none
        table.delegate = self
        table.register(MusicSourceRowCell.self, forCellReuseIdentifier: MusicSourceRowCell.reuseIdentifier)
        dataSource = UITableViewDiffableDataSource(tableView: table) { [weak self] table, path, id in
            guard let self, let source = self.rowProjection[id] else { return nil }
            let cell = table.dequeueReusableCell(withIdentifier: MusicSourceRowCell.reuseIdentifier,
                                                for: path) as! MusicSourceRowCell
            cell.configure(source: source.source, isCurrent: source.isCurrent, theme: self.theme)
            return cell
        }
        table.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(table)
        NSLayoutConstraint.activate([
            table.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            table.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            table.topAnchor.constraint(equalTo: contentTopAnchor),
            table.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
        more.setTitle("加载更多", for: .normal)
        more.frame.size.height = 48
        more.addAction(UIAction { [weak self] _ in self?.loadMore() }, for: .touchUpInside)
        table.tableFooterView = more
        pageHeader.setTrailing([PageHeaderButton(
            image: UIImage(systemName: "arrow.clockwise")!, accessibilityLabel: "刷新"
        ) { [weak self] in self?.loadMore() }])
        observeDistinct(queue.$queueState.eraseToAnyPublisher()) { [weak self] _ in self?.reconcileAccess() }
        observeDistinct(accounts.$snapshots.eraseToAnyPublisher()) { [weak self] _ in self?.reconcileAccess() }
        observeDistinct(sourceSession.activeAttemptPublisher) { [weak self] _ in self?.render() }
        observeDistinct(sourceSession.$activeAudioDelivery.eraseToAnyPublisher()) { [weak self] _ in self?.render() }
        render()
    }

    override func pageDidBecomeActive() { startInspection() }
    override func pageDidBecomeVisible() { render() }
    override func pageDidBecomeInactive() {
        if ownsInspection, let session {
            self.session = nil
            ownsInspection = false
            Task { await session.close() }
        } else { closeInspection() }
    }

    private var admitted: Bool {
        isPageActive && originIsCurrent() && (!inspectingCurrent || queue.current?.id == occurrence) &&
            accounts.snapshots == access
    }

    private var canSelect: Bool {
        tracks.contains { $0.songID == queue.current?.songID } && !sourceSession.isResolving
    }

    private func reconcileAccess() {
        guard isPageActive, !admitted else { return }
        closeInspection()
        dismissSheet()
    }

    private func closeInspection() {
        cancelObservationTask(key: "inspect.updates")
        if ownsInspection, let session { Task { await session.close() } }
        ownsInspection = false
        session = nil
    }

    private func startInspection() {
        guard admitted, session == nil,
              let song = tracks.first(where: { $0.songID == queue.current?.songID }) ?? tracks.first else { return }
        let revision = queue.queueState.revision
        runPageTask(key: "inspect") { [weak self] in
            guard let self else { return }
            do {
                let value: MusicSourceSession
                let ownsInspection: Bool
                if self.inspectingCurrent, let occurrence = self.occurrence {
                    value = try await self.resolver.sourceSession(occurrenceID: occurrence, expectedQueueRevision: revision)
                    ownsInspection = false
                } else {
                    value = try await self.resolver.inspectSources(for: song)
                    ownsInspection = true
                }
                guard self.admitted else {
                    if ownsInspection { await value.close() }
                    return
                }
                self.session = value
                self.ownsInspection = ownsInspection
                let updates = await value.updates()
                self.loadMore()
                self.runObservationTask(key: "inspect.updates") { [weak self] in
                    guard let self else { return }
                    do {
                        for try await snapshot in updates {
                            guard self.admitted, !Task.isCancelled else { return }
                            self.snapshot = snapshot
                            self.render()
                        }
                    } catch {
                        guard self.admitted, !Task.isCancelled, MusicServiceError.sanitized(error) != .cancelled else { return }
                        self.readError = MusicServiceError.sanitized(error).localizedDescription
                        self.render()
                    }
                }
            } catch {
                guard self.admitted, MusicServiceError.sanitized(error) != .cancelled else { return }
                self.readError = MusicServiceError.sanitized(error).localizedDescription
                self.render()
            }
        }
    }

    private func loadMore() {
        guard admitted, !loading, !changing else { return }
        guard let session else { startInspection(); return }
        loading = true
        readError = nil
        render()
        runPageTask { [weak self] in
            guard let self else { return }
            defer { self.loading = false; self.render() }
            do {
                let value = try await session.loadMore()
                guard self.admitted, !Task.isCancelled else { return }
                self.snapshot = value
            } catch {
                if self.admitted, !Task.isCancelled, MusicServiceError.sanitized(error) != .cancelled { self.readError = MusicServiceError.sanitized(error).localizedDescription }
            }
        }
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard admitted, canSelect, !changing, let session,
              let id = dataSource.itemIdentifier(for: indexPath) else { return }
        changing = true
        let host = noticeHost
        Task { @MainActor [weak self, weak host] in
            guard let self else { return }
            defer { self.changing = false; self.render() }
            do {
                try await self.sourceSession.choose(sourceID: id, from: session)
                if self.admitted { self.dismissSheet() }
            } catch {
                guard MusicServiceError.sanitized(error) != .cancelled else { return }
                let message = (error as? PlaybackNetworkError)?.localizedDescription ?? (error as? NativePlaybackError)?.localizedDescription ?? MusicServiceError.sanitized(error).localizedDescription
                if self.isPageActive { self.enqueueError(message) } else { host?.enqueueNotice(PageNoticeItem(key: "source-select-error", text: message, persistent: true)) }
            }
        }
    }

    func tableView(_ tableView: UITableView, trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath)
        -> UISwipeActionsConfiguration? {
        guard admitted, !changing, let session,
              let id = dataSource.itemIdentifier(for: indexPath), let source = rowProjection[id]?.source,
              let song = snapshot?.song ?? tracks.first,
              song.sources.count > 1 || song.sources.first?.sourceKey != source.selection.sourceKey else { return nil }
        let action = UIContextualAction(style: .destructive, title: "不是这首歌") { [weak self] _, _, finish in
            guard let self, self.admitted else { finish(false); return }
            self.changing = true
            self.runPageTask { [weak self] in
                guard let self else { return }
                defer { self.changing = false; self.render() }
                do {
                    if self.canSelect { try await self.sourceSession.excludeRecording(source) }
                    else {
                        try await self.exclusions.excludeRecordingSource(songID: song.songID, sourceKey: source.selection.sourceKey)
                        try await session.reject(sourceKey: source.selection.sourceKey)
                    }
                } catch { if !Task.isCancelled, MusicServiceError.sanitized(error) != .cancelled { self.enqueueError(MusicServiceError.sanitized(error).localizedDescription) } }
            }
            finish(true)
        }
        let configuration = UISwipeActionsConfiguration(actions: [action])
        configuration.performsFirstActionWithFullSwipe = false
        return configuration
    }

    override func applyTheme() {
        super.applyTheme()
        guard isViewLoaded else { return }
        more.tintColor = UIColor(theme.ink)
        emptyLabel.textColor = UIColor(theme.muted)
        for cell in table.visibleCells {
            (cell as? MusicSourceRowCell)?.applyTheme(theme)
        }
    }

    private func render() {
        guard dataSource != nil else { return }
        let current = sourceSession.activeSelection
        let activeDelivery = sourceSession.activeAudioDelivery
        let rows = (snapshot?.sources ?? []).map { source -> Row in
            let isCurrent = source.selection == current
            let projected = isCurrent && activeDelivery != nil
                ? MusicResolvedSource(id: source.id, selection: source.selection, title: source.title, delivery: activeDelivery)
                : source
            return Row(source: projected, isCurrent: isCurrent)
        }
        let update = rowProjection.update(section: 0, items: rows, id: { $0.source.id },
            isChanged: { $0.source.title != $1.source.title || $0.source.selection != $1.source.selection || $0.source.delivery != $1.source.delivery || $0.isCurrent != $1.isCurrent })
        dataSource.applyIfNeeded(update, animatingDifferences: false)
        more.isHidden = snapshot?.hasMore == false
        more.isEnabled = admitted && !loading && !changing
        emptyLabel.text = loading ? "正在获取音源" : snapshot?.sources.isEmpty == true ? "暂无可用音源" : nil
        emptyLabel.textAlignment = .center
        table.backgroundView = emptyLabel.text == nil ? nil : emptyLabel
        applyTheme()
        if admitted {
            syncErrorSource("read", message: readError, token: occurrence)
        }
    }

    private func dismissSheet() { dismissSelf(animated: true) }

}

@MainActor
private final class MusicSourceRowCell: UITableViewCell, PageThemeable {
    static let reuseIdentifier = "music.source.row"

    private let titleLabel = UILabel()
    private let detailLabel = UILabel()

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        backgroundColor = .clear
        titleLabel.font = .preferredFont(forTextStyle: .body)
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.numberOfLines = 0
        detailLabel.font = .preferredFont(forTextStyle: .subheadline)
        detailLabel.adjustsFontForContentSizeCategory = true
        detailLabel.numberOfLines = 0
        let stack = UIStackView(arrangedSubviews: [titleLabel, detailLabel])
        stack.axis = .vertical
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -16),
            stack.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 10),
            stack.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -10),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func prepareForReuse() {
        super.prepareForReuse()
        titleLabel.text = nil
        detailLabel.text = nil
    }

    func configure(source: MusicResolvedSource, isCurrent: Bool, theme: PageTheme) {
        let platform = MusicPlatformID(rawValue: source.selection.siteId)?.title ?? source.selection.siteId
        let quality = source.delivery.map { MusicQualityLabel.name($0.quality) }
            ?? "请求\(MusicQualityLabel.name(source.selection.quality)) · 实际音质未确认"
        titleLabel.text = source.title + (isCurrent ? "  当前" : "")
        titleLabel.font = .preferredFont(forTextStyle: .body, compatibleWith: traitCollection)
        let showsPlatform = source.selection.installationId.hasPrefix("official:") == false && !source.title.contains(platform)
        detailLabel.text = showsPlatform ? platform + " · " + quality : quality
        detailLabel.font = .preferredFont(forTextStyle: .subheadline, compatibleWith: traitCollection)
        applyTheme(theme)
    }

    func applyTheme(_ theme: PageTheme) {
        titleLabel.textColor = UIColor(theme.ink)
        detailLabel.textColor = UIColor(theme.muted)
    }
}
#endif
