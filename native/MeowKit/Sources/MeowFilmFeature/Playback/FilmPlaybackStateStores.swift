import Combine
import Foundation
import MeowContracts

/// High-frequency playback telemetry store (position, buffering, rate, chapters, preferences).
/// Observed exclusively by active video player UI (`FilmPlayerViewController`) so playback
/// ticks never wake browsing or detail pages.
@MainActor
public final class FilmMediaStateStore: ObservableObject {
    public let didChange = PassthroughSubject<Void, Never>()
    @Published public internal(set) var mediaState = FilmMediaState() {
        didSet { didChange.send() }
    }
    @Published public internal(set) var nativeStatus: FilmPlaybackStatus? {
        didSet { didChange.send() }
    }

    public init() {}

    func notifyChange() {
        objectWillChange.send()
        didChange.send()
    }
}

/// Low-frequency browsing/detail/directory/error presentation store.
/// Observed by `FilmDetailViewController` and `FilmDirectoryViewController`; completely
/// isolated from high-frequency playback position/buffer ticks and progress-only snapshots.
@MainActor
public final class FilmPresentationStateStore: ObservableObject {
    public struct Content: Equatable {
        public var snapshot: FilmPlaybackSnapshot?
        public var presentation: FilmPlaybackSnapshot?
        public static func == (lhs: Self, rhs: Self) -> Bool {
            same(lhs.snapshot, rhs.snapshot) && same(lhs.presentation, rhs.presentation)
        }
        private static func same(_ lhs: FilmPlaybackSnapshot?, _ rhs: FilmPlaybackSnapshot?) -> Bool {
            switch (lhs, rhs) {
            case (nil, nil): return true
            case (let lhs?, let rhs?): return lhs.hasSamePresentation(as: rhs)
            default: return false
            }
        }
    }
    public struct Lifecycle: Equatable {
        public var opening = false
        public var nativeStatus: FilmPlaybackStatus?
    }
    public struct Errors: Equatable {
        public var observation: FilmPlaybackError?
        public var action: FilmPlaybackError?
        public var mediaStop: FilmPlaybackError?
        public var sessionRelease: FilmPlaybackError?
    }
    @Published public internal(set) var content = Content()
    @Published public internal(set) var lifecycle = Lifecycle()
    @Published public internal(set) var errors = Errors()

    public internal(set) var snapshot: FilmPlaybackSnapshot? {
        get { content.snapshot }
        set { content.snapshot = newValue }
    }
    public internal(set) var presentation: FilmPlaybackSnapshot? {
        get { content.presentation }
        set { content.presentation = newValue }
    }
    public internal(set) var opening: Bool {
        get { lifecycle.opening }
        set { lifecycle.opening = newValue }
    }
    public internal(set) var nativeStatus: FilmPlaybackStatus? {
        get { lifecycle.nativeStatus }
        set { lifecycle.nativeStatus = newValue }
    }
    public internal(set) var observationError: FilmPlaybackError? {
        get { errors.observation }
        set { errors.observation = newValue }
    }
    public internal(set) var actionError: FilmPlaybackError? {
        get { errors.action }
        set { errors.action = newValue }
    }
    public internal(set) var mediaStopError: FilmPlaybackError? {
        get { errors.mediaStop }
        set { errors.mediaStop = newValue }
    }
    public internal(set) var sessionReleaseError: FilmPlaybackError? {
        get { errors.sessionRelease }
        set { errors.sessionRelease = newValue }
    }
    public init() {}
}
