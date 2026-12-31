#if os(iOS)
import Foundation
import Combine
import MeowMusicPlatform
import MeowMusicNativeService

@MainActor public final class MusicCollectionEditorDraft: ObservableObject, Identifiable {
    public let id = UUID()
    public let title: String
    @Published public private(set) var tracks: [MusicSong]
    @Published public private(set) var selected: Set<MusicReference> = []
    fileprivate let collection: MusicCollection
    fileprivate let original: [MusicSong]
    fileprivate var consumed = false
    fileprivate var revoked = false

    fileprivate init(collection: MusicCollection, tracks: [MusicSong]) {
        self.collection = collection
        self.tracks = tracks
        original = tracks
        title = collection.title
    }
    public var hasChanges: Bool { tracks.map(\.ref) != original.map(\.ref) }
    public var allSelected: Bool { !tracks.isEmpty && tracks.allSatisfy { selected.contains($0.ref) } }
    public var selectedTracks: [MusicSong] { tracks.filter { selected.contains($0.ref) } }
    public var canEdit: Bool { !revoked && !consumed }
    public func toggle(_ ref: MusicReference) {
        guard canEdit, tracks.contains(where: { $0.ref == ref }) else { return }
        if !selected.insert(ref).inserted { selected.remove(ref) }
    }
    public func toggleAll() {
        guard canEdit else { return }
        selected = allSelected ? [] : Set(tracks.map(\.ref))
    }
    public func deleteSelected() {
        guard canEdit else { return }
        tracks.removeAll { selected.contains($0.ref) }
        selected = []
    }
    public func remove(at offsets: IndexSet) {
        guard canEdit, !offsets.isEmpty, offsets.allSatisfy(tracks.indices.contains) else { return }
        for index in offsets { selected.remove(tracks[index].ref) }
        tracks = tracks.enumerated().filter { !offsets.contains($0.offset) }.map(\.element)
    }
    public func move(from offsets: IndexSet, to destination: Int) {
        guard canEdit, !offsets.isEmpty, offsets.allSatisfy(tracks.indices.contains),
              (0...tracks.count).contains(destination) else { return }
        let moving = offsets.map { tracks[$0] }
        var remaining = tracks.enumerated().filter { !offsets.contains($0.offset) }.map(\.element)
        remaining.insert(contentsOf: moving, at: destination - offsets.filter { $0 < destination }.count)
        tracks = remaining
    }
    fileprivate func project(_ songs: [String: MusicSong]) { tracks = tracks.map { songs[$0.songID] ?? $0 } }
}

@MainActor
public final class MusicCollectionViewModel: ObservableObject {
    @Published public private(set) var collection: MusicCollection?
    @Published public private(set) var tracks: [MusicSong] = []
    @Published public private(set) var editor: MusicCollectionEditorDraft?
    @Published public private(set) var isLoading = false
    @Published public private(set) var isActing = false
    @Published public private(set) var isMissing = false
    @Published public private(set) var error: MusicServiceError?
    @Published public var searchQuery = ""
    public let collectionID: String
    let library: MusicLibraryController
    let queue: MusicQueueController
    let playback: MusicPlaybackController
    private let songs: MusicSongService
    private var visible = false
    private var displayVisible = false
    private var read: Task<Void, Never>?
    private var action: Task<Void, Never>?
    private var subscriptions: Set<AnyCancellable> = []
    private lazy var projection = MusicSongProjectionObserver(songs: songs, apply: { [weak self] values in
        guard let self else { return }
        self.tracks = self.tracks.map { values[$0.songID] ?? $0 }
        self.editor?.project(values)
    }, failed: { [weak self] in self?.error = MusicServiceError.notification($0) })

    public init(library: MusicLibraryController, queue: MusicQueueController, playback: MusicPlaybackController,
                songs: MusicSongService, collectionID: String) {
        self.library = library
        self.queue = queue
        self.playback = playback
        self.songs = songs
        self.collectionID = collectionID
        library.$collections.dropFirst().receive(on: RunLoop.main).sink { [weak self] rows in
            guard let self, self.visible, self.displayVisible else { return }
            let next = rows.first { $0.id == self.collectionID }
            guard next != self.collection, self.read == nil else { return }
            if let draft = self.editor, !draft.consumed {
                draft.revoked = true
                self.error = .staleRevision
            } else { self.reload() }
        }.store(in: &subscriptions)
    }

    public var filteredTracks: [MusicSong] { Self.filter(tracks, query: searchQuery) }
    public static func filter(_ tracks: [MusicSong], query: String) -> [MusicSong] {
        tracks.filter { MusicRemoteCollectionFilter.matches($0, query: query) }
    }
    public var canAct: Bool { visible && !isLoading && !isMissing && collection != nil }
    public var canEdit: Bool { canAct && collection?.canEdit == true }
    public var canRename: Bool { canEdit && collection?.kind == "playlist" }
    public var isCurrentCollection: Bool { searchQuery.isEmpty && queue.queueState.source?.sourceId == collectionID }
    public var isPlayingCollection: Bool { isCurrentCollection && (playback.phase == .playing) }
    public var playAllTitle: String { isPlayingCollection ? "暂停播放" : isCurrentCollection ? "继续播放" : "播放全部" }

    @discardableResult
    public func appear() -> Task<Void, Never>? {
        guard !visible else { return nil }
        visible = true
        displayVisible = true
        return reload()
    }
    func setDisplayVisible(_ value: Bool) {
        displayVisible = value
        if value, visible, library.collections.first(where: { $0.id == collectionID }) != collection {
            reload()
        }
    }
    public func disappear() {
        visible = false
        displayVisible = false
        read = nil
        projection.close()
        editor?.revoked = true
        editor = nil
        searchQuery = ""
    }
    @discardableResult
    public func reload() -> Task<Void, Never>? {
        guard visible else { return nil }
        error = nil
        isLoading = true
        var work: Task<Void, Never>?
        work = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.read == work {
                    self.read = nil
                    self.isLoading = false
                }
            }
            do {
                try await self.library.load()
                guard let value = self.library.collections.first(where: { $0.id == self.collectionID }) else {
                    if self.read == work {
                        self.isMissing = true
                        self.collection = nil
                        self.tracks = []
                    }
                    return
                }
                guard self.visible, self.displayVisible, self.read == work else { return }
                let tracks = try await self.library.tracks(in: value)
                guard self.visible, self.read == work,
                      self.library.collections.first(where: { $0.id == self.collectionID }) == value else { return }
                self.collection = value
                self.tracks = tracks
                self.isMissing = false
                self.editor = nil
                self.projection.observe(Set(tracks.map(\.songID)))
            } catch {
                guard self.visible, self.read == work else { return }
                self.error = MusicServiceError.notification(error)
            }
        }
        read = work
        return work
    }
    public func isFavorite(_ song: MusicSong) -> Bool { library.isFavorite(song) }
    @discardableResult
    public func toggleFavorite(_ song: MusicSong) -> Task<Void, Never>? {
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.library.toggleFavorite(song)
            } catch {
                guard !(error is CancellationError), (error as? URLError)?.code != .cancelled else { return }
                self.error = MusicServiceError.notification(error)
            }
        }
    }
    public func beginEditing() -> MusicCollectionEditorDraft? {
        guard canEdit, let collection else { return nil }
        let draft = MusicCollectionEditorDraft(collection: collection, tracks: tracks)
        editor = draft
        return draft
    }
    public func discardEditing(_ draft: MusicCollectionEditorDraft) {
        guard editor === draft, !isActing else { return }
        draft.revoked = true
        editor = nil
    }
    @discardableResult
    public func saveEditing(_ draft: MusicCollectionEditorDraft) -> Task<Void, Never>? {
        guard editor === draft, draft.canEdit else { return nil }
        guard draft.hasChanges else {
            discardEditing(draft)
            return nil
        }
        draft.consumed = true
        return run(reload: true) {
            do {
                try await self.library.editPlaylist(draft.collection, songs: draft.tracks, order: draft.tracks.map(\.songID))
            } catch {
                draft.consumed = false
                throw error
            }
        }
    }
    @discardableResult
    public func playFiltered(at index: Int = 0, toggleCurrent: Bool = false) -> Task<Void, Never>? {
        let filtered = filteredTracks
        guard filtered.indices.contains(index), let collection else { return nil }
        let toggle = toggleCurrent && isCurrentCollection
        return Task { [weak self] in
            guard let self else { return }
            do {
                if toggle { try await self.playback.togglePlayback() }
                else if self.searchQuery.isEmpty { try await self.queue.play(collection, index: index) }
                else { try await self.queue.playDisplayed(filtered, index: index, title: collection.title) }
            } catch {
                guard !(error is CancellationError), (error as? URLError)?.code != .cancelled else { return }
                self.error = MusicServiceError.notification(error)
            }
        }
    }
    @discardableResult
    public func removeCollection() -> Task<Void, Never>? {
        guard canRename, let collection else { return nil }
        return run(reload: true) { try await self.library.removePlaylist(collection) }
    }
    @discardableResult
    public func rename(_ name: String) -> Task<Void, Never>? {
        guard canRename, let collection else { return nil }
        return run(reload: true) { try await self.library.editPlaylist(collection, name: name) }
    }
    @discardableResult
    public func deleteMembers(at offsets: IndexSet) -> Task<Void, Never>? {
        guard canEdit, let collection else { return nil }
        let refs = offsets.map { tracks[$0].ref }
        return run(reload: true) { try await self.library.changeMembership(collection, adding: [], removing: refs) }
    }
    private func run(reload: Bool = false, _ operation: @escaping @MainActor () async throws -> Void) -> Task<Void, Never>? {
        guard canAct, action == nil else { return nil }
        isActing = true
        var work: Task<Void, Never>?
        work = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.action == work {
                    self.action = nil
                    self.isActing = false
                }
            }
            do {
                try await operation()
                if reload, self.visible, self.displayVisible { self.reload() }
            } catch {
                if self.visible { self.error = MusicServiceError.notification(error) }
            }
        }
        action = work
        return work
    }
}
#endif
