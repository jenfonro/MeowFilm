// SPDX-License-Identifier: GPL-3.0-only
#if os(iOS)
import Combine
import Foundation
import MeowContracts
import MeowMusicPlatform
import MeowPlayback
import MeowUI

/// Projects admitted music into the existing system media session.
@MainActor
public final class MusicSystemMetadataCoordinator {
    private let playback: MusicPlaybackController
    private let metadata: MusicMetadataController
    private let queue: MusicQueueController
    private let library: MusicLibraryController
    private let appearance: MusicAppearancePreferencesStore
    private var observations: Set<AnyCancellable> = []
    private var publishedAttempt: PlayAttempt?
    private var publishedMetadata: PlaybackNowPlayingMetadata?
    private var lyricIndex: Int?
    private var closed = false

    public init(playback: MusicPlaybackController, metadata: MusicMetadataController,
                queue: MusicQueueController, library: MusicLibraryController,
                appearance: MusicAppearancePreferencesStore) {
        self.playback = playback
        self.metadata = metadata
        self.queue = queue
        self.library = library
        self.appearance = appearance
        let changes: [AnyPublisher<Void, Never>] = [
            playback.$phase.map { _ in () }.eraseToAnyPublisher(),
            metadata.$track.map { _ in () }.eraseToAnyPublisher(),
            metadata.$currentLyrics.map { _ in () }.eraseToAnyPublisher(),
            library.$favoriteSongIDs.map { _ in () }.eraseToAnyPublisher(),
            appearance.$preferences.map { _ in () }.eraseToAnyPublisher(),
            appearance.nowPlayingArtwork.$displayedArtwork.map { _ in () }.eraseToAnyPublisher(),
            playback.transport.$currentAttempt.map { _ in () }.eraseToAnyPublisher()
        ]
        Publishers.MergeMany(changes).receive(on: RunLoop.main).sink { [weak self] in self?.refresh() }.store(in: &observations)
        playback.clock.$position.receive(on: RunLoop.main).sink { [weak self] position in
            guard let self else { return }
            let next = MusicLyricTimeline.activeIndex(lines: self.metadata.lyricLines, at: position)
            if self.lyricIndex != next {
                self.lyricIndex = next
                self.refresh()
            }
        }.store(in: &observations)
    }

    private func refresh() {
        guard !closed, let entry = queue.current else { revoke(); return }
        guard let track = metadata.track, track.songID == entry.songID,
              metadata.occurrenceID == entry.id,
              let attempt = playback.nativeAttempt, playback.transport.isCurrent(attempt),
              MusicSystemMetadataBinding(entry: entry, attempt: attempt,
                activeAttemptID: playback.activeNativeAttemptID, activeResourceID: playback.activeResourceID,
                activeOccurrenceID: playback.activeOccurrenceID, snapshot: playback.transport.snapshot) != nil else {
            if playback.isClosed { revoke() }
            return
        }
        let value = Self.metadata(track: track, lines: metadata.lyricLines, position: playback.clock.position,
            preferences: appearance.preferences, favorite: library.isFavorite(track),
            artwork: appearance.nowPlayingArtwork.displayedArtwork)
        guard publishedAttempt != attempt || publishedMetadata != value else { return }
        if playback.transport.setNowPlayingMetadata(value, attempt: attempt) {
            publishedAttempt = attempt
            publishedMetadata = value
        }
    }

    static func metadata(track: MusicSong, lines: [MusicLyricLine], position: Double,
                         preferences: MusicAppearancePreferences, favorite: Bool,
                         artwork: MusicSystemArtwork?) -> PlaybackNowPlayingMetadata {
        let lyric = MusicLyricTimeline.activeIndex(lines: lines, at: position).map { lines[$0].text }
        let text = preferences.lockScreenMetadata(songTitle: track.title, songArtist: track.artistText,
            lyric: lyric, isFavorite: favorite)
        let image = artwork.flatMap { $0.matches(track) ? PlaybackNowPlayingArtwork(data: $0.data) : nil }
        return .init(title: text.title, artist: text.artist, album: text.album, artwork: image)
    }

    private func revoke() {
        if let publishedAttempt { _ = playback.transport.clearNowPlayingMetadata(attempt: publishedAttempt) }
        publishedAttempt = nil
        publishedMetadata = nil
    }
    public func close() {
        closed = true
        observations = []
        revoke()
    }
}

/// Domain admission, separate from the shared controller's generic exact-
/// attempt fence. A reused URL/resource/song is not ownership of a new attempt.
struct MusicSystemMetadataBinding: Equatable {
    let attempt: PlayAttempt
    let occurrenceID: String
    let songKey: String

    init?(entry: MusicQueueEntry, attempt: PlayAttempt, activeAttemptID: UUID?,
          activeResourceID: String?, activeOccurrenceID: String?,
          snapshot: PlaybackSnapshot) {
        guard attempt.owner == "music", attempt.id == activeAttemptID,
              attempt.resourceID == activeResourceID, entry.id == activeOccurrenceID,
              snapshot.owner == attempt.owner, snapshot.resourceID == attempt.resourceID,
              snapshot.phase != .idle, snapshot.phase != .failed else { return nil }
        self.attempt = attempt; occurrenceID = entry.id
        songKey = entry.songID
    }

    func matches(_ track: MusicSong) -> Bool {
        songKey.utf16.elementsEqual(MusicAppearanceSongIdentity(track: track).stableKey.utf16)
    }
}
#endif
