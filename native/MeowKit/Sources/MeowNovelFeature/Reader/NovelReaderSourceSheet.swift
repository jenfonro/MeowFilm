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
        let respondTimeMs: Double?
        let book: NovelBook?
        let current: Bool
    }
    private final class NovelSourceCardCell: UITableViewCell {
        private let card = UIView()
        private let nameLabel = UILabel()
        private let statusLabel = UILabel()
        private let badgeLabel = UILabel()
        private let badgeContainer = UIView()

        override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
            super.init(style: style, reuseIdentifier: reuseIdentifier)
            backgroundColor = .clear
            contentView.backgroundColor = .clear
            selectionStyle = .none

            card.layer.cornerRadius = 14
            card.clipsToBounds = true
            contentView.addSubview(card)
            card.translatesAutoresizingMaskIntoConstraints = false

            nameLabel.font = .systemFont(ofSize: 15)
            nameLabel.numberOfLines = 1
            nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

            badgeLabel.font = .systemFont(ofSize: 12)
            badgeLabel.textAlignment = .center
            badgeContainer.layer.cornerRadius = 10
            badgeContainer.addSubview(badgeLabel)
            badgeLabel.translatesAutoresizingMaskIntoConstraints = false
            badgeContainer.setContentHuggingPriority(.required, for: .horizontal)
            badgeContainer.setContentCompressionResistancePriority(.required, for: .horizontal)

            let topRow = UIStackView(arrangedSubviews: [nameLabel, UIView(), badgeContainer])
            topRow.axis = .horizontal
            topRow.alignment = .center
            topRow.spacing = 8

            statusLabel.font = .systemFont(ofSize: 13)
            statusLabel.numberOfLines = 1

            let stack = UIStackView(arrangedSubviews: [topRow, statusLabel])
            stack.axis = .vertical
            stack.spacing = 4
            card.addSubview(stack)
            stack.translatesAutoresizingMaskIntoConstraints = false

            NSLayoutConstraint.activate([
                card.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
                card.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
                card.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 4),
                card.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -4),

                badgeLabel.leadingAnchor.constraint(equalTo: badgeContainer.leadingAnchor, constant: 8),
                badgeLabel.trailingAnchor.constraint(equalTo: badgeContainer.trailingAnchor, constant: -8),
                badgeLabel.topAnchor.constraint(equalTo: badgeContainer.topAnchor, constant: 2),
                badgeLabel.bottomAnchor.constraint(equalTo: badgeContainer.bottomAnchor, constant: -2),

                stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 14),
                stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -14),
                stack.centerYAnchor.constraint(equalTo: card.centerYAnchor)
            ])
        }
        @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

        func configure(row: Row, ink: UIColor) {
            nameLabel.text = row.name
            statusLabel.text = row.status
            if row.current {
                card.backgroundColor = UIColor.systemBlue.withAlphaComponent(0.14)
                card.layer.borderWidth = 1
                card.layer.borderColor = UIColor.systemBlue.withAlphaComponent(0.55).cgColor
                nameLabel.textColor = .systemBlue
                statusLabel.textColor = ink.withAlphaComponent(0.68)
                badgeLabel.text = "当前"
                badgeLabel.textColor = ink.withAlphaComponent(0.65)
                badgeContainer.backgroundColor = ink.withAlphaComponent(0.08)
                badgeContainer.isHidden = false
            } else {
                card.backgroundColor = ink.withAlphaComponent(0.06)
                card.layer.borderWidth = 0.5
                card.layer.borderColor = ink.withAlphaComponent(0.08).cgColor
                nameLabel.textColor = ink
                statusLabel.textColor = ink.withAlphaComponent(0.6)
                if let ms = row.respondTimeMs {
                    badgeLabel.text = "\(Int(ms.rounded()))ms"
                    badgeLabel.textColor = ink.withAlphaComponent(0.6)
                    badgeContainer.backgroundColor = ink.withAlphaComponent(0.08)
                    badgeContainer.isHidden = false
                } else {
                    badgeContainer.isHidden = true
                }
            }
        }
    }

    private struct CardsIdentity: Equatable {
        let keys: [String]
        init(cards: [NovelSearchCard]) {
            keys = cards.flatMap { card in
                card.candidates.map { "\($0.installationId)\n\($0.bookUrl)\n\($0.latestChapterTitle)" }
            }
        }
    }

    private let session: NovelReadingSession
    private let table = UITableView()
    private let spinner = UIActivityIndicatorView(style: .medium)
    private var dataSource: UITableViewDiffableDataSource<Int, String>!
    private var projection = IndexedDiffableProjection<Int, String, Row>()
    private var search: NovelSearchSession?
    private var subscription: AnyCancellable?
    private var loadingSubscription: AnyCancellable?
    private var request: Task<Void, Never>?
    private var matching: Task<Void, Never>?
    private var matchedCandidates: [NovelBook] = []
    private var matchedCardsIdentity: CardsIdentity?
    private var group = ""
    private var groupButton: UIButton!
    private var refreshButton: UIButton!
    private var loadMoreButton: UIButton!
    var onSelect: ((NovelBook) -> Void)?
    var onError: ((Error) -> Void)?

    init(session: NovelReadingSession, surface: UIColor, ink: UIColor) {
        self.session = session
        super.init(title: "来源(0)", surface: surface, ink: ink)
        spinner.color = ink.withAlphaComponent(0.65)
        spinner.hidesWhenStopped = true
        header.addArrangedSubview(spinner)
        header.addArrangedSubview(UIView())

        groupButton = makeCapsuleButton(title: "全部分组 ⌄", color: ink)
        groupButton.showsMenuAsPrimaryAction = true
        refreshButton = makeCapsuleButton(title: "刷新", color: .systemBlue)
        refreshButton.addAction(UIAction { [weak self] _ in self?.refresh() }, for: .touchUpInside)
        loadMoreButton = makeCapsuleButton(title: "加载更多", color: .systemBlue)
        loadMoreButton.addAction(UIAction { [weak self] _ in self?.search?.loadMore() }, for: .touchUpInside)
        loadMoreButton.isEnabled = false
        loadMoreButton.alpha = 0.45

        let toolbar = UIStackView(arrangedSubviews: [groupButton, refreshButton, loadMoreButton, UIView()])
        toolbar.axis = .horizontal
        toolbar.spacing = 8
        toolbar.alignment = .center
        body.insertArrangedSubview(toolbar, at: 1)
        body.addArrangedSubview(table)

        table.backgroundColor = .clear
        table.separatorStyle = .none
        table.delegate = self
        table.rowHeight = 72
        table.register(NovelSourceCardCell.self, forCellReuseIdentifier: "source")
        dataSource = UITableViewDiffableDataSource<Int, String>(tableView: table) { [weak self] table, path, id in
            let cell = table.dequeueReusableCell(withIdentifier: "source", for: path) as! NovelSourceCardCell
            guard let row = self?.projection[id] else { return cell }
            cell.configure(row: row, ink: ink)
            return cell
        }
        updateGroupMenu()
        let current = session.book
        let initialRow = Row(
            id: current.id,
            name: currentSourceName(for: current),
            status: current.latestChapterTitle.isEmpty ? "当前书源" : current.latestChapterTitle,
            respondTimeMs: nil,
            book: current,
            current: true
        )
        titleLabel.text = "来源(1)"
        dataSource.applyIfNeeded(projection.update(section: 0, items: [initialRow], id: \.id), animatingDifferences: false)
    }

    private func currentSourceName(for book: NovelBook) -> String {
        (session.contentSource
            ?? (try? session.feature.source(for: book))
            ?? session.feature.sources.first(where: { $0.id == book.installationId }))?.name ?? book.installationId
    }

    private func makeCapsuleButton(title: String, color: UIColor) -> UIButton {
        let button = UIButton(type: .system)
        var config = UIButton.Configuration.plain()
        config.title = title
        config.baseForegroundColor = color
        config.contentInsets = .init(top: 5, leading: 12, bottom: 5, trailing: 12)
        config.titleTextAttributesTransformer = .init { attributes in
            var updated = attributes
            updated.font = .systemFont(ofSize: 13)
            return updated
        }
        button.configuration = config
        button.backgroundColor = ink.withAlphaComponent(0.08)
        button.layer.cornerRadius = 15
        button.clipsToBounds = true
        button.heightAnchor.constraint(equalToConstant: 30).isActive = true
        return button
    }

    private func availableGroups() -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        let sources = search?.states.map(\.source) ?? session.feature.sources.filter { $0.enabled && $0.enabledSearch }
        for source in sources {
            let trimmed = source.group.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            result.append(trimmed)
        }
        return result.sorted()
    }

    private func updateGroupMenu() {
        let groups = availableGroups()
        var actions: [UIAction] = [
            UIAction(title: "全部分组", state: group.isEmpty ? .on : .off) { [weak self] _ in
                guard let self else { return }
                self.group = ""
                self.groupButton.configuration?.title = "全部分组 ⌄"
                self.updateGroupMenu()
                self.applyRows()
            }
        ]
        for item in groups {
            actions.append(UIAction(title: item, state: group == item ? .on : .off) { [weak self] _ in
                guard let self else { return }
                self.group = item
                self.groupButton.configuration?.title = item + " ⌄"
                self.updateGroupMenu()
                self.applyRows()
            })
        }
        groupButton.menu = UIMenu(children: actions)
    }

    func start() {
        guard search == nil, request == nil else { return }
        spinner.startAnimating()
        request = Task { [weak self, session] in
            do {
                let search = try await session.feature.searchSession(forQuery: session.book.name)
                guard let self, request != nil, self.search == nil else { return }
                self.search = search
                search.setConsumerActive(true, owner: self)
                updateGroupMenu()
                subscription = search.$cards
                    .receive(on: RunLoop.main)
                    .sink { [weak self] _ in self?.refreshCandidatesIfNeeded() }
                loadingSubscription = search.$loading
                    .receive(on: RunLoop.main)
                    .sink { [weak self] _ in self?.updateLoadingChrome() }
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.spinner.stopAnimating()
                self.onError?(error)
            }
        }
    }
    func stop() {
        request?.cancel(); request = nil
        matching?.cancel(); matching = nil
        subscription = nil; loadingSubscription = nil
        matchedCandidates = []
        matchedCardsIdentity = nil
        spinner.stopAnimating()
        search?.detach(self); search = nil
    }
    private func refresh() {
        if let search { search.refresh() } else { start() }
    }
    private func updateLoadingChrome() {
        guard let search else { return }
        updateGroupMenu()
        if search.loading { spinner.startAnimating() } else { spinner.stopAnimating() }
        loadMoreButton.isEnabled = search.canLoadMore && !search.loading
        loadMoreButton.alpha = loadMoreButton.isEnabled ? 1 : 0.45
        loadMoreButton.configuration?.title = search.loading ? "加载中…" : "加载更多"
        if let error = search.error {
            search.error = nil
            onError?(NovelError.invalidInput(error))
        }
    }
    private func refreshCandidatesIfNeeded() {
        guard let search else { return }
        updateLoadingChrome()
        let cards = search.cards
        let identity = CardsIdentity(cards: cards)
        if matchedCardsIdentity == identity {
            applyRows()
            return
        }
        if cards.isEmpty {
            matching?.cancel(); matching = nil
            matchedCandidates = []
            matchedCardsIdentity = identity
            applyRows()
            return
        }
        matching?.cancel()
        matching = Task { [weak self, session] in
            do {
                let candidates = try await search.candidates(from: cards, for: session.book)
                guard let self, !Task.isCancelled, self.search === search, CardsIdentity(cards: search.cards) == identity else { return }
                self.matchedCandidates = candidates
                self.matchedCardsIdentity = identity
                self.updateLoadingChrome()
                self.applyRows()
            } catch { if !Task.isCancelled, self?.search === search { self?.onError?(error) } }
        }
    }
    private func applyRows() {
        guard let search else { return }
        let current = session.book
        let currentSubtitle = current.latestChapterTitle.isEmpty ? "当前书源" : current.latestChapterTitle
        var rows = [Row(id: current.id, name: currentSourceName(for: current),
                        status: currentSubtitle, respondTimeMs: nil, book: current, current: true)]
        let candidatesBySource = Dictionary(grouping: matchedCandidates.filter {
            $0.installationId != current.installationId || $0.bookUrl != current.bookUrl
        }, by: \.installationId)
        for state in search.states where group.isEmpty || state.source.group.trimmingCharacters(in: .whitespacesAndNewlines) == group {
            guard let matches = candidatesBySource[state.source.id], !matches.isEmpty else { continue }
            let respondTimeMs: Double? = {
                guard let value = state.source.respondTime, value > 0, value < 180_000 else { return nil }
                return value
            }()
            for candidate in matches {
                rows.append(Row(id: candidate.id, name: state.source.name,
                    status: candidate.latestChapterTitle.isEmpty ? "已匹配" : candidate.latestChapterTitle,
                    respondTimeMs: respondTimeMs, book: candidate, current: false))
            }
        }
        titleLabel.text = "来源(\(rows.count))"
        dataSource.applyIfNeeded(projection.update(section: 0, items: rows, id: \.id))
    }
    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        guard let id = dataSource.itemIdentifier(for: indexPath), let row = projection[id], !row.current, let book = row.book else { return }
        onSelect?(book)
    }
}
#endif
