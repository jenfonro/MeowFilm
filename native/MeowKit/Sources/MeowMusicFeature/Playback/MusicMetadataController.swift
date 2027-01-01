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
    @Published private(set) var currentLyrics: MusicLyricsResult?
    public var lyricLines: [MusicLyricLine] { currentLyrics?.lines ?? [] }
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
    private var currentReadIdentity: MusicQueueAuthorization?
    private var adjacent: [String: URL] = [:]
    private var requestedCovers = Set<String>()
    private var artworkSongID: String?
    private var artworkRead: Task<Void, Never>?
    private var chorusRead: Task<Void, Never>?
    private var lastAccountSnapshots: [MusicAccountPlatform: MusicAccountSnapshot]
    private var closed = false
    private lazy var projection = MusicSongProjectionObserver(songs: services.songs, apply: { [weak self] rows in
        guard let self, let id = self.track?.songID, let song = rows[id] else { return }
        self.track = song
        self.appearance.nowPlayingArtwork.select(song)
        self.selectArtwork(song.coverURL)
    }, failed: { [weak self] error in self?.lastError = MusicServiceError.notification(error)?.localizedDescription })

    public init(services: MusicNativeApplication, queue: MusicQueueController, playback: MusicPlaybackController,
                accounts: MusicAccountAccessStore, appearance: MusicAppearancePreferencesStore, images: MusicArtworkImages) {
        self.services = services
        self.queue = queue
        self.playback = playback
        self.accounts = accounts
        self.appearance = appearance
        self.images = images
        self.lastAccountSnapshots = accounts.snapshots
        queue.$queueState.combineLatest(queue.$tracksByID).receive(on: RunLoop.main).sink { [weak self] _ in
            self?.preloadArtwork()
        }.store(in: &observations)
        queue.$queueState.dropFirst().receive(on: RunLoop.main).sink { [weak self] _ in self?.selectCurrent() }.store(in: &observations)
        queue.$preferences.map(\.lyricsEnabled).removeDuplicates().receive(on: RunLoop.main).sink { [weak self] enabled in
            guard let self else { return }
            if !enabled {
                self.currentReadIdentity?.revoke()
                self.currentRead = nil
                self.currentReadIdentity = nil
                self.currentLyrics = nil
                self.lyricState = "disabled"
            } else {
                self.selectCurrent(force: true)
            }
        }.store(in: &observations)
        appearance.$preferences.removeDuplicates().map(\.colorMode).removeDuplicates().dropFirst().receive(on: RunLoop.main).sink { [weak self] _ in
            guard let self, let image = self.artwork else { return }
            self.processArtwork(image)
        }.store(in: &observations)
        playback.clock.$duration.removeDuplicates().dropFirst().receive(on: RunLoop.main).sink { [weak self] _ in
            self?.loadChorus()
        }.store(in: &observations)
        accounts.$snapshots.removeDuplicates().dropFirst().receive(on: RunLoop.main).sink { [weak self] snapshots in
            guard let self else { return }
            let changed = Set(MusicAccountPlatform.allCases.filter { self.lastAccountSnapshots[$0] != snapshots[$0] })
            self.lastAccountSnapshots = snapshots
            guard !changed.isEmpty else { return }
            if let lyrics = self.currentLyrics {
                guard let platform = self.lyricAccountPlatform(for: lyrics), changed.contains(platform) else { return }
            }
            self.selectCurrent(force: true, restoreOnly: false, preserveLyrics: true)
        }.store(in: &observations)
    }

    private func lyricAccountPlatform(for lyrics: MusicLyricsResult) -> MusicAccountPlatform? {
        let key = lyrics.sourceKey
        if key.hasPrefix("script:") { return nil }
        if let platform = track?.sources.first(where: { $0.sourceKey == key })?.platform {
            return MusicAccountPlatform(rawValue: platform)
        }
        if key.hasPrefix("[\""),
           let endQuote = key.dropFirst(2).firstIndex(of: "\"") {
            let start = key.index(key.startIndex, offsetBy: 2)
            return MusicAccountPlatform(rawValue: String(key[start..<endQuote]))
        }
        return nil
    }

    public func selectCurrent(force: Bool = false, restoreOnly: Bool = false) {
        selectCurrent(force: force, restoreOnly: restoreOnly, preserveLyrics: false)
    }

    private func selectCurrent(force: Bool, restoreOnly: Bool, preserveLyrics: Bool) {
        guard !closed else { return }
        let entry = queue.current
        guard force || occurrenceID != entry?.id else { return }
        let sameOccurrence = occurrenceID == entry?.id
        let keepLyrics = preserveLyrics && sameOccurrence
        occurrenceID = entry?.id
        currentReadIdentity?.revoke()
        currentRead = nil
        let readIdentity = MusicQueueAuthorization()
        currentReadIdentity = readIdentity
        artworkRead = nil
        chorusRead = nil
        chorus = nil
        if !keepLyrics { currentLyrics = nil }
        guard let entry else {
            track = nil
            artwork = nil
            artworkURL = nil
            currentLyrics = nil
            lyricState = "idle"
            projection.observe([])
            return
        }
        let cachedSong = queue.tracksByID[entry.songID]
        if var song = cachedSong {
            song.occurrenceID = entry.id
            track = song
            projection.observe([song.songID])
            appearance.selectSong(.init(songID: song.songID))
            appearance.nowPlayingArtwork.select(song)
            selectArtwork(song.coverURL)
        }
        let lyricsEnabled = queue.preferences.lyricsEnabled
        if !lyricsEnabled {
            currentLyrics = nil
            lyricState = "disabled"
        } else if !keepLyrics {
            lyricState = "loading"
        }
        if cachedSong != nil && !lyricsEnabled {
            currentReadIdentity = nil
            loadChorus()
            return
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
                if cachedSong == nil {
                    var song = try await self.services.songs.readSong(entry.songID)
                    guard !self.closed, !Task.isCancelled, self.currentReadIdentity === readIdentity,
                          self.accounts.snapshots == access, self.occurrenceID == entry.id else { return }
                    song.occurrenceID = entry.id
                    self.track = song
                    self.projection.observe([song.songID])
                    self.appearance.selectSong(.init(songID: song.songID))
                    self.appearance.nowPlayingArtwork.select(song)
                    self.selectArtwork(song.coverURL)
                }
                guard self.queue.preferences.lyricsEnabled else {
                    self.currentLyrics = nil
                    self.lyricState = "disabled"
                    return
                }
                let result: MusicLyricsResult?
                let candidate = self.playback.candidate
                if restoreOnly || candidate?.occurrenceId != entry.id || self.playback.nativeAttempt == nil {
                    result = try await self.services.presentationCache.lyrics(songID: entry.songID, authorization: readIdentity)
                } else {
                    result = try await self.services.lyrics.lyrics(songID: entry.songID, occurrenceID: entry.id, activeSourceKey: candidate!.resolvedSelection.sourceKey, consumer: readIdentity)
                }
                guard !Task.isCancelled, self.currentReadIdentity === readIdentity,
                      self.accounts.snapshots == access, self.occurrenceID == entry.id,
                      queue.preferences.lyricsEnabled, !self.closed else { return }
                self.lastError = nil
                self.currentLyrics = result
                self.lyricState = result?.state.rawValue ?? "none"
            } catch {
                guard !Task.isCancelled, self.currentReadIdentity === readIdentity,
                              self.accounts.snapshots == access, self.occurrenceID == entry.id,
                              queue.preferences.lyricsEnabled, !self.closed else { return }
                guard MusicServiceError.sanitized(error) != .cancelled else { return }
                self.lastError = MusicServiceError.notification(error)?.localizedDescription
                if !keepLyrics || self.currentLyrics == nil { self.lyricState = "none" }
            }
        }
        currentRead = task
        reads[id] = task
        loadChorus()
    }

    func lyricCandidates(query: String? = nil, access: MusicQueueAuthorization) async throws -> [MusicLyricsResult] {
        guard let entry = queue.current, entry.id == occurrenceID, queue.preferences.lyricsEnabled, !closed else { return [] }
        let candidate = playback.candidate
        let sourceKey = candidate?.occurrenceId == entry.id ? candidate?.resolvedSelection.sourceKey : nil
        return try await services.lyrics.candidates(songID: entry.songID, occurrenceID: entry.id,
                                                    activeSourceKey: sourceKey, query: query, access: access)
    }

    func persistLyricsSelection(_ result: MusicLyricsResult, access: MusicQueueAuthorization) async throws {
        guard queue.current?.id == result.occurrenceID, queue.current?.songID == result.songID,
              queue.preferences.lyricsEnabled, !closed else { throw MusicServiceError.lyricSessionChanged }
        try await services.lyrics.select(result, access: access)
        guard result.occurrenceID == occurrenceID, queue.current?.id == occurrenceID,
              queue.preferences.lyricsEnabled, !closed else { return }
        currentReadIdentity?.revoke()
        currentReadIdentity = nil
        currentRead = nil
        lastError = nil
        currentLyrics = result
        lyricState = "ready"
    }

    public func currentLyricText(at position: Double) -> String? {
        MusicLyricTimeline.activeIndex(lines: lyricLines, at: position).map { lyricLines[$0].text }
    }

    var currentLyricIndex: Int? {
        let lead = playback.phase == .playing ? 0.10 : 0
        return MusicLyricTimeline.activeIndex(lines: lyricLines, at: playback.clock.position, lead: lead)
    }

    var artworkImages: MusicArtworkImages { images }

    private func preloadArtwork() {
        guard !closed else { return }
        let entries = [queue.recordPreview(.previous), queue.current, queue.recordPreview(.next)].compactMap { $0 }
        let ids = Set(entries.map(\.songID))
        appearance.nowPlayingArtwork.retain(ids)
        requestedCovers.formIntersection(ids)
        adjacent = adjacent.filter { ids.contains($0.key) }
        for entry in entries {
            guard let song = queue.tracksByID[entry.songID] else { continue }
            let key = song.songID
            if let url = song.coverURL {
                requestedCovers.remove(key)
                guard entry.id != queue.current?.id, adjacent[key] != url else { continue }
                adjacent[key] = url
                let id = UUID()
                reads[id] = Task { [weak self] in
                    guard let self else { return }
                    defer { self.reads[id] = nil }
                    do {
                        let (image, data, _) = try await self.images.read(url)
                        let value = await Task.detached(priority: .utility) {
                            (data ?? image.jpegData(compressionQuality: 0.85),
                             image.cgImage.flatMap(MusicCoverPaletteSampler.rgba).flatMap(MusicSongPalette.fromPixels))
                        }.value
                        guard !self.closed, self.adjacent[key] == url else { return }
                        if let bytes = value.0 {
                            self.appearance.nowPlayingArtwork.prepare(bytes, identity: .init(songKey: key, artworkID: url.absoluteString))
                        }
                        if let color = value.1 { self.appearance.rememberCover(color, songKey: key) }
                    } catch {
                        DebugRuntime.logError(.musicPlayback, sub: "artwork", event: "preload.failed", error: error)
                        guard !self.closed, self.adjacent[key] == url, MusicServiceError.sanitized(error) != .cancelled else { return }
                        do {
                            _ = try await self.services.songs.failedArtwork(songID: key, url: url)
                        } catch {
                            DebugRuntime.logError(.musicPlayback, sub: "artwork", event: "selection.failed", error: error)
                        }
                    }
                }
            } else if requestedCovers.insert(key).inserted {
                let id = UUID()
                reads[id] = Task { [weak self] in
                    guard let self else { return }
                    defer { self.reads[id] = nil }
                    do {
                        _ = try await self.images.resolveCover(songID: key) {
                            !self.closed && [self.queue.current, self.queue.recordPreview(.previous), self.queue.recordPreview(.next)]
                                .contains { $0?.songID == key }
                        }
                    } catch is CancellationError {
                        return
                    } catch {
                        DebugRuntime.logError(.musicPlayback, sub: "artwork", event: "resolve.failed", error: error)
                    }
                }
            }
        }
    }

    private func selectArtwork(_ url: URL?) {
        if artworkURL != url || artworkSongID != track?.songID {
            artworkSongID = track?.songID
            artworkURL = url
            artwork = url.flatMap { images.cached($0) }
            artworkRead = nil
            if let artwork { processArtwork(artwork) }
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
                guard MusicServiceError.sanitized(error) != .cancelled else { return }
                self.lastError = MusicServiceError.notification(error)?.localizedDescription
                do {
                    let next = try await self.services.songs.failedArtwork(songID: song.songID, url: url)
                    self.artworkRead = nil
                    if let track = self.track { self.appearance.nowPlayingArtwork.select(track) }
                    self.selectArtwork(next)
                } catch { self.lastError = MusicServiceError.notification(error)?.localizedDescription }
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
                (image.jpegData(compressionQuality: 0.85), image.cgImage.flatMap(MusicCoverPaletteSampler.rgba).flatMap(MusicSongPalette.fromPixels))
            }.value
            guard let self else { return }
            defer { self.reads[id] = nil }
            guard !self.closed, self.track?.songID == song.songID, self.artwork === image else { return }
            if let data = value.0 { _ = self.appearance.nowPlayingArtwork.apply(data, identity: identity) }
            if let palette, self.appearance.accepts(palette), let found = value.1 { self.appearance.rememberCover(found, songKey: palette.songKey) }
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
            } catch { self.lastError = MusicServiceError.notification(error)?.localizedDescription }
        }
        chorusRead = task
        reads[id] = task
    }

    public func reloadPreferences() { selectCurrent(force: true) }
    public func clearMemoryCache() async { await services.presentationCache.clearMemory() }
    public func debugCacheStats() async -> DebugJSONValue { await services.presentationCache.memoryStats() }
    public func close() async {
        closed = true
        currentReadIdentity?.revoke()
        projection.close()
        observations = []
        for read in Array(reads.values) { await read.value }
    }
}
#endif
