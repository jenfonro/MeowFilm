// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import MeowMusicNativeService
import MeowMusicPlatform

/// A projection reader retains its subscription independently of cell reuse.
@MainActor
public final class MusicSongProjectionObserver {
    private let songs: MusicSongService
    private var ids: Set<String> = []
    private var observation: Task<Void, Never>?
    private let apply: @MainActor ([String: MusicSong]) -> Void
    private let failed: @MainActor (Error) -> Void

    public init(songs: MusicSongService, apply: @escaping @MainActor ([String: MusicSong]) -> Void,
                failed: @escaping @MainActor (Error) -> Void) {
        self.songs = songs
        self.apply = apply
        self.failed = failed
    }

    public func observe(_ ids: Set<String>) {
        self.ids = ids
        guard observation == nil else { return }
        let stream = songs.songChanges()
        observation = Task { [weak self] in
            for await changed in stream {
                guard let self, !Task.isCancelled else { return }
                let selected = changed.intersection(self.ids)
                guard !selected.isEmpty else { continue }
                do { self.apply(try await self.songs.readSongs(selected)) }
                catch { self.failed(error) }
            }
        }
    }

    public func close() {
        observation?.cancel()
        observation = nil
        ids = []
    }

    deinit { observation?.cancel() }
}

extension MusicPublicBrowseItem {
    var songIDs: Set<String> {
        var ids = Set(previewSongs.map(\.songID))
        if case .track(let song) = content { ids.insert(song.songID) }
        return ids
    }

    func projected(_ songs: [String: MusicSong], layout: MusicPublicBrowseSection.Layout) -> Self {
        guard !songIDs.isDisjoint(with: songs.keys) else { return self }
        let nextContent: MusicPublicBrowseContent
        var nextTitle = title
        var nextSubtitle = subtitle
        var nextArtwork = artwork
        if case .track(let previous) = content {
            let song = songs[previous.songID] ?? previous
            nextContent = .track(song)
            if kind == nil {
                nextTitle = song.title
                nextArtwork = song.coverURL
                nextSubtitle = [song.artistText, layout == .vipSongs ? "" : song.album]
                    .filter { !$0.isEmpty }.joined(separator: " · ")
            }
        } else { nextContent = content }
        let previews = previewSongs.map { songs[$0.songID] ?? $0 }
        let nextRanking = ranking.map { value in
            MusicPublicBrowseRanking(preview: value.preview.map { entry in
                guard let song = previews.first(where: { $0.songID == entry.id }) else { return entry }
                return .init(id: song.songID, title: song.title, artist: song.artistText,
                    artwork: song.coverURL, rank: entry.rank, lastRank: entry.lastRank)
            }, songArtwork: previews.first?.coverURL ?? value.songArtwork, updateFrequency: value.updateFrequency)
        }
        return .init(id: id, title: nextTitle, subtitle: nextSubtitle, artwork: nextArtwork,
            content: nextContent, ranking: nextRanking, previewSongs: previews, coverLabel: coverLabel,
            requiresAccount: requiresAccount, kind: kind, label: label, presentation: presentation,
            coverRef: coverRef, contextText: contextText, playCount: playCount)
    }
}

extension MusicPublicBrowseSection {
    var songIDs: Set<String> {
        (items + tabs.flatMap(\.items)).reduce(into: Set<String>()) { $0.formUnion($1.songIDs) }
    }
    func projected(_ songs: [String: MusicSong]) -> Self {
        guard !songIDs.isDisjoint(with: songs.keys) else { return self }
        return .init(id: id, title: title, items: items.map { $0.projected(songs, layout: layout) },
            layout: layout, avatars: avatars, channel: channel, filters: filters,
            selectedFilter: selectedFilter, error: error, tabs: tabs.map {
                .init(id: $0.id, title: $0.title, items: $0.items.map { $0.projected(songs, layout: layout) })
            }, selectedTab: selectedTab)
    }
}
