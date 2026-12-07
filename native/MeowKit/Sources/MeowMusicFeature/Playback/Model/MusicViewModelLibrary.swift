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
    public func add(_ track: MusicRemoteTrack, to collection: MusicCollection) async {
        await add([track], to: collection)
    }
    /// Adds a selected batch with one playlist write.
    public func add(_ tracks: [MusicRemoteTrack], to collection: MusicCollection) async {
        guard !tracks.isEmpty else { return }
        await updateLibrary(operation: "添加到歌单") { try await self.libraryActions.add(tracks, to: collection) }
    }
    public func createPlaylist(_ title: String, tracks: [MusicRemoteTrack] = []) async {
        await updateLibrary(operation: "创建歌单") { try await self.libraryActions.create(title, tracks: tracks) }
    }
    public func editPlaylist(_ collection: MusicCollection, name: String? = nil, tracks: [MusicRemoteTrack]? = nil,
                             order: [String]? = nil) async {
        await updateLibrary(operation: "编辑歌单") {
            try await self.libraryActions.edit(collection, name: name, tracks: tracks, order: order)
        }
    }
    public func removePlaylist(_ collection: MusicCollection) async {
        await updateLibrary(operation: "删除歌单") { try await self.libraryActions.remove(collection) }
    }
    func updateLibrary(operation: String,
                               action: @MainActor () async throws -> [MusicCollection]?) async {
        let account: [MusicAccountPlatform: MusicAccountSnapshot]
        do { account = try requireOpen() } catch { return }
        do {
            let next = try await action()
            try checkAccess(account)
            if let next { publishCollections(next) }
        } catch { report(error, account: account, operation: operation, kind: .library) }
    }
    public func loadHistory() async {
        let account: [MusicAccountPlatform: MusicAccountSnapshot]
        do { account = try requireOpen() } catch { return }
        do {
            let value = try await libraryActions.history()
            try checkAccess(account)
            libraryState.playedSongs = value.songs
            libraryState.playedPlaylists = value.playlists
        } catch { report(error, account: account, operation: "读取播放历史", kind: .library) }
    }
    public func restoreHistory(_ playlist: MusicPlayedPlaylist) async {
        cancelRemoteQueuePreparation(); cancelFMNavigation()
        let account: [MusicAccountPlatform: MusicAccountSnapshot]
        do { account = try requireOpen() } catch { return }
        guard !isChangingQueue, !isNavigating else { return }
        playbackState.isChangingQueue = true
        defer { if accountSnapshots == account { playbackState.isChangingQueue = false } }
        do {
            await flushPlaybackFacts(); try checkAccess(account)
            let queueService = try requireQueue(), before = try await queueService.state()
            try checkAccess(account)
            let restored = try await queueService.restoreHistory(id: playlist.id, expectedRevision: before.revision)
            try checkAccess(account); stopFM(); invalidateSelection(stopMedia: true, reason: .ui); playbackState.state = restored; notices.queueNotice = nil
            try await refreshQueue(queueService, account: account)
            // History restore, like app restore, does not auto-sound.
        } catch { report(error, account: account, operation: "恢复历史队列", kind: .queue) }
    }
    public func historyDetail(id: String) async throws -> MusicHistoryDetail {
        let account = try requireOpen()
        let detail = try await requireQueue().historyDetail(id: id)
        try checkAccess(account); return detail
    }
    public func removeHistory(detail: MusicHistoryDetail) async {
        let account: [MusicAccountPlatform: MusicAccountSnapshot]
        do { account = try requireOpen() } catch { return }
        do {
            try await requireQueue().removeHistory(detail: detail)
            try await refreshHistory(.playlists, account: account)
        } catch {
            report(error, account: account, operation: "删除播放历史", kind: .library)
        }
    }
    public func clearHistory(_ category: MusicHistoryCategory) async {
        let account: [MusicAccountPlatform: MusicAccountSnapshot]
        do { account = try requireOpen() } catch { return }
        do {
            let queueService = try requireQueue()
            if category == .songs { await flushPlaybackFacts(); try checkAccess(account) }
            try await queueService.clearHistory(category)
            try await refreshHistory(category, account: account)
        } catch {
            report(error, account: account, operation: category == .songs ? "清空已播歌曲" : "清空已播歌单", kind: .library)
        }
    }
    private func refreshHistory(_ category: MusicHistoryCategory, account: [MusicAccountPlatform: MusicAccountSnapshot]) async throws {
        // Invalidate older reads only after the mutation commits. The two
        // histories have independent reads, so clearing one cannot stale the other.
        try checkAccess(account)
        let queueService = try requireQueue()
        switch category {
        case .songs:
            let next = try await queueService.playedSongs()
            try checkAccess(account)
            libraryState.playedSongs = next
        case .playlists:
            let next = try await queueService.playedPlaylists()
            try checkAccess(account)
            libraryState.playedPlaylists = next
        }
    }
    /// Restores the selected history detail and explicitly continues playback.
    public func restoreHistory(detail: MusicHistoryDetail, startIndex: Int? = nil) async {
        cancelRemoteQueuePreparation(); cancelFMNavigation()
        let account: [MusicAccountPlatform: MusicAccountSnapshot]
        do { account = try requireOpen() } catch { return }
        guard !isChangingQueue, !isNavigating else { return }
        let navigation = navigationTask
        var token = selectionIdentity
        playbackState.isChangingQueue = true
        defer {
            if accountSnapshots == account, navigationTask == navigation { playbackState.isChangingQueue = false }
        }
        func checkRequest() throws {
            try checkAccess(account)
            guard navigationTask == navigation, selectionIdentity == token else { throw MusicServiceError.cancelled }
        }
        do {
            let queueService = try requireQueue()
            await flushPlaybackFacts(); try checkRequest()
            let before = try await queueService.state()
            try checkRequest()
            let restored = try await queueService.restoreHistory(detail: detail, startIndex: startIndex,
                                                            expectedRevision: before.revision)
            try checkRequest()
            try await queueService.cancelSimilarMode()
            try checkRequest(); stopFM(); invalidateSelection(stopMedia: true, reason: .ui)
            playbackState.state = restored; notices.queueNotice = nil
            token = selectionIdentity
            try await refreshQueue(queueService, account: account, selection: token)
            try checkRequest()
            await prepareCurrent()
        } catch {
            guard accountSnapshots == account, navigationTask == navigation, selectionIdentity == token else { return }
            report(error, account: account, operation: "继续播放历史歌单")
        }
    }

}
#endif
