#if os(iOS) || os(macOS)
import Foundation
import MeowContracts
import MeowDebug

/// Off-main actor owning exclusive active media ownership (`"music"` vs `"film"`),
/// serial `AVAudioSession` admission, diffed `MPNowPlayingInfoCenter` /
/// `MPRemoteCommandCenter` updates, and `PlaybackVolumePersisting` persistence.
public actor PlaybackOwnershipCoordinator {
    private let volumeStore: (any PlaybackVolumePersisting)?
    private var activeOwner: String?
    private var activeAttempt: PlayAttempt?
    private var activeTeardown: (@Sendable () async -> Void)?
    private var isClosed = false

    #if os(iOS)
    @MainActor private var systemSession: PlaybackSystemSession?
    @MainActor private var systemEventHandler: (@MainActor (PlaybackSystemEvent, UUID) -> Void)?
    @MainActor private var systemCommandHandler: (@MainActor (PlaybackTransportCommand, UUID, PlaybackPlayPauseRoute?) -> Bool)?
    @MainActor private var systemNavigationHandler: (@MainActor (PlaybackNavigationRoute) -> Bool)?
    @MainActor private var systemOutputUnavailableHandler: (@MainActor () -> Void)?
    #endif

    public init(volumeStore: (any PlaybackVolumePersisting)? = nil) {
        self.volumeStore = volumeStore
    }

    public func currentAttempt() -> PlayAttempt? { activeAttempt }

    public func resolvedVolume(for owner: String) async -> Double {
        guard let volumeStore else { return 1 }
        let saved = await MainActor.run { volumeStore.volume(for: owner) }
        return saved.isFinite && (0...1).contains(saved) ? saved : 1
    }

    public func saveVolume(_ volume: Double, for owner: String) async {
        guard let volumeStore, volume.isFinite, (0...1).contains(volume) else { return }
        await MainActor.run {
            volumeStore.saveVolume(volume, for: owner)
        }
    }

    /// Two-phase audio admission: activates `AVAudioSession` while the current
    /// owner remains intact so failed candidates never interrupt playing audio.
    func prepareAudioAdmission(for owner: String) async throws {
        guard !isClosed else { throw NativePlaybackError.audioSessionUnavailable }
        #if os(iOS)
        let failure = await MainActor.run { [self] () -> Task<NativePlaybackError?, Never> in
            let session = ensureSystemSessionOnMain()
            return session.activate(owner: owner)
        }.value
        try Task.checkCancellation()
        if let failure { throw failure }
        #endif
    }

    func isAudioSessionActive() async -> Bool {
        #if os(iOS)
        return await MainActor.run { systemSession?.isActive == true }
        #else
        return true
        #endif
    }

    @MainActor public var isAudioSessionActiveOnMain: Bool {
        #if os(iOS)
        return systemSession?.isActive == true
        #else
        return true
        #endif
    }

    func claimOwnership(
        owner: String,
        attempt: PlayAttempt,
        onTeardown: @escaping @Sendable () async -> Void,
        onSystemEvent: (@MainActor (PlaybackSystemEvent, UUID) -> Void)? = nil,
        onCommand: (@MainActor (PlaybackTransportCommand, UUID, PlaybackPlayPauseRoute?) -> Bool)? = nil,
        onNavigation: (@MainActor (PlaybackNavigationRoute) -> Bool)? = nil,
        onOutputUnavailable: (@MainActor () -> Void)? = nil
    ) async {
        guard !isClosed else { return }
        if activeOwner != owner || activeAttempt != attempt {
            let previousTeardown = activeTeardown
            activeOwner = owner
            activeAttempt = attempt
            activeTeardown = onTeardown
            if let previousTeardown { await previousTeardown() }
            guard !isClosed, activeOwner == owner, activeAttempt == attempt else { return }
        } else {
            activeTeardown = onTeardown
        }
        #if os(iOS)
        guard !isClosed, activeOwner == owner, activeAttempt == attempt else { return }
        let generation = attempt.id
        await MainActor.run { [self] in
            let session = ensureSystemSessionOnMain()
            self.systemEventHandler = onSystemEvent
            self.systemCommandHandler = onCommand
            self.systemNavigationHandler = onNavigation
            self.systemOutputUnavailableHandler = onOutputUnavailable
            session.beginSession(generation: generation, owner: owner)
        }
        #endif
    }

    func releaseOwnership(attempt: PlayAttempt, deactivateAudio: Bool) async {
        guard activeAttempt == attempt else { return }
        activeOwner = nil
        activeAttempt = nil
        activeTeardown = nil
        #if os(iOS)
        let deactivation = await MainActor.run { [self] () -> Task<NativePlaybackError?, Never>? in
            self.systemEventHandler = nil
            self.systemCommandHandler = nil
            self.systemNavigationHandler = nil
            if deactivateAudio {
                return self.systemSession?.endSession()
            }
            return nil
        }
        if let deactivation {
            _ = await deactivation.value
        }
        #endif
    }

    func deactivateAudioIfOwned(attempt: PlayAttempt) async {
        guard activeAttempt == attempt else { return }
        #if os(iOS)
        let task = await MainActor.run { [self] () -> Task<NativePlaybackError?, Never>? in
            self.systemSession?.deactivate()
        }
        if let task {
            _ = await task.value
        }
        #endif
    }

    #if os(iOS)
    @MainActor
    private func ensureSystemSessionOnMain() -> PlaybackSystemSession {
        if let existing = systemSession { return existing }
        let created = PlaybackSystemSession(
            onEvent: { [weak self] event, generation in
                self?.systemEventHandler?(event, generation)
            },
            onCommand: { [weak self] command, generation, route in
                self?.systemCommandHandler?(command, generation, route) ?? false
            },
            onNavigation: { [weak self] route in
                self?.systemNavigationHandler?(route) ?? false
            },
            onOutputUnavailable: { [weak self] in
                self?.systemOutputUnavailableHandler?()
            }
        )
        systemSession = created
        return created
    }

    @MainActor
    func updateNowPlayingOnMain(
        snapshot: PlaybackSnapshot,
        position: Double,
        attempt: PlayAttempt?,
        metadata: PlaybackNowPlayingMetadata?,
        rate: Float,
        canSeek: Bool,
        navigation: PlaybackNavigationRoutes,
        playPause: PlaybackPlayPauseRoute?,
        showsNowPlaying: Bool,
        forceTimeSync: Bool, isSeeking: Bool = false
    ) {
        systemSession?.update(
            snapshot: snapshot,
            position: position,
            attempt: attempt,
            metadata: metadata,
            rate: rate,
            canSeek: canSeek,
            navigation: navigation,
            playPause: playPause,
            showsNowPlaying: showsNowPlaying,
            forceTimeSync: forceTimeSync, isSeeking: isSeeking
        )
    }

    @MainActor
    func updateOutputSubscriptionOnMain(_ subscribed: Bool) {
        ensureSystemSessionOnMain().updateOutputSubscription(subscribed)
    }
    #endif

    public func debugSnapshot() async -> DebugJSONValue {
        #if os(iOS)
        let isActive = await MainActor.run { systemSession?.isActive == true }
        return .object([
            "activeOwner": .optional(activeOwner),
            "activeAttemptId": .optional(activeAttempt?.id.uuidString),
            "isAudioSessionActive": .bool(isActive)
        ])
        #else
        return .object([
            "activeOwner": .optional(activeOwner),
            "activeAttemptId": .optional(activeAttempt?.id.uuidString)
        ])
        #endif
    }

    public func close() async {
        isClosed = true
        let teardown = activeTeardown
        activeOwner = nil
        activeAttempt = nil
        activeTeardown = nil
        await teardown?()
        #if os(iOS)
        await MainActor.run { [self] in
            self.systemEventHandler = nil
            self.systemCommandHandler = nil
            self.systemNavigationHandler = nil
            self.systemOutputUnavailableHandler = nil
            self.systemSession?.invalidate()
            self.systemSession = nil
        }
        #endif
    }
}
#endif
