#if os(iOS)
import UIKit
import Combine
import MeowUI

@MainActor
final class NovelReaderSourceSheet: NovelReaderSheet, UITableViewDelegate {
    private struct Row: Equatable {
        let id: String
        let name: String
        let status: String
        let book: NovelBook?
        let current: Bool
    }
    private let session: NovelReadingSession
    private let table = UITableView()
    private var dataSource: UITableViewDiffableDataSource<Int, String>!
    private var projection = IndexedDiffableProjection<Int, String, Row>()
    private var search: NovelSearchSession?
    private var subscription: AnyCancellable?
    private var request: Task<Void, Never>?
    private var matching: Task<Void, Never>?
    var onSelect: ((NovelBook) -> Void)?
    var onError: ((Error) -> Void)?

    init(session: NovelReadingSession, surface: UIColor, ink: UIColor) {
        self.session = session
        super.init(title: "换源", surface: surface, ink: ink)
        header.insertArrangedSubview(button("刷新") { [weak self] in self?.refresh() }, at: 1)
        body.addArrangedSubview(table)
        table.backgroundColor = .clear; table.delegate = self; table.rowHeight = 66
        table.register(UITableViewCell.self, forCellReuseIdentifier: "source")
        dataSource = UITableViewDiffableDataSource<Int, String>(tableView: table) { [weak self] table, path, id in
            let cell = table.dequeueReusableCell(withIdentifier: "source", for: path)
            guard let row = self?.projection[id] else { return cell }
            var content = cell.defaultContentConfiguration()
            content.text = row.name; content.secondaryText = row.status
            content.textProperties.font = .systemFont(ofSize: 15); content.textProperties.color = ink
            content.secondaryTextProperties.font = .systemFont(ofSize: 13)
            content.secondaryTextProperties.color = ink.withAlphaComponent(0.7)
            content.secondaryTextProperties.numberOfLines = 1
            cell.contentConfiguration = content; cell.backgroundColor = .clear
            cell.accessoryType = row.current ? .checkmark : .none
            cell.selectionStyle = row.book == nil || row.current ? .none : .default
            return cell
        }
    }

    func start() {
        guard search == nil else { return }
        request = Task { [weak self, session] in
            do {
                let search = try await session.feature.searchSession(forQuery: session.book.name)
                guard let self, !Task.isCancelled else { return }
                self.search = search
                search.attach()
                subscription = search.$cards.combineLatest(search.$loading)
                    .receive(on: RunLoop.main).sink { [weak self] _ in self?.update() }
            } catch { if !Task.isCancelled { self?.onError?(error) } }
        }
    }
    func stop() {
        request?.cancel(); matching?.cancel(); subscription = nil
        search?.detach(); search = nil
    }
    private func refresh() {
        if let search { search.submit(search.query, force: true) } else { start() }
    }
    private func update() {
        guard let search else { return }
        matching?.cancel()
        matching = Task { [weak self, session] in
            do {
                let candidates = try await search.candidates(for: session.book)
                guard let self, !Task.isCancelled else { return }
                if let error = search.error { search.error = nil; onError?(NovelError.invalidInput(error)) }
                let current = session.book
                var rows = [Row(id: current.id, name: session.contentSource?.name ?? current.name,
                                status: "当前书源 · " + current.latestChapterTitle, book: current, current: true)]
                for state in search.states {
                    let matches = candidates.filter { $0.installationId == state.source.id && ($0.installationId != current.installationId || $0.bookUrl != current.bookUrl) }
                    for candidate in matches {
                        rows.append(Row(id: candidate.id, name: state.source.name,
                            status: candidate.latestChapterTitle.isEmpty ? "已匹配" : candidate.latestChapterTitle, book: candidate, current: false))
                    }
                    if matches.isEmpty, state.source.id != current.installationId {
                        let status: String
                        switch state.status {
                        case .idle, .loading: status = "搜索中"
                        case .failed(let reason): status = reason
                        case .cancelled: status = "已取消"
                        case .exhausted, .loaded: status = "未匹配"
                        }
                        rows.append(Row(id: state.source.id, name: state.source.name, status: status, book: nil, current: false))
                    }
                }
                dataSource.applyIfNeeded(projection.update(section: 0, items: rows, id: \.id))
            } catch { if !Task.isCancelled { self?.onError?(error) } }
        }
    }
    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        guard let id = dataSource.itemIdentifier(for: indexPath), let row = projection[id], !row.current, let book = row.book else { return }
        onSelect?(book)
    }
}
#endif
