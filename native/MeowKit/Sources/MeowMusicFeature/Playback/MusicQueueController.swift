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
    private var preferencesObservation: Task<Void, Never>?
    private var exclusionsObservation: Task<Void, Never>?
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
        guard !ids.isEmpty else {
            if !tracksByID.isEmpty { tracksByID = [:] }
            return
        }
        let missing = ids.subtracting(tracksByID.keys)
        let fetched = missing.isEmpty ? [:] : try await services.songs.readSongs(missing)
        var next = tracksByID.filter { ids.contains($0.key) }
        for (id, song) in fetched {
            next[id] = song
        }
        if next != tracksByID {
            tracksByID = next
        }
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
        guard !closed else { return }
        if recommendationObservation == nil {
            let stream = await services.recommendations.changes()
            guard !closed else { return }
            recommendationObservation = Task { [weak self] in
                for await _ in stream {
                    guard let self, !Task.isCancelled, !self.closed else { return }
                    do { try await self.refreshRecommendations() }
                    catch { if MusicServiceError.sanitized(error) != .cancelled { self.lastError = MusicServiceError.sanitized(error).localizedDescription } }
                }
            }
        }
        if preferencesObservation == nil {
            let stream = services.preferences.changes()
            preferencesObservation = Task { [weak self] in
                for await _ in stream {
                    guard let self, !Task.isCancelled, !self.closed else { return }
                    await self.refreshPlaybackPreferences()
                }
            }
        }
        if exclusionsObservation == nil {
            let stream = services.exclusions.changes()
            exclusionsObservation = Task { [weak self] in
                for await _ in stream {
                    guard let self, !Task.isCancelled, !self.closed else { return }
                    await self.refreshPlaybackPreferences()
                }
            }
        }
    }

    private func refreshPlaybackPreferences() async {
        do {
            let next = try await services.preferences.playbackPreferences()
            guard !Task.isCancelled, !closed else { return }
            if next.revision >= preferences.revision, next != preferences {
                preferences = next
            }
        } catch {
            if !Task.isCancelled, !closed, MusicServiceError.sanitized(error) != .cancelled {
                lastError = MusicServiceError.sanitized(error).localizedDescription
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

    public enum AutomaticAdvanceOutcome: Sendable {
        case advanced(MusicQueueEntry?)
        case skipped
        case noNext
    }

    private struct QueueMutationResult: Sendable {
        let state: MusicQueueState
        let shouldPrefetchTail: Bool
        let consumedRecommendations: Bool
        init(_ state: MusicQueueState, shouldPrefetchTail: Bool = false, consumedRecommendations: Bool = false) {
            self.state = state
            self.shouldPrefetchTail = shouldPrefetchTail
            self.consumedRecommendations = consumedRecommendations
        }
    }

    private enum AutomaticSelectionResult: Sendable {
        case select(latest: MusicQueueState, targetID: String, shouldPrefetchTail: Bool, consumedRecommendations: Bool)
        case skipped
        case noNext
    }

    private func change(startPlayback: Bool, preservingRecommendations: Bool = false, automatic: Bool = false,
                        onCommitted: (@MainActor (MusicQueueState) async throws -> Void)? = nil,
                        _ operation: @escaping @MainActor (Int, MusicQueueAuthorization) async throws -> MusicQueueState) async throws {
        _ = try await performChange(startPlayback: startPlayback,
                                    preservingRecommendations: preservingRecommendations,
                                    automatic: automatic,
                                    onCommitted: onCommitted) { revision, permission in
            QueueMutationResult(try await operation(revision, permission))
        }
    }

    private func performChange(startPlayback: Bool, preservingRecommendations: Bool = false, automatic: Bool = false,
                               onCommitted: (@MainActor (MusicQueueState) async throws -> Void)? = nil,
                               _ operation: @escaping @MainActor (Int, MusicQueueAuthorization) async throws -> QueueMutationResult) async throws -> QueueMutationResult {
        guard !closed else { throw MusicServiceError.closed }
        let access = accounts?.snapshots
        if MusicHomePlaybackContext.intent != primaryPlayback?.id { cancelHomePlayback() }
        let permission = MusicQueueAuthorization()
        command?.revoke()
        command = permission
        isChangingQueue = true
        if startPlayback { playback?.cancelPendingSourceSelection() }
        let prior = mutationTail
        let work = Task<QueueMutationResult, Error> { @MainActor in
            defer {
                permission.revoke()
                if self.command === permission {
                    self.command = nil
                    self.isChangingQueue = false
                }
            }
            await prior?.value
            try permission.check()
            let before = try await self.services.queue.state()
            try permission.check()
            let result = try await operation(before.revision, permission)
            let value = result.state
            try permission.check()
            guard self.accounts?.snapshots == access, !self.closed else { throw MusicServiceError.staleAccess }
            let changedSelection = before.currentID != value.currentID
            var replaysEnded = false
            if startPlayback, automatic, !changedSelection, let currentID = value.currentID {
                replaysEnded = (await self.playback?.replayEndedOccurrence(currentID)) ?? false
            }
            if !replaysEnded, startPlayback || changedSelection {
                let transition = automatic && self.playback?.phase == .ended
                self.playback?.retireSelection(reason: transition ? .playend : .ui, preservingTransition: transition)
            }
            try await self.syncTracks(for: value)
            self.queueState = value
            self.bindPendingPlaybackToCurrent()
            self.isChangingQueue = false
            try await onCommitted?(value)
            self.queueNotice = nil
            if !preservingRecommendations {
                await self.services.recommendations.retire()
                self.similarMode = nil
                self.queueRecommendations = nil
                self.fmPlayback = nil
            }
            if startPlayback, permission.isActive, !replaysEnded {
                self.playback?.beginPrepareCurrent(automatic: automatic)
            }
            self.lastError = nil
            return result
        }
        mutationTail = Task { @MainActor in _ = try? await work.value }
        return try await work.value
    }

    private func changeAutomatic(expectedOccurrenceID: String,
                                 preservingRecommendations: Bool = true,
                                 allowReplayEnded: Bool,
                                 onSelection: (@MainActor (MusicQueueEntry) -> Void)? = nil,
                                 operation: @escaping @MainActor (MusicQueueState, [MusicAccountPlatform: MusicAccountSnapshot]?) async throws -> AutomaticSelectionResult) async throws -> AutomaticAdvanceOutcome {
        guard !closed else { throw MusicServiceError.closed }
        let access = accounts?.snapshots
        let prior = mutationTail
        let work = Task<(outcome: AutomaticAdvanceOutcome, shouldPrefetchTail: Bool, consumedRecommendations: Bool), Error> { @MainActor in
            await prior?.value
            guard !self.closed, self.accounts?.snapshots == access, self.command == nil else {
                return (.skipped, false, false)
            }
            let before = try await self.services.queue.state()
            guard !self.closed, self.accounts?.snapshots == access, self.command == nil,
                  before.currentID == expectedOccurrenceID else {
                return (.skipped, false, false)
            }
            let resolution = try await operation(before, access)
            guard case .select(let latest, let selected, let shouldPrefetchTail, let consumedRecommendations) = resolution else {
                if case .noNext = resolution { return (.noNext, false, false) }
                return (.skipped, false, false)
            }
            guard !self.closed, self.accounts?.snapshots == access, self.command == nil,
                  latest.currentID == expectedOccurrenceID else {
                return (.skipped, false, false)
            }
            if MusicHomePlaybackContext.intent != self.primaryPlayback?.id { self.cancelHomePlayback() }
            let permission = MusicQueueAuthorization()
            self.command = permission
            self.isChangingQueue = true
            defer {
                permission.revoke()
                if self.command === permission {
                    self.command = nil
                    self.isChangingQueue = false
                }
            }
            let value = try await self.services.queue.advanceSelection(
                to: selected, poppedHistoryCount: 0, appendingHistory: true, expectedRevision: latest.revision
            )
            guard permission.isActive else { return (.skipped, false, false) }
            guard self.accounts?.snapshots == access, !self.closed else { throw MusicServiceError.staleAccess }
            let changedSelection = latest.currentID != value.currentID
            var replaysEnded = false
            if allowReplayEnded, !changedSelection, let currentID = value.currentID {
                replaysEnded = (await self.playback?.replayEndedOccurrence(currentID)) ?? false
                guard permission.isActive else { return (.skipped, false, false) }
            }
            if !replaysEnded {
                let reason: MusicPlaybackFeedbackReport.Reason = self.playback?.phase == .ended ? .playend : .ui
                self.playback?.retireSelection(reason: reason, preservingTransition: true)
            }
            try await self.syncTracks(for: value)
            self.queueState = value
            self.bindPendingPlaybackToCurrent()
            self.isChangingQueue = false
            let selectedEntry = value.entries.first(where: { $0.id == selected })
            if let selectedEntry { onSelection?(selectedEntry) }
            self.queueNotice = nil
            if !preservingRecommendations {
                await self.services.recommendations.retire()
                self.similarMode = nil
                self.queueRecommendations = nil
                self.fmPlayback = nil
            }
            if permission.isActive, !replaysEnded {
                self.playback?.beginPrepareCurrent(automatic: true)
            }
            self.lastError = nil
            return (.advanced(selectedEntry), permission.isActive && shouldPrefetchTail, permission.isActive && consumedRecommendations)
        }
        mutationTail = Task { @MainActor in _ = try? await work.value }
        let result = try await work.value
        if result.shouldPrefetchTail {
            await services.recommendations.prefetchTail()
        }
        if result.shouldPrefetchTail || result.consumedRecommendations {
            do { try await refreshRecommendations() }
            catch {
                if MusicServiceError.sanitized(error) != .cancelled {
                    lastError = MusicServiceError.sanitized(error).localizedDescription
                }
            }
        }
        return result.outcome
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
            let state = try await self.services.queue.selectEntry(id, expectedRevision: revision)
            return state
        }
    }

    public func setLyricTracks(_ change: MusicSettingsChange) async throws {
        preferences = try await services.preferences.updatePlaybackPreferences(change)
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
        let result = try await performChange(startPlayback: true, preservingRecommendations: true, automatic: automatic,
                                             onCommitted: { value in
            if let id = value.currentID, let entry = value.entries.first(where: { $0.id == id }) {
                onSelection?(entry)
            }
        }) { _, permission in
            var latest = try await self.services.queue.state()
            try permission.check()
            var shouldPrefetchTail = false
            var consumedRecommendations = false
            if direction == .next, self.isAtRecommendationTail(latest) {
                let outcome = try await self.services.recommendations.consumeBufferedCandidates(expectedRevision: latest.revision)
                consumedRecommendations = outcome.consumed
                shouldPrefetchTail = !outcome.consumed
                try permission.check()
                latest = try await self.services.queue.state()
                try permission.check()
            }
            guard let selected = Self.nextEntry(in: latest, mode: self.preferences.mode, direction: direction,
                                                automatic: automatic, random: { $0.randomElement()?.id }) else {
                throw MusicServiceError.notFound
            }
            var poppedHistoryCount = 0
            let appendingHistory: Bool
            if direction == .previous, self.preferences.mode == .shuffle {
                var remainingHistory = latest.history
                while let last = remainingHistory.popLast() {
                    poppedHistoryCount += 1
                    if last == selected { break }
                }
                appendingHistory = false
            } else {
                appendingHistory = true
            }
            let state = try await self.services.queue.advanceSelection(
                to: selected,
                poppedHistoryCount: poppedHistoryCount,
                appendingHistory: appendingHistory,
                expectedRevision: latest.revision
            )
            return QueueMutationResult(state, shouldPrefetchTail: shouldPrefetchTail,
                                       consumedRecommendations: consumedRecommendations)
        }
        if result.shouldPrefetchTail {
            await services.recommendations.prefetchTail()
        }
        if result.shouldPrefetchTail || result.consumedRecommendations {
            do { try await refreshRecommendations() }
            catch {
                if MusicServiceError.sanitized(error) != .cancelled {
                    lastError = MusicServiceError.sanitized(error).localizedDescription
                }
            }
        }
    }

    @discardableResult
    public func advanceAutomatic(fromOccurrenceID expectedOccurrenceID: String,
                                 onSelection: (@MainActor (MusicQueueEntry) -> Void)? = nil) async throws -> AutomaticAdvanceOutcome {
        try await changeAutomatic(expectedOccurrenceID: expectedOccurrenceID,
                                  preservingRecommendations: true,
                                  allowReplayEnded: true,
                                  onSelection: onSelection) { before, access in
            var latest = before
            var shouldPrefetchTail = false
            var consumedRecommendations = false
            if self.isAtRecommendationTail(latest) {
                let outcome = try await self.services.recommendations.consumeBufferedCandidates(expectedRevision: latest.revision)
                consumedRecommendations = outcome.consumed
                shouldPrefetchTail = !outcome.consumed
                latest = try await self.services.queue.state()
                guard !self.closed, self.accounts?.snapshots == access, self.command == nil,
                      latest.currentID == expectedOccurrenceID else {
                    return .skipped
                }
            }
            guard let selected = Self.nextEntry(in: latest, mode: self.preferences.mode, direction: .next,
                                                automatic: true, random: { $0.randomElement()?.id }) else {
                return .noNext
            }
            return .select(latest: latest, targetID: selected,
                           shouldPrefetchTail: shouldPrefetchTail,
                           consumedRecommendations: consumedRecommendations)
        }
    }

    /// Advances past tracks whose playback is restricted (`previewOnly` /
    /// `permissionDenied`). Priority entries are consumed first, recommendation
    /// continuation pulls fresh tracks when the queue has no eligible entry left,
    /// and `.single` repeat always steps forward instead of replaying the restricted
    /// item. Returns `.noNext` once no eligible entry remains (circuit breaker).
    @discardableResult
    public func advanceSkippingRestricted(excluding restrictedIDs: Set<String>,
                                          expectedOccurrenceID: String,
                                          onSelection: (@MainActor (MusicQueueEntry) -> Void)? = nil) async throws -> AutomaticAdvanceOutcome {
        try await changeAutomatic(expectedOccurrenceID: expectedOccurrenceID,
                                  preservingRecommendations: true,
                                  allowReplayEnded: false,
                                  onSelection: onSelection) { before, access in
            var current = before
            var consumedAny = false
            for _ in 0..<6 {
                try Task.checkCancellation()
                if let selected = Self.nextEntry(in: current, mode: self.preferences.mode, direction: .next,
                                                 automatic: false, restricted: restrictedIDs,
                                                 random: { $0.randomElement()?.id }) {
                    return .select(latest: current, targetID: selected,
                                   shouldPrefetchTail: false,
                                   consumedRecommendations: consumedAny)
                }
                guard self.isRecommendationActive, self.canExtendRecommendationTail else {
                    return .noNext
                }
                let outcome = try await self.services.recommendations.consumeBufferedCandidates(expectedRevision: current.revision)
                if outcome.consumed { consumedAny = true }
                current = try await self.services.queue.state()
                guard !self.closed, self.accounts?.snapshots == access, self.command == nil,
                      current.currentID == expectedOccurrenceID else {
                    return .skipped
                }
                guard outcome.consumed else {
                    return .noNext
                }
            }
            return .noNext
        }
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
        preferencesObservation?.cancel()
        preferencesObservation = nil
        exclusionsObservation?.cancel()
        exclusionsObservation = nil
    }
}
#endif
