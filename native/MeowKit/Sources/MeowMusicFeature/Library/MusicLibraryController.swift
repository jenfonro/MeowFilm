// SPDX-License-Identifier: GPL-3.0-only
#if os(iOS)
import Combine
import Foundation
import MeowMusicNativeService
import MeowMusicPlatform

/// The collection receipt is also the authority for every favorite affordance.
@MainActor
public final class MusicLibraryController: ObservableObject {
    @Published public private(set) var collections: [MusicCollection] = []
    @Published public private(set) var favoriteReferences: Set<MusicReference> = []
    @Published public private(set) var favoriteSongIDs: Set<String> = []
    @Published public private(set) var isLoading = false
    @Published public private(set) var isChangingLibrary = false
    @Published public private(set) var lastError: String?
    private let service: MusicCollectionService
    private var loadTask: Task<Void, Error>?
    private var mutation: Task<Void, Error>?
    private var closed = false

    public init(service: MusicCollectionService) { self.service = service }

    public func load() async throws {
        guard !closed else { throw MusicServiceError.closed }
        if let loadTask { return try await loadTask.value }
        let work = Task {
            let values = try await service.collections()
            guard !closed else { return }
            publish(values)
        }
        loadTask = work
        isLoading = true
        defer {
            if loadTask == work {
                loadTask = nil
                isLoading = false
            }
        }
        try await work.value
    }

    private func publish(_ values: [MusicCollection]) {
        if collections != values { collections = values }
        let ids = Set(values.first { $0.kind == "favorites" }?.order ?? [])
        if favoriteSongIDs != ids {
            favoriteSongIDs = ids
            favoriteReferences = Set(ids.map { .init(kind: .library, id: $0) })
        }
    }

    public func isFavorite(_ song: MusicSong) -> Bool { favoriteSongIDs.contains(song.songID) }

    private func change(_ operation: @escaping @MainActor () async throws -> Void) async throws {
        guard !closed else { throw MusicServiceError.closed }
        guard mutation == nil else { throw MusicServiceError.busy }
        let work = Task {
            try await operation()
            let next = try await service.collections()
            if !closed { publish(next) }
        }
        mutation = work
        isChangingLibrary = true
        defer {
            mutation = nil
            isChangingLibrary = false
        }
        do {
            try await work.value
            lastError = nil
        } catch {
            lastError = MusicServiceError.sanitized(error).localizedDescription
            throw error
        }
    }

    public func toggleFavorite(_ song: MusicSong) async throws {
        try await change {
            let values = try await self.service.collections()
            guard let favorites = values.first(where: { $0.kind == "favorites" }) else {
                throw MusicServiceError.notFound
            }
            let liked = favorites.order.contains(song.songID)
            _ = try await self.service.changeCollectionMembership(favorites,
                adding: liked ? [] : [song.ref], removing: liked ? [song.ref] : [])
        }
    }

    public func add(_ song: MusicSong, to collection: MusicCollection) async throws {
        try await add([song], to: collection)
    }

    public func add(_ songs: [MusicSong], to collection: MusicCollection) async throws {
        try await change {
            _ = try await self.service.changeCollectionMembership(collection, adding: songs.map(\.ref), removing: [])
        }
    }

    public func createPlaylist(_ title: String, songs: [MusicSong] = []) async throws {
        try await change {
            _ = try await self.service.createPlaylist(name: title, references: songs.map(\.ref))
        }
    }

    public func editPlaylist(_ collection: MusicCollection, name: String? = nil,
                             songs: [MusicSong]? = nil, order: [String]? = nil) async throws {
        try await change {
            _ = try await self.service.editPlaylist(collection, name: name, references: songs?.map(\.ref), order: order)
        }
    }

    public func changeMembership(_ collection: MusicCollection, adding: [MusicReference],
                                 removing: [MusicReference]) async throws {
        try await change {
            _ = try await self.service.changeCollectionMembership(collection, adding: adding, removing: removing)
        }
    }

    public func removePlaylist(_ collection: MusicCollection) async throws {
        try await change { try await self.service.removePlaylist(collection) }
    }

    public func saveNetworkPlaylist(_ collection: MusicPublicBrowseCollection) async throws {
        let permission = MusicQueueAuthorization()
        defer { permission.revoke() }
        try await withTaskCancellationHandler {
            try await change { _ = try await self.service.saveNetworkPlaylist(collection, intent: permission) }
        } onCancel: { permission.revoke() }
    }

    public func removeNetworkPlaylist(_ collection: MusicCollection) async throws {
        let permission = MusicQueueAuthorization()
        defer { permission.revoke() }
        try await withTaskCancellationHandler {
            try await change { try await self.service.removeNetworkPlaylist(collection, intent: permission) }
        } onCancel: { permission.revoke() }
    }

    public func saveRemoteCollection(songs: [MusicSong], title: String,
                                      reference: MusicNetworkPlaylistReference?) async throws {
        let permission = MusicQueueAuthorization()
        defer { permission.revoke() }
        try await withTaskCancellationHandler {
            try await change {
                _ = try await self.service.saveRemoteCollection(songs: songs, title: title,
                    reference: reference, intent: permission)
            }
        } onCancel: { permission.revoke() }
    }

    public func tracks(in collection: MusicCollection) async throws -> [MusicSong] {
        try await service.tracks(in: collection)
    }

    public func references(in collection: MusicCollection) async throws -> [MusicReference] {
        try await service.collectionReferences(in: collection)
    }

    func accountChanged() async {
        do { try await load() }
        catch { lastError = MusicServiceError.sanitized(error).localizedDescription }
    }

    func close() async {
        closed = true
        _ = await mutation?.result
        _ = await loadTask?.result
    }
}
#endif
