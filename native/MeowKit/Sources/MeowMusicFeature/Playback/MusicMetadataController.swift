// SPDX-License-Identifier: GPL-3.0-only
#if os(iOS)
import Combine
import Foundation
import UIKit
import MeowDebug
import MeowContracts
import MeowMusicNativeService
import MeowMusicPlatform
import MeowUI

@MainActor
public final class MusicMetadataController: ObservableObject {
    @Published public private(set) var track: MusicSong?
    @Published public private(set) var lyricLines: [MusicLyricLine] = []
    @Published public private(set) var lyricState = "idle"
    @Published public private(set) var artwork: UIImage?
    @Published public private(set) var artworkURL: URL?
    @Published public private(set) var chorus: MusicChorusPoint?
    @Published public private(set) var lastError: String?
    public private(set) var occurrenceID: String?
    private let services: MusicNativeApplication
    private let queue: MusicQueueController
    private let playback: MusicPlaybackController
    private let accounts: MusicAccountAccessStore
    private let appearance: MusicAppearancePreferencesStore
    private let images: MusicArtworkImages
    private var observations: Set<AnyCancellable> = []
    private var reads: [UUID: Task<Void, Never>] = [:]
    private var currentRead: Task<Void, Never>?
    private var currentReadIdentity: AnyObject?
    private var artworkRead: Task<Void, Never>?
    private var chorusRead: Task<Void, Never>?
    private var closed = false
    private let lyricsCache = AsyncValueCache<String, MusicLyricsResult>(capacity: 64)
    private lazy var projection = MusicSongProjectionObserver(songs: services.songs, apply: { [weak self] rows in
        guard let self, let id = self.track?.songID, let song = rows[id] else { return }
        self.track = song
        self.appearance.nowPlayingArtwork.select(song)
        self.selectArtwork(song.coverURL)
    }, failed: { [weak self] error in self?.lastError = MusicServiceError.sanitized(error).localizedDescription })

    public init(services: MusicNativeApplication, queue: MusicQueueController, playback: MusicPlaybackController,
                accounts: MusicAccountAccessStore, appearance: MusicAppearancePreferencesStore, images: MusicArtworkImages) {
        self.services = services
        self.queue = queue
        self.playback = playback
        self.accounts = accounts
        self.appearance = appearance
        self.images = images
        queue.$queueState.dropFirst().receive(on: RunLoop.main).sink { [weak self] _ in self?.selectCurrent() }.store(in: &observations)
        queue.$preferences.map(\.lyricsEnabled).removeDuplicates().receive(on: RunLoop.main).sink { [weak self] enabled in
            guard let self else { return }
            if !enabled {
                self.currentRead?.cancel()
                self.currentRead = nil
                self.currentReadIdentity = nil
                self.lyricLines = []
                self.lyricState = "disabled"
            } else {
                self.selectCurrent(force: true)
            }
        }.store(in: &observations)
        appearance.$preferences.dropFirst().receive(on: RunLoop.main).sink { [weak self] _ in
            guard let self, let image = self.artwork else { return }
            self.processArtwork(image)
        }.store(in: &observations)
        playback.clock.$duration.removeDuplicates().dropFirst().receive(on: RunLoop.main).sink { [weak self] _ in
            self?.loadChorus()
        }.store(in: &observations)
        accounts.$snapshots.removeDuplicates().dropFirst().receive(on: RunLoop.main).sink { [weak self] _ in self?.selectCurrent(force: true) }.store(in: &observations)
    }

    public func selectCurrent(force: Bool = false, restoreOnly: Bool = false) {
        guard !closed else { return }
        let entry = queue.current
        guard force || occurrenceID != entry?.id else { return }
        occurrenceID = entry?.id
        currentRead?.cancel()
        currentRead = nil
        let readIdentity = NSObject()
        currentReadIdentity = readIdentity
        artworkRead = nil
        chorusRead = nil
        chorus = nil
        lyricLines = []
        guard let entry else {
            track = nil
            artwork = nil
            artworkURL = nil
            lyricState = "idle"
            projection.observe([])
            return
        }
        lyricState = queue.preferences.lyricsEnabled ? "loading" : "disabled"
        if var song = queue.tracksByID[entry.songID] {
            song.occurrenceID = entry.id
            track = song
            projection.observe([song.songID])
            appearance.selectSong(.init(songID: song.songID))
            appearance.nowPlayingArtwork.select(song)
            selectArtwork(song.coverURL)
        }
        let access = accounts.snapshots
        let id = UUID()
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                self.reads[id] = nil
                if self.currentReadIdentity === readIdentity { self.currentRead = nil; self.currentReadIdentity = nil }
            }
            do {
                var song = try await self.services.songs.readSong(entry.songID)
                guard !self.closed, !Task.isCancelled, self.currentReadIdentity === readIdentity,
                      self.accounts.snapshots == access, self.occurrenceID == entry.id else { return }
                song.occurrenceID = entry.id
                self.track = song
                self.projection.observe([song.songID])
                self.appearance.selectSong(.init(songID: song.songID))
                self.appearance.nowPlayingArtwork.select(song)
                self.selectArtwork(song.coverURL)
                let enabled = try await self.services.preferences.playbackPreferences().lyricsEnabled
                guard self.currentReadIdentity === readIdentity, !Task.isCancelled,
                      self.accounts.snapshots == access, self.occurrenceID == entry.id else { return }
                self.lyricState = enabled ? "loading" : "disabled"
                guard enabled else { return }
                if restoreOnly {
                    let cached = try await self.services.presentationCache.lyrics(songID: entry.songID, authorization: .init())
                    guard !Task.isCancelled, self.currentReadIdentity === readIdentity,
                          self.accounts.snapshots == access, self.occurrenceID == entry.id,
                          queue.preferences.lyricsEnabled else { return }
                    self.lyricLines = cached?.lines ?? []
                    self.lyricState = self.lyricLines.isEmpty ? "none" : "ready"
                    return
                }
                let candidates = try await self.services.playbackSession.metadataCandidates(occurrenceID: entry.id)
                for candidate in candidates {
                    guard !Task.isCancelled, self.currentReadIdentity === readIdentity,
                              self.accounts.snapshots == access, self.occurrenceID == entry.id,
                              queue.preferences.lyricsEnabled, !self.closed else { return }
                    do {
                        let service = self.services.lyrics
                        let result = try await self.lyricsCache.value(for: entry.songID + candidate.source.sourceKey, lifetime: 300) {
                            try await service.lyrics(songID: entry.songID, sourceKey: candidate.source.sourceKey, occurrenceID: entry.id)
                        }
                        guard !Task.isCancelled, self.currentReadIdentity === readIdentity,
                              self.accounts.snapshots == access, self.occurrenceID == entry.id,
                              queue.preferences.lyricsEnabled, !self.closed else { return }
                        if !result.lines.isEmpty {
                            self.lastError = nil
                            self.lyricLines = result.lines
                            self.lyricState = "ready"
                            return
                        }
                    } catch {
                        let failure = MusicServiceError.sanitized(error)
                        guard MusicSourceFailureClassifier.mayTryAnother(failure) || MusicSourceFailureClassifier.isContentFailure(failure) else { throw error }
                        self.lastError = failure.localizedDescription
                    }
                }
                self.lyricState = "none"
            } catch {
                guard !Task.isCancelled, self.currentReadIdentity === readIdentity,
                              self.accounts.snapshots == access, self.occurrenceID == entry.id,
                              queue.preferences.lyricsEnabled, !self.closed else { return }
                self.lastError = MusicServiceError.sanitized(error).localizedDescription
                self.lyricState = "none"
            }
        }
        currentRead = task
        currentReadIdentity = readIdentity
        reads[id] = task
        loadChorus()
    }

    public func currentLyricText(at position: Double) -> String? {
        MusicLyricTimeline.activeIndex(lines: lyricLines, at: position).map { lyricLines[$0].text }
    }

    var currentLyricIndex: Int? {
        let lead = playback.phase == .playing ? 0.10 : 0
        return MusicLyricTimeline.activeIndex(lines: lyricLines, at: playback.clock.position, lead: lead)
    }

    var artworkImages: MusicArtworkImages { images }

    private func selectArtwork(_ url: URL?) {
        if artworkURL != url {
            artworkURL = url
            artwork = nil
            artworkRead = nil
        }
        guard let url, artwork == nil, artworkRead == nil, let song = track else { return }
        let access = accounts.snapshots
        let id = UUID()
        let task = Task { [weak self] in
            guard let self else { return }
            defer { self.reads[id] = nil }
            do {
                let (image, data, resourceURL) = try await self.images.read(url)
                Task { try? await self.services.songs.succeededArtwork(songID: song.songID, url: resourceURL) }
                guard !self.closed, self.accounts.snapshots == access, self.track?.songID == song.songID, self.artworkURL == url else { return }
                self.artwork = image
                if let data { _ = self.appearance.nowPlayingArtwork.apply(data, identity: .init(songKey: song.songID, artworkID: resourceURL.absoluteString)) }
                self.processArtwork(image)
            } catch {
                guard !self.closed, self.accounts.snapshots == access, self.track?.songID == song.songID else { return }
                self.lastError = MusicServiceError.sanitized(error).localizedDescription
                do {
                    let next = try await self.services.songs.failedArtwork(songID: song.songID, url: url)
                    self.artworkRead = nil
                    if let track = self.track { self.appearance.nowPlayingArtwork.select(track) }
                    self.selectArtwork(next)
                } catch { self.lastError = MusicServiceError.sanitized(error).localizedDescription }
            }
        }
        artworkRead = task
        reads[id] = task
    }

    private func processArtwork(_ image: UIImage) {
        guard let song = track, let url = artworkURL else { return }
        let identity = MusicArtworkIdentity(songKey: song.songID, artworkID: url.absoluteString)
        let palette = appearance.beginCover(for: .init(songID: song.songID), artworkID: url.absoluteString)
        let id = UUID()
        reads[id] = Task { [weak self] in
            let value = await Task.detached(priority: .utility) {
                (image.jpegData(compressionQuality: 0.85), image.cgImage.flatMap(MusicCoverPaletteSampler.rgba))
            }.value
            guard let self else { return }
            defer { self.reads[id] = nil }
            guard !self.closed, self.track?.songID == song.songID, self.artwork === image else { return }
            if let data = value.0 { _ = self.appearance.nowPlayingArtwork.apply(data, identity: identity) }
            if let palette, let rgba = value.1 { _ = self.appearance.applyCover(rgba: rgba, identity: palette) }
        }
    }

    public func loadChorus() {
        guard chorusRead == nil, let candidate = playback.candidate, let duration = playback.clock.duration else { return }
        let id = UUID()
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                self.reads[id] = nil
                self.chorusRead = nil
            }
            do {
                let point = try await self.services.playbackSession.chorus(attemptID: candidate.attemptId, actualDuration: duration)
                guard !self.closed, self.playback.candidate?.attemptId == candidate.attemptId else { return }
                self.chorus = point
            } catch { self.lastError = MusicServiceError.sanitized(error).localizedDescription }
        }
        chorusRead = task
        reads[id] = task
    }

    public func reloadPreferences() { selectCurrent(force: true) }
    public func clearMemoryCache() async { await lyricsCache.invalidate() }
    public func debugCacheStats() async -> DebugJSONValue {
        let stats = await lyricsCache.stats()
        return .object(["entryCount": .int(stats.entryCount), "inFlightCount": .int(stats.inFlightCount),
            "totalCost": .int(stats.totalCost), "capacity": stats.capacity.map(DebugJSONValue.int) ?? .null,
            "maximumCost": .int(stats.maximumCost)])
    }
    public func close() async {
        closed = true
        projection.close()
        observations = []
        for read in Array(reads.values) { await read.value }
        await lyricsCache.invalidate()
    }
}
#endif
