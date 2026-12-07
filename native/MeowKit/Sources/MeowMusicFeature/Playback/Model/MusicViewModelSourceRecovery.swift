#if os(iOS) || os(macOS)
import MeowUI
import MeowContracts
import MeowMusicNativeService
import MeowMusicPlatform
import Foundation
import MeowDebug
import MeowPlayback

@MainActor
extension MusicViewModel {
    /// Recovery is a continuation of the user's selection, not a new automatic
    /// play. All peers, caches and media failures remain in the same session.
    func recoverSourceAudio(_ fact: MusicPlaybackFact) -> Bool {
        guard fact.kind == .failed,
              let queueService, let previous = candidate, let selection = lastSelection else { return false }
        if sourcePlayback.sourceCommit?.attemptID == previous.attemptId {
            sourcePlayback.sourceCommit?.failure = fact
            return true
        }
        guard sourcePlayback.sourceRecoveryTask == nil else { return true }
        if let pending = sourcePlayback.pendingSourceSelection {
            // The running selection owns its match and preparation. A donor
            // failure only changes how it will prepare/commit, never reissues it.
            sourcePlayback.pendingSourceFailure = (pending.id, fact)
            sourcePlayback.sourceRecoveryWantsPlayback = phase != .paused
            terminalAttempt = previous.attemptId
            position = fact.position
            playbackState.isResolving = true
            return true
        }
        let account = accountSnapshots, token = selectionIdentity, intent = sourcePlayback.sourceIntent
        let automatic = feedbackAutomatic, prior = eventTail, operation = sourcePlayback.sourceSwitchID
        let recoveryPosition = sourcePlayback.sourceRecoveryWantsPlayback != nil && lastProgressWrite == nil && fact.position == 0
            ? previous.startPosition : fact.position
        let shouldResume = sourcePlayback.sourceRecoveryWantsPlayback ?? (phase != .paused)
        sourcePlayback.sourceRecoveryWantsPlayback = shouldResume
        let admission = recommendations.fmSource.map { QueuePlaybackAdmission(source: $0, intent: nil) }
        let key = selection.installationId + ":" + selection.siteId + ":" + selection.sourceKey + ":" + selection.quality
        let mayRenew = sourcePlayback.sourceCommittedSettingsRevision == state.settingsRevision &&
            !previous.isCachedAudio &&
            selection.installationId.hasPrefix("official:") && !sourcePlayback.sourceRenewed.contains(key)
        sourcePlayback.sourceRenewed.insert(key)
        sourcePlayback.cachedAudioObservation?.cancel(); sourcePlayback.cachedAudioObservation = nil
        terminalAttempt = previous.attemptId
        playbackState.isResolving = true
        let drainID = UUID()
        let task = Task { [weak self] in
            await prior?.value
            guard let self else { return }
            await self.feedbackConsumer.flush()
            defer {
                self.sourcePlayback.recoveryDrains[drainID] = nil
                if self.accountSnapshots == account, self.selectionIdentity == token, self.sourcePlayback.sourceRecoveryTask == self.sourcePlayback.recoveryDrains[drainID] {
                    self.sourcePlayback.sourceRecoveryTask = nil
                    self.sourcePlayback.sourceRecoveryWantsPlayback = nil
                    if self.sourcePlayback.sourceSwitchTask == nil { self.playbackState.isResolving = false }
                }
            }
            var retiredPrevious = false
            var rejectedRenewal: MusicPlaybackRecovery?
            @MainActor func checkRecovery() throws {
                try self.checkSelection(account, token: token, occurrenceID: fact.occurrenceId, admission: admission)
                guard self.sourcePlayback.sourceRecoveryTask == self.sourcePlayback.recoveryDrains[drainID], self.sourcePlayback.sourceSwitchID === operation,
                      retiredPrevious ? self.candidate == nil : self.candidate?.attemptId == previous.attemptId else {
                    throw MusicServiceError.staleResult
                }
            }
            do {
                try checkRecovery()
                // Before any accepted fact, the service has no committed pin.
                // Drain prior facts first; a preparation failure uses the session.
                if mayRenew, self.lastProgressWrite != nil {
                    var renewed: MusicPlaybackRecovery?
                    do {
                        renewed = try await queueService.recoverPlayback(previousAttemptID: previous.attemptId,
                            attemptID: UUID().uuidString.lowercased(), rejectedURL: previous.url, position: recoveryPosition)
                        try checkRecovery()
                        if let renewed {
                            self.stopOwned()
                            retiredPrevious = true
                            self.feedbackAutomatic = automatic
                            // Synchronous native failure may start its own successor.
                            self.sourcePlayback.sourceRecoveryTask = nil
                            let accepted = try self.acceptResolvedCandidate(renewed.candidate, selection: renewed.selection,
                                attemptID: renewed.candidate.attemptId, occurrenceID: fact.occurrenceId,
                                account: account, token: token, admission: admission)
                            if !accepted { await self.releaseUnacceptedAttempt(renewed.candidate.attemptId, queueService: queueService) }
                            else {
                                if !shouldResume, let native = self.nativeAttempt { self.playback.pause(attempt: native) }
                                self.beginPlaybackMetadata()
                            }
                            return
                        }
                    } catch {
                        if self.accountSnapshots == account, self.selectionIdentity == token,
                           self.sourcePlayback.sourceRecoveryTask == self.sourcePlayback.recoveryDrains[drainID], self.sourcePlayback.sourceSwitchID === operation {
                            self.sourcePlayback.sourceRecoveryTask = self.sourcePlayback.recoveryDrains[drainID]
                        }
                        if let renewed {
                            // Clear only this unaccepted item before suspending for
                            // cleanup. Never retire a reentrant/newer recovery.
                            if self.accountSnapshots == account, self.selectionIdentity == token,
                               self.sourcePlayback.sourceRecoveryTask == self.sourcePlayback.recoveryDrains[drainID], self.sourcePlayback.sourceSwitchID === operation,
                               self.candidate?.attemptId == renewed.candidate.attemptId {
                                self.stopOwned()
                            }
                            await self.releaseUnacceptedAttempt(renewed.candidate.attemptId, queueService: queueService)
                        }
                        try checkRecovery()
                        let failure = MusicServiceError.sanitized(error)
                        guard MusicSourceFailureClassifier.mayTryAnother(failure) ||
                            MusicSourceFailureClassifier.isContentFailure(failure) else { throw failure }
                        rejectedRenewal = renewed
                    }
                }
                let session = try await self.requireSourceResolution().sourceSession(occurrenceID: fact.occurrenceId,
                                                              expectedQueueRevision: self.state.revision)
                try checkRecovery()
                await session.rejectMedia(candidate: previous, selection: selection)
                try checkRecovery()
                if let rejectedRenewal {
                    await session.rejectMedia(candidate: rejectedRenewal.candidate, selection: rejectedRenewal.selection)
                    try checkRecovery()
                }
                self.stopOwned()
                self.position = recoveryPosition
                await self.selectSource(intent: intent, automatic: automatic, admission: admission,
                                        recovering: true, recoveryPosition: recoveryPosition)
                try self.checkSelection(account, token: token, occurrenceID: fact.occurrenceId, admission: admission)
                guard self.sourcePlayback.sourceRecoveryTask == self.sourcePlayback.recoveryDrains[drainID] else { return }
                if let native = self.nativeAttempt {
                    if !shouldResume { self.playback.pause(attempt: native) }
                } else if self.phase == .failed {
                    // Only exhaustion is a terminal song failure. Some failures
                    // precede the first native fact, so no old writer may exist.
                    do {
                        _ = try await queueService.record(.init(attemptId: previous.attemptId, occurrenceId: fact.occurrenceId,
                            resourceId: previous.resourceId, kind: .failed, position: fact.position))
                    } catch {
                        if !Task.isCancelled, MusicServiceError.sanitized(error) != .staleResult {
                            DebugRuntime.logError(.musicPlayback, sub: "sourceRecovery", event: "recordFailure.error", error: error)
                        }
                    }
                    await self.feedbackConsumer.finish(reason: .exception)
                    let state = try await queueService.state()
                    try self.checkSelection(account, token: token, occurrenceID: fact.occurrenceId, admission: admission)
                    self.playbackState.state = state
                }
            } catch {
                guard self.accountSnapshots == account, self.selectionIdentity == token,
                      self.sourcePlayback.sourceRecoveryTask == self.sourcePlayback.recoveryDrains[drainID], !Task.isCancelled else { return }
                if MusicServiceError.sanitized(error) == .cancelled {
                    self.stopOwned(); self.position = recoveryPosition
                    self.playbackState.phase = .paused
                } else {
                    self.report(error, account: account)
                    self.playbackState.phase = .failed
                    await self.feedbackConsumer.finish(reason: .exception)
                }
            }
        }
        sourcePlayback.sourceRecoveryTask = task
        sourcePlayback.recoveryDrains[drainID] = task
        return true
    }
}
#endif
