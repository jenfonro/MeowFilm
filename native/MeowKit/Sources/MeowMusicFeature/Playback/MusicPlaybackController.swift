// SPDX-License-Identifier: GPL-3.0-only
#if os(iOS)
import Combine
import Foundation
import UIKit
import MeowContracts
import MeowDebug
import MeowMusicNativeService
import MeowMusicPlatform
import MeowPlayback

/// Time samples never invalidate collection, navigation, artwork or queue observers.
@MainActor
public final class MusicReferencePlaybackClock: ObservableObject {
    @Published public internal(set) var position: Double = 0
    @Published public internal(set) var duration: Double?
    @Published public internal(set) var buffers: [Range<Double>] = []
    @Published public internal(set) var rate: Double = 1
}

@MainActor
public final class MusicPlaybackController: ObservableObject {
    public let clock = MusicReferencePlaybackClock()
    public let transport: MusicPlaybackCoordinator
    @Published public private(set) var phase = PlaybackPhase.idle
    @Published public var lastError: String?
    @Published public private(set) var errorEvent: (id: UInt64, message: String)?
    private var nextErrorEventID: UInt64 = 0
    @Published public private(set) var activeAttemptID: String?
    @Published public private(set) var isNavigating = false
    let seekEvents = PassthroughSubject<Void, Never>()
    public private(set) var candidate: MusicPlaybackCandidate?
    public private(set) var nativeAttempt: PlayAttempt?
    @Published public private(set) var activeAudioDelivery: MusicAudioDelivery?
    @Published public private(set) var restoredAudioDelivery: MusicAudioDelivery?
    public private(set) var restoredSelection: MusicPlaybackSelection?
    public private(set) var isClosed = false
    public private(set) var isClosing = false
    private let services: MusicNativeApplication
    private let queue: MusicQueueController
    private let sourceSession: MusicSourceSessionController
    private let accounts: MusicAccountAccessStore
    private let feedback: MusicPlaybackFeedbackConsumer
    private weak var metadata: MusicMetadataController?
    private var pendingResourceID: String?
    private(set) var terminalAttemptID: String?
    private var factTail: Task<Void, Never>?
    private var control: Task<Void, Never>?
    private var controlIdentity: AnyObject?
    private var navigation: Task<Void, Never>?
    private var navigationIdentity: AnyObject?
    private var byteUpdates: Task<Void, Never>?
    @Published public private(set) var wantsPlay = false
    private var preparation: Task<Void, Never>?
    private var automatic = false
    private var streamSubscription: AnyCancellable?
    private var queueSubscription: AnyCancellable?
    private var restoreTask: Task<Void, Never>?
    private var restrictedFailed: Set<String> = []
    private var restrictedSkipIdentity: NSObject?
    private var restrictedSkip: Task<Void, Never>?
    private var transitionBackgroundTask = UIBackgroundTaskIdentifier.invalid

    private func beginTransitionBackgroundTask() {
        guard transitionBackgroundTask == .invalid else { return }
        transitionBackgroundTask = UIApplication.shared.beginBackgroundTask(withName: "meowmusic.track-transition") { [weak self] in
            guard let self else { return }
            self.sourceSession.cancelSelection()
            self.transport.releasePreservedSession()
            self.endTransitionBackgroundTask()
        }
    }
    private func endTransitionBackgroundTask() {
        guard transitionBackgroundTask != .invalid else { return }
        let task = transitionBackgroundTask
        transitionBackgroundTask = .invalid
        UIApplication.shared.endBackgroundTask(task)
    }

    public init(services: MusicNativeApplication, queue: MusicQueueController,
                sourceSession: MusicSourceSessionController, accounts: MusicAccountAccessStore,
                transport: MusicPlaybackCoordinator) {
        self.services = services
        self.queue = queue
        self.sourceSession = sourceSession
        self.accounts = accounts
        self.transport = transport
        feedback = MusicPlaybackFeedbackConsumer(service: services.feedback)
        streamSubscription = transport.$activeAudioStreamInfo.sink { [weak self] stream in
            self?.syncActiveAudioDelivery(stream: stream)
        }
        queueSubscription = queue.$queueState.map(\.currentID).removeDuplicates().dropFirst().receive(on: RunLoop.main).sink { [weak self] _ in
            guard let self else { return }
            self.restoreTask?.cancel()
            self.restoreTask = nil
            self.restoredAudioDelivery = nil
            self.restoredSelection = nil
            self.sourceSession.syncActiveSourceTitle()
            if !self.isClosed, !self.isClosing, !self.isNavigating, !self.sourceSession.isResolving,
               !self.wantsPlay, self.candidate == nil, self.nativeAttempt == nil {
                self.restoreCurrentIfIdle()
            }
        }
    }

    private func syncActiveAudioDelivery(stream: AudioMeasuredStreamInfo?) {
        guard let candidate = self.candidate, self.nativeAttempt != nil else {
            activeAudioDelivery = nil
            sourceSession.updateActiveAudioDelivery(nil)
            return
        }
        restoreTask?.cancel()
        restoreTask = nil
        restoredAudioDelivery = nil
        restoredSelection = nil
        if let stream {
            let duration = self.clock.duration ?? 0
            if let measured = MusicAudioQualityClassifier.apply(
                existing: candidate.delivery,
                stream: stream,
                totalBytes: nil,
                fallbackDuration: duration > 0 ? duration : nil
            ) {
                activeAudioDelivery = measured
                sourceSession.updateActiveAudioDelivery(measured)
                if measured.evidence == .decodedStream {
                    Task { await self.services.playbackSession.recordMeasuredDelivery(attemptID: candidate.attemptId, delivery: measured) }
                }
                return
            }
        }
        activeAudioDelivery = candidate.delivery
        sourceSession.updateActiveAudioDelivery(candidate.delivery)
    }

    func bind(metadata: MusicMetadataController) { self.metadata = metadata }
    public var selectionIdentity: String? { queue.current?.id }
    public var wantsPlayback: Bool { wantsPlay }
    public var activePlaybackSelection: MusicPlaybackSelection? { nativeAttempt == nil ? nil : candidate?.resolvedSelection }
    public func restoreCurrentIfIdle() {
        restoreTask?.cancel()
        restoreTask = nil
        guard !isClosed, !isClosing, candidate == nil, nativeAttempt == nil, let occurrence = queue.current?.id else { return }
        restoreTask = Task { [weak self] in
            guard let self else { return }
            defer { self.restoreTask = nil }
            guard let info = (try? await self.services.playbackSession.restoredPlaybackInfo(occurrenceID: occurrence)) ?? nil else { return }
            guard !Task.isCancelled, !self.isClosed, !self.isClosing, self.candidate == nil, self.nativeAttempt == nil,
                  self.queue.current?.id == occurrence else { return }
            self.restoredAudioDelivery = info.delivery
            self.restoredSelection = info.selection
            self.sourceSession.syncActiveSourceTitle()
        }
    }
    public func cancelPendingSourceSelection() { preparation?.cancel(); preparation = nil; sourceSession.cancelSelection(); cancelRestrictedSkip() }
    public var activeResourceID: String? { candidate?.resourceId }
    public var activeOccurrenceID: String? { candidate?.occurrenceId }
    public var activeNativeAttemptID: UUID? { nativeAttempt?.id }
    public var canNext: Bool { canNavigate && (queue.previewID(.next) != nil || queue.canExtendRecommendationTail) }
    public var canPrevious: Bool { canNavigate && queue.previewID(.previous) != nil }
    var canNavigate: Bool {
        !isClosed && !isClosing && !queue.isChangingQueue
    }

    public func beginPrepareCurrent(automatic: Bool = true) {
        clearError()
        preparation?.cancel()
        restoreTask?.cancel()
        restoreTask = nil
        restoredAudioDelivery = nil
        restoredSelection = nil
        wantsPlay = true
        if !automatic { restrictedFailed.removeAll() }
        preparation = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            do { try await self.prepareCurrent(automatic: automatic) } catch {}
        }
    }

    public func prepareCurrent(automatic: Bool = false) async throws {
        guard !isClosed, !isClosing else { throw MusicServiceError.closed }
        clearError()
        restoreTask?.cancel()
        restoreTask = nil
        restoredAudioDelivery = nil
        restoredSelection = nil
        wantsPlay = true
        self.automatic = automatic
        if !automatic { restrictedFailed.removeAll() }
        try await sourceSession.select(.automatic)
    }

    func beginAdmission(_ value: MusicPlaybackCandidate) {
        restoreTask?.cancel()
        restoreTask = nil
        restoredAudioDelivery = nil
        restoredSelection = nil
        candidate = value
        activeAudioDelivery = nil
        sourceSession.updateActiveAudioDelivery(nil)
        activeAttemptID = value.attemptId
        nativeAttempt = nil
        pendingResourceID = value.resourceId
        terminalAttemptID = nil
        phase = .preparing
    }

    func completeAdmission(_ value: MusicPlaybackCandidate, native: PlayAttempt) {
        guard candidate?.attemptId == value.attemptId else { return }
        clearError()
        nativeAttempt = native
        pendingResourceID = nil
        syncActiveAudioDelivery(stream: transport.activeAudioStreamInfo)
        sourceSession.syncActiveSourceTitle()
        clock.position = value.startPosition
        metadata?.selectCurrent(force: true)
        observeBytes(value)
    }

    func restoreAdmission(_ value: MusicPlaybackCandidate?, native: PlayAttempt?) {
        candidate = value
        activeAttemptID = value?.attemptId
        nativeAttempt = native
        pendingResourceID = nil
        syncActiveAudioDelivery(stream: transport.activeAudioStreamInfo)
        sourceSession.syncActiveSourceTitle()
        if let native, transport.isCurrent(native) { phase = transport.snapshot.phase }
    }

    private func observeBytes(_ value: MusicPlaybackCandidate) {
        byteUpdates?.cancel()
        if value.isCachedAudio { clock.buffers = [0..<1] } else { clock.buffers = [] }
        guard let source = value.byteSource else { return }
        let stream = source.updates()
        byteUpdates = Task { [weak self] in
            for await progress in stream {
                guard let self, !Task.isCancelled, self.candidate?.attemptId == value.attemptId else { return }
                let fraction: Double
                if progress.failed {
                    fraction = 0
                } else if progress.complete {
                    fraction = 1
                } else if progress.length > 0 {
                    fraction = min(0.99, Double(progress.received) / Double(progress.length))
                } else {
                    fraction = 0
                }
                self.clock.buffers = fraction > 0 ? [0..<fraction] : []
            }
        }
    }

    public func togglePlayback() async throws {
        guard !isClosed, !isClosing else { throw MusicServiceError.closed }
        if phase == .playing || phase == .buffering || (wantsPlay && (phase == .preparing || sourceSession.isResolving || queue.isChangingQueue)) {
            pause()
            return
        }
        wantsPlay = true
        queue.bindPendingPlaybackToCurrent()
        if let nativeAttempt, terminalAttemptID == nil || phase == .ended {
            guard try await isCurrentMediaAuthorized(), self.nativeAttempt == nativeAttempt,
                  self.candidate?.attemptId == candidate?.attemptId else {
                guard self.nativeAttempt == nativeAttempt else { return }
                retireSelection(reason: .ui)
                beginPrepareCurrent(automatic: false)
                return
            }
            terminalAttemptID = nil
            if !transport.resume(attempt: nativeAttempt) { retireSelection(reason: .ui); beginPrepareCurrent(automatic: false) }
        } else {
            if nativeAttempt == nil, candidate != nil || activeAttemptID != nil { retireSelection(reason: .ui) }
            beginPrepareCurrent(automatic: false)
        }
    }

    private func isCurrentMediaAuthorized() async throws -> Bool {
        guard let candidate, let nativeAttempt, let current = queue.current,
              current.id == candidate.occurrenceId, transport.isCurrent(nativeAttempt) else { return false }
        try candidate.fileAuthorization?.check()
        try candidate.playbackAuthorization?.check()
        let song = try await services.songs.readSong(current.songID)
        if try await services.exclusions.recordingExclusions(for: song).contains(candidate.resolvedSelection.sourceKey) {
            return false
        }
        if try await services.exclusions.isSourceExcluded(songID: song.songID,
            provider: candidate.resolvedSelection.installationId, platform: candidate.resolvedSelection.siteId) {
            return false
        }
        let isCachedOrLocal = candidate.isCachedAudio || candidate.byteSource != nil
        if !isCachedOrLocal {
            guard song.sources.contains(where: { $0.sourceKey == candidate.resolvedSelection.sourceKey &&
                $0.platform == candidate.resolvedSelection.siteId }) else { return false }
            if candidate.resolvedSelection.installationId.hasPrefix("official:") {
                let preferences = try await services.preferences.playbackPreferences()
                guard let platform = MusicAccountPlatform(rawValue: candidate.resolvedSelection.siteId),
                      preferences.officialSources.contains(platform) else { return false }
            } else {
                let declarations = try await services.scripts.sources()
                guard declarations.contains(where: { declaration in
                    declaration.item.id == candidate.resolvedSelection.installationId &&
                    declaration.generation == candidate.resolvedSelection.generation &&
                    declaration.item.enabled &&
                    [.idle, .starting, .ready].contains(declaration.item.state) &&
                    declaration.capabilities.contains(where: {
                        $0.siteID == candidate.resolvedSelection.siteId && $0.actions.contains("musicUrl")
                    })
                }) else { return false }
            }
        }
        return self.nativeAttempt == nativeAttempt && self.candidate?.attemptId == candidate.attemptId &&
            self.queue.current?.id == current.id && !self.isClosed && !self.isClosing
    }

    private func pause() {
        wantsPlay = false
        endTransitionBackgroundTask()
        transport.releasePreservedSession()
        cancelRestrictedSkip()
        queue.cancelPendingPlayback()
        if !sourceSession.pausePending(), let nativeAttempt { transport.pause(attempt: nativeAttempt) }
        phase = .paused
    }

    public func acceptPlayPause(_ request: PlaybackPlayPauseCommand, attempt: PlayAttempt) -> Bool {
        guard admits(attempt), !isClosed, !isClosing else { return false }
        let command: PlaybackPlayPauseCommand
        switch request {
        case .toggle(let playing): command = playing || wantsPlay ? .pause : .play
        case .play, .pause: command = request
        }
        if command == .pause { pause() }
        else if !wantsPlay || terminalAttemptID != nil {
            let access = accounts.snapshots
            let occurrence = selectionIdentity
            let identity = NSObject()
            controlIdentity = identity
            wantsPlay = true
            control = Task { [weak self] in
                guard let self, self.accounts.snapshots == access, self.selectionIdentity == occurrence,
                      self.nativeAttempt == attempt, !Task.isCancelled else {
                    if self?.controlIdentity === identity { self?.control = nil; self?.controlIdentity = nil }
                    return
                }
                do {
                    let authorized = try await self.isCurrentMediaAuthorized()
                    guard self.controlIdentity === identity, self.accounts.snapshots == access,
                          self.selectionIdentity == occurrence, self.nativeAttempt == attempt,
                          !Task.isCancelled else { return }
                    guard authorized else {
                        self.retireSelection(reason: .ui)
                        self.beginPrepareCurrent(automatic: false)
                        return
                    }
                    if self.terminalAttemptID != nil, self.phase != .ended {
                        do { try await self.prepareCurrent() } catch {}
                    } else {
                        let terminal = self.terminalAttemptID
                        self.terminalAttemptID = nil
                        if !self.transport.resume(attempt: attempt) { self.terminalAttemptID = terminal }
                    }
                } catch {
                    if self.restrictedSkipIdentity == nil { self.report(error) }
                }
                if self.controlIdentity === identity { self.control = nil; self.controlIdentity = nil }
            }
        }
        return true
    }

    private func admits(_ attempt: PlayAttempt) -> Bool {
        attempt.owner == "music" && nativeAttempt == attempt && candidate?.resourceId == attempt.resourceID
    }
    public func acceptPrevious(_ attempt: PlayAttempt) -> Bool { admits(attempt) && requestPrevious() }
    public func acceptNext(_ attempt: PlayAttempt) -> Bool { admits(attempt) && requestNext() }
    @discardableResult public func requestPrevious() -> Bool { navigate(.previous) }
    @discardableResult public func requestNext() -> Bool { navigate(.next) }

    var navigationTask: Task<Void, Never>? { navigation }

    @discardableResult
    func requestNavigation(_ direction: MusicDirection,
                           onSelection: @escaping @MainActor (MusicQueueEntry) -> Void,
                           onCompletion: @escaping @MainActor () -> Void) -> Bool {
        navigate(direction, onSelection: onSelection, onCompletion: onCompletion)
    }

    private func advanceAfterNaturalEnd(attemptID: String, occurrenceID: String) {
        guard !isClosed, !isClosing else {
            endTransitionBackgroundTask()
            transport.releasePreservedSession()
            return
        }
        let access = accounts.snapshots
        let identity = NSObject()
        navigationIdentity = identity
        isNavigating = true
        let work = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.navigationIdentity === identity {
                    self.navigation = nil
                    self.navigationIdentity = nil
                    self.isNavigating = false
                }
            }
            do {
                try self.accounts.check(access)
                let outcome = try await self.queue.advanceAutomatic(fromOccurrenceID: occurrenceID)
                switch outcome {
                case .advanced, .skipped:
                    break
                case .noNext:
                    if self.candidate?.attemptId == attemptID || (self.candidate == nil && !self.wantsPlay) {
                        self.endTransitionBackgroundTask()
                        self.transport.releasePreservedSession()
                    }
                }
            } catch {
                if self.candidate?.attemptId == attemptID || (self.candidate == nil && !self.wantsPlay) {
                    self.endTransitionBackgroundTask()
                    self.transport.releasePreservedSession()
                }
                self.report(error)
            }
        }
        navigation = work
    }

    private func navigate(_ direction: MusicDirection,
                          onSelection: (@MainActor (MusicQueueEntry) -> Void)? = nil,
                          onCompletion: (@MainActor () -> Void)? = nil) -> Bool {
        guard direction == .next ? canNext : canPrevious else { return false }
        let access = accounts.snapshots
        let identity = NSObject()
        navigationIdentity = identity
        isNavigating = true
        let work = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.navigationIdentity === identity {
                    self.navigation = nil
                    self.navigationIdentity = nil
                    self.isNavigating = false
                }
                onCompletion?()
            }
            do {
                try self.accounts.check(access)
                try await self.queue.advance(direction, automatic: false, onSelection: onSelection)
            } catch {
                self.report(error)
            }
        }
        navigation = work
        return true
    }

    @discardableResult public func seek(to seconds: Double) -> Bool {
        guard !isClosed, !isClosing, let nativeAttempt, terminalAttemptID == nil || phase == .ended else { return false }
        guard transport.seek(to: seconds, attempt: nativeAttempt) else { return false }
        terminalAttemptID = nil
        feedback.discontinuity()
        return true
    }

    /// Same-occurrence EOF repeat: resume the live native attempt from 0 so the
    /// decoder session and its active cache sink survive without a new search.
    func replayEndedOccurrence(_ id: String) async -> Bool {
        guard !isClosed, !isClosing, phase == .ended, let nativeAttempt, let candidate,
              candidate.occurrenceId == id,
              terminalAttemptID == candidate.attemptId, transport.isCurrent(nativeAttempt),
              !queue.queueState.failed.contains(id) else { return false }
        guard (try? await isCurrentMediaAuthorized()) == true else { return false }
        guard !isClosed, !isClosing, phase == .ended,
              self.nativeAttempt == nativeAttempt,
              self.candidate?.attemptId == candidate.attemptId,
              transport.isCurrent(nativeAttempt) else { return false }
        wantsPlay = true
        automatic = true
        terminalAttemptID = nil
        guard transport.resume(attempt: nativeAttempt) else {
            terminalAttemptID = candidate.attemptId
            return false
        }
        return true
    }

    public func onOutputUnavailable() {
        guard !isClosed, !isClosing else { return }
        guard nativeAttempt != nil || wantsPlay || sourceSession.isResolving || queue.isChangingQueue else { return }
        pause()
    }

    public func onPlayback(_ event: PlaybackEvent) {
        guard !isClosed, event.attempt.owner == "music", event.snapshot.owner == "music",
              let candidate, candidate.resourceId == event.attempt.resourceID,
              event.snapshot.resourceID == candidate.resourceId else { return }
        if let nativeAttempt, nativeAttempt != event.attempt { return }
        if nativeAttempt == nil {
            guard pendingResourceID == event.attempt.resourceID else { return }
            nativeAttempt = event.attempt
        }
        if event.kind == .stopped || event.kind == .replaced {
            let wasEnded = (phase == .ended)
            let wasTerminal = (terminalAttemptID == candidate.attemptId)
            if !wasTerminal {
                clock.position = event.position
                if event.discontinuity && !transport.isSeeking { seekEvents.send() }
                clock.duration = event.snapshot.duration
                clock.rate = event.rate
            }
            nativeAttempt = nil
            pendingResourceID = nil
            activeAudioDelivery = nil
            sourceSession.updateActiveAudioDelivery(nil)
            sourceSession.cancelSelection()
            queue.cancelPendingPlayback()
            byteUpdates?.cancel()
            byteUpdates = nil
            phase = .idle
            wantsPlay = false
            terminalAttemptID = nil
            if !wasTerminal {
                let fact = MusicPlaybackFact(attemptId: candidate.attemptId, occurrenceId: candidate.occurrenceId,
                    resourceId: candidate.resourceId, kind: .stopped, position: event.position, duration: event.snapshot.duration)
                enqueue(fact, event: event)
            } else if wasEnded {
                let stoppedFact = MusicPlaybackFact(attemptId: candidate.attemptId, occurrenceId: candidate.occurrenceId,
                    resourceId: candidate.resourceId, kind: .stopped, position: 0, duration: event.snapshot.duration)
                enqueue(stoppedFact, event: nil)
            }
            return
        }
        guard terminalAttemptID != candidate.attemptId else { return }
        let kind: MusicPlaybackFact.Kind
        switch event.kind {
        case .played: kind = .playing
        case .progress: kind = .progress
        case .paused: kind = .paused
        case .ended: kind = .ended
        case .failed: kind = .failed
        case .replaced, .stopped: kind = .stopped
        case .prepared: kind = .ready
        case .preparing:
            if phase != event.snapshot.phase { phase = event.snapshot.phase }
            return
        }
        let streamInfo: AudioMeasuredStreamInfo? = (kind == .playing || kind == .ready) ? transport.activeAudioStreamInfo : nil
        let isCorruptMedia: Bool
        if kind == .failed, let failureError = event.error ?? transport.lastError {
            isCorruptMedia = MusicSourceSessionController.isCorruptMediaError(failureError)
        } else {
            isCorruptMedia = false
        }
        let fact = MusicPlaybackFact(attemptId: candidate.attemptId, occurrenceId: candidate.occurrenceId,
            resourceId: candidate.resourceId, kind: kind, position: event.position, duration: event.snapshot.duration,
            streamInfo: streamInfo, isCorruptMedia: isCorruptMedia)
        if kind == .failed, sourceSession.recover(fact) {
            _ = feedback.consume(event, candidate: candidate, automatic: automatic, continuing: true)
            return
        }
        if phase != event.snapshot.phase { phase = event.snapshot.phase }
        clock.position = event.position
        if event.discontinuity && !transport.isSeeking { seekEvents.send() }
        clock.duration = event.snapshot.duration
        clock.rate = event.rate
        if kind == .paused || kind == .stopped || (kind == .ready && !event.wantsPlayback) { wantsPlay = false }
        if kind == .paused || kind == .failed { queue.cancelHomePlayback() }
        if kind == .failed {
            endTransitionBackgroundTask()
            transport.releasePreservedSession()
        }
        if kind == .playing {
            endTransitionBackgroundTask()
            restrictedFailed.removeAll()
            queue.beganPlayback(.init(occurrenceID: candidate.occurrenceId, nativeAttemptID: event.attempt.id))
        }
        if [.stopped, .ended, .failed].contains(kind) { terminalAttemptID = candidate.attemptId }
        enqueue(fact, event: event)
        if kind == .stopped {
            queue.cancelPendingPlayback()
            nativeAttempt = nil
            pendingResourceID = nil
            sourceSession.cancelSelection()
            activeAudioDelivery = nil
            sourceSession.updateActiveAudioDelivery(nil)
            byteUpdates?.cancel()
        }
    }

    public func onPlayback(_ fact: MusicPlaybackFact) {
        guard candidate?.attemptId == fact.attemptId else { return }
        if fact.kind == .failed, sourceSession.recover(fact) { return }
        clock.position = fact.position
        if let duration = fact.duration { clock.duration = duration }
        enqueue(fact, event: nil)
    }

    private func enqueue(_ fact: MusicPlaybackFact, event: PlaybackEvent?) {
        let playbackCandidate = candidate
        if fact.kind == .ended {
            beginTransitionBackgroundTask()
            advanceAfterNaturalEnd(attemptID: fact.attemptId, occurrenceID: fact.occurrenceId)
        }
        if let event, let playbackCandidate {
            _ = feedback.consume(event, candidate: playbackCandidate, automatic: automatic)
        }
        let previous = factTail
        let access = accounts.snapshots
        factTail = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            do {
                try self.accounts.check(access)
                let accepted = try await self.services.playbackSession.record(fact)
                guard accepted, self.candidate?.attemptId == fact.attemptId else { return }
                if fact.kind == .playing || fact.kind == .failed {
                    try await self.queue.refresh()
                }
            } catch {
                let failure = MusicServiceError.sanitized(error)
                if self.accounts.snapshots == access, self.candidate?.attemptId == fact.attemptId,
                   ![.staleResult, .targetChanged, .closed, .cancelled].contains(failure) {
                    self.report(failure)
                }
            }
        }
    }

    func finishFailedFact(_ fact: MusicPlaybackFact) { enqueue(fact, event: nil) }
    @discardableResult
    func sourceFailed(_ error: Error, automatic: Bool = true) -> Bool {
        queue.cancelHomePlayback()
        if automatic, let noCopyright = error as? MusicNoCopyrightError {
            publishError(noCopyright.localizedDescription)
            if let occurrence = selectionIdentity, beginNoCopyrightSkip(occurrence: occurrence) {
                return true
            }
            endTransitionBackgroundTask()
            transport.releasePreservedSession()
            return true
        }
        if automatic, let occurrence = selectionIdentity, let restricted = restrictedFailure(error),
           beginRestrictedSkip(failure: restricted, occurrence: occurrence) {
            return true
        }
        endTransitionBackgroundTask()
        transport.releasePreservedSession()
        phase = .failed
        report(error)
        if let occurrence = selectionIdentity, queue.canExtendRecommendationTail {
            Task { [weak self] in
                guard let self else { return }
                _ = try? await self.services.playbackSession.recordSourceFailure(occurrenceID: occurrence)
                _ = try? await self.queue.refreshRecommendations()
            }
        }
        return false
    }

    @discardableResult
    private func beginNoCopyrightSkip(occurrence: String) -> Bool {
        guard !isClosed, !isClosing else { return false }
        if restrictedSkipIdentity != nil { return true }
        restrictedFailed.insert(occurrence)
        let excluded = restrictedFailed
        let access = accounts.snapshots
        let identity = NSObject()
        restrictedSkipIdentity = identity
        isNavigating = true
        restrictedSkip = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.restrictedSkipIdentity === identity {
                    self.restrictedSkipIdentity = nil
                    self.restrictedSkip = nil
                    if self.navigation == nil { self.isNavigating = false }
                }
            }
            do {
                try Task.checkCancellation()
                try self.accounts.check(access)
                let outcome = try await self.queue.advanceSkippingRestricted(excluding: excluded, expectedOccurrenceID: occurrence)
                switch outcome {
                case .advanced, .skipped:
                    break
                case .noNext:
                    self.phase = .failed
                    self.endTransitionBackgroundTask()
                    self.transport.releasePreservedSession()
                }
            } catch {
                let failure = MusicServiceError.sanitized(error)
                if failure != .cancelled {
                    self.endTransitionBackgroundTask()
                    self.transport.releasePreservedSession()
                    self.report(failure)
                }
            }
        }
        return true
    }

    private func cancelRestrictedSkip() {
        guard restrictedSkipIdentity != nil else { return }
        restrictedSkip?.cancel()
        restrictedSkip = nil
        restrictedSkipIdentity = nil
        if navigation == nil { isNavigating = false }
    }

    private func restrictedFailure(_ error: Error) -> MusicServiceError? {
        let failure = MusicServiceError.sanitized(error)
        return failure == .previewOnly || failure == .permissionDenied ? failure : nil
    }

    /// Silently steps forward past a preview-only / permission-denied track. The
    /// chain ends on the final restricted track when no eligible entry remains, at
    /// which point the failure is surfaced once.
    private func beginRestrictedSkip(failure: MusicServiceError, occurrence: String) -> Bool {
        guard !isClosed, !isClosing else { return false }
        if restrictedSkipIdentity != nil { return true }
        restrictedFailed.insert(occurrence)
        let excluded = restrictedFailed
        let access = accounts.snapshots
        let identity = NSObject()
        restrictedSkipIdentity = identity
        isNavigating = true
        restrictedSkip = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.restrictedSkipIdentity === identity {
                    self.restrictedSkipIdentity = nil
                    self.restrictedSkip = nil
                    if self.navigation == nil { self.isNavigating = false }
                }
            }
            do {
                try Task.checkCancellation()
                try self.accounts.check(access)
                let outcome = try await self.queue.advanceSkippingRestricted(excluding: excluded, expectedOccurrenceID: occurrence)
                switch outcome {
                case .advanced, .skipped:
                    return
                case .noNext:
                    self.phase = .failed
                    self.endTransitionBackgroundTask()
                    self.transport.releasePreservedSession()
                    self.report(failure)
                    if let occurrence = self.selectionIdentity, self.queue.canExtendRecommendationTail {
                        _ = try? await self.services.playbackSession.recordSourceFailure(occurrenceID: occurrence)
                        _ = try? await self.queue.refreshRecommendations()
                    }
                }
            } catch {
                let sanitized = MusicServiceError.sanitized(error)
                if sanitized != .cancelled {
                    self.phase = .failed
                    self.endTransitionBackgroundTask()
                    self.transport.releasePreservedSession()
                    self.report(sanitized)
                }
            }
        }
        return true
    }
    func report(_ error: Error) {
        if let message = Self.failureMessage(error) { publishError(message) }
    }

    static func failureMessage(_ error: Error) -> String? {
        if let error = error as? PlaybackNetworkError { return error == .cancelled ? nil : error.localizedDescription }
        if let error = error as? NativePlaybackError { return error.localizedDescription }
        let failure = MusicServiceError.sanitized(error)
        return failure.isCancellationError ? nil : failure.localizedDescription
    }

    private func publishError(_ message: String) {
        nextErrorEventID += 1
        lastError = message
        errorEvent = (nextErrorEventID, message)
    }

    private func clearError() {
        lastError = nil
    }

    public func flushPlaybackFacts() async throws {
        await factTail?.value
        try await feedback.flush()
    }

    func retireSelection(reason: MusicPlaybackFeedbackReport.Reason, rejecting: Bool = false,
                         preservingTransition: Bool = false) {
        if !preservingTransition {
            endTransitionBackgroundTask()
            transport.releasePreservedSession()
        }
        preparation?.cancel()
        restoreTask?.cancel()
        restoreTask = nil
        restoredAudioDelivery = nil
        restoredSelection = nil
        sourceSession.cancelSelection()
        clock.position = 0
        clock.buffers = []
        clock.duration = nil
        feedback.invalidate(rejecting: rejecting, reason: reason)
        let old = nativeAttempt
        let retiringAttemptID = candidate?.attemptId
        nativeAttempt = nil
        activeAudioDelivery = nil
        sourceSession.updateActiveAudioDelivery(nil)
        sourceSession.clearActiveSourceTitle()
        pendingResourceID = nil
        candidate = nil
        activeAttemptID = nil
        terminalAttemptID = nil
        byteUpdates?.cancel()
        if let old { transport.stop(attempt: old, releaseSystemSession: !preservingTransition) }
        if let retiringAttemptID {
            let previous = factTail
            factTail = Task { [weak self] in
                await previous?.value
                guard let self else { return }
                await self.services.playbackSession.retireActive(attemptID: retiringAttemptID)
            }
        }
        phase = .idle
    }

    func retireTerminalAttemptForSelection(_ retiring: PlayAttempt) {
        guard nativeAttempt == retiring else { return }
        transport.stop(attempt: retiring, releaseSystemSession: false)
        nativeAttempt = nil
        candidate = nil
        activeAttemptID = nil
        pendingResourceID = nil
        terminalAttemptID = nil
        phase = .idle
        activeAudioDelivery = nil
        sourceSession.updateActiveAudioDelivery(nil)
    }

    public func mediaHandoffCompletion() -> @MainActor () -> Void {
        let access = accounts.snapshots
        let selection = selectionIdentity
        let native = nativeAttempt
        let attempt = activeAttemptID
        return { [weak self] in
            guard let self, self.accounts.snapshots == access, self.selectionIdentity == selection,
                  (self.nativeAttempt == native || self.nativeAttempt == nil), self.activeAttemptID == attempt else { return }
            self.stopForMediaHandoff()
        }
    }

    public func stopForMediaHandoff() {
        endTransitionBackgroundTask()
        transport.releasePreservedSession()
        preparation?.cancel()
        restoreTask?.cancel()
        restoreTask = nil
        restoredAudioDelivery = nil
        restoredSelection = nil
        wantsPlay = false
        restrictedFailed.removeAll()
        cancelRestrictedSkip()
        isNavigating = false
        navigation = nil
        queue.cancelPendingPlayback()
        sourceSession.cancelSelection()
        // Freeze the donor exit before dropping its native address; accepted facts retain their attempt.
        if let nativeAttempt { transport.stop(attempt: nativeAttempt) }
        nativeAttempt = nil
        activeAudioDelivery = nil
        sourceSession.updateActiveAudioDelivery(nil)
        sourceSession.clearActiveSourceTitle()
        pendingResourceID = nil
        phase = .idle
    }

    public func prepareForClose() {
        guard !isClosing, !isClosed else { return }
        isClosing = true
        stopForMediaHandoff()
    }
    public func close() async throws {
        prepareForClose()
        queueSubscription?.cancel()
        queueSubscription = nil
        await sourceSession.waitForRecovery()
        if services.songs.dataDatabase.isAvailable {
            try await flushPlaybackFacts()
            try await feedback.finishForClose(reason: .interrupt)
        } else {
            await factTail?.value
        }
        byteUpdates?.cancel()
        try await services.playbackSession.cancel()
        isClosed = true
    }

    public var debugPlaybackState: DebugJSONValue {
        let song = metadata?.track
        let debug = transport.debugSnapshot()
        let audio = debug["audio"]
        let owned = transport.snapshot.owner == "music"
        let state: String
        switch phase {
        case .idle: state = "stopped"
        case .preparing, .buffering: state = "buffering"
        case .playing: state = transport.isOutputPlaying || transport.wantsPlayback ? "playing" : "paused"
        case .paused: state = "paused"
        case .ended: state = "ended"
        case .failed: state = "error"
        }
        let selection = activePlaybackSelection
        return .object([
            "state": .string(owned ? state : "stopped"),
            "track": song.map { .object(["occurrenceId": .optional(selectionIdentity), "songId": .string($0.songID),
                "title": .string($0.title), "artist": .string($0.artistText), "album": .string($0.album),
                "duration": .number($0.durationSeconds), "artworkUrl": .optional($0.coverURL?.absoluteString)]) } ?? .null,
            "source": selection.map { .object(["installationId": .string($0.installationId),
                "siteId": .string($0.siteId), "sourceKey": .string($0.sourceKey), "quality": .string($0.quality)]) } ?? .null,
            "quality": .string(selection?.quality ?? queue.preferences.requestQuality),
            "rate": .number(owned ? transport.effectiveRate : 1),
            "canSeek": .bool(owned && debug["canSeek"]?.boolValue == true),
            "positionSec": .number(owned ? transport.currentPosition : 0), "durationSec": .optional(clock.duration),
            "bufferedSec": .number(owned ? audio?["bufferedSeconds"]?.doubleValue ?? 0 : 0),
            "underrunCount": .int(owned ? audio?["underrunCount"]?.intValue ?? 0 : 0),
            "inputRoute": .optional(owned ? audio?["inputRoute"]?.stringValue : nil),
            "mode": .string(queue.preferences.mode.title), "modeRaw": .int(queue.preferences.mode.rawValue),
            "queueIndex": .optional(queue.entries.firstIndex { $0.id == selectionIdentity }), "queueCount": .int(queue.entries.count),
            "lyricLine": .optional(metadata?.currentLyricText(at: clock.position)), "lyricCount": .int(metadata?.lyricLines.count ?? 0),
            "sourceTitle": .string(queue.playbackSourceTitle), "isFMActive": .bool(queue.isFMActive),
            "availableOptionsCount": .int(sourceSession.sources.count), "lastError": .optional(lastError)
        ])
    }

    public func debugPerformPlaybackCommand(_ command: String, params: [String: DebugJSONValue]) async throws -> DebugJSONValue {
        switch command {
        case "play":
            if queue.current == nil, let first = queue.entries.first {
                try await queue.selectOccurrence(first.id)
            } else if phase != .playing && phase != .buffering && !(wantsPlay && (phase == .preparing || sourceSession.isResolving || queue.isChangingQueue)) { try await togglePlayback() }
        case "pause": pause()
        case "toggle": try await togglePlayback()
        case "stop": stopForMediaHandoff()
        case "next": try await queue.advance(.next)
        case "previous", "prev": try await queue.advance(.previous)
        case "seek":
            guard let seconds = params["seconds"]?.doubleValue else { throw DebugAPIError.invalidArgument("Missing numeric 'seconds' for seek") }
            guard seek(to: seconds) else { throw DebugAPIError.invalidState("Music playback is not seekable right now") }
        case "mode":
            let mode: MusicPlaybackMode?
            if let raw = params["mode"]?.intValue { mode = MusicPlaybackMode(rawValue: raw) }
            else {
                switch params["mode"]?.stringValue?.lowercased() {
                case "loop", "list", "列表循环": mode = .loop
                case "shuffle", "random", "随机播放": mode = .shuffle
                case "single", "repeat_one", "单曲循环": mode = .single
                default: mode = nil
                }
            }
            guard let mode else { throw DebugAPIError.invalidArgument("Unknown music playback mode") }
            try await queue.setMode(mode)
        case "play_queue_index":
            guard let index = params["index"]?.intValue, queue.entries.indices.contains(index) else {
                throw DebugAPIError.invalidArgument("Queue index out of range")
            }
            try await queue.selectOccurrence(queue.entries[index].id)
        case "select_source":
            let selected: MusicResolvedSource?
            if let index = params["index"]?.intValue { selected = sourceSession.sources.indices.contains(index) ? sourceSession.sources[index] : nil }
            else { selected = sourceSession.sources.first { $0.id == params["id"]?.stringValue || $0.selection.sourceKey == params["id"]?.stringValue } }
            guard let selected else { throw DebugAPIError.notFound("Music source option not found") }
            let quality = params["quality"]?.stringValue ?? selected.selection.quality
            func matches(_ source: MusicResolvedSource) -> Bool {
                source.selection.installationId == selected.selection.installationId &&
                source.selection.generation == selected.selection.generation &&
                source.selection.siteId == selected.selection.siteId &&
                source.selection.sourceKey == selected.selection.sourceKey && source.selection.quality == quality
            }
            if !sourceSession.sources.contains(where: matches) { try await sourceSession.loadMore() }
            guard let source = sourceSession.sources.first(where: matches) else {
                throw DebugAPIError.notFound("Music source option not found for quality: \(quality)")
            }
            try await sourceSession.choose(sourceID: source.id)
        case "start_fm":
            guard let mode = MusicHomeAction.FMMode(rawValue: params["mode"]?.stringValue ?? "DEFAULT") else {
                throw DebugAPIError.invalidArgument("Unknown FM mode")
            }
            try await queue.playHomeAction(.fm(mode: mode, submode: params["submode"]?.stringValue ?? "", entry: nil), title: "私人漫游")
        default: throw DebugAPIError.invalidArgument("Unsupported music playback command: \(command)")
        }
        return debugPlaybackState
    }
}
#endif
