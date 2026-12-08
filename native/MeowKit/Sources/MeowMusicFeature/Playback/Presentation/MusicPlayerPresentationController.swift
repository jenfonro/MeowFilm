// SPDX-License-Identifier: GPL-3.0-only
#if os(iOS)
import Combine
import Foundation
import MeowMusicPlatform
import MeowUI

/// Rendering state only. Views observe each domain controller directly.
@MainActor
public final class MusicPlayerPresentationController: ObservableObject {
    public let playback: MusicPlaybackController
    public let queue: MusicQueueController
    public let sourceSession: MusicSourceSessionController
    public let metadata: MusicMetadataController
    public let library: MusicLibraryController
    public let accounts: MusicAccountAccessStore
    public let appearance: MusicAppearancePreferencesStore
    public let primaryPlaybackPresentation: MusicMiniPlayerPresentation
    @Published private(set) var dockState = MusicMiniPlayerLifecycle()
    @Published public private(set) var isFullPlayerPresented = false
    let recordTextures = MusicRecordTextureCache()
    private var observations: Set<AnyCancellable> = []
    private var collapseTimer: Timer?

    public init(playback: MusicPlaybackController, queue: MusicQueueController,
                sourceSession: MusicSourceSessionController, metadata: MusicMetadataController,
                library: MusicLibraryController, accounts: MusicAccountAccessStore,
                appearance: MusicAppearancePreferencesStore,
                primaryPlaybackPresentation: MusicMiniPlayerPresentation? = nil) {
        self.playback = playback
        self.queue = queue
        self.sourceSession = sourceSession
        self.metadata = metadata
        self.library = library
        self.accounts = accounts
        self.appearance = appearance
        let primaryPlaybackPresentation = primaryPlaybackPresentation ?? .init()
        self.primaryPlaybackPresentation = primaryPlaybackPresentation
        queue.$queueState.map(\.currentID).removeDuplicates().receive(on: RunLoop.main).sink { [weak self] id in
            self?.changeDock { $0.select(id) }
        }.store(in: &observations)
        accounts.$snapshots.dropFirst().receive(on: RunLoop.main).sink { [weak self] _ in self?.collapseDock() }.store(in: &observations)
        primaryPlaybackPresentation.$activation.compactMap { $0 }.receive(on: RunLoop.main).sink { [weak self] activation in
            guard let self, !self.isFullPlayerPresented, self.queue.current?.id == activation.playback.occurrenceID,
                  self.playback.activeNativeAttemptID == activation.playback.nativeAttemptID else { return }
            self.changeDock { $0.activate(activation.playback.occurrenceID, at: ProcessInfo.processInfo.systemUptime) }
        }.store(in: &observations)
    }

    var fence: MusicReferencePlayerFence {
        .init(occurrence: queue.current?.id, attempt: playback.activeNativeAttemptID,
            access: accounts.snapshots, queueRevision: queue.queueState.revision, settingsRevision: queue.preferences.revision)
    }
    public var dockExpanded: Bool { dockState.expanded }
    public func controlTheme(dark: Bool) -> PageTheme { .init(colors: appearance.effectivePalette, dark: dark) }
    public func setFullPlayerPresented(_ presented: Bool) {
        isFullPlayerPresented = presented
        primaryPlaybackPresentation.setFullPlayerPresented(presented)
        if presented { collapseDock() }
    }
    public func collapseDock() {
        changeDock { $0.invalidate() }
        primaryPlaybackPresentation.invalidate()
    }
    public func holdDock() { changeDock { $0.hold() } }
    public func interactOutsideDock() { changeDock { $0.interactOutside() } }
    private func changeDock(_ change: (inout MusicMiniPlayerLifecycle) -> Void) {
        var next = dockState
        change(&next)
        guard next != dockState else { return }
        dockState = next
        collapseTimer?.invalidate()
        collapseTimer = nil
        if let deadline = next.autoCollapseAt {
            collapseTimer = Timer.scheduledTimer(withTimeInterval: max(0, deadline - ProcessInfo.processInfo.systemUptime), repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.changeDock { $0.expire(at: deadline) } }
            }
        }
    }
    func close() {
        observations = []
        collapseTimer?.invalidate()
        collapseTimer = nil
        collapseDock()
    }
}
#endif
