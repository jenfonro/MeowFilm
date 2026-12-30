#if os(iOS)
import Combine
import UIKit
import MeowMusicPlatform
import MeowUI

@MainActor
final class MusicLyricsPickerViewController: FloatingCardDialogController, UITableViewDelegate {
    override var usesCompactHeader: Bool { true }
    override var showsHeaderDivider: Bool { false }
    override var usesCustomBodyContainer: Bool { true }
    override var fixedCardHeightRatio: CGFloat? { 0.68 }
    override var fixedCardMaxHeight: CGFloat { 540 }

    private let presentation: MusicPlayerPresentationController
    private let occurrence: String?
    private let accounts: [MusicAccountPlatform: MusicAccountSnapshot]
    private let access = MusicQueueAuthorization()
    private var observations: Set<AnyCancellable> = []
    private let currentTitle = UILabel()
    private let currentCard = SelectionCardTableCell(style: .default, reuseIdentifier: nil)
    private let status = UILabel()
    private let table = UITableView(frame: .zero, style: .plain)
    private var dataSource: UITableViewDiffableDataSource<Int, String>!
    private struct Row {
        let result: MusicLyricsResult
        let selected: Bool
    }
    private var projection = IndexedDiffableProjection<Int, String, Row>()
    private var candidates: [MusicLyricsResult] = []

    init(presentation: MusicPlayerPresentationController, themeProvider: any PageThemeProviding) {
        self.presentation = presentation
        occurrence = presentation.queue.current?.id
        accounts = presentation.accounts.snapshots
        super.init(title: "更换歌词", themeProvider: themeProvider)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        currentTitle.text = "当前歌词"
        currentTitle.font = .systemFont(ofSize: 12)
        status.font = .systemFont(ofSize: 14)
        status.textAlignment = .center
        status.text = "加载中"
        table.backgroundView = status
        table.backgroundColor = .clear
        table.separatorStyle = .none
        table.delegate = self
        table.rowHeight = 64
        table.register(SelectionCardTableCell.self, forCellReuseIdentifier: SelectionCardTableCell.reuseIdentifier)
        for item in [currentTitle, currentCard, table] as [UIView] {
            item.translatesAutoresizingMaskIntoConstraints = false
            bodyContainer.addSubview(item)
        }
        NSLayoutConstraint.activate([
            currentTitle.topAnchor.constraint(equalTo: bodyContainer.topAnchor),
            currentTitle.leadingAnchor.constraint(equalTo: bodyContainer.leadingAnchor, constant: 16),
            currentCard.leadingAnchor.constraint(equalTo: bodyContainer.leadingAnchor),
            currentCard.trailingAnchor.constraint(equalTo: bodyContainer.trailingAnchor),
            currentCard.topAnchor.constraint(equalTo: currentTitle.bottomAnchor, constant: 4),
            currentCard.heightAnchor.constraint(equalToConstant: 64),
            table.leadingAnchor.constraint(equalTo: bodyContainer.leadingAnchor),
            table.trailingAnchor.constraint(equalTo: bodyContainer.trailingAnchor),
            table.topAnchor.constraint(equalTo: currentCard.bottomAnchor),
            table.bottomAnchor.constraint(equalTo: bodyContainer.bottomAnchor)
        ])
        dataSource = UITableViewDiffableDataSource<Int, String>(tableView: table) { [weak self] table, path, id in
            guard let self, let row = self.projection[id] else { return nil }
            let cell = table.dequeueReusableCell(withIdentifier: SelectionCardTableCell.reuseIdentifier, for: path) as! SelectionCardTableCell
            self.configure(cell, row: row)
            return cell
        }
        presentation.queue.$queueState.map(\.currentID).removeDuplicates().dropFirst().receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.reconcileAccess() }.store(in: &observations)
        presentation.queue.$preferences.map(\.lyricsEnabled).removeDuplicates().dropFirst().receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.reconcileAccess() }.store(in: &observations)
        presentation.accounts.$snapshots.removeDuplicates().dropFirst().receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.reconcileAccess() }.store(in: &observations)
        presentation.metadata.$currentLyrics.receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.render() }.store(in: &observations)
        applyTheme()
        render()
        runDialogTask(key: "candidates", onError: { [weak self] error in
            guard let self, self.admitted else { return }
            self.status.text = "暂无歌词"
            self.enqueueError(MusicServiceError.sanitized(error).localizedDescription)
        }) { [weak self] in
            guard let self, self.admitted else { return }
            let values = try await self.presentation.metadata.lyricCandidates(access: self.access)
            guard self.admitted else { return }
            self.status.text = values.isEmpty ? "暂无歌词" : nil
            self.candidates = values
            self.render()
        }
    }

    private var admitted: Bool {
        access.isActive && presentation.queue.current?.id == occurrence
            && presentation.queue.preferences.lyricsEnabled && presentation.accounts.snapshots == accounts
    }

    private func reconcileAccess() {
        if !admitted { access.revoke(); requestDismiss() }
    }

    override func dialogWillClose() {
        access.revoke()
        observations.removeAll()
    }

    private func configure(_ cell: SelectionCardTableCell, row: Row) {
        let mode = row.result.hasKaraoke ? "逐字" : "逐行"
        let translated = row.result.lines.contains { !$0.translation.isEmpty }
        cell.configure(title: row.result.providerLabel, detail: translated ? mode + " · 翻译" : mode,
                       leadingBadgeText: mode, selected: row.selected, theme: theme)
    }

    private func render() {
        guard admitted else { return }
        let current = presentation.metadata.currentLyrics
        if let current, !current.lines.isEmpty {
            configure(currentCard, row: Row(result: current, selected: true))
        } else {
            currentCard.configure(title: "暂无歌词", detail: "", selected: false, theme: theme)
        }
        let rows = candidates.map { Row(result: $0, selected: $0.sourceKey == current?.sourceKey) }
        let update = projection.update(section: 0, items: rows, id: { $0.result.sourceKey },
                                       isChanged: { $0.selected != $1.selected })
        dataSource.applyIfNeeded(update)
    }

    override func applyTheme() {
        super.applyTheme()
        guard isViewLoaded else { return }
        currentTitle.textColor = UIColor(theme.muted)
        status.textColor = UIColor(theme.muted)
        currentCard.applyTheme(theme)
        for case let cell as SelectionCardTableCell in table.visibleCells { cell.applyTheme(theme) }
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        guard admitted, !hasActiveDialogTask(key: "select"),
              let id = dataSource.itemIdentifier(for: indexPath), let row = projection[id] else { return }
        runDialogTask(key: "select", onError: { [weak self] error in
            guard let self, self.admitted else { return }
            self.enqueueError(MusicServiceError.sanitized(error).localizedDescription)
        }) { [weak self] in
            guard let self, self.admitted else { return }
            try await self.presentation.metadata.persistLyricsSelection(row.result, access: self.access)
            if self.admitted { self.requestDismiss() }
        }
    }
}
#endif
