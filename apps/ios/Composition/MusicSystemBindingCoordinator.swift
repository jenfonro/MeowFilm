#if os(iOS)
import Combine
import MeowPlayback
import MeowMusicFeature

@MainActor
final class MusicSystemBindingCoordinator {
    nonisolated(unsafe) var lease: PlaybackOwnerLease?
    var commandObservation: AnyCancellable?
    nonisolated(unsafe) var commandRefresh: Task<Void, Never>?
    var navigationCommands: (Bool, Bool)?
    var systemMetadata: MusicSystemMetadataCoordinator?
    nonisolated(unsafe) var closeMusic: (@MainActor @Sendable () async throws -> Void)?
    var automaticSync: MusicAutomaticLibrarySync?
}
#endif
