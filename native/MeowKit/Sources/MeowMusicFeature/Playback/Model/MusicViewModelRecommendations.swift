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
    func clearRecommendationSnapshots() {
        recommendations.recommendationReadTask = nil
        recommendations.recommendationPreviewReadTask = nil
        recommendations.recommendationQueueRevision = nil; recommendations.recommendationAccount = nil
        playbackState.similarMode = nil; playbackState.queueRecommendations = nil
        playbackState.canEnterSimilarMode = false; playbackState.canEnterSongRecommendations = false
        playbackState.fmPlayback = nil
    }
    func cancelRecommendationOperation() {
        recommendations.recommendationReturnID = nil
        recommendations.recommendationIntent?.revoke(); recommendations.recommendationIntent = nil
        recommendations.recommendationTask?.cancel(); recommendations.recommendationTask = nil
        recommendations.recommendationPlaybackIntent?.revoke(); recommendations.recommendationPlaybackIntent = nil
        playbackState.isChangingSimilarMode = false
        playbackState.isChangingQueueRecommendations = false
    }
    func stopSimilarObservation() {
        recommendations.similarObservation?.cancel(); recommendations.similarObservation = nil
        cancelRecommendationOperation()
        cancelQueueRecommendationPreview()
        clearRecommendationSnapshots()
    }
    func observeSimilarMode() {
        guard recommendations.similarObservation == nil, !isClosed, let queueService else { return }
        let own = accountSnapshots
        recommendations.similarObservation = Task { [weak self] in
            let events = await queueService.similarModeChanges()
            for await _ in events {
                guard let self, !Task.isCancelled, self.accountSnapshots == own else { return }
                await self.loadRecommendationState()
            }
        }
    }
    func requestRecommendationRefresh() {
        guard queueService != nil else { return }
        let own = accountSnapshots, account = accountSnapshots, read = recommendations.recommendationReadTask
        Task { [weak self] in
            guard let self, self.accountSnapshots == own, self.accountSnapshots == account,
                  self.recommendations.recommendationReadTask == read else { return }
            await self.loadRecommendationState()
        }
    }
    public func loadSimilarMode(preview: Bool = false) async {
        await loadRecommendationState(previewSimilar: preview)
    }
    public func previewQueueRecommendations() async {
        await loadRecommendationState(previewQueue: true)
    }
    public func cancelQueueRecommendationPreview() {
        recommendations.recommendationReadTask = nil
        recommendations.recommendationPreviewReadTask = nil
        guard let queueService else { return }
        let previous = recommendations.queuePreviewCancellation
        recommendations.queuePreviewCancellation = Task {
            await previous?.value
            await queueService.cancelQueueRecommendationPreview()
        }
    }
    /// Read the queue and both recommendation projections as one fenced view.
    /// Events refresh rows; they never select, resolve or restart playback.
    func loadRecommendationState(previewSimilar: Bool = false, previewQueue: Bool = false,
                                 refreshQueue: Bool = true) async {
        guard !isClosed, let queueService,
              !isChangingQueue, !isNavigating, !isChangingSimilarMode, !isChangingQueueRecommendations else { return }
        if let work = recommendations.recommendationReadTask { await work.value; return }
        let work = Task { await self.readRecommendationState(previewSimilar: previewSimilar, previewQueue: previewQueue, refreshQueue: refreshQueue) }
        recommendations.recommendationReadTask = work
        defer { if recommendations.recommendationReadTask == work { recommendations.recommendationReadTask = nil } }
        await work.value
    }

    private func readRecommendationState(previewSimilar: Bool, previewQueue: Bool, refreshQueue: Bool) async {
        guard let queueService else { return }
        let preview = previewSimilar || previewQueue
        // Stream refreshes cannot invalidate an explicit preview before it has
        // even submitted its candidate request.
        guard preview || recommendations.recommendationPreviewReadTask != recommendations.recommendationReadTask else { return }
        observeSimilarMode()
        let own = accountSnapshots, account = accountSnapshots, read = recommendations.recommendationReadTask
        let revision = state.revision, selection = selectionIdentity
        if preview { recommendations.recommendationPreviewReadTask = read }
        defer {
            if recommendations.recommendationPreviewReadTask == read { recommendations.recommendationPreviewReadTask = nil }
        }
        func admitted() throws {
            try checkAccess(own)
            guard recommendations.recommendationReadTask == read, accountSnapshots == account,
                  state.revision == revision, selectionIdentity == selection,
                  !isChangingQueue, !isNavigating, !isChangingSimilarMode, !isChangingQueueRecommendations
            else { throw MusicServiceError.cancelled }
        }
        do {
            if previewSimilar { recommendations.recommendationPreviewReadTask = nil }
            let mode = try await (previewSimilar ? queueService.previewSimilarMode() : queueService.similarModeSnapshot())
            let canEnter = try await queueService.canEnterSimilarMode()
            let canRecommend = try await queueService.canEnterSongRecommendations()
            let radio = try await queueService.fmPlaybackSnapshot()
            let batch: MusicQueueRecommendationSnapshot?
            if previewQueue {
                await recommendations.queuePreviewCancellation?.value
                try admitted()
                recommendations.recommendationPreviewReadTask = nil
                batch = try await queueService.previewQueueRecommendations()
            } else { batch = try await queueService.queueRecommendationSnapshot() }
            let next = try await queueService.state(), rows = try await queueService.queue()
            try admitted()
            guard next.revision == rows.revision, next.currentId == rows.currentId,
                  next.revision >= state.revision, next.settingsRevision >= state.settingsRevision else { return }
            if refreshQueue {
                if next.sourceCollectionID != state.sourceCollectionID || rows.entries.isEmpty { notices.queueNotice = nil }
                playbackState.state = next; playbackState.queue = rows.entries
                pruneRetainedFMSources()
                if candidate == nil { position = next.position }
            } else if next.revision != state.revision || next.currentId != state.currentId {
                return
            } else if rows.entries != playbackState.queue {
                playbackState.queue = rows.entries
            }
            playbackState.similarMode = mode
            playbackState.canEnterSimilarMode = canEnter
            playbackState.canEnterSongRecommendations = canRecommend
            playbackState.fmPlayback = radio
            if let radio {
                playbackState.isFMActive = true
                if recommendations.fmSource == nil || playbackState.activeHomeFM == nil {
                    playbackState.activeHomeFM = radio.action
                }
            } else if recommendations.fmSource == nil {
                playbackState.isFMActive = false
                playbackState.activeHomeFM = nil
            }
            recommendations.recommendationQueueRevision = next.revision; recommendations.recommendationAccount = account
            playbackState.queueRecommendations = mode?.active != true && !isFMActive &&
                batch?.currentEntryID == next.currentId ? batch : nil
            let failureID = mode?.errorID ?? batch?.errorID ?? radio?.errorID
            if let failureID, failureID != recommendations.lastRecommendationFailure,
               let failure = mode?.error ?? batch?.error ?? radio?.error {
                recommendations.lastRecommendationFailure = failureID
                report(failure, account: own, operation: "读取后续歌曲")
            }
        } catch {
            do { try admitted() } catch { return }
            let failure = MusicServiceError.sanitized(error)
            if failure.isAuthenticationFailure || [.accessUnavailable, .staleAccess, .unsupported].contains(failure) {
                clearRecommendationSnapshots()
            }
            if previewQueue || previewSimilar { report(error, account: own, operation: "读取推荐歌曲") }
        }
    }

    /// Service cancellation and audio admission have separate lifetimes: pause
    /// keeps a committed batch, while revoking every late route to the player.
    func performRecommendation(ordinary: Bool = false,
        _ operation: @escaping @MainActor () async throws -> MusicSimilarModeResult
    ) async throws {
        let own = try requireOpen()
        guard !isChangingSimilarMode, !isChangingQueueRecommendations, !isChangingQueue, !isNavigating else {
            throw MusicServiceError.busy
        }
        let account = accountSnapshots, selection = selectionIdentity
        let intent = MusicQueueAuthorization(), audio = MusicQueueAuthorization()
        let control = wantsPlayback
        recommendations.recommendationPlaybackIntent?.revoke()
        recommendations.recommendationIntent = intent
        recommendations.recommendationPlaybackIntent = audio
        recommendations.recommendationReadTask = nil
        if ordinary { playbackState.isChangingQueueRecommendations = true }
        else { playbackState.isChangingSimilarMode = true }
        defer {
            intent.revoke(); audio.revoke()
            if recommendations.recommendationIntent === intent {
                recommendations.recommendationTask = nil
                recommendations.recommendationIntent = nil
                recommendations.recommendationPlaybackIntent = nil
                playbackState.isChangingSimilarMode = false; playbackState.isChangingQueueRecommendations = false
            }
        }
        func admitted() throws {
            try checkAccess(own)
            guard intent.isActive, accountSnapshots == account,
                  recommendations.recommendationIntent === intent else { throw MusicServiceError.cancelled }
        }
        cancelRemoteQueuePreparation(); cancelFMNavigation()
        await flushPlaybackFacts()
        try admitted()
        guard selectionIdentity == selection else { throw MusicServiceError.cancelled }
        let task = Task {
            try Task.checkCancellation()
            return try await operation()
        }
        recommendations.recommendationTask = task
        do {
            let result = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: { intent.revoke(); audio.revoke(); task.cancel() }
            try admitted()
            guard selectionIdentity == selection,
                  result.state.revision >= state.revision,
                  result.state.settingsRevision >= state.settingsRevision else { throw MusicServiceError.cancelled }
            stopFM()
            switch result.action {
            case .playCurrent, .restoreOnly: invalidateSelection(stopMedia: true, reason: .ui, preservingQueueIntent: intent)
            case .keepCurrent, .togglePlayback: break
            }
            playbackState.state = result.state; notices.queueNotice = nil
            try await refreshQueue(try requireQueue(), account: own, selection: selectionIdentity)
            try admitted()
            switch result.action {
            case .playCurrent:
                if audio.isActive, wantsPlayback == control {
                    await prepareCurrent(forceSelection: false, automatic: false,
                                         admission: QueuePlaybackAdmission(source: nil, intent: audio))
                } else { playbackState.phase = .paused }
            case .togglePlayback:
                if audio.isActive, wantsPlayback == control {
                    playbackState.isChangingSimilarMode = false; playbackState.isChangingQueueRecommendations = false
                    await togglePlayback()
                }
            case .keepCurrent, .restoreOnly: break
            }
            try admitted()
        } catch {
            try admitted()
            throw error
        }
    }
    func performSimilarMode(
        _ operation: @escaping @MainActor (MusicQueueService) async throws -> MusicSimilarModeResult
    ) async throws {
        let queueService = try requireQueue()
        let own = accountSnapshots, account = accountSnapshots
        do { try await performRecommendation { try await operation(queueService) } }
        catch {
            if accountSnapshots == own, accountSnapshots == account, !Task.isCancelled { await loadRecommendationState() }
            throw error
        }
        if accountSnapshots == own, accountSnapshots == account, !Task.isCancelled { await loadRecommendationState() }
    }
    public func startHeartbeat() async {
        let own = accountSnapshots, account = accountSnapshots
        do { try await playHomeAction(.heartbeat, title: "心动模式") }
        catch {
            if accountSnapshots == account, !Task.isCancelled { report(error, account: own, operation: "开启心动模式") }
        }
    }
    public func startSongRecommendations(occurrenceID: String, expectedRevision: Int) async {
        let own = accountSnapshots, account = accountSnapshots
        guard current?.id == occurrenceID, state.revision == expectedRevision else { return }
        do {
            try await performSimilarMode {
                try await $0.startSimilarMode(.recommendations(occurrenceID: occurrenceID, expectedRevision: expectedRevision))
            }
        } catch {
            if accountSnapshots == account, !Task.isCancelled { report(error, account: own, operation: "开启单曲推荐") }
        }
    }
    public func setFMContinue(_ enabled: Bool, sessionID: UUID) async {
        let own = accountSnapshots, account = accountSnapshots
        guard !isClosed, fmPlayback?.id == sessionID, !Task.isCancelled, let queueService else { return }
        do {
            try await queueService.setFMContinue(enabled, sessionID: sessionID)
            try checkAccess(own)
            guard accountSnapshots == account else { return }
            await loadRecommendationState()
        } catch {
            if accountSnapshots == account, !Task.isCancelled {
                report(error, account: own, operation: "保存漫游续播设置", kind: .settings)
            }
        }
    }
    public func startCurrentHeartbeat(occurrenceID: String, expectedRevision: Int) async {
        let own = accountSnapshots, account = accountSnapshots
        guard current?.id == occurrenceID, state.revision == expectedRevision else { return }
        do {
            try await performSimilarMode {
                try await $0.startSimilarMode(.currentHeartbeat(occurrenceID: occurrenceID, expectedRevision: expectedRevision))
            }
        } catch {
            if accountSnapshots == account, !Task.isCancelled { report(error, account: own, operation: "开启心动模式") }
        }
    }
    public func enterSimilarMode() async {
        let own = accountSnapshots, account = accountSnapshots
        do { try await performSimilarMode { try await $0.enterSimilarMode() } }
        catch { if accountSnapshots == account, !Task.isCancelled { report(error, account: own) } }
    }
    public func exitSimilarMode() async {
        // Return drains an entry still waiting for its first batch before exit
        // restores the checkpoint. It must not erase that checkpoint via cancel.
        guard recommendations.recommendationReturnID == nil else { return }
        let pending = recommendations.recommendationTask, own = accountSnapshots, account = accountSnapshots
        cancelRecommendationOperation()
        let intent = MusicQueueAuthorization()
        recommendations.recommendationIntent = intent
        recommendations.recommendationReturnID = intent
        defer { if recommendations.recommendationReturnID === intent { recommendations.recommendationReturnID = nil } }
        playbackState.isChangingSimilarMode = true
        _ = await pending?.result
        guard accountSnapshots == own, accountSnapshots == account,
              recommendations.recommendationIntent === intent else { return }
        playbackState.isChangingSimilarMode = false
        do { try await performSimilarMode { try await $0.exitSimilarMode() } }
        catch { if accountSnapshots == account, !Task.isCancelled { report(error, account: own) } }
    }
    public func playSimilarCandidate(snapshotID: UUID, candidateID: String) async {
        let own = accountSnapshots, account = accountSnapshots
        guard similarMode?.id == snapshotID else { return }
        do { try await performSimilarMode { try await $0.playSimilarCandidate(snapshotID: snapshotID, candidateID: candidateID) } }
        catch {
            if accountSnapshots == account, !Task.isCancelled { report(error, account: own, operation: "播放相似歌曲") }
        }
    }
    public func setSimilarContinue(_ enabled: Bool, snapshotID: UUID) async {
        let own = accountSnapshots, account = accountSnapshots
        guard !isClosed, similarMode?.id == snapshotID, !Task.isCancelled, let queueService else { return }
        do {
            try await queueService.setSimilarContinue(enabled, snapshotID: snapshotID)
            try checkAccess(own)
            guard accountSnapshots == account else { return }
            await loadRecommendationState()
        } catch {
            if accountSnapshots == account, !Task.isCancelled {
                report(error, account: own, operation: "保存推荐续播设置", kind: .settings)
            }
        }
    }
    public func retrySimilarMode(snapshotID: UUID) async {
        let own = accountSnapshots, account = accountSnapshots
        guard similarMode?.id == snapshotID else { return }
        do { try await performSimilarMode { try await $0.retrySimilarMode(snapshotID: snapshotID) } }
        catch { if accountSnapshots == account, !Task.isCancelled { report(error, account: own) } }
    }
    public func playQueueRecommendation(snapshotID: UUID, candidateID: String) async {
        let own = accountSnapshots, account = accountSnapshots
        guard queueRecommendations?.id == snapshotID, let queueService else { return }
        do {
            try await performRecommendation(ordinary: true) {
                try await queueService.playQueueRecommendation(snapshotID: snapshotID, candidateID: candidateID)
            }
            await loadRecommendationState()
        } catch {
            guard accountSnapshots == account, !Task.isCancelled else { return }
            await loadRecommendationState()
            if accountSnapshots == account { report(error, account: own, operation: "播放推荐歌曲") }
        }
    }
    public func setQueueRecommendationContinue(_ enabled: Bool, snapshotID: UUID) async {
        let own = accountSnapshots, account = accountSnapshots
        guard !isClosed, queueRecommendations?.id == snapshotID, !Task.isCancelled, let queueService else { return }
        do {
            try await queueService.setQueueRecommendationContinue(enabled, snapshotID: snapshotID)
            try checkAccess(own)
            guard accountSnapshots == account else { return }
            await loadRecommendationState()
        } catch {
            if accountSnapshots == account, !Task.isCancelled {
                report(error, account: own, operation: "保存推荐续播设置", kind: .settings)
            }
        }
    }
    public func retryQueueRecommendations(snapshotID: UUID) async {
        let own = accountSnapshots, account = accountSnapshots
        guard queueRecommendations?.id == snapshotID, let queueService else { return }
        do {
            try await performRecommendation(ordinary: true) { try await queueService.retryQueueRecommendations(snapshotID: snapshotID) }
            await loadRecommendationState()
        } catch {
            guard accountSnapshots == account, !Task.isCancelled else { return }
            await loadRecommendationState()
            if accountSnapshots == account { report(error, account: own, operation: "重试推荐歌曲") }
        }
    }
}
#endif
