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
    public func play(_ track: MusicRemoteTrack) async { await queueAction(.replace([track.ref], index: 0), startPlayback: true) }
    public func performPrimaryPlayback(presentation: MusicMiniPlayerPresentation?,
                                       operation: @escaping @MainActor () async throws -> Void) async throws {
        guard let presentation else { try await operation(); return }
        let account = accountSnapshots, intent = presentation.beginHomePlayback()
        if let old = primaryPlayback { old.presentation.cancelHomePlayback(old.intent) }
        primaryPlayback = (intent, presentation, nil)
        do {
            try await MusicPrimaryPlaybackContext.$intent.withValue(intent) { try await operation() }
            try checkAccess(account)
            guard primaryPlayback?.intent == intent else { return }
            if primaryPlayback?.receipt == nil {
                presentation.cancelHomePlayback(intent); primaryPlayback = nil
            } else { completePrimaryPlaybackIfPlaying() }
        } catch {
            presentation.cancelHomePlayback(intent)
            if primaryPlayback?.intent == intent { primaryPlayback = nil }
            throw error
        }
    }
    func capturePrimaryPlayback() {
        guard let intent = MusicPrimaryPlaybackContext.intent,
              primaryPlayback?.intent == intent, let current, let nativeAttempt else { return }
        primaryPlayback?.receipt = .init(occurrenceID: current.id, nativeAttemptID: nativeAttempt.id)
        completePrimaryPlaybackIfPlaying()
    }
    func completePrimaryPlaybackIfPlaying() {
        guard !isClosed, phase == .playing, let pending = primaryPlayback, let receipt = pending.receipt,
              current?.id == receipt.occurrenceID, nativeAttempt?.id == receipt.nativeAttemptID else { return }
        _ = pending.presentation.finishHomePlayback(pending.intent, playback: receipt)
        primaryPlayback = nil
    }
    /// A search section/playlist preview is one queue transaction, not a series
    /// of single-song plays that replace each other or lose occurrence order.
    public func play(_ tracks: [MusicRemoteTrack], index: Int) async {
        guard !tracks.isEmpty, tracks.indices.contains(index) else {
            error = MusicServiceError.invalidRequest.localizedDescription
            return
        }
        await queueAction(.replace(tracks.map(\.ref), index: index), startPlayback: true)
    }
    public func play(_ collection: MusicCollection, index: Int) async {
        await queueAction(.collection(id: collection.id, revision: collection.revision, index: index), startPlayback: true)
    }
    public func selectOccurrence(_ id: String) async { await queueAction(.select(id), startPlayback: true) }
    public func insertNext(_ track: MusicRemoteTrack) async { await queueAction(.append([track.ref], next: true), startPlayback: false) }
    /// Inserts a selected batch as one queue transaction, preserving its order.
    public func insertNext(_ tracks: [MusicRemoteTrack]) async {
        guard !tracks.isEmpty else { return }
        await queueAction(.append(tracks.map(\.ref), next: true), startPlayback: false)
    }
    public func append(_ track: MusicRemoteTrack) async { await queueAction(.append([track.ref], next: false), startPlayback: false) }
    public func removeOccurrence(_ id: String) async {
        await queueAction(.remove(id), startPlayback: false)
    }
    public func clearQueue() async { await queueAction(.clear, startPlayback: false) }
    /// UI commands retain the rendered occurrence order across confirmations
    /// and native moves. A later service reread must not retarget that command.
    func changeDisplayedQueue(_ change: MusicQueueChange, intent: MusicReferenceQueueIntent,
                              startPlayback: Bool = false) async {
        guard intent.admits(revision: state.revision,
                            ids: queue.map(\.id), permitted: !isClosed && !Task.isCancelled)
        else { return }
        await queueAction(change, startPlayback: startPlayback, expectedQueueRevision: intent.revision)
    }

    public func openAccountQueue(platform: MusicAccountPlatform, kind: MusicAccountQueueKind,
                                 title: String) async throws -> MusicRemoteQueueSource {
        let account = try requireOpen()
        let queueService = try requireQueue()
        let source = try await queueService.openAccountQueue(platform: platform, kind: kind, title: title)
        do { try checkAccess(account); return source }
        catch { source.revoke(); await source.close(); throw error }
    }
    public func openHomeActionQueue(_ action: MusicHomeAction, title: String) async throws -> MusicRemoteQueueSource {
        let account = try requireOpen()
        let queueService = try requireQueue()
        let source = try await queueService.openHomeActionQueue(action, title: title)
        do { try checkAccess(account); return source }
        catch { source.revoke(); await source.close(); throw error }
    }
    public func playHomeAction(_ requested: MusicHomeAction, title: String, forceReload: Bool = false) async throws {
        let account = try requireOpen(), selection = selectionIdentity
        let action: MusicHomeAction
        if !forceReload, case .fm(.default, "", nil) = requested, let queueService {
            action = try await queueService.rememberedFM()
        } else { action = requested }
        try checkAccess(account)
        guard accountSnapshots == account, selectionIdentity == selection else { throw MusicServiceError.cancelled }
        switch action {
        case .similar(let ids, let name):
            try await performSimilarMode { try await $0.startSimilarMode(.songRoaming(sourceIDs: ids, sourceName: name)) }
            return
        case .similarArtist(let ids, let name):
            try await performSimilarMode { try await $0.startSimilarMode(.artistRoaming(sourceIDs: ids, sourceName: name)) }
            return
        case .heartbeatSong(let id):
            try await performSimilarMode { try await $0.startSimilarMode(.heartbeatSong(songID: id)) }
            return
        case .heartbeat:
            try await performSimilarMode { try await $0.startSimilarMode(.heartbeat) }
            return
        default: break
        }
        let hasLiveFM = recommendations.fmSource?.authorization.isActive == true ||
            (recommendations.fmSource == nil && playbackState.fmPlayback != nil)
        if !forceReload, action.isPersonalFM, activeHomeFM?.fmConfiguration == action.fmConfiguration, hasLiveFM {
            await togglePlayback(); return
        }
        let source = try await openHomeActionQueue(action, title: title)
        defer { releaseRemoteQueueSource(source) }
        try checkAccess(account)
        guard accountSnapshots == account, selectionIdentity == selection else { throw MusicServiceError.cancelled }
        let first = try await remoteQueuePage(source, cursor: nil)
        try checkAccess(account)
        guard accountSnapshots == account, selectionIdentity == selection else { throw MusicServiceError.cancelled }
        guard !first.items.isEmpty else { throw MusicServiceError.notFound }
        try await prepareRemoteQueue(source, start: .init(index: 0))
        try checkAccess(account)
        guard accountSnapshots == account else { throw MusicServiceError.cancelled }
        if recommendations.fmSource?.id == source.id, source.authorization.isActive { playbackState.activeHomeFM = action }
    }
    public func remoteQueuePage(_ source: MusicRemoteQueueSource, cursor: String?) async throws -> MusicBrowsePage {
        let account = try requireOpen()
        let queueService = try requireQueue()
        let page = try await queueService.remoteQueuePage(source, cursor: cursor)
        try checkAccess(account); try source.authorization.check(); return page
    }
    public func filteredRemoteQueue(_ source: MusicRemoteQueueSource, query: String) async throws -> MusicRemoteQueueSource {
        let account = try requireOpen()
        let queueService = try requireQueue()
        let intent = MusicQueueAuthorization()
        defer { intent.revoke() }
        let filtered = try await withTaskCancellationHandler {
            try await queueService.filteredRemoteQueue(source: source, query: query, intent: intent)
        } onCancel: { intent.revoke() }
        do { try checkAccess(account); try intent.check(); return filtered }
        catch { filtered.revoke(); await filtered.close(); throw error }
    }
    public func saveRemoteCollection(_ source: MusicRemoteQueueSource, name: String) async throws {
        let account = try requireOpen()
        let queueService = try requireQueue()
        let intent = MusicQueueAuthorization()
        defer { intent.revoke() }
        _ = try await withTaskCancellationHandler {
            try await requireCollections().saveRemoteCollection(source: source, name: name, intent: intent)
        } onCancel: { intent.revoke() }
        try checkAccess(account); try intent.check()
        let next = try await requireCollections().collections()
        try checkAccess(account); publishCollections(next)
    }
    /// Search owns its selected query/platform/page order. Rehydrate that exact
    /// selection once, commit once, and carry the same page intent into playback.
    public func playSearchBatch(_ batch: MusicSearchBatchRequest) async {
        await playPreparedQueue { queueService, revision, intent in
            try await queueService.replaceSearchBatch(batch, expectedRevision: revision, intent: intent)
        }
    }
    public func playDisplayed(_ tracks: [MusicRemoteTrack], index: Int,
                              origin: MusicDisplayedQueueOrigin) async {
        await playPreparedQueue { queueService, revision, intent in
            try await queueService.replaceDisplayedQueue(tracks, index: index, origin: origin,
                expectedRevision: revision, intent: intent)
        }
    }
    public func playHistorySong(_ row: MusicPlayedSong) async {
        await playDisplayed([row.track], index: 0, origin: .history(date: row.date))
    }
    func playPreparedQueue(_ prepare: @escaping @Sendable
        (MusicQueueService, Int, MusicQueueAuthorization) async throws -> MusicPlaybackState) async {
        cancelRemoteQueuePreparation(); cancelFMNavigation()
        let own: [MusicAccountPlatform: MusicAccountSnapshot]
        do { own = try requireOpen() } catch { return }
        guard !isChangingQueue, !isNavigating, !isChangingSimilarMode, !isChangingQueueRecommendations,
              let queueService else {
            report(MusicServiceError.busy, account: own); return
        }
        let intent = MusicQueueAuthorization(), selection = selectionIdentity
        recommendations.remoteQueueIntent = intent
        playbackState.isPreparingRemoteQueue = true; playbackState.isChangingQueue = true
        defer {
            intent.revoke()
            if recommendations.remoteQueueIntent === intent {
                recommendations.remoteQueueTask = nil
                recommendations.remoteQueueIntent = nil
                recommendations.remoteQueueSourceID = nil
                playbackState.isPreparingRemoteQueue = false; playbackState.isChangingQueue = false
                requestRecommendationRefresh()
            }
        }
        do {
            await queueService.pauseSimilarNavigation()
            await flushPlaybackFacts(); try checkAccess(own); try intent.check()
            let before = try await queueService.state()
            try checkAccess(own); try intent.check()
            guard selection == selectionIdentity, recommendations.remoteQueueIntent === intent else { throw MusicServiceError.staleResult }
            let task = Task {
                try await prepare(queueService, before.revision, intent)
            }
            recommendations.remoteQueueTask = task
            let next = try await withTaskCancellationHandler { try await task.value } onCancel: {
                intent.revoke(); task.cancel()
            }
            try checkAccess(own); try intent.check()
            guard selection == selectionIdentity, recommendations.remoteQueueIntent === intent else { throw MusicServiceError.staleResult }
            recommendations.remoteQueueTask = nil; stopFM()
            invalidateSelection(stopMedia: true, reason: .ui, preservingQueueIntent: intent)
            playbackState.state = next; notices.queueNotice = nil
            try await refreshQueue(queueService, account: own, selection: selectionIdentity)
            try intent.check()
            await prepareCurrent(forceSelection: false, automatic: false,
                                 admission: QueuePlaybackAdmission(source: nil, intent: intent))
        } catch {
            if recommendations.remoteQueueIntent === intent { report(error, account: own) }
        }
    }
    /// Public playlist/album consumers use the same complete-snapshot path.
    /// Only this explicit action commits a queue; page reads are side-effect free.
    public func playRemoteQueue(_ source: MusicRemoteQueueSource, start: MusicRemoteQueueStart) async {
        let account = accountSnapshots
        do { try await prepareRemoteQueue(source, start: start) }
        catch { report(error, account: account) }
    }
    func prepareRemoteQueue(_ source: MusicRemoteQueueSource, start: MusicRemoteQueueStart) async throws {
        cancelRemoteQueuePreparation(); cancelFMNavigation()
        let account = try requireOpen()
        guard !isChangingQueue, !isNavigating, !isChangingSimilarMode, !isChangingQueueRecommendations,
              let queueService else {
            throw MusicServiceError.busy
        }
        let intent = MusicQueueAuthorization(), selection = selectionIdentity
        recommendations.remoteQueueIntent = intent
        recommendations.remoteQueueSourceID = source.id
        recommendations.remoteQueueIsFM = source.context.kind == .fm
        if recommendations.remoteQueueIsFM { recommendations.fmShouldPlay = true }
        playbackState.isPreparingRemoteQueue = true; playbackState.isChangingQueue = true
        defer {
            intent.revoke()
            if recommendations.remoteQueueIntent === intent {
                recommendations.remoteQueueTask = nil
                recommendations.remoteQueueIntent = nil
                recommendations.remoteQueueSourceID = nil
                recommendations.remoteQueueIsFM = false
                playbackState.isPreparingRemoteQueue = false; playbackState.isChangingQueue = false
                requestRecommendationRefresh()
            }
        }
        do {
            await flushPlaybackFacts(); try checkAccess(account); try intent.check(); try source.authorization.check()
            let before = try await queueService.state()
            try checkAccess(account); try intent.check()
            guard selection == selectionIdentity, recommendations.remoteQueueIntent === intent else { throw MusicServiceError.staleResult }
            let task = Task {
                try await queueService.replaceRemoteQueue(source, start: start,
                    expectedRevision: before.revision, intent: intent)
            }
            recommendations.remoteQueueTask = task
            let next = try await withTaskCancellationHandler { try await task.value } onCancel: { intent.revoke(); task.cancel() }
            try checkAccess(account); try intent.check(); try source.authorization.check()
            guard selection == selectionIdentity, recommendations.remoteQueueIntent === intent else { throw MusicServiceError.staleResult }
            // Keep this admission through queue refresh and audio resolution.
            // A committed queue is not permission for a late page callback to
            // sound after departure/cancellation/account revocation.
            recommendations.remoteQueueTask = nil
            if source.context.kind == .fm { activateFM(source) } else { stopFM() }
            invalidateSelection(stopMedia: true, reason: .ui, preservingQueueIntent: intent)
            let admission = QueuePlaybackAdmission(source: source, intent: intent)
            playbackState.state = next
            let committedSelection = selectionIdentity
            try await refreshQueue(queueService, account: account, selection: committedSelection)
            notices.queueNotice = source.context.availabilityNotice
            try admission.check()
            if source.context.kind != .fm || recommendations.fmShouldPlay {
                await prepareCurrent(forceSelection: false, automatic: false, admission: admission)
            } else { playbackState.phase = .paused }
        } catch {
            guard recommendations.remoteQueueIntent === intent else { throw MusicServiceError.cancelled }
            throw error
        }
    }
    public func cancelRemoteQueuePreparation() {
        guard isPreparingRemoteQueue || recommendations.remoteQueueIntent != nil ||
                recommendations.remoteQueueTask != nil || recommendations.remoteQueueSourceID != nil else { return }
        let wasPreparing = isPreparingRemoteQueue
        recommendations.remoteQueueIntent?.revoke(); recommendations.remoteQueueIntent = nil
        recommendations.remoteQueueTask?.cancel(); recommendations.remoteQueueTask = nil
        recommendations.remoteQueueSourceID = nil
        recommendations.remoteQueueIsFM = false
        playbackState.isPreparingRemoteQueue = false
        if wasPreparing { playbackState.isChangingQueue = false }
    }
    /// On page departure an admitted FM transfers to the product-lifetime model.
    /// Uncommitted actions and non-FM browsing scopes are synchronously revoked.
    public func releaseRemoteQueueSource(_ source: MusicRemoteQueueSource) {
        if recommendations.ownsFMSource(source.id) { return }
        if recommendations.remoteQueueSourceID == source.id { cancelRemoteQueuePreparation() }
        source.revoke(); Task { await source.close() }
    }
    func activateFM(_ source: MusicRemoteQueueSource) {
        if recommendations.fmSource?.id == source.id { return }
        recommendations.switchFMSource(to: source)
        playbackState.isFMActive = true
        let events = source.authorization.revocations()
        recommendations.fmRevocationTask = Task { [weak self] in
            for await _ in events {
                guard let self, !Task.isCancelled, self.recommendations.fmSource?.id == source.id else { return }
                let duringLogin = self.isAccountLoginInProgress
                self.cancelFMNavigation(); self.stopFM()
                self.invalidateSelection(stopMedia: true)
                if !self.isClosed, !duringLogin {
                    self.error = MusicServiceError.staleAccess.localizedDescription
                }
            }
        }
    }
    func stopFM() {
        playbackState.activeHomeFM = nil
        playbackState.isFMActive = false; playbackState.fmPlayback = nil
        recommendations.revokeAllFMSourcesAsync()
    }
    func stopFMAndDrain() async {
        playbackState.activeHomeFM = nil
        playbackState.isFMActive = false; playbackState.fmPlayback = nil
        await recommendations.revokeAndCloseAllFMSources()
    }
    func pruneRetainedFMSources() {
        let referenced = Set(playbackState.queue.compactMap(\.remoteSessionID))
        recommendations.pruneRetainedFMSources(referencedSessionIDs: referenced)
    }
    func cancelFMNavigation() {
        guard recommendations.fmAdvanceIntent != nil else { return }
        recommendations.fmAdvanceIntent?.revoke(); recommendations.fmAdvanceIntent = nil
        navigationTask?.cancel(); navigationTask = nil
        playbackState.isNavigating = false; playbackState.isChangingQueue = false
    }
    func retirePlaybackNavigation() {
        let ownsQueue = navigationQueueTask == navigationTask
        navigationTask?.cancel(); navigationTask = nil
        playbackState.isNavigating = false
        if ownsQueue { navigationQueueTask = nil; playbackState.isChangingQueue = false }
        // Keep selection/fact delivery intact: an exit still owns its history,
        // but neither an old queue acknowledgement nor an ended fact may play.
    }

    public func next() async { await advance(.next, reason: .manual) }
    public func previous() async { await advance(.previous, reason: .manual) }
    func advance(_ direction: MusicDirection, reason: MusicAdvanceReason,
                         onSelection: (@MainActor (MusicQueueEntry) -> Void)? = nil) async {
        let account: [MusicAccountPlatform: MusicAccountSnapshot]
        do { account = try requireOpen() } catch { return }
        guard !isChangingQueue, !isChangingSimilarMode, !isChangingQueueRecommendations else { return }
        playbackState.isChangingQueue = true
        let navigation = navigationTask
        navigationQueueTask = navigation
        defer {
            if navigationQueueTask == navigation { navigationQueueTask = nil }
            if accountSnapshots == account, navigationTask == navigation {
                playbackState.isChangingQueue = false
                requestRecommendationRefresh()
            }
        }
        let token = selectionIdentity
        let fm = recommendations.fmSource
        let intent = MusicQueueAuthorization()
        if fm == nil { navigationPlaybackIntent = intent }
        if fm != nil { recommendations.fmAdvanceIntent = intent; recommendations.fmShouldPlay = true }
        defer {
            intent.revoke()
            if navigationPlaybackIntent === intent { navigationPlaybackIntent = nil }
            if recommendations.fmAdvanceIntent === intent { recommendations.fmAdvanceIntent = nil }
        }
        do {
            await flushPlaybackFacts(); try checkAccess(account)
            guard navigationTask == navigation, accountSnapshots == account else { return }
            let queueService = try requireQueue(), before = try await queueService.state()
            try checkAccess(account)
            guard navigationTask == navigation, token == selectionIdentity, accountSnapshots == account else { return }
            let result: MusicAdvanceResult
            if let fm {
                result = try await queueService.advanceFM(fm, direction: direction, reason: reason,
                    expectedRevision: before.revision, intent: intent)
                try intent.check(); try fm.authorization.check()
                guard recommendations.fmSource?.id == fm.id else { throw MusicServiceError.staleResult }
            } else {
                result = try await queueService.advance(direction, reason: reason, expectedRevision: before.revision)
            }
            try checkAccess(account)
            guard navigationTask == navigation, token == selectionIdentity, accountSnapshots == account else { return }
            if result.selectedId != nil {
                invalidateSelection(stopMedia: true, reason: reason == .ended ? .playend : .ui,
                                    preservingQueueIntent: intent)
            }
            let admission = QueuePlaybackAdmission(source: fm, intent: intent)
            playbackState.state = result.state
            let committedSelection = selectionIdentity
            try await refreshQueue(queueService, account: account, selection: committedSelection)
            guard navigationTask == navigation, accountSnapshots == account else { return }
            try fm?.authorization.check()
            if let selected = result.selectedId, let entry = current, entry.id == selected {
                // A visual transition receives the actual committed occurrence,
                // before URL resolution. It never selects a preview itself.
                onSelection?(entry)
            }
            if result.selectedId != nil, intent.isActive, fm == nil || recommendations.fmShouldPlay {
                await prepareCurrent(forceSelection: false, automatic: reason == .ended, admission: admission)
            }
            else if result.selectedId != nil { playbackState.phase = .paused }
        } catch {
            if navigationTask == navigation, accountSnapshots == account { report(error, account: account) }
        }
    }
    /// Synchronous admission for the product's system-command closures.
    /// True means accepted/scheduled, never "audio already played".
    public func acceptNext(_ attempt: PlayAttempt) -> Bool { acceptNavigation(attempt, direction: .next) }
    public func acceptPrevious(_ attempt: PlayAttempt) -> Bool { acceptNavigation(attempt, direction: .previous) }
    func acceptNavigation(_ attempt: PlayAttempt, direction: MusicDirection) -> Bool {
        guard attempt.owner == "music", candidate?.resourceId == attempt.resourceID,
              nativeAttempt?.id == attempt.id else { return false }
        return requestNavigation(direction)
    }
    @discardableResult public func requestNext() -> Bool { requestNavigation(.next) }
    @discardableResult public func requestPrevious() -> Bool { requestNavigation(.previous) }
    @discardableResult
    func requestNavigation(_ direction: MusicDirection, reason: MusicAdvanceReason = .manual,
                           onSelection: (@MainActor (MusicQueueEntry) -> Void)? = nil,
                           onCompletion: (@MainActor () -> Void)? = nil) -> Bool {
        guard direction == .next ? canNext : canPrevious else { return false }
        if reason == .manual { cancelPlayPauseCommands() }
        playbackState.isNavigating = true
        navigationTask = Task { [weak self] in
            guard let self, !Task.isCancelled, !self.isClosed, !self.isClosing else { return }
            await self.advance(direction, reason: reason, onSelection: onSelection)
            if !Task.isCancelled {
                self.navigationTask = nil; playbackState.isNavigating = false
                self.requestRecommendationRefresh()
            }
            onCompletion?()
        }
        return true
    }

    /// Explicit play uses business automatic candidates when supported.
    /// `forceSelection` opens the existing exact-target picker instead.
}
#endif
