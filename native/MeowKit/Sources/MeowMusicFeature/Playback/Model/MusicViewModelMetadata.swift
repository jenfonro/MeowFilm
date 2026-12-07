#if os(iOS) || os(macOS)
import MeowMusicNativeService
import MeowMusicPlatform
import Foundation
import MeowContracts
import MeowDebug
import MeowPlayback
import MeowStorage
import MeowUI

@MainActor
extension MusicViewModel {
    func observeSongRepository() {
        songRepositoryObservation?.cancel(); songRepositoryObservation = nil
        guard !isClosed, let repository = songRepository else { return }
        let access = accountSnapshots
        songRepositoryObservation = Task { [weak self] in
            let changes: AsyncStream<Set<String>>
            do { changes = try await repository.songChanges() } catch { self?.error = MusicServiceError.sanitized(error).localizedDescription; return }
            await self?.refreshRepositoryProjections(repository, access: access)
            for await changed in changes {
                guard !Task.isCancelled else { return }
                await self?.refreshRepositoryProjections(repository, access: access, changed: changed)
            }
        }
    }
    func refreshRepositoryProjections(_ repository: MusicSongRepositoryService, access: [MusicAccountPlatform: MusicAccountSnapshot], changed: Set<String>? = nil) async {
        guard !Task.isCancelled, !isClosed, accountSnapshots == access else { return }
        let snapshot = queue, history = playedSongs
        let referenced = Set(queue.map { $0.track.songId } + playedSongs.map { $0.track.songId })
        let ids = changed.map { referenced.intersection($0) } ?? referenced
        guard !ids.isEmpty else { return }
        do {
            let songs = try await repository.repositoryTracks(songIDs: ids)
            try checkAccess(access)
            guard queue == snapshot, playedSongs == history else { return }
            playbackState.queue = queue.map {
                guard songs[$0.track.songId] != nil else { return $0 }
                return .init(id: $0.id, track: $0.track.projected(songs), sourceTitle: $0.sourceTitle,
                    remoteSessionID: $0.remoteSessionID, displayIdentity: $0.displayIdentity)
            }
            libraryState.playedSongs = playedSongs.map {
                guard songs[$0.track.songId] != nil else { return $0 }
                return .init(date: $0.date, at: $0.at, track: $0.track.projected(songs), displayIdentity: $0.displayIdentity)
            }
            if let current, songs[current.track.songId] != nil { playbackMetadata.project(current.track) }
        } catch {
            if !Task.isCancelled, MusicServiceError.sanitized(error) != .cancelled {
                DebugRuntime.logError(.musicLibrary, sub: "model", event: "refreshRepositoryProjections.error", error: error)
            }
        }
    }
    func configureMetadata() {
        playbackMetadata.configure(service: sourceResolutionService, accounts: accountContent) { [weak self] value in
            guard let self else { return }
            self.metadataOccurrenceID = value.occurrenceID
            metadataState.lyricLines = value.lines; metadataState.lyricState = value.lyricState
            metadataState.artworkURL = value.artwork; metadataState.track = value.track
        }
    }
    public func setPresentationCache(_ cache: MusicNativePresentationCache?,
                                     artworkByteCache: (any ArtworkByteCaching)? = nil) {
        playbackMetadata.setDisplayCache(cache)
        #if os(iOS)
        artworkImages.configure(byteCache: artworkByteCache, sourceResolution: sourceResolutionService)
        artworkImages.bind(songs: songRepository, sourceResolution: sourceResolutionService)
        #endif
    }
    public func artworkFailed(_ url: URL?) { playbackMetadata.artworkFailed(url) }
    public func artworkLoaded(_ url: URL, resourceURL: URL) { playbackMetadata.artworkLoaded(url, resourceURL: resourceURL) }
    func beginPlaybackMetadata(restoreOnly: Bool = false, force: Bool = false, refreshSources: Bool = false) {
        guard let current else { playbackMetadata.clearSelection(); return }
        playbackMetadata.select(current, lyricsEnabled: state.lyricsEnabled, restoreOnly: restoreOnly,
                                force: force, refreshSources: refreshSources)
    }
    public func metadataPreferencesChanged() async {
        let own = accountSnapshots
        do {
            let value = try await requireQueue().state(); try checkAccess(own); playbackState.state = value
            beginPlaybackMetadata(force: true)
        } catch { report(error, account: own, operation: "读取歌词与封面设置", kind: .settings) }
    }
    func scheduleMetadataPreferencesRefresh() {
        guard !isClosed else { return }
        metadataPreferencesRefreshRequested = true
        guard metadataPreferencesRefreshTask == nil else { return }
        metadataPreferencesRefreshRequested = false
        metadataPreferencesRefreshTask = Task { [weak self] in
            guard let self else { return }
            await self.metadataPreferencesChanged()
            self.metadataPreferencesRefreshTask = nil
            if self.metadataPreferencesRefreshRequested {
                self.scheduleMetadataPreferencesRefresh()
            }
        }
    }
}
#endif
