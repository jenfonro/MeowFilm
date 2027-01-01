#if os(iOS) || os(macOS)
import Foundation
import MeowContracts

/// Shared attempt ownership, command routing and publication for native outputs.
@MainActor
final class PlaybackCoordinatorCore {
    let ownership: PlaybackOwnershipCoordinator
    let owners = PlaybackOwnerRouter()
    var state = PlaybackStateMachine()
    var systemMetadata = PlaybackNowPlayingMetadataState()
    var activeToken: UUID?
    private let volumeOwner: PlaybackVolumeOwner
    private final class SeekCompletions: @unchecked Sendable {
        var entries: [(id: UUID, completion: @MainActor () -> Void)] = []
        var pending: [@MainActor () -> Void] = []
        var delivering = false

        @MainActor func finish(except id: UUID? = nil) {
            pending += entries.filter { $0.id != id }.map(\.completion)
            entries.removeAll { $0.id != id }
        }

        @MainActor func deliver() {
            guard !delivering else { return }
            delivering = true
            var index = 0
            while index < pending.count {
                let completion = pending[index]
                index += 1
                completion()
            }
            pending.removeAll(); delivering = false
        }
    }
    private nonisolated let seekCompletions = SeekCompletions()
    var onPublish: (@MainActor () -> Void)!
    var onDrive: (@MainActor (UUID) -> Void)!
    var onFailure: (@MainActor (Error, UUID) -> Void)!
    var onTeardown: (@MainActor (PlayAttempt) async -> Void)!
    var onPause: (@MainActor () -> Bool)!
    var onResume: (@MainActor () -> Bool)!
    var onStop: (@MainActor () -> Void)!
    var onSeek: (@MainActor (Double) -> Bool)!
    var onExternalPlaybackIntent: (@MainActor (PlayAttempt, Bool) -> Void)?
    var onInterrupt: (@MainActor () -> Void)!
    var rate: (@MainActor () -> Double)!
    var visible: @MainActor () -> Bool = { true }

    init(ownership: PlaybackOwnershipCoordinator, volumeOwner: PlaybackVolumeOwner) {
        self.ownership = ownership; self.volumeOwner = volumeOwner
        owners.onBindingsChanged = { [weak self] in self?.syncNowPlaying(forceTimeSync: false) }
    }

    func claimOwnership(owner: String, attempt: PlayAttempt) async {
        await ownership.claimOwnership(
            owner: owner, attempt: attempt,
            onTeardown: { [weak self] in await self?.onTeardown(attempt) },
            onSystemEvent: { [weak self] in self?.handleSystemEvent($0, generation: $1) },
            onCommand: { [weak self] in self?.handleSystemCommand($0, generation: $1, route: $2) ?? false },
            onNavigation: { [weak self] in self?.owners.perform($0) ?? false },
            onOutputUnavailable: { [weak self] in
                guard let self else { return }
                if self.onPause() { self.publishExternalPlaybackIntent() }
                self.owners.outputUnavailable()
            }
        )
    }

    @discardableResult
    func resume(attempt: PlayAttempt?, userInitiated: Bool, forceTimeSync: Bool) -> Bool {
        if let attempt, state.attempt != attempt { return false }
        let needsAudioAdmission = !ownership.isAudioSessionActiveOnMain
        guard let token = activeToken, state.resume(userInitiated: userInitiated, requiresAudioAdmission: needsAudioAdmission) else { return false }
        if state.requestsAudioAdmission { admitAudio(token: token, activate: true, forceTimeSync: forceTimeSync) }
        else { onDrive(token) }
        publish(forceTimeSync: forceTimeSync)
        return true
    }

    private func admitAudio(token: UUID, activate: Bool, forceTimeSync: Bool) {
        let owner = state.attempt?.owner ?? volumeOwner.rawValue
        Task { [weak self] in
            guard let self else { return }
            do {
                try await ownership.prepareAudioAdmission(for: owner)
                guard activeToken == token else { return }
                if activate { state.audioSessionActivated(generation: token) }
                onDrive(token)
            } catch {
                guard activeToken == token else { return }
                state.audioSessionUnavailable(generation: token)
            }
            publish(forceTimeSync: forceTimeSync)
        }
    }

    func requestSeek(to position: Double, completion: (@MainActor () -> Void)?) -> Bool {
        guard state.requestSeek(to: position), let seek = state.pendingSeek else { return false }
        if let completion { seekCompletions.entries.append((seek.id, completion)) }
        return true
    }

    func saveVolume(_ value: Double, owner: String? = nil) {
        let owner = owner ?? volumeOwner.rawValue
        Task { [ownership] in await ownership.saveVolume(value, for: owner) }
    }

    func handleSystemEvent(_ event: PlaybackSystemEvent, generation: UUID) {
        guard activeToken == generation else { return }
        switch event {
        case .interruptionBegan:
            state.interruptionBegan(); onInterrupt(); publish()
        case .interruptionEnded(let shouldResume):
            state.interruptionEnded(shouldResume: shouldResume)
            if state.shouldPlay { admitAudio(token: generation, activate: false, forceTimeSync: false) }
            else { publish() }
            publishExternalPlaybackIntent()
        case .mediaServicesReset:
            onFailure(NativePlaybackError.mediaServicesReset, generation)
        }
    }

    func publishExternalPlaybackIntent() {
        if let attempt = state.attempt { onExternalPlaybackIntent?(attempt, state.wantsPlayback) }
    }

    func handleSystemCommand(_ command: PlaybackTransportCommand, generation: UUID, route: PlaybackPlayPauseRoute?) -> Bool {
        guard activeToken == generation, state.commandContext.accepts(command, generation: generation) else { return false }
        switch command {
        case .play:
            if let route { return owners.perform(.play, route: route) }
            let accepted = onResume()
            if accepted { publishExternalPlaybackIntent() }
            return accepted
        case .pause:
            if let route { return owners.perform(.pause, route: route) }
            let accepted = onPause()
            if accepted { publishExternalPlaybackIntent() }
            return accepted
        case .toggle:
            if let route { return owners.perform(.toggle(wantsPlayback: state.wantsPlayback), route: route) }
            let accepted = state.wantsPlayback ? onPause() : onResume()
            if accepted { publishExternalPlaybackIntent() }
            return accepted
        case .stop: onStop(); return true
        case .seek(let target): return onSeek(target)
        }
    }

    func publish(forceTimeSync: Bool = false) {
        onPublish()
        owners.updateContext(state.commandContext)
        seekCompletions.finish(except: state.outstandingSeek?.id)
        owners.enqueue(state.takeEvents())
        syncNowPlaying(forceTimeSync: forceTimeSync)
        seekCompletions.deliver()
        owners.deliverPending()
    }

    nonisolated deinit {
        let completions = seekCompletions
        if Thread.isMainThread {
            MainActor.assumeIsolated { completions.finish(); completions.deliver() }
        } else {
            DispatchQueue.main.async { MainActor.assumeIsolated { completions.finish(); completions.deliver() } }
        }
    }

    func syncNowPlaying(forceTimeSync: Bool) {
        #if os(iOS)
        let attempt = state.attempt
        ownership.updateNowPlayingOnMain(
            snapshot: state.snapshot, position: state.position, attempt: attempt,
            metadata: state.isPlayable ? systemMetadata.value(for: attempt, fallbackTitle: state.title) : nil,
            rate: Float(rate()), canSeek: state.canSeek, navigation: owners.navigationRoutes,
            playPause: owners.playPauseRoute, showsNowPlaying: visible(), forceTimeSync: forceTimeSync, isSeeking: state.outstandingSeek != nil
        )
        #endif
    }
}
#endif
