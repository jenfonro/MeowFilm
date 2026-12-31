#if os(iOS)
import Combine
import MeowMusicPlatform
import MeowUI
import UIKit

@MainActor
final class MusicCollectionEditorViewController: MusicPageViewController, UITableViewDelegate {
    private final class DataSource: UITableViewDiffableDataSource<Int, MusicReference> {
        weak var owner: MusicCollectionEditorViewController?
        override func tableView(_ tableView: UITableView, canEditRowAt indexPath: IndexPath) -> Bool { owner?.canReorder == true }
        override func tableView(_ tableView: UITableView, canMoveRowAt indexPath: IndexPath) -> Bool { owner?.canReorder == true }
        override func tableView(_ tableView: UITableView, moveRowAt source: IndexPath, to destination: IndexPath) {
            owner?.moveTrack(from: source, to: destination)
        }
    }
    enum Content {
        case local(MusicCollectionViewModel, MusicCollectionEditorDraft)
        case remote(MusicPublicBrowseViewModel)
    }
    let content: Content
    let owner: MusicFeature
    weak var origin: MusicCollectionViewController?
    let table = UITableView(frame: .zero, style: .plain)
    private let toolbar = MusicCollectionEditorToolbarView()
    private let actions = MusicCollectionEditorActionsView()
    private var dataSource: DataSource!
    private var projection = IndexedDiffableProjection<Int, MusicReference, MusicSong>()
    private var closing = false
    var remoteSelected: Set<MusicReference> = []
    var displayedTracks: [MusicSong] { projection.items }
    var localContent: (page: MusicCollectionViewModel, draft: MusicCollectionEditorDraft)? {
        guard case .local(let page, let draft) = content else { return nil }
        return (page, draft)
    }
    var remotePage: MusicPublicBrowseViewModel? {
        guard case .remote(let page) = content else { return nil }
        return page
    }
    var selectedReferences: Set<MusicReference> { localContent?.draft.selected ?? remoteSelected }
    var selectedTracks: [MusicSong] { displayedTracks.filter { selectedReferences.contains($0.ref) } }
    var canAct: Bool { localContent?.page.canAct ?? remotePage.map { $0.loaded && $0.contentIsCurrent && !$0.isLoading && !$0.isActing } ?? false }
    var canSelect: Bool { localContent?.draft.canEdit ?? canAct }
    var canReorder: Bool { localContent?.draft.canEdit == true }
    private var allSelected: Bool { !displayedTracks.isEmpty && displayedTracks.allSatisfy { selectedReferences.contains($0.ref) } }
    private var collectionTargets: [MusicCollection] {
        owner.library.collections.filter { ["playlist", "favorites"].contains($0.kind) && $0.id != localContent?.page.collectionID }
    }

    init(page: MusicCollectionViewModel, draft: MusicCollectionEditorDraft, owner: MusicFeature,
         origin: MusicCollectionViewController, appearance: MusicAppearancePreferencesStore, themeProvider: any PageThemeProviding) {
        content = .local(page, draft)
        self.owner = owner
        self.origin = origin
        super.init(appearance: appearance, themeProvider: themeProvider)
        pageTitle = draft.title
    }
    init(page: MusicPublicBrowseViewModel, title: String, owner: MusicFeature,
         origin: MusicCollectionViewController, appearance: MusicAppearancePreferencesStore, themeProvider: any PageThemeProviding) {
        content = .remote(page)
        self.owner = owner
        self.origin = origin
        super.init(appearance: appearance, themeProvider: themeProvider)
        pageTitle = title
    }
    override func viewDidLoad() {
        super.viewDidLoad()
        table.backgroundColor = .clear
        table.accessibilityIdentifier = "music.collection.editor.tracks"
        table.separatorStyle = .none
        table.contentInsetAdjustmentBehavior = .never
        table.rowHeight = 72
        table.estimatedRowHeight = 72
        table.contentInset.bottom = 18
        table.delegate = self
        table.register(MusicCollectionEditorTrackCell.self, forCellReuseIdentifier: MusicCollectionEditorTrackCell.reuseIdentifier)
        dataSource = DataSource(tableView: table) { [weak self] table, path, reference in
            let cell = table.dequeueReusableCell(withIdentifier: MusicCollectionEditorTrackCell.reuseIdentifier, for: path) as! MusicCollectionEditorTrackCell
            if let self, let song = projection[reference] { configure(cell, song: song) }
            return cell
        }
        dataSource.owner = self
        table.isEditing = localContent != nil
        table.allowsSelectionDuringEditing = true
        toolbar.onSelectAll = { [weak self] in self?.toggleAll() }
        toolbar.onDone = { [weak self] in self?.save() }
        actions.showsDelete = localContent != nil
        actions.enqueue.addAction(UIAction { [weak self] _ in self?.enqueueSelected() }, for: .touchUpInside)
        actions.addToCollection.addAction(UIAction { [weak self] _ in self?.chooseCollection() }, for: .touchUpInside)
        actions.deleteSelected.addAction(UIAction { [weak self] _ in self?.localContent?.draft.deleteSelected() }, for: .touchUpInside)
        for child in [toolbar, table, actions] {
            child.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(child)
            child.leadingAnchor.constraint(equalTo: view.leadingAnchor).isActive = true
            child.trailingAnchor.constraint(equalTo: view.trailingAnchor).isActive = true
        }
        NSLayoutConstraint.activate([
            toolbar.topAnchor.constraint(equalTo: contentTopAnchor),
            toolbar.heightAnchor.constraint(equalToConstant: 58),
            table.topAnchor.constraint(equalTo: toolbar.bottomAnchor),
            table.bottomAnchor.constraint(equalTo: actions.topAnchor),
            actions.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor),
            actions.heightAnchor.constraint(equalToConstant: 72)
        ])
        switch content {
        case .local(let page, let draft):
            observeDistinct(draft.$tracks.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.renderTracks() }
            observeDistinct(draft.$selected.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.renderActions() }
            observeDistinct(page.$isActing.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.renderActions() }
            observeDistinct(page.$editor.map { $0?.id }.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.renderTracks() }
            observeDistinct(page.$error.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.renderActions() }
        case .remote(let page):
            observeDistinct(page.$sections.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.renderTracks() }
            observeDistinct(page.$isActing.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.renderActions() }
            observeDistinct(page.$actionError.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.renderActions() }
        }
        observeDistinct(owner.library.$collections.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.renderActions() }
        renderTracks()
    }
    override func pageDidBecomeVisible() {
        localContent?.page.setDisplayVisible(true)
        remotePage?.setDisplayVisible(true)
        owner.artworkImages.retryFailedVisible()
        renderActions()
    }
    override func pageDidBecomeHidden() {
        localContent?.page.setDisplayVisible(false)
        remotePage?.setDisplayVisible(false)
    }
    override func pageDidFinishAppearing() { renderActions() }
    override func pageDidBecomeInactive() {
        if origin?.navigationController != nil {
            if let local = localContent { local.page.discardEditing(local.draft) }
        } else {
            localContent?.page.disappear()
            remotePage?.disappear()
        }
    }
    override func requestsBackConfirmationForNavigationPop() -> Bool {
        guard let local = localContent else { return false }
        return local.page.editor === local.draft && local.draft.hasChanges
    }
    override func requestBackConfirmationForNavigationPop() { requestClose() }
    override func applyTheme() {
        super.applyTheme()
        guard isViewLoaded else { return }
        toolbar.applyTheme(theme)
        actions.applyTheme(theme)
        updateVisibleTracks()
    }
    func renderTracks() {
        let songs: [MusicSong]
        if let local = localContent { songs = local.page.editor === local.draft ? local.draft.tracks : [] }
        else { songs = remotePage?.contentIsCurrent == true ? remotePage?.tracks ?? [] : [] }
        remoteSelected.formIntersection(Set(songs.map(\.ref)))
        let update = projection.update(section: 0, items: songs, id: { $0.ref })
        dataSource.applyIfNeeded(update, animatingDifferences: false)
        renderActions()
    }
    func renderActions() {
        if let local = localContent, local.page.editor !== local.draft,
           canPresentPageAlert, !closing, navigationController?.topViewController === self {
            navigationController?.popViewController(animated: true)
            return
        }
        let selected = !selectedReferences.isEmpty
        actions.deleteSelected.isEnabled = canReorder && selected
        actions.enqueue.isEnabled = canAct && selected
        actions.addToCollection.isEnabled = canAct && selected && !collectionTargets.isEmpty
        toolbar.configure(allSelected: allSelected, canSelect: canSelect && !displayedTracks.isEmpty,
            canSave: localContent == nil || canAct, theme: theme)
        actions.applyTheme(theme)
        table.isUserInteractionEnabled = canSelect
        updateVisibleTracks()
        if let local = localContent { syncErrorSource("read", message: local.page.error?.localizedDescription) }
        if let page = remotePage, let error = page.actionError, let id = page.actionErrorID {
            enqueueError(error.message(operation: page.actionOperation, diagnosticID: page.actionDiagnosticID),
                acknowledged: { [weak page] in page?.dismissActionError(id: id) })
        }
    }
    private func configure(_ cell: MusicCollectionEditorTrackCell, song: MusicSong) {
        cell.configure(track: song, selected: selectedReferences.contains(song.ref), selectable: canSelect,
            showsReorder: canReorder, theme: theme, images: owner.artworkImages)
        cell.onToggle = { [weak self] in self?.toggleSelection(song.ref) }
    }
    private func updateVisibleTracks() {
        for path in table.indexPathsForVisibleRows ?? [] {
            guard let reference = dataSource?.itemIdentifier(for: path), let song = projection[reference],
                  let cell = table.cellForRow(at: path) as? MusicCollectionEditorTrackCell else { continue }
            configure(cell, song: song)
        }
    }
    private func moveTrack(from source: IndexPath, to destination: IndexPath) {
        localContent?.draft.move(from: IndexSet(integer: source.row), to: destination.row > source.row ? destination.row + 1 : destination.row)
        renderTracks()
    }
    func toggleSelection(_ reference: MusicReference) {
        guard canSelect else { return }
        if let local = localContent { local.draft.toggle(reference) }
        else if !remoteSelected.insert(reference).inserted { remoteSelected.remove(reference) }
        renderActions()
    }
    func toggleAll() {
        guard canSelect else { return }
        if let local = localContent { local.draft.toggleAll() }
        else { remoteSelected = allSelected ? [] : Set(displayedTracks.map(\.ref)) }
        renderActions()
    }
    func save() {
        guard !closing else { return }
        guard let local = localContent else {
            requestClose()
            return
        }
        runPageTask { [self] in
            closing = true
            defer { closing = false }
            await local.page.saveEditing(local.draft)?.value
            if local.page.editor == nil, navigationController?.topViewController === self {
                navigationController?.popViewController(animated: true)
            }
        }
    }
    func requestClose() {
        guard !closing else { return }
        let close = { [weak self] in
            guard let self else { return }
            closing = true
            if let local = localContent { local.page.discardEditing(local.draft) }
            navigationController?.popViewController(animated: true)
        }
        if localContent?.draft.hasChanges == true {
            presentPageConfirmation(title: "放弃未保存的修改？", confirmTitle: "放弃", cancelTitle: "继续编辑",
                destructive: true, onConfirm: close)
        } else { close() }
    }
    func enqueueSelected() {
        let songs = selectedTracks
        guard !songs.isEmpty, canAct else { return }
        perform(operation: "下一首播放", kind: .queue) { [owner] in try await owner.queue.insertNext(songs) }
        origin?.router?.animateAddToQueue(from: actions.enqueue)
    }
    func chooseCollection() {
        let songs = selectedTracks
        guard !songs.isEmpty else { return }
        let choices = collectionTargets.map { target in
            PageAlertAction(title: target.title) { [weak self] in
                self?.perform(operation: "收藏到歌单", kind: .library) { [weak self] in
                    try await self?.owner.library.add(songs, to: target)
                }
            }
        }
        presentPageActionSheet(title: "收藏到歌单", sourceView: actions.addToCollection, actions: choices)
    }
    private func perform(operation: String, kind: MusicRequestTrace.Operation,
                         _ action: @escaping @MainActor () async throws -> Void) {
        guard canAct else { return }
        runPageTask { [self] in
            if let page = remotePage { await page.perform(operation: operation, kind: kind, action) }
            else { try await action() }
        }
    }
    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        if let reference = dataSource.itemIdentifier(for: indexPath) { toggleSelection(reference) }
    }
    func tableView(_ tableView: UITableView, editingStyleForRowAt indexPath: IndexPath) -> UITableViewCell.EditingStyle { .none }
    func tableView(_ tableView: UITableView, shouldIndentWhileEditingRowAt indexPath: IndexPath) -> Bool { false }
}
#endif
