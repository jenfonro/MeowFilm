// SPDX-License-Identifier: GPL-3.0-only
#if os(iOS) || os(macOS)
import MeowMusicPlatform
import MeowMusicNativeService
import MeowContracts
import MeowUI
import Foundation
import Combine

@MainActor public final class MusicSearchActions: ObservableObject {
    public struct ContentState: Equatable {
        public var favorites: Set<MusicReference> = []
        public static func == (lhs: Self, rhs: Self) -> Bool {
            (lhs.favorites == rhs.favorites)
        }
    }
    @Published public private(set) var contentState = ContentState()
    public struct ActivityState: Equatable {
        public var favoritesLoaded: Bool = false
        public var favoritesLoading: Bool = false
        public var busy: Bool = false
        public static func == (lhs: Self, rhs: Self) -> Bool {
            (lhs.favoritesLoaded == rhs.favoritesLoaded) &&
            (lhs.favoritesLoading == rhs.favoritesLoading) &&
            (lhs.busy == rhs.busy)
        }
    }
    @Published public private(set) var activityState = ActivityState()
    public struct FeedbackState: Equatable {
        public var error: MusicServiceError? = nil
        public var actionError: String? = nil
        public static func == (lhs: Self, rhs: Self) -> Bool {
            (lhs.error == rhs.error) &&
            (lhs.actionError == rhs.actionError)
        }
    }
    @Published public private(set) var feedbackState = FeedbackState()

    private(set) var favorites: Set<MusicReference> {
        get { contentState.favorites }
        set { contentState.favorites = newValue }
    }
    private(set) var favoritesLoaded: Bool {
        get { activityState.favoritesLoaded }
        set { activityState.favoritesLoaded = newValue }
    }
    private(set) var favoritesLoading: Bool {
        get { activityState.favoritesLoading }
        set { activityState.favoritesLoading = newValue }
    }
    private(set) var busy: Bool {
        get { activityState.busy }
        set { activityState.busy = newValue }
    }
    private(set) var error: MusicServiceError? {
        get { feedbackState.error }
        set { feedbackState.error = newValue }
    }
    private(set) var actionError: String? {
        get { feedbackState.actionError }
        set { feedbackState.actionError = newValue }
    }
    private let model: MusicViewModel
    private var favoriteCollection: MusicCollection?
    private var readTask: Task<Void, Never>?
    private var reads: [Task<Void, Never>] = []
    private var actionTask: Task<Void, Never>?
    private var accountObservation: AnyCancellable?
    private var active = false
    var isActive: Bool { active && !model.isClosed }
    private var needsRead = false

    public init(model: MusicViewModel) {
        self.model = model
        accountObservation = model.accountChanges.sink { [weak self] _ in
            guard let self else { return }
            let active = self.active
            self.suspend()
            self.setActive(active)
        }
    }
    public func setActive(_ active: Bool) {
        let valid = active && !model.isClosed
        if valid, self.active { return }
        suspend()
        guard valid else { return }
        self.active = true
        refreshFavorites()
    }
    public func clearErrors() { actionError = nil; error = nil }
    public func suspend() {
        active = false
        readTask = nil
        needsRead = false
        favorites = []; favoriteCollection = nil
        favoritesLoaded = false; favoritesLoading = false; busy = actionTask != nil
        error = nil; actionError = nil
    }
    public func isFavorite(_ song: MusicSearchSong) -> Bool {
        song.variants.contains { favorites.contains(.init(kind: .library, id: $0.songId)) }
    }
    public func refreshFavorites() {
        guard active, !model.isClosed, !busy else { return }
        guard readTask == nil else { needsRead = true; return }
        needsRead = false
        let own = model.accountSnapshots
        favoritesLoading = true; error = nil
        var work: Task<Void, Never>?
        work = Task { [weak self] in
            guard let self else { return }
            defer {
                self.reads.removeAll { $0 == work }
                if self.readTask == work {
                    self.readTask = nil; self.favoritesLoading = false
                    if self.active, !self.busy, self.needsRead { self.refreshFavorites() }
                }
            }
            do {
                let snapshot = try await self.favoriteSnapshot(own)
                guard !Task.isCancelled, self.readTask == work, self.active, !self.model.isClosed, self.model.accountSnapshots == own else { return }
                self.favoriteCollection = snapshot.collection
                self.favorites = snapshot.refs; self.favoritesLoaded = true
            } catch {
                guard !Task.isCancelled, self.readTask == work, self.active, !self.model.isClosed, self.model.accountSnapshots == own else { return }
                self.error = MusicServiceError.sanitized(error)
            }
        }
        readTask = work; if let work { reads.append(work) }
    }
    @discardableResult public func toggleFavorite(_ song: MusicSearchSong,
        refresh: (@MainActor () async throws -> MusicRemoteTrack)? = nil) -> Task<Void, Never>? {
        guard active, !model.isClosed, !busy, favoritesLoaded, let collection = favoriteCollection else { return nil }
        let remove = isFavorite(song), own = model.accountSnapshots
        busy = true; actionError = nil; error = nil
        readTask = nil; favoritesLoading = false
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                self.busy = false; self.actionTask = nil
                if self.active, self.needsRead || self.model.accountSnapshots != own { self.refreshFavorites() }
            }
            do {
                let snapshot = try await self.favoriteSnapshot(own, collection: collection)
                guard !Task.isCancelled, self.actionTask != nil, self.active, !self.model.isClosed, self.model.accountSnapshots == own else { return }
                let matching = snapshot.refs.intersection(song.variants.map { MusicReference(kind: .library, id: $0.songId) })
                if remove {
                    if !matching.isEmpty {
                        try await self.model.changeCollectionPageMembership(collection, adding: [], removing: Array(matching))
                    }
                } else if matching.isEmpty {
                    let track: MusicRemoteTrack
                    if let refresh { track = try await refresh() } else { track = song.track }
                    guard !Task.isCancelled, self.actionTask != nil, self.active, !self.model.isClosed, self.model.accountSnapshots == own else { return }
                    try await self.model.changeCollectionPageMembership(collection, adding: [track.ref], removing: [])
                }
                let updated = try await self.favoriteSnapshot(own)
                guard !Task.isCancelled, self.actionTask != nil, self.active, !self.model.isClosed, self.model.accountSnapshots == own else { return }
                self.favoriteCollection = updated.collection
                self.favorites = updated.refs; self.favoritesLoaded = true
            } catch {
                guard !Task.isCancelled, self.actionTask != nil, self.active, !self.model.isClosed, self.model.accountSnapshots == own else { return }
                self.error = MusicServiceError.sanitized(error)
            }
        }
        actionTask = task
        return task
    }
    @discardableResult func perform(_ body: @escaping @MainActor () async throws -> Void) -> Task<Void, Never>? {
        guard active, !model.isClosed, !busy else { return nil }
        let own = model.accountSnapshots; busy = true; actionError = nil
        model.error = nil
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                self.busy = false; self.actionTask = nil
                if self.active, self.needsRead || self.model.accountSnapshots != own { self.refreshFavorites() }
            }
            do {
                try Task.checkCancellation()
                guard self.active, !self.model.isClosed, self.model.accountSnapshots == own else { return }
                try await body()
                guard !Task.isCancelled, self.active, !self.model.isClosed, self.model.accountSnapshots == own, self.actionTask != nil else { return }
                self.actionError = self.model.notices.error
            } catch {
                guard !Task.isCancelled, self.active, !self.model.isClosed, self.model.accountSnapshots == own, self.actionTask != nil else { return }
                self.actionError = MusicServiceError.sanitized(error).localizedDescription
            }
        }
        actionTask = task
        return task
    }
    @discardableResult func perform(song: MusicSearchSong, session: MusicSearchResultsModel,
        operation: @escaping @MainActor (MusicRemoteTrack) async -> Void) -> Task<Void, Never>? {
        let request = session.query, accounts = model.accountSnapshots
        return perform {
            guard session.query == request && self.model.accountSnapshots == accounts else { throw MusicServiceError.staleResult }
            let fresh = try await session.refreshTrack(song)
            guard session.query == request && self.model.accountSnapshots == accounts else { throw MusicServiceError.staleResult }
            await operation(fresh)
        }
    }
    @discardableResult public func playAll(session: MusicSearchResultsModel) -> Task<Void, Never>? {
        guard active, !model.isClosed, !busy else { return nil }
        let request: MusicSearchBatchRequest
        do { request = try session.makeBatchRequest() }
        catch { actionError = MusicServiceError.sanitized(error).localizedDescription; return nil }
        let page = session.query, accounts = model.accountSnapshots
        session.holdPagination()
        return perform { [model] in
            guard session.query == page && model.accountSnapshots == accounts else { throw MusicServiceError.staleResult }
            await model.playSearchBatch(request)
        }
    }
    @discardableResult public func playSingle(_ song: MusicSearchSong,
                                      session: MusicSearchResultsModel) -> Task<Void, Never>? {
        guard active, !model.isClosed, !busy else { return nil }
        let request: MusicSearchBatchRequest
        do { request = try session.makeBatchRequest(for: song) }
        catch { actionError = MusicServiceError.sanitized(error).localizedDescription; return nil }
        let page = session.query, accounts = model.accountSnapshots
        session.holdPagination()
        return perform { [model] in
            guard session.query == page && model.accountSnapshots == accounts else { throw MusicServiceError.staleResult }
            await model.playSearchBatch(request)
        }
    }
    private func favoriteSnapshot(_ own: [MusicAccountPlatform: MusicAccountSnapshot],
                                  collection requested: MusicCollection? = nil) async throws ->
        (collection: MusicCollection, refs: Set<MusicReference>) {
        if let requested {
            let refs = try await model.readCollectionReferences(requested)
            return (requested, Set(refs))
        }
        let id = model.collections.first(where: { $0.kind == "favorites" })?.id ?? "favorites"
        if let current = model.collections.first(where: { $0.id == id && $0.kind == "favorites" }) {
            do {
                let refs = try await model.readCollectionReferences(current)
                return (current, Set(refs))
            } catch {
                guard [.notFound, .staleRevision].contains(MusicServiceError.sanitized(error)) else { throw error }
            }
        }
        let account = try model.requireOpen(), catalogueID = model.collections
        let values = try await model.requireCollections().collections()
        try model.checkAccess(account)
        guard let collection = values.first(where: { $0.id == id && $0.kind == "favorites" }) else {
            if model.collections == catalogueID { model.publishCollections(values) }
            throw MusicServiceError.notFound
        }
        let refs = try await model.readCollectionReferences(collection)
        if model.collections == catalogueID { model.publishCollections(values) }
        return (collection, Set(refs))
    }
    deinit { accountObservation?.cancel() }
}
#endif
