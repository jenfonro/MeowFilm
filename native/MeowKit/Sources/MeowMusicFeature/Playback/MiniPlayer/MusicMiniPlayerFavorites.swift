// SPDX-License-Identifier: GPL-3.0-only
#if os(iOS) || os(macOS)
import MeowUI
import MeowContracts
import MeowMusicNativeService
import MeowMusicPlatform
import Foundation
import Combine

@MainActor public final class MusicMiniPlayerFavorites: ObservableObject {
    @Published public private(set) var references: Set<MusicReference> = []
    @Published public private(set) var loaded = false
    @Published public private(set) var loading = false
    @Published public private(set) var busy = false
    @Published public private(set) var error: MusicServiceError?
    private struct Pending: Equatable { let ref: MusicReference; let liked: Bool }
    private var pending: Pending?
    private weak var model: MusicViewModel?
    private struct CollectionIdentity: Equatable {
        let id: String
        let revision: Int
        init(_ collection: MusicCollection) { id = collection.id; revision = collection.revision }
    }
    private var collectionIdentity: CollectionIdentity?
    private var favoriteCollection: MusicCollection?
    private var reads: [Task<Void, Never>] = []
    private var readTask: Task<Void, Never>?
    private var write: Task<Void, Never>?
    private var visible = false
    private var needsReload = false

    public init(model: MusicViewModel) { self.model = model }

    public var favoriteChanges: AnyPublisher<Void, Never> {
        Publishers.MergeMany([
            $references.dropFirst().map { _ -> Void in }.eraseToAnyPublisher(),
            $loaded.removeDuplicates().dropFirst().map { _ -> Void in }.eraseToAnyPublisher(),
            $loading.removeDuplicates().dropFirst().map { _ -> Void in }.eraseToAnyPublisher(),
            $busy.removeDuplicates().dropFirst().map { _ -> Void in }.eraseToAnyPublisher(),
        ]).eraseToAnyPublisher()
    }

    func reconcile() {
        guard let model, !model.isClosed,
              let collection = model.collections.first(where: { $0.kind == "favorites" }) else {
            if visible { suspend() }
            return
        }
        if !visible { setActive(true); return }
        let next = CollectionIdentity(collection)
        guard collectionIdentity != next else { return }
        if collectionIdentity?.id != next.id { references = []; favoriteCollection = nil; loaded = false }
        collectionIdentity = next
        if write != nil { needsReload = true } else { reload() }
    }

    @discardableResult public func setActive(_ active: Bool) -> Task<Void, Never>? {
        guard let model else { suspend(); return nil }
        let active = active && !model.isClosed
        if active == visible { return nil }
        suspend()
        guard active else { return nil }
        visible = true
        collectionIdentity = model.collections.first { $0.kind == "favorites" }.map(CollectionIdentity.init)
        return reload()
    }

    public func suspend() {
        visible = false; readTask = nil
        collectionIdentity = nil; favoriteCollection = nil; needsReload = false
        references = []; loaded = false; loading = false; pending = nil; error = nil
        busy = write != nil
    }

    public func isFavorite(_ track: MusicRemoteTrack) -> Bool {
        let ref = MusicReference(kind: .library, id: track.songId)
        if let pending, pending.ref == ref { return pending.liked }
        return references.contains(ref)
    }

    static func sameSong(_ lhs: MusicRemoteTrack, _ rhs: MusicRemoteTrack) -> Bool {
        if !lhs.songId.isEmpty, lhs.songId.utf8.elementsEqual(rhs.songId.utf8) { return true }
        if lhs.ref == rhs.ref { return true }
        return lhs.sources.contains { left in
            !left.sourceKey.isEmpty && rhs.sources.contains { left.sourceKey.utf8.elementsEqual($0.sourceKey.utf8) }
        }
    }

    @discardableResult public func reload() -> Task<Void, Never>? {
        guard let model, visible, !model.isClosed, write == nil else { return nil }
        needsReload = false
        if let readTask { return readTask }
        let own = model.accountSnapshots, expected = collectionIdentity
        loading = true
        var work: Task<Void, Never>?
        work = Task { [weak self, weak model] in
            guard let self else { return }
            defer {
                self.reads.removeAll { $0 == work }
                if self.readTask == work { self.readTask = nil; self.loading = false }
                if self.visible, self.needsReload || (model?.accountSnapshots != own && !self.loaded && !self.loading) {
                    self.reload()
                }
            }
            guard let model else { return }
            do {
                let snapshot = try await self.read(own, model: model)
                guard !Task.isCancelled, self.visible, !model.isClosed, model.accountSnapshots == own, self.collectionIdentity == expected && self.readTask == work else { return }
                if !self.accept(snapshot, model: model) { self.needsReload = true }
            } catch {
                guard !Task.isCancelled, self.visible, !model.isClosed, model.accountSnapshots == own, self.collectionIdentity == expected && self.readTask == work else { return }
                self.error = MusicServiceError.sanitized(error)
            }
        }
        readTask = work; if let work { reads.append(work) }
        return work
    }

    @discardableResult public func toggle(_ track: MusicRemoteTrack) -> Task<Void, Never>? {
        guard let model, visible, !model.isClosed, loaded, !loading, write == nil,
              let collection = favoriteCollection else { return nil }
        let liked = !isFavorite(track), own = model.accountSnapshots
        let ref = MusicReference(kind: .library, id: track.songId)
        pending = Pending(ref: ref, liked: liked); busy = true; error = nil
        readTask = nil; loading = false
        let task = Task { [weak self, weak model] in
            guard let self else { return }
            var needsReconciliation = false
            defer {
                if self.write != nil {
                    self.write = nil; self.busy = false
                    if model?.accountSnapshots == own { self.pending = nil }
                    if self.visible, needsReconciliation || self.needsReload || model?.accountSnapshots != own { self.reload() }
                }
            }
            guard let model else { return }
            do {
                let snapshot = try await self.read(own, model: model, collection: collection)
                guard !Task.isCancelled, model.accountSnapshots == own, self.visible, !model.isClosed else { return }
                if snapshot.refs.contains(ref) != liked {
                    needsReconciliation = true
                    try await model.changeCollectionPageMembership(collection,
                        adding: liked ? [track.ref] : [], removing: liked ? [] : [ref])
                }
                guard !Task.isCancelled, model.accountSnapshots == own, self.visible, !model.isClosed else { return }
                let saved = try await self.read(own, model: model)
                guard !Task.isCancelled, model.accountSnapshots == own, self.visible, !model.isClosed else { return }
                needsReconciliation = !self.accept(saved, model: model)
            } catch {
                guard !Task.isCancelled, model.accountSnapshots == own, self.visible, !model.isClosed else { return }
                self.error = MusicServiceError.sanitized(error)
            }
        }
        write = task
        return task
    }

    public func clearError() { error = nil }

    func flush() async {
        while !reads.isEmpty || write != nil {
            let pending = reads + [write].compactMap { $0 }
            for task in pending { await task.value }
        }
    }

    private func accept(_ snapshot: (collection: MusicCollection, refs: Set<MusicReference>), model: MusicViewModel) -> Bool {
        guard let collection = model.collections.first(where: { $0.kind == "favorites" }),
              CollectionIdentity(collection) == CollectionIdentity(snapshot.collection) else { return false }
        collectionIdentity = CollectionIdentity(snapshot.collection)
        favoriteCollection = snapshot.collection
        references = snapshot.refs; loaded = true; needsReload = false
        return true
    }

    private func read(_ own: [MusicAccountPlatform: MusicAccountSnapshot], model: MusicViewModel,
                      collection requested: MusicCollection? = nil) async throws ->
        (collection: MusicCollection, refs: Set<MusicReference>) {
        if let requested {
            let refs = try await model.readCollectionReferences(requested)
            return (requested, Set(refs))
        }
        let id = model.collections.first { $0.kind == "favorites" }?.id ?? "favorites"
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

}
#endif
