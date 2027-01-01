// SPDX-License-Identifier: GPL-3.0-only
#if os(iOS)
import Combine
import Foundation
import MeowMusicNativeService
import MeowMusicPlatform
import MeowPlayback

@MainActor
public final class MusicSourceSessionController: ObservableObject {
    public enum Intent: Equatable {
        case automatic
        case quality(String)
        case candidate(String)
    }
    @Published public private(set) var activeAudioDelivery: MusicAudioDelivery?
    @Published public private(set) var activeSourceTitle: String?
    @Published public private(set) var sources: [MusicResolvedSource] = []
    @Published public private(set) var isResolving = false
    @Published public private(set) var hasMore = true
    @Published public private(set) var lastError: String?
    public func updateActiveAudioDelivery(_ delivery: MusicAudioDelivery?) { if activeAudioDelivery != delivery { activeAudioDelivery = delivery } }
    public var activeSelection: MusicPlaybackSelection? { playback?.activePlaybackSelection ?? playback?.restoredSelection }
    public var activeAttemptPublisher: AnyPublisher<String?, Never> { playback?.$activeAttemptID.eraseToAnyPublisher() ?? Just(nil).eraseToAnyPublisher() }
    public private(set) var intent = Intent.automatic
    private let services: MusicNativeApplication
    private let queue: MusicQueueController
    private let transport: MusicPlaybackCoordinator
    private weak var playback: MusicPlaybackController?
    private weak var accounts: MusicAccountAccessStore?
    private var session: MusicSourceSession?
    private var updates: Task<Void, Never>?
    private var selection: MusicQueueAuthorization?
    private var matching: Task<MusicPlaybackCandidate, Error>?
    private var preparing: Task<PlaybackPreparedReplacement, Error>?
    private var recovery: Task<Void, Never>?
    private var renewed = Set<String>()
    private var pendingFailure: MusicPlaybackFact?
    private var authorizationObservation: Task<Void, Never>?
    private var titleObservation: Set<AnyCancellable> = []
    private var titleSelection: MusicPlaybackSelection?
    private var titleTask: Task<Void, Never>?
    private var closed = false

    public init(services: MusicNativeApplication, queue: MusicQueueController, transport: MusicPlaybackCoordinator) {
        self.services = services
        self.queue = queue
        self.transport = transport
    }

    var resolver: MusicSourceResolver { services.resolver }
    var exclusions: MusicExclusionService { services.exclusions }

    func bind(playback: MusicPlaybackController, accounts: MusicAccountAccessStore) {
        self.playback = playback
        self.accounts = accounts
        titleObservation = [
            playback.$activeAttemptID.receive(on: RunLoop.main).sink { [weak self] _ in self?.syncActiveSourceTitle() },
            playback.$activeAudioDelivery.receive(on: RunLoop.main).sink { [weak self] _ in self?.syncActiveSourceTitle() },
            playback.$phase.receive(on: RunLoop.main).sink { [weak self] _ in self?.syncActiveSourceTitle() }
        ]
    }

    func syncActiveSourceTitle() {
        let selection = activeSelection
        guard selection != titleSelection else { return }
        titleSelection = selection
        titleTask?.cancel()
        titleTask = nil
        guard let selection else { activeSourceTitle = nil; return }
        let resolver = self.resolver
        titleTask = Task { [weak self] in
            let title = await resolver.displayTitle(for: selection)
            guard !Task.isCancelled, let self, self.titleSelection == selection else { return }
            self.activeSourceTitle = title
        }
    }

    private func currentSession() async throws -> MusicSourceSession {
        guard let occurrence = queue.current?.id else { throw MusicServiceError.notFound }
        let value = try await services.resolver.sourceSession(occurrenceID: occurrence)
        if session !== value {
            updates?.cancel()
            session = value
            let stream = await value.updates()
            updates = Task { [weak self] in
                do {
                    for try await snapshot in stream {
                        guard let self, self.session === value, !self.closed, !Task.isCancelled else { return }
                        self.sources = snapshot.sources
                        self.hasMore = snapshot.hasMore
                    }
                } catch { if !Task.isCancelled, MusicServiceError.sanitized(error) != .cancelled { self?.lastError = MusicServiceError.sanitized(error).localizedDescription } }
            }
        }
        return value
    }

    public func loadMore() async throws {
        let value = try await currentSession()
        let snapshot = try await value.loadMore()
        guard session === value, !closed else { return }
        sources = snapshot.sources
        hasMore = snapshot.hasMore
    }

    public func switchQuality(_ quality: String) async throws { try await select(.quality(quality)) }
    public func choose(sourceID: String) async throws {
        let position = playback?.activeOccurrenceID == queue.current?.id ? playback?.clock.position : nil
        try await select(.candidate(sourceID), position: position, autoplay: playback?.wantsPlayback ?? true)
    }

    private func preflight<T>(_ operation: @MainActor () async throws -> T) async rethrows -> T {
        do { return try await operation() }
        catch {
            playback?.report(error)
            throw error
        }
    }

    func choose(sourceID: String, from inspection: MusicSourceSession) async throws {
        try await preflight {
            let value = try await currentSession()
            if value !== inspection { try await value.include(sourceID: sourceID, from: inspection) }
        }
        try await choose(sourceID: sourceID)
    }

    public func select(_ requested: Intent = .automatic, recovering: Bool = false,
                        position: Double? = nil, autoplay: Bool = true) async throws {
        guard !closed, let playback, let occurrence = queue.current?.id else {
            if !recovering { playback?.report(MusicServiceError.closed) }
            throw MusicServiceError.closed
        }
        let own = accounts?.snapshots
        let oldNative = playback.nativeAttempt
        var expectedNative = oldNative
        let oldCandidate = playback.candidate
        let oldMatch = matching
        let oldPreparation = preparing
        selection?.revoke()
        preparing?.cancel()
        let permission = MusicQueueAuthorization()
        selection = permission
        isResolving = false
        lastError = nil
        var committed = false
        var prepared: PlaybackPreparedReplacement?
        var candidate: MusicPlaybackCandidate?
        defer {
            if !committed { prepared?.cancel() }
            if selection === permission {
                matching = nil
                preparing = nil
                selection = nil
                isResolving = recovery != nil
            }
            permission.revoke()
        }
        func check() throws {
            try permission.check()
            guard !closed, accounts?.snapshots == own, queue.current?.id == occurrence,
                  selection === permission, playback.nativeAttempt == expectedNative else { throw MusicServiceError.staleResult }
        }
        do {
            matching = nil
            if case .success(let old)? = await oldPreparation?.result { old.cancel() }
            try check()
            var value: MusicSourceSession?
            if case .automatic = requested, !recovering {
                candidate = try await services.playbackSession.prepareAnyCachedSource(occurrenceID: occurrence)
                try check()
                if candidate != nil { isResolving = false }
            }
            if candidate == nil {
                isResolving = true
                value = try await currentSession()
                try check()
                if !recovering {
                    await value?.beginSelection()
                    renewed = []
                }
            }
            while true {
                try check()
                if candidate == nil {
                    guard let session = value else { throw MusicServiceError.staleResult }
                    let request = Task {
                        switch requested {
                        case .automatic: return try await session.match(quality: nil)
                        case .quality(let quality): return try await session.match(quality: quality)
                        case .candidate(let id): return try await session.adopt(sourceID: id)
                        }
                    }
                    matching = request
                    candidate = try await request.value
                }
                guard let resolved = candidate else { throw MusicServiceError.sourceUnavailable }
                try check()
                let start = pendingFailure?.position ?? position
                let selected = start.map { resolved.starting(at: $0) } ?? resolved
                candidate = selected
                do {
                    let resource = try selected.resource()
                    let donor = (playback.phase != .ended && playback.terminalAttemptID == nil)
                        ? oldNative.flatMap { transport.isCurrent($0) ? $0 : nil } : nil
                    if let oldNative, donor == nil {
                        playback.retireTerminalAttemptForSelection(oldNative)
                        expectedNative = nil
                    }
                    try check()
                    let wantsPlayback = playback.wantsPlayback
                    let mediaTask = Task {
                        if let donor { return try await self.transport.prepareReplacement(resource: resource, replacing: donor) }
                        return try await self.transport.preparePlayback(resource: resource, owner: "music",
                            autoplay: wantsPlayback)
                    }
                    preparing = mediaTask
                    prepared = try await withTaskCancellationHandler {
                        try await mediaTask.value
                    } onCancel: { mediaTask.cancel() }
                    guard let prepared else { throw MusicServiceError.staleResult }
                    try check()
                    try validatePrepared(selected, prepared: prepared)
                    try check()
                    try await services.playbackSession.activateSource(attemptID: selected.attemptId)
                    try check()
                    try await transport.synchronizeReplacement(prepared)
                    try check()
                    try validatePrepared(selected, prepared: prepared)
                    try selected.fileAuthorization?.check()
                    try selected.playbackAuthorization?.check()
                    let previous = playback.candidate
                    playback.beginAdmission(selected)
                    do {
                        let started = try permission.perform { try self.transport.commitReplacement(prepared, autoplay: playback.wantsPlayback) }
                        playback.completeAdmission(selected, native: started)
                        let shouldPlay = playback.wantsPlayback
                        if !shouldPlay { transport.pause(attempt: started) }
                        intent = requested
                        committed = true
                        pendingFailure = nil
                        observeAuthorization(selected, native: started)
                        return
                    } catch {
                        playback.restoreAdmission(previous, native: oldNative)
                        throw error
                    }
                } catch {
                    try check()
                    let failure = MusicServiceError.sanitized(error)
                    let contentOrDecodeFailure = MusicSourceFailureClassifier.isContentFailure(failure) || Self.isCorruptMediaError(error)
                    let seekOnlyFailure = (error as? NativePlaybackError) == .seekFailed || (error as? NativePlaybackError) == .seekTimedOut
                    let seeking = !recovering && !contentOrDecodeFailure && (prepared?.hasAttemptedSeek == true || seekOnlyFailure)
                    prepared?.cancel()
                    prepared = nil
                    if selected.isCachedAudio && Self.isCorruptMediaError(error) {
                        await services.playbackSession.evictCachedSource(attemptID: selected.attemptId)
                    }
                    await services.playbackSession.discardSource(attemptID: selected.attemptId)
                    candidate = nil
                    if seeking { throw error }
                    guard MusicSourceFailureClassifier.mayTryAnother(failure) || MusicSourceFailureClassifier.isContentFailure(failure) || error is NativePlaybackError || error is PlaybackNetworkError else { throw error }
                    if value == nil {
                        value = try await currentSession()
                        await value?.beginSelection()
                    }
                    // Media rejection exhausts peers within this selection; a healthy donor remains untouched.
                    await value?.rejectMedia(selected)
                    if case .candidate = requested { throw error }
                    if let pendingFailure, let oldCandidate {
                        await value?.rejectMedia(oldCandidate)
                    }
                }
            }
        } catch {
            if let candidate { await services.playbackSession.discardSource(attemptID: candidate.attemptId) }
            if !permission.isActive { throw MusicServiceError.cancelled }
            if selection === permission {
                lastError = MusicPlaybackController.failureMessage(error)
                if recovering { throw error }
                if expectedNative == nil || pendingFailure != nil {
                    if case .automatic = requested { playback.sourceFailed(error, automatic: true) }
                    else { playback.sourceFailed(error, automatic: false) }
                } else {
                    playback.report(error)
                }
            }
            throw error
        }
    }

    public var canRejectCurrentSource: Bool {
        playback?.candidate?.occurrenceId == queue.current?.id && playback?.nativeAttempt != nil
    }

    public func rejectCurrentSource() async throws {
        let (quality, position, playing) = try await preflight {
            guard let playback, let candidate = playback.candidate, let current = queue.current else {
                throw MusicServiceError.notFound
            }
            let quality = candidate.delivery?.quality ?? candidate.resolvedSelection.quality
            let position = playback.clock.position
            let playing = playback.wantsPlayback
            playback.retireSelection(reason: .interrupt, rejecting: true)
            try await services.exclusions.excludeSource(songID: current.songID,
                provider: candidate.resolvedSelection.installationId, platform: candidate.resolvedSelection.siteId)
            try await services.playbackSession.cancel(attemptID: candidate.attemptId)
            return (quality, position, playing)
        }
        try await select(.quality(quality), position: position, autoplay: playing)
    }

    public func excludeRecording(_ source: MusicResolvedSource) async throws {
        let replacement: (Double, Bool)? = try await preflight {
            guard let current = queue.current else { throw MusicServiceError.notFound }
            let matchingCurrent: (attemptId: String, position: Double, playing: Bool)?
            if let playback, let candidate = playback.candidate,
               source.selection.sourceKey == candidate.resolvedSelection.sourceKey {
                matchingCurrent = (candidate.attemptId, playback.clock.position, playback.wantsPlayback)
            } else {
                matchingCurrent = nil
            }
            try await services.exclusions.excludeRecordingSource(songID: current.songID, sourceKey: source.selection.sourceKey)
            let value = try await currentSession()
            try await value.reject(sourceKey: source.selection.sourceKey)
            guard let matchingCurrent else { return nil }
            if let playback, playback.candidate?.attemptId == matchingCurrent.attemptId {
                playback.retireSelection(reason: .interrupt, rejecting: true)
            }
            try await services.playbackSession.cancel(attemptID: matchingCurrent.attemptId)
            return (matchingCurrent.position, matchingCurrent.playing)
        }
        if let (position, playing) = replacement {
            try await select(.automatic, position: position, autoplay: playing)
        }
    }

    public func reject(_ source: MusicResolvedSource) async throws {
        if playback?.candidate?.resolvedSelection.sourceKey == source.selection.sourceKey {
            try await rejectCurrentSource()
        } else {
            let value = try await currentSession()
            try await value.reject(sourceKey: source.selection.sourceKey)
        }
    }

    func recover(_ fact: MusicPlaybackFact) -> Bool {
        guard let playback, let previous = playback.candidate, fact.kind == .failed else { return false }
        if selection != nil {
            pendingFailure = fact
            return true
        }
        guard recovery == nil else { return true }
        let own = accounts?.snapshots
        let occurrence = queue.current?.id
        let desired = intent
        let playing = playback.wantsPlayback
        var failureError: Error = MusicServiceError.sourceUnavailable
        let key = previous.resolvedSelection.installationId + previous.resolvedSelection.sourceKey + previous.resolvedSelection.quality
        let mayRenew = !previous.isCachedAudio && previous.resolvedSelection.installationId.hasPrefix("official:") && renewed.insert(key).inserted
        let isCorruptCached = previous.isCachedAudio && fact.isCorruptMedia
        isResolving = true
        recovery = Task { [weak self] in
            guard let self else { return }
            defer {
                self.recovery = nil
                self.isResolving = self.selection != nil
            }
            do {
                guard self.accounts?.snapshots == own, self.queue.current?.id == occurrence else { throw MusicServiceError.staleResult }
                if isCorruptCached {
                    await self.services.playbackSession.evictCachedSource(attemptID: previous.attemptId)
                }
                if mayRenew {
                    do {
                        let renewed = try await self.services.playbackSession.recoverPlayback(attemptID: previous.attemptId)
                        guard playback.candidate?.attemptId == previous.attemptId else { throw MusicServiceError.staleResult }
                        try await self.installRecovery(renewed.starting(at: fact.position), autoplay: playing, own: own, occurrence: occurrence)
                        return
                    } catch {
                        failureError = error
                        let failure = MusicServiceError.sanitized(error)
                        guard MusicSourceFailureClassifier.mayTryAnother(failure) || MusicSourceFailureClassifier.isContentFailure(failure) || error is NativePlaybackError || error is PlaybackNetworkError else { throw error }
                        self.lastError = MusicPlaybackController.failureMessage(error)
                    }
                }
                let value = try await self.currentSession()
                await value.rejectMedia(previous)
                if case .candidate = desired { throw failureError }
                guard !Task.isCancelled, self.accounts?.snapshots == own, self.queue.current?.id == occurrence else { throw MusicServiceError.cancelled }
                try await self.select(desired, recovering: true, position: fact.position, autoplay: playing)
            } catch {
                guard !Task.isCancelled, self.accounts?.snapshots == own, self.queue.current?.id == occurrence else { return }
                playback.sourceFailed(error, automatic: desired == .automatic)
                playback.finishFailedFact(fact)
            }
        }
        return true
    }

    private func installRecovery(_ candidate: MusicPlaybackCandidate, autoplay: Bool, own: [MusicAccountPlatform: MusicAccountSnapshot]?, occurrence: String?) async throws {
        guard let playback else { throw MusicServiceError.closed }
        let old = playback.nativeAttempt
        let previous = playback.candidate
        let resource = try candidate.resource()
        let media: PlaybackPreparedReplacement
        let wantsPlayback = playback.wantsPlayback
        if let old, transport.isCurrent(old) { media = try await transport.prepareReplacement(resource: resource, replacing: old) }
        else { media = try await transport.preparePlayback(resource: resource, owner: "music", autoplay: wantsPlayback) }
        do {
            guard !Task.isCancelled, accounts?.snapshots == own, queue.current?.id == occurrence else { throw MusicServiceError.cancelled }
            try validatePrepared(candidate, prepared: media)
            try await services.playbackSession.activateSource(attemptID: candidate.attemptId)
            guard !Task.isCancelled, accounts?.snapshots == own, queue.current?.id == occurrence else { throw MusicServiceError.cancelled }
            try await transport.synchronizeReplacement(media)
            try validatePrepared(candidate, prepared: media)
            guard !Task.isCancelled, accounts?.snapshots == own, queue.current?.id == occurrence else { throw MusicServiceError.cancelled }
            playback.beginAdmission(candidate)
            let native = try transport.commitReplacement(media, autoplay: playback.wantsPlayback)
            playback.completeAdmission(candidate, native: native)
            let shouldPlay = playback.wantsPlayback
            if !shouldPlay { transport.pause(attempt: native) }
            observeAuthorization(candidate, native: native)
        } catch {
            media.cancel()
            playback.restoreAdmission(previous, native: old)
            await services.playbackSession.discardSource(attemptID: candidate.attemptId)
            throw error
        }
    }


    static func isCorruptMediaError(_ error: Error) -> Bool {
        if error is CancellationError || error is PlaybackNetworkError { return false }
        if let native = error as? NativePlaybackError {
            switch native {
            case .preparationFailed, .playbackFailed:
                return true
            case .outputFailed, .audioSessionUnavailable, .audioSessionDeactivationFailed,
                 .mediaServicesReset, .resourceReleaseFailed, .seekFailed, .seekTimedOut:
                return false
            }
        }
        return false
    }

    private func validatePrepared(_ candidate: MusicPlaybackCandidate, prepared: PlaybackPreparedReplacement) throws {
        if !candidate.isCachedAudio {
            let song = queue.tracksByID[queue.current?.songID ?? ""]
            let baseline = song?.baselineDuration ?? song?.durationSeconds
            if let baseline, baseline > 0, let decoded = prepared.duration, decoded > 0,
               abs(decoded - baseline) > 10 {
                prepared.cancel()
                throw MusicServiceError.invalidMediaCandidate
            }
        }
        if !candidate.isCachedAudio && candidate.byteSource == nil, let expiresAt = candidate.expiresAt,
           expiresAt <= Date().timeIntervalSince1970 * 1000 {
            prepared.cancel()
            throw MusicServiceError.invalidMediaCandidate
        }
    }

    private func observeAuthorization(_ candidate: MusicPlaybackCandidate, native: PlayAttempt) {
        authorizationObservation?.cancel()
        guard let permission = candidate.playbackAuthorization ?? candidate.fileAuthorization else { return }
        let stream = permission.revocations()
        authorizationObservation = Task { [weak self] in
            for await _ in stream {
                guard let self, !Task.isCancelled, self.playback?.nativeAttempt == native else { return }
                self.playback?.retireSelection(reason: .interrupt)
                self.lastError = MusicServiceError.staleAccess.localizedDescription
                return
            }
        }
    }

    func pausePending() -> Bool {
        guard recovery != nil || selection != nil else { return false }
        if let native = playback?.nativeAttempt { transport.pause(attempt: native) }
        return true
    }

    func cancelSelection() {
        selection?.revoke()
        selection = nil
        preparing?.cancel()
        preparing = nil
        matching?.cancel()
        matching = nil
        recovery?.cancel()
        recovery = nil
        pendingFailure = nil
        isResolving = false
    }

    func clearActiveSourceTitle() {
        titleSelection = nil
        titleTask?.cancel()
        titleTask = nil
        activeSourceTitle = nil
    }

    func waitForRecovery() async { await recovery?.value }

    func close() async {
        closed = true
        let oldMatching = matching
        let oldPreparing = preparing
        let oldRecovery = recovery
        cancelSelection()
        clearActiveSourceTitle()
        titleObservation.removeAll()
        authorizationObservation?.cancel()
        updates?.cancel()
        await session?.close()
        _ = await oldMatching?.result
        _ = await oldPreparing?.result
        await oldRecovery?.value
    }
}

private extension MusicPlaybackCandidate {
    func starting(at position: Double) -> Self {
        .init(attemptId: attemptId, occurrenceId: occurrenceId, resourceId: resourceId, url: url,
            headers: headers, title: title, startPosition: position, requestedQuality: requestedQuality,
            resolvedSelection: resolvedSelection, expiresAt: expiresAt, fileAuthorization: fileAuthorization,
            delivery: delivery, playbackAuthorization: playbackAuthorization, byteSource: byteSource)
    }
}
#endif
