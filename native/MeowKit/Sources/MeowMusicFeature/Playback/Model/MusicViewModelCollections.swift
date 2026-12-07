#if os(iOS) || os(macOS)
import MeowUI
import MeowMusicNativeService
import MeowMusicPlatform
import Foundation
import MeowContracts
import MeowPlayback
import MeowStorage

@MainActor
extension MusicViewModel {
    public func collectionTracks(_ collection: MusicCollection) async throws -> [MusicRemoteTrack] {
        let account = try requireOpen()
        let values = try await requireCollections().tracks(in: collection); try checkAccess(account); return values
    }

    func observeCollectionPage(_ page: MusicCollectionViewModel, id: UUID) {
        collectionConsumers[id] = WeakMusicCollectionConsumer(page)
    }
    func removeCollectionPage(id: UUID) { collectionConsumers.removeValue(forKey: id) }
    func notifyCollectionPagesClosed() {
        collectionConsumers = collectionConsumers.filter { $0.value.value != nil }
        for observer in Array(collectionConsumers.values) { observer.value?.ownerClosed() }
    }
    func publishCollections(_ values: [MusicCollection], origin: UUID? = nil) {
        libraryState.collections = values
        collectionConsumers = collectionConsumers.filter { $0.value.value != nil }
        for observer in Array(collectionConsumers.values) { observer.value?.catalogueChanged(values, origin: origin) }
    }
    func readCollectionPage(id: String, origin: UUID) async throws -> MusicCollectionPageSnapshot? {
        let account = try requireOpen()
        let queueService = try requireQueue()
        if let current = collections.first(where: { $0.id.utf8.elementsEqual(id.utf8) }) {
            do {
                let tracks = try await requireCollections().tracks(in: current)
                try checkAccess(account)
                return .init(collection: current, tracks: tracks)
            } catch {
                try checkAccess(account)
                guard [.notFound, .staleRevision].contains(MusicServiceError.sanitized(error)) else { throw error }
            }
        }
        let catalogueID = collections
        let values = try await requireCollections().collections()
        try checkAccess(account)
        guard let collection = values.first(where: { $0.id.utf8.elementsEqual(id.utf8) }) else {
            if collections == catalogueID { publishCollections(values, origin: origin) }
            return nil
        }
        let tracks = try await requireCollections().tracks(in: collection)
        try checkAccess(account)
        if collections == catalogueID { publishCollections(values, origin: origin) }
        return .init(collection: collection, tracks: tracks)
    }
    func editCollectionPage(_ collection: MusicCollection, name: String?,
                            refs: [MusicReference]?, order: [String]?) async throws {
        let account = try requireOpen()
        loadTask = nil; libraryState.isLoading = false
        let queueService = try requireQueue()
        _ = try await requireCollections().editPlaylist(collection, name: name, refs: refs, order: order)
        try checkAccess(account)
        let values = try await requireCollections().collections()
        try checkAccess(account); publishCollections(values)
    }
    func readCollectionReferences(_ collection: MusicCollection) async throws -> [MusicReference] {
        let account = try requireOpen()
        let refs = try await requireCollections().collectionReferences(in: collection)
        try checkAccess(account)
        return refs
    }
    func changeCollectionPageMembership(_ collection: MusicCollection, adding: [MusicReference], removing: [MusicReference]) async throws {
        let account = try requireOpen()
        let queueService = try requireQueue()
        loadTask = nil; libraryState.isLoading = false
        _ = try await requireCollections().changeCollectionMembership(collection, adding: adding, removing: removing)
        try checkAccess(account)
        let values = try await requireCollections().collections()
        try checkAccess(account); publishCollections(values)
    }

    public func saveNetworkPlaylist(_ collection: MusicPublicBrowseCollection) async throws {
        let account = try requireOpen()
        let queueService = try requireQueue()
        let intent = MusicQueueAuthorization()
        defer { intent.revoke() }
        _ = try await withTaskCancellationHandler {
            try await requireCollections().saveNetworkPlaylist(collection, intent: intent)
        } onCancel: { intent.revoke() }
        try checkAccess(account); try intent.check()
        let values = try await requireCollections().collections()
        try checkAccess(account); publishCollections(values)
    }

    public func removeNetworkPlaylist(_ collection: MusicCollection) async {
        await updateLibrary(operation: "取消收藏歌单") {
            let queueService = try self.requireQueue()
            let intent = MusicQueueAuthorization()
            defer { intent.revoke() }
            try await withTaskCancellationHandler {
                try await self.requireCollections().removeNetworkPlaylist(collection, intent: intent)
            } onCancel: { intent.revoke() }
            try intent.check()
            return try await self.requireCollections().collections()
        }
    }

    func refreshQueue(_ queueService: MusicQueueService, account: [MusicAccountPlatform: MusicAccountSnapshot], selection: MusicPlaybackSelectionIdentity? = nil) async throws {
        let snapshot = try await queueService.queue(); try checkAccess(account)
        if let selection, selection != selectionIdentity { throw MusicServiceError.staleResult }
        guard snapshot.revision == state.revision, snapshot.currentId == state.currentId else { throw MusicServiceError.staleRevision }
        playbackState.queue = snapshot.entries; position = state.position
        pruneRetainedFMSources()
        if queue.isEmpty { notices.queueNotice = nil }
    }
    func queueAction(_ change: MusicQueueChange, startPlayback: Bool,
                     collection: MusicCollection? = nil,
                     expectedQueueRevision: Int? = nil) async {
        cancelRemoteQueuePreparation()
        cancelFMNavigation()
        let account: [MusicAccountPlatform: MusicAccountSnapshot]
        do { account = try requireOpen() } catch { return }
        guard !isChangingQueue, !isNavigating, !isChangingSimilarMode, !isChangingQueueRecommendations else {
            report(MusicServiceError.busy, account: account, operation: "更新播放队列", kind: .queue); return
        }
        let navigation = navigationTask
        var token = selectionIdentity
        playbackState.isChangingQueue = true
        defer {
            if accountSnapshots == account, navigationTask == navigation {
                playbackState.isChangingQueue = false
                requestRecommendationRefresh()
            }
        }
        func checkRequest() throws {
            try checkAccess(account)
            guard navigationTask == navigation, selectionIdentity == token else { throw MusicServiceError.cancelled }
        }
        do {
            await queueService?.pauseSimilarNavigation()
            try checkRequest()
            await flushPlaybackFacts(); try checkRequest()
            let queueService = try requireQueue(), before = try await queueService.state()
            try checkRequest()
            if let expectedQueueRevision, before.revision != expectedQueueRevision {
                let latest = try await queueService.queue()
                try checkRequest()
                if latest.revision == before.revision, latest.currentId == before.currentId {
                    if before.currentId != state.currentId {
                        invalidateSelection(stopMedia: true)
                    }
                    playbackState.state = before; playbackState.queue = latest.entries
                    token = selectionIdentity
                }
                throw MusicServiceError.revisionConflict
            }
            let next: MusicPlaybackState
            if let collection, case .replace(let refs, let index) = change {
                next = try await queueService.changeCollectionQueue(collection: collection, refs: refs,
                    index: index, expectedRevision: before.revision)
            } else { next = try await queueService.changeQueue(change, expectedRevision: before.revision) }
            try checkRequest()
            switch change {
            case .replace, .collection, .clear: stopFM(); notices.queueNotice = nil
            default: if next.total == 0 { stopFM() }
            }
            if startPlayback || next.currentId != before.currentId { invalidateSelection(stopMedia: true, reason: .ui) }
            playbackState.state = next
            token = selectionIdentity
            try await refreshQueue(queueService, account: account, selection: token)
            try checkRequest()
            if startPlayback { await prepareCurrent() }
        } catch {
            guard accountSnapshots == account, navigationTask == navigation, selectionIdentity == token else { return }
            report(error, account: account, operation: "更新播放队列", kind: startPlayback ? .playback : .queue)
        }
    }
}
#endif
