// SPDX-License-Identifier: GPL-3.0-only
public enum MusicDirection: Sendable { case previous, next }

#if os(iOS)
import Combine
import Foundation
import MeowContracts
import MeowMusicNativeService
import MeowMusicPlatform

enum MusicHomePlaybackContext {
    @TaskLocal static var intent: UUID?
}

@MainActor
public final class MusicQueueController: ObservableObject {
    @Published public private(set) var tracksByID: [String: MusicSong] = [:]
    @Published public private(set) var queueState = MusicQueueState.default
    @Published public private(set) var preferences = MusicPlaybackPreferences()
    @Published public private(set) var playedSongs: [MusicPlayedSong] = []
    @Published public private(set) var playedPlaylists: [MusicPlayedPlaylist] = []
    @Published public private(set) var similarMode: MusicSimilarModeSnapshot?
    @Published public private(set) var queueRecommendations: MusicQueueRecommendationSnapshot?
    @Published public private(set) var fmPlayback: MusicFMPlaybackSnapshot?
    @Published public private(set) var isChangingQueue = false
    @Published public private(set) var lastError: String?
    @Published public private(set) var queueNotice: String?
    private let services: MusicNativeApplication
    private weak var playback: MusicPlaybackController?
    private weak var accounts: MusicAccountAccessStore?
    private var recommendationObservation: Task<Void, Never>?
    private var command: MusicQueueAuthorization?
    private var mutationTail: Task<Void, Never>?
    private var closed = false
    private struct MusicHomePlaybackIntent {
        let id: UUID
        let presentation: MusicMiniPlayerPresentation
        var targetOccurrenceID: String?
    }
    private var primaryPlayback: MusicHomePlaybackIntent?

    private lazy var songObserver = MusicSongProjectionObserver(songs: services.songs, apply: { [weak self] rows in
        guard let self, !self.closed else { return }
        var next = self.tracksByID
        var changed = false
        for (id, song) in rows where next[id] != nil {
            if next[id] != song { next[id] = song; changed = true }
        }
        if changed { self.tracksByID = next }
    }, failed: { [weak self] error in if MusicServiceError.sanitized(error) != .cancelled { self?.lastError = MusicServiceError.sanitized(error).localizedDescription } })

    private func syncTracks(for state: MusicQueueState) async throws {
        let ids = Set(state.entries.map(\.songID))
        songObserver.observe(ids)
        tracksByID = ids.isEmpty ? [:] : try await services.songs.readSongs(ids)
    }

    public init(services: MusicNativeApplication) {
        self.services = services
        if let cached = services.preferences.cachedPlaybackPreferences { preferences = cached }
    }

    func bind(playback: MusicPlaybackController, accounts: MusicAccountAccessStore) {
        self.playback = playback
        self.accounts = accounts
    }

    public var entries: [MusicQueueEntry] { queueState.entries }
    public var current: MusicQueueEntry? { entries.first { $0.id == queueState.currentID } }
    public var currentSong: MusicSong? {
        guard let current, var song = tracksByID[current.songID] else { return nil }
        song.occurrenceID = current.id
        return song
    }

    func song(for entry: MusicQueueEntry) -> MusicSong {
        var song = tracksByID[entry.songID] ?? MusicSong(songID: entry.songID)
        song.occurrenceID = entry.id
        return song
    }

    func recordPreview(_ direction: MusicDirection) -> MusicQueueEntry? {
        guard let id = previewID(direction) else { return nil }
        return entries.first { $0.id == id }
    }

    var currentDisplayIdentity: MusicQueueDisplayIdentity? {
        current.map {
            .init(songID: $0.songID, occurrenceID: $0.id, sourceType: $0.context.sourceType ?? "",
                  sourceID: $0.context.sourceId ?? "", hasContext: !$0.context.isEmpty)
        }
    }

    func rememberedFM() async throws -> MusicHomeAction {
        try await services.recommendations.rememberedFM()
    }
    public var isFMActive: Bool { fmPlayback != nil }
    public var activeHomeFM: MusicHomeAction? { fmPlayback?.action }
    public var isChangingSimilarMode: Bool { isChangingQueue && similarMode != nil }
    public var isChangingQueueRecommendations: Bool { isChangingQueue && queueRecommendations != nil }
    public var playbackSourceTitle: String {
        if isFMActive { return "私人漫游" }
        if let similarMode, similarMode.active { return similarMode.sourceTitle }
        if queueRecommendations?.active == true { return "推荐" }
        return queueState.source?.sourceTitle ?? "普通列表"
    }

    public func load() async throws {
        let next = try await services.queue.state()
        guard !closed else { return }
        try await syncTracks(for: next)
        queueState = next
        preferences = try await services.preferences.playbackPreferences()
        do { try await services.recommendations.restore() }
        catch { if MusicServiceError.sanitized(error) != .cancelled { lastError = MusicServiceError.sanitized(error).localizedDescription } }
        try await refreshRecommendations()
        try await loadHistory()
        guard recommendationObservation == nil else { return }
        let stream = await services.recommendations.changes()
        recommendationObservation = Task { [weak self] in
            for await _ in stream {
                guard let self, !Task.isCancelled, !self.closed else { return }
                do { try await self.refreshRecommendations() }
                catch { if MusicServiceError.sanitized(error) != .cancelled { self.lastError = MusicServiceError.sanitized(error).localizedDescription } }
            }
        }
    }

    public func refresh() async throws {
        let value = try await services.queue.state()
        guard !closed else { return }
        if value.revision >= queueState.revision {
            try await syncTracks(for: value)
            queueState = value
        }
        preferences = try await services.preferences.playbackPreferences()
    }

    public func refreshRecommendations() async throws {
        let similar = try await services.recommendations.similarModeSnapshot()
        let batch = try await services.recommendations.queueRecommendationSnapshot()
        let fm = await services.recommendations.fmPlaybackSnapshot()
        try await refresh()
        guard !closed else { return }
        similarMode = similar
        fmPlayback = fm
        queueRecommendations = fm == nil && similar?.active != true && batch?.currentEntryID == current?.id ? batch : nil
        if let failure = similar?.error ?? batch?.error ?? fm?.error, MusicServiceError.sanitized(failure) != .cancelled {
            lastError = failure.localizedDescription
        } else {
            lastError = nil
        }
    }

    public func dismissError(_ message: String) {
        if lastError == message { lastError = nil }
    }

    private func change(startPlayback: Bool, preservingRecommendations: Bool = false, automatic: Bool = false,
                        onCommitted: (@MainActor (MusicQueueState) async throws -> Void)? = nil,
                        _ operation: @escaping @MainActor (Int, MusicQueueAuthorization) async throws -> MusicQueueState) async throws {
        guard !closed else { throw MusicServiceError.closed }
        let access = accounts?.snapshots
        if MusicHomePlaybackContext.intent != primaryPlayback?.id { cancelHomePlayback() }
        let permission = MusicQueueAuthorization()
        command?.revoke()
        command = permission
        isChangingQueue = true
        if startPlayback { playback?.cancelPendingSourceSelection() }
        defer {
            permission.revoke()
            if command === permission {
                command = nil
                isChangingQueue = false
            }
        }
        let prior = mutationTail
        let mutation = Task<(MusicQueueState, MusicQueueState), Error> { @MainActor in
            await prior?.value
            try permission.check()
            let before = try await services.queue.state()
            try permission.check()
            let value = try await operation(before.revision, permission)
            return (before, value)
        }
        mutationTail = Task { @MainActor in _ = try? await mutation.value }
        let (before, value) = try await mutation.value
        try permission.check()
        guard accounts?.snapshots == access, !closed else { throw MusicServiceError.staleAccess }
        let changedSelection = before.currentID != value.currentID
        var replaysEnded = false
        if startPlayback, automatic, !changedSelection, let currentID = value.currentID {
            replaysEnded = (await playback?.replayEndedOccurrence(currentID)) ?? false
        }
        if !replaysEnded, startPlayback || changedSelection {
            let transition = automatic && playback?.phase == .ended
            playback?.retireSelection(reason: transition ? .playend : .ui, preservingTransition: transition)
        }
        try await syncTracks(for: value)
        queueState = value
        bindPendingPlaybackToCurrent()
        isChangingQueue = false
        try await onCommitted?(value)
        queueNotice = nil
        if !preservingRecommendations {
            await services.recommendations.retire()
            similarMode = nil
            queueRecommendations = nil
            fmPlayback = nil
        }
        if startPlayback, permission.isActive, !replaysEnded { playback?.beginPrepareCurrent(automatic: automatic) }
        lastError = nil
    }

    public func play(_ song: MusicSong) async throws { try await play([song], index: 0) }

    public func play(_ songs: [MusicSong], index: Int) async throws {
        try await change(startPlayback: true) { revision, intent in
            try await self.services.queue.replace(songs: songs, startIndex: index, expectedRevision: revision, intent: intent)
        }
    }

    public func play(_ collection: MusicCollection, index: Int) async throws {
        let songs = try await services.collections.tracks(in: collection)
        try await change(startPlayback: true) { revision, intent in
            try await self.services.queue.replaceCollection(collection, songs: songs, startIndex: index,
                expectedRevision: revision, intent: intent)
        }
    }

    public func playDisplayed(_ songs: [MusicSong], index: Int, title: String) async throws {
        try await change(startPlayback: true) { revision, intent in
            try await self.services.queue.replaceDisplayedQueue(songs, title: title, startIndex: index,
                expectedRevision: revision, intent: intent)
        }
    }

    public func playSearchBatch(_ songs: [MusicSong], query: String, index: Int) async throws {
        try await change(startPlayback: true) { revision, intent in
            try await self.services.queue.replaceSearchBatch(songs, query: query, startIndex: index,
                expectedRevision: revision, intent: intent)
        }
    }

    public func playRemoteSongs(_ songs: [MusicSong], title: String,
                                reference: MusicNetworkPlaylistReference?, index: Int,
                                sourceType: String = "playlist", dailyBranch: String? = nil) async throws {
        try await change(startPlayback: true) { revision, intent in
            try await self.services.queue.replaceRemoteSongs(songs, title: title, reference: reference,
                startIndex: index, sourceType: sourceType, dailyBranch: dailyBranch, expectedRevision: revision, intent: intent)
        }
    }

    public func selectOccurrence(_ id: String) async throws {
        try await change(startPlayback: true, preservingRecommendations: true) { revision, _ in
            let previous = try await self.services.queue.state()
            let state = try await self.services.queue.selectEntry(id, expectedRevision: revision)
            if previous.currentID == id { return try await self.services.queue.resetDurablePosition(for: id) }
            return state
        }
    }

    public func append(_ songs: [MusicSong]) async throws {
        try await change(startPlayback: false, preservingRecommendations: true) { revision, intent in
            try await self.services.queue.append(songs: songs, priority: false,
                expectedRevision: revision, intent: intent)
        }
    }

    public func insertNext(_ songs: [MusicSong]) async throws {
        try await change(startPlayback: false, preservingRecommendations: true) { revision, intent in
            try await self.services.queue.append(songs: songs, priority: true, expectedRevision: revision, intent: intent)
        }
    }

    public func removeOccurrences(_ ids: Set<String>, expectedRevision: Int) async throws {
        try await change(startPlayback: false, preservingRecommendations: true) { revision, _ in
            guard revision == expectedRevision else { throw MusicServiceError.revisionConflict }
            return try await self.services.queue.removeEntries(ids, expectedRevision: revision)
        }
    }

    public func reorder(_ ids: [String], expectedRevision: Int) async throws {
        try await change(startPlayback: false, preservingRecommendations: true) { revision, _ in
            guard revision == expectedRevision else { throw MusicServiceError.revisionConflict }
            return try await self.services.queue.reorderEntries(ids, expectedRevision: revision)
        }
    }

    public func prioritize(_ ids: [String], expectedRevision: Int) async throws {
        try await change(startPlayback: false, preservingRecommendations: true) { revision, _ in
            guard revision == expectedRevision else { throw MusicServiceError.revisionConflict }
            return try await self.services.queue.prioritizeEntries(ids, expectedRevision: revision)
        }
    }

    public func clearQueue() async throws {
        try await change(startPlayback: false) { revision, _ in
            var value = try await self.services.queue.state()
            value.entries = []
            value.currentID = nil
            value.priority = []
            value.history = []
            value.failed = []
            value.similar = nil
            value.source = nil
            return try await self.services.queue.updateState(value, expectedRevision: revision)
        }
    }

    public func setMode(_ mode: MusicPlaybackMode) async throws {
        let latest = try await services.preferences.playbackPreferences()
        preferences = latest
        let ids = [fmPlayback.flatMap { $0.continueEnabled ? $0.id : nil },
                       similarMode.flatMap { $0.active && $0.continueEnabled ? $0.id : nil },
                       queueRecommendations.flatMap { $0.active && $0.continueEnabled ? $0.id : nil }]
            for id in ids.compactMap({ $0 }) { try await services.recommendations.setContinue(false, sessionID: id) }
        if latest.mode != mode {
            preferences = try await services.preferences.updatePlaybackPreferences(.init(ifRevision: latest.revision, mode: mode))
        }
        try await refreshRecommendations()
    }

    public var canExtendRecommendationTail: Bool {
        guard preferences.mode == .loop else { return false }
        if let fmPlayback, fmPlayback.continueEnabled, !fmPlayback.exhausted { return true }
        if let similarMode, similarMode.active, similarMode.continueEnabled, !similarMode.exhausted { return true }
        if let queueRecommendations, queueRecommendations.active, queueRecommendations.continueEnabled, !queueRecommendations.exhausted { return true }
        return false
    }

    private func isAtRecommendationTail(_ state: MusicQueueState) -> Bool {
        guard canExtendRecommendationTail else { return false }
        let eligible = state.entries.filter { !state.failed.contains($0.id) }
        if eligible.isEmpty { return true }
        guard state.priority.first(where: { id in eligible.contains { $0.id == id } }) == nil else { return false }
        return eligible.last?.id == state.currentID || state.entries.last?.id == state.currentID
    }

    /// Active FM / similar-mode / queue-recommendation continuation, independent of the
    /// ordinary playback mode.
    public var isRecommendationActive: Bool {
        if isFMActive { return true }
        if similarMode?.active == true { return true }
        if queueRecommendations?.active == true { return true }
        return false
    }

    public func previewID(_ direction: MusicDirection) -> String? {
        Self.nextEntry(in: queueState, mode: preferences.mode, direction: direction, automatic: false, random: { $0.first?.id })
    }

    public func advance(_ direction: MusicDirection, automatic: Bool = false,
                        onSelection: (@MainActor (MusicQueueEntry) -> Void)? = nil) async throws {
        if direction == .next, isAtRecommendationTail(queueState) {
            let expectedRevision = queueState.revision
            let expectedCurrentID = queueState.currentID
            let outcome = try await services.recommendations.consumeBufferedCandidates(expectedRevision: expectedRevision)
            if !outcome.consumed { await services.recommendations.prefetchTail() }
            try await refreshRecommendations()
            guard queueState.revision == outcome.revision,
                  queueState.currentID == expectedCurrentID else { throw MusicServiceError.staleRevision }
        }
        let selectionRevision = queueState.revision
        let selectionCurrentID = queueState.currentID
        let selected = Self.nextEntry(in: queueState, mode: preferences.mode, direction: direction, automatic: automatic, random: { $0.randomElement()?.id })
        guard let selected else { throw MusicServiceError.notFound }
        try await change(startPlayback: true, preservingRecommendations: true, automatic: automatic,
                         onCommitted: { value in
            if automatic, self.playback?.phase == .ended {
                self.playback?.clearEndedAttemptForQueueAdvance()
            }
            if let entry = value.entries.first(where: { $0.id == selected }) { onSelection?(entry) }
        }) { revision, _ in
            var value = try await self.services.queue.state()
            guard revision == selectionRevision, value.revision == selectionRevision,
                  value.currentID == selectionCurrentID else { throw MusicServiceError.staleRevision }
            let previous = value.currentID
            if direction == .previous, self.preferences.mode == .shuffle {
                while let last = value.history.popLast() {
                    if last == selected { break }
                }
            } else if let old = previous, old != selected { value.history.append(old) }
            value.currentID = selected
            value.priority.removeAll { $0 == selected }
            let state = try await self.services.queue.updateState(value, expectedRevision: revision)
            if previous == selected { return try await self.services.queue.resetDurablePosition(for: selected) }
            return state
        }
    }

    /// Advances past tracks whose playback is restricted (`previewOnly` /
    /// `permissionDenied`). Priority entries are consumed first, recommendation
    /// continuation pulls fresh tracks when the queue has no eligible entry left,
    /// and `.single` repeat always steps forward instead of replaying the restricted
    /// item. Returns `nil` once no eligible entry remains (circuit breaker).
    @discardableResult
    public func advanceSkippingRestricted(excluding restrictedIDs: Set<String>,
                                          onSelection: (@MainActor (MusicQueueEntry) -> Void)? = nil) async throws -> MusicQueueEntry? {
        guard !closed else { throw MusicServiceError.closed }
        for _ in 0..<6 {
            try Task.checkCancellation()
            let revision = queueState.revision
            let currentID = queueState.currentID
            if let selected = Self.nextEntry(in: queueState, mode: preferences.mode, direction: .next,
                                             automatic: false, restricted: restrictedIDs,
                                             random: { $0.randomElement()?.id }) {
                try await change(startPlayback: true, preservingRecommendations: true, automatic: true, onCommitted: { value in
                    if self.playback?.phase == .ended { self.playback?.clearEndedAttemptForQueueAdvance() }
                    if let entry = value.entries.first(where: { $0.id == selected }) { onSelection?(entry) }
                }) { expectedRevision, _ in
                    var value = try await self.services.queue.state()
                    guard expectedRevision == revision, value.revision == revision,
                          value.currentID == currentID else { throw MusicServiceError.staleRevision }
                    if let old = value.currentID, old != selected { value.history.append(old) }
                    value.currentID = selected
                    value.priority.removeAll { $0 == selected }
                    return try await self.services.queue.updateState(value, expectedRevision: expectedRevision)
                }
                return queueState.entries.first { $0.id == selected }
            }
            guard isRecommendationActive, canExtendRecommendationTail else { return nil }
            let expectedCurrentID = queueState.currentID
            let outcome = try await services.recommendations.consumeBufferedCandidates(expectedRevision: revision)
            try await refreshRecommendations()
            guard queueState.revision == outcome.revision,
                  queueState.currentID == expectedCurrentID else { throw MusicServiceError.staleRevision }
            guard outcome.consumed else { return nil }
        }
        return nil
    }

    private static func nextEntry(in state: MusicQueueState, mode: MusicPlaybackMode, direction: MusicDirection, automatic: Bool,
                                  restricted: Set<String> = [],
                                  random: ([MusicQueueEntry]) -> String?) -> String? {
        // `.single` repeat and a single-song list always replay the same occurrence,
        // before failed-entry filtering could hide it.
        if automatic, restricted.isEmpty, let current = state.currentID {
            if mode == .single, state.priority.isEmpty, state.entries.contains(where: { $0.id == current }) { return current }
            if mode == .loop, state.entries.count == 1, state.entries[0].id == current { return current }
        }
        // Manual navigation (Next/Previous, swipe deck, adjacent previews) walks every
        // entry in the queue; automatic advancement and the restricted-skip chain leave
        // out entries already marked failed.
        let excludesFailed = automatic || !restricted.isEmpty
        let eligible = state.entries.filter { !restricted.contains($0.id) && (!excludesFailed || !state.failed.contains($0.id)) }
        guard !eligible.isEmpty else { return nil }
        if direction == .next, let priority = state.priority.first(where: { id in eligible.contains { $0.id == id } }) { return priority }
        guard let index = eligible.firstIndex(where: { $0.id == state.currentID }) else {
            guard let currentIndex = state.entries.firstIndex(where: { $0.id == state.currentID }) else { return eligible.first?.id }
            for offset in 1...state.entries.count {
                let candidateIndex = (currentIndex + (direction == .next ? offset : state.entries.count - offset)) % state.entries.count
                let candidate = state.entries[candidateIndex]
                if eligible.contains(where: { $0.id == candidate.id }) { return candidate.id }
            }
            return nil
        }
        if mode == .shuffle, direction == .next { return random(eligible.filter { $0.id != state.currentID }) ?? eligible[index].id }
        if mode == .shuffle, direction == .previous {
            return state.history.reversed().first { id in id != state.currentID && eligible.contains(where: { $0.id == id }) }
                ?? eligible[(index + eligible.count - 1) % eligible.count].id
        }
        return eligible[(index + (direction == .next ? 1 : eligible.count - 1)) % eligible.count].id
    }

    public func loadHistory() async throws {
        let songs = try await services.history.playedSongs()
        let playlists = try await services.history.playedPlaylists()
        guard !closed else { return }
        playedSongs = songs
        playedPlaylists = playlists
    }

    public func historyDetail(id: String) async throws -> MusicHistoryDetail {
        try await services.history.historyDetail(id: id)
    }

    public func restoreHistory(id: String, startIndex: Int? = nil, startPlayback: Bool = false) async throws {
        try await change(startPlayback: startPlayback) { revision, _ in
            try await self.services.history.restoreHistory(id: id, startIndex: startIndex, expectedRevision: revision)
        }
    }

    public func removeHistory(id: String) async throws {
        try await services.history.removeHistory(id: id)
        try await loadHistory()
    }

    public func clearHistory(_ category: MusicHistoryCategory) async throws {
        try await playback?.flushPlaybackFacts()
        try await services.history.clearHistory(category)
        try await loadHistory()
    }

    private func recommendation(_ operation: @escaping @MainActor () async throws -> MusicSimilarModeResult) async throws {
        guard !isChangingQueue else { throw MusicServiceError.busy }
        if MusicHomePlaybackContext.intent != primaryPlayback?.id { cancelHomePlayback() }
        let permission = MusicQueueAuthorization()
        command = permission
        isChangingQueue = true
        defer {
            permission.revoke()
            if command === permission {
                command = nil
                isChangingQueue = false
            }
        }
        let result = try await operation()
        try permission.check()
        switch result.action {
        case .playCurrent, .restoreOnly: playback?.retireSelection(reason: .ui)
        case .keepCurrent, .togglePlayback: break
        }
        try await syncTracks(for: result.state)
        queueState = result.state
        bindPendingPlaybackToCurrent()
        if command === permission { isChangingQueue = false }
        try await refreshRecommendations()
        switch result.action {
        case .playCurrent: playback?.beginPrepareCurrent(automatic: false)
        case .togglePlayback: try await playback?.togglePlayback()
        case .keepCurrent, .restoreOnly: break
        }
    }

    public func playHomeAction(_ requested: MusicHomeAction, title: String, forceReload: Bool = false) async throws {
        var action = requested
        if !forceReload, case .fm(.default, "", nil) = requested { action = try await services.recommendations.rememberedFM() }
        switch action {
        case .daily(let branch):
            let songs = try await services.catalog.actionTracks(action)
            try await playRemoteSongs(songs, title: title, reference: MusicNetworkPlaylistReference(platform: .netease, remoteID: branch == .style ? "daily:style" : "daily"), index: 0, sourceType: "daily", dailyBranch: branch.rawValue)
        case .songCollection(let ids):
            let songs = try await services.catalog.actionTracks(action)
            try await playRemoteSongs(songs, title: title, reference: MusicNetworkPlaylistReference(platform: .netease, remoteID: MusicPlaybackMatch.songCollectionSourceID(ids: ids)), index: 0, sourceType: "song-collection")
        case .heartbeat: try await startSimilarMode(.heartbeat)
        case .heartbeatSong(let id): try await startSimilarMode(.heartbeatSong(songID: id))
        case .similar(let ids, let name): try await startSimilarMode(.songRoaming(sourceIDs: ids, sourceName: name))
        case .similarArtist(let ids, let name): try await startSimilarMode(.artistRoaming(sourceIDs: ids, sourceName: name))
        default:
            if action.isPersonalFM {
                if !forceReload, fmPlayback?.action == action {
                    try await playback?.togglePlayback()
                    return
                }
                try await change(startPlayback: true, preservingRecommendations: true, onCommitted: { _ in
                    try await self.refreshRecommendations()
                }) { _, intent in
                    try await self.services.recommendations.startFM(action, intent: intent)
                }
                try await refreshRecommendations()
            } else {
                let songs = try await services.catalog.actionTracks(action)
                try await playDisplayed(songs, index: 0, title: title)
            }
        }
    }

    public func startSimilarMode(_ start: MusicSimilarModeStart) async throws {
        try await recommendation { try await self.services.recommendations.startSimilarMode(start) }
    }
    public func enterSimilarMode() async throws {
        let expectedRevision = queueState.revision
        try await recommendation { try await self.services.recommendations.enterSimilarMode(expectedRevision: expectedRevision) }
    }
    public func exitSimilarMode() async throws {
        try await recommendation { try await self.services.recommendations.exitSimilarMode() }
    }
    public func playSimilarCandidate(snapshotID: UUID, candidateID: String) async throws {
        try await recommendation { try await self.services.recommendations.playSimilarCandidate(snapshotID: snapshotID, candidateID: candidateID) }
    }
    public func playQueueRecommendation(snapshotID: UUID, candidateID: String) async throws {
        try await recommendation { try await self.services.recommendations.playQueueRecommendation(snapshotID: snapshotID, candidateID: candidateID) }
    }
    public func previewQueueRecommendations() async throws {
        queueRecommendations = try await services.recommendations.previewQueueRecommendations()
    }
    public func previewSimilarMode() async throws {
        similarMode = try await services.recommendations.previewSimilarMode()
    }
    public func setContinue(_ enabled: Bool, sessionID: UUID) async throws {
        try await services.recommendations.setContinue(enabled, sessionID: sessionID)
        try await refreshRecommendations()
    }
    public func retryRecommendations(sessionID: UUID) async throws {
        try await services.recommendations.retry(sessionID: sessionID)
        try await refreshRecommendations()
    }

    public var canEnterSimilarMode: Bool {
        guard canEnterSongRecommendations, let current else { return false }
        return current.context.collectionId == "favorites" || current.context.sourceId == "favorites"
    }
    public var canEnterSongRecommendations: Bool {
        guard let current, !isFMActive, similarMode?.active != true else { return false }
        return tracksByID[current.songID]?.sources.contains { $0.platform == "wy" && !$0.nativeID.isEmpty } == true
    }
    public func startSongRecommendations(occurrenceID: String, expectedRevision: Int) async throws {
        try await startSimilarMode(.recommendations(occurrenceID: occurrenceID, expectedRevision: expectedRevision))
    }
    public func startCurrentHeartbeat(occurrenceID: String, expectedRevision: Int) async throws {
        try await startSimilarMode(.currentHeartbeat(occurrenceID: occurrenceID, expectedRevision: expectedRevision))
    }

    public func performPrimaryPlayback(presentation: MusicMiniPlayerPresentation,
                                       operation: @escaping @MainActor () async throws -> Void) async throws {
        cancelHomePlayback()
        let intent = presentation.beginHomePlayback()
        primaryPlayback = MusicHomePlaybackIntent(id: intent, presentation: presentation)
        do {
            // Task-local scope identifies the originating queue commit only. The
            // receipt stays bound to its occurrence after this operation returns.
            try await MusicHomePlaybackContext.$intent.withValue(intent) { try await operation() }
            if primaryPlayback?.id == intent, primaryPlayback?.targetOccurrenceID == nil {
                cancelHomePlayback()
            }
        } catch {
            presentation.cancelHomePlayback(intent)
            if primaryPlayback?.id == intent { primaryPlayback = nil }
            throw error
        }
    }

    func bindPendingPlaybackToCurrent() {
        guard let intent = MusicHomePlaybackContext.intent, primaryPlayback?.id == intent else { return }
        primaryPlayback?.targetOccurrenceID = current?.id
    }
    func beganPlayback(_ identity: MusicMiniPlayerPlaybackIdentity) {
        guard let pending = primaryPlayback, pending.targetOccurrenceID == identity.occurrenceID else { return }
        _ = pending.presentation.finishHomePlayback(pending.id, playback: identity)
        primaryPlayback = nil
    }
    func cancelHomePlayback() {
        if let pending = primaryPlayback { pending.presentation.cancelHomePlayback(pending.id) }
        primaryPlayback = nil
    }
    func cancelPendingPlayback() {
        command?.revoke()
        cancelHomePlayback()
    }
    func accountChanged(_ change: MusicAccountChange) async {
        cancelPendingPlayback()
        if change.current.platform == .netease {
            similarMode = nil
            queueRecommendations = nil
            fmPlayback = nil
        }
        do { try await refresh() }
        catch { if MusicServiceError.sanitized(error) != .cancelled { lastError = MusicServiceError.sanitized(error).localizedDescription } }
    }
    func close() {
        closed = true
        songObserver.close()
        tracksByID = [:]
        cancelPendingPlayback()
        recommendationObservation?.cancel()
        recommendationObservation = nil
    }
}
#endif
