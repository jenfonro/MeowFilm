#if os(iOS) || os(macOS)
import MeowUI
import MeowMusicNativeService
import MeowMusicPlatform
import Foundation
import Combine
import MeowContracts
import MeowPlayback

/// The feature coordinator applies service receipts; these owners retain the
/// state for their own consumers without publishing unrelated feature changes.
public struct MusicLibraryLoadSnapshot: Equatable, Sendable {
    public var isLoading: Bool = false
    public var isLoaded: Bool = false
    public init(isLoading: Bool = false, isLoaded: Bool = false) {
        self.isLoading = isLoading
        self.isLoaded = isLoaded
    }
}

public struct MusicPlayedHistorySnapshot: Equatable, Sendable {
    public var songs: [MusicPlayedSong] = []
    public var playlists: [MusicPlayedPlaylist] = []
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.songs.elementsEqual(rhs.songs, by: {
            $0.date == $1.date && $0.at == $1.at && $0.track == $1.track && $0.displayIdentity == $1.displayIdentity
        }) && lhs.playlists.elementsEqual(rhs.playlists, by: {
            $0.id == $1.id && $0.title == $1.title && $0.count == $1.count && $0.at == $1.at
        })
    }
    public init(songs: [MusicPlayedSong] = [], playlists: [MusicPlayedPlaylist] = []) {
        self.songs = songs
        self.playlists = playlists
    }
}

public struct MusicPlaybackTransportSnapshot: Equatable, Sendable {
    public var phase: PlaybackPhase = .idle
    public var isResolving: Bool = false
    public var isNavigating: Bool = false
    public var isChangingQueue: Bool = false
    public var isPreparingRemoteQueue: Bool = false
    public init(phase: PlaybackPhase = .idle, isResolving: Bool = false, isNavigating: Bool = false, isChangingQueue: Bool = false, isPreparingRemoteQueue: Bool = false) {
        self.phase = phase
        self.isResolving = isResolving
        self.isNavigating = isNavigating
        self.isChangingQueue = isChangingQueue
        self.isPreparingRemoteQueue = isPreparingRemoteQueue
    }
}

public struct MusicPlaybackSourcesSnapshot: Equatable, Sendable {
    public var options: [MusicPlaybackOption] = []
    public var scriptSourceError: String? = nil
    public init(options: [MusicPlaybackOption] = [], scriptSourceError: String? = nil) {
        self.options = options
        self.scriptSourceError = scriptSourceError
    }
}

public struct MusicPlaybackDiscoverySnapshot: Equatable, Sendable {
    public var isFMActive: Bool = false
    public var similarMode: MusicSimilarModeSnapshot? = nil
    public var queueRecommendations: MusicQueueRecommendationSnapshot? = nil
    public var canEnterSimilarMode: Bool = false
    public var canEnterSongRecommendations: Bool = false
    public var fmPlayback: MusicFMPlaybackSnapshot? = nil
    public var isChangingSimilarMode: Bool = false
    public var isChangingQueueRecommendations: Bool = false
    public var activeHomeFM: MusicHomeAction? = nil
    public init(isFMActive: Bool = false, similarMode: MusicSimilarModeSnapshot? = nil, queueRecommendations: MusicQueueRecommendationSnapshot? = nil, canEnterSimilarMode: Bool = false, canEnterSongRecommendations: Bool = false, fmPlayback: MusicFMPlaybackSnapshot? = nil, isChangingSimilarMode: Bool = false, isChangingQueueRecommendations: Bool = false, activeHomeFM: MusicHomeAction? = nil) {
        self.isFMActive = isFMActive
        self.similarMode = similarMode
        self.queueRecommendations = queueRecommendations
        self.canEnterSimilarMode = canEnterSimilarMode
        self.canEnterSongRecommendations = canEnterSongRecommendations
        self.fmPlayback = fmPlayback
        self.isChangingSimilarMode = isChangingSimilarMode
        self.isChangingQueueRecommendations = isChangingQueueRecommendations
        self.activeHomeFM = activeHomeFM
    }
}

@MainActor
public final class MusicLibraryState: ObservableObject {
    @Published public internal(set) var collections: [MusicCollection] = []
    @Published public internal(set) var platforms: [MusicPlatform] = []
    @Published public internal(set) var loadState = MusicLibraryLoadSnapshot()
    @Published public internal(set) var history = MusicPlayedHistorySnapshot()
    public internal(set) var isLoading: Bool { get { loadState.isLoading } set { loadState.isLoading = newValue } }
    public internal(set) var isLoaded: Bool { get { loadState.isLoaded } set { loadState.isLoaded = newValue } }
    public internal(set) var playedSongs: [MusicPlayedSong] { get { history.songs } set { history.songs = newValue } }
    public internal(set) var playedPlaylists: [MusicPlayedPlaylist] { get { history.playlists } set { history.playlists = newValue } }
}

@MainActor
public final class MusicPlaybackFeatureState: ObservableObject {
    @Published public internal(set) var state = MusicPlaybackState()
    @Published public internal(set) var queue: [MusicQueueEntry] = []
    @Published public internal(set) var transport = MusicPlaybackTransportSnapshot()
    public internal(set) var phase: PlaybackPhase { get { transport.phase } set { transport.phase = newValue } }
    public internal(set) var isResolving: Bool { get { transport.isResolving } set { transport.isResolving = newValue } }
    public internal(set) var isNavigating: Bool { get { transport.isNavigating } set { transport.isNavigating = newValue } }
    public internal(set) var isChangingQueue: Bool { get { transport.isChangingQueue } set { transport.isChangingQueue = newValue } }
    public internal(set) var isPreparingRemoteQueue: Bool { get { transport.isPreparingRemoteQueue } set { transport.isPreparingRemoteQueue = newValue } }
    @Published public internal(set) var sources = MusicPlaybackSourcesSnapshot()
    public internal(set) var options: [MusicPlaybackOption] { get { sources.options } set { sources.options = newValue } }
    public internal(set) var scriptSourceError: String? { get { sources.scriptSourceError } set { sources.scriptSourceError = newValue } }
    @Published public internal(set) var discovery = MusicPlaybackDiscoverySnapshot()
    public internal(set) var isFMActive: Bool { get { discovery.isFMActive } set { discovery.isFMActive = newValue } }
    public internal(set) var similarMode: MusicSimilarModeSnapshot? { get { discovery.similarMode } set { discovery.similarMode = newValue } }
    public internal(set) var queueRecommendations: MusicQueueRecommendationSnapshot? { get { discovery.queueRecommendations } set { discovery.queueRecommendations = newValue } }
    public internal(set) var canEnterSimilarMode: Bool { get { discovery.canEnterSimilarMode } set { discovery.canEnterSimilarMode = newValue } }
    public internal(set) var canEnterSongRecommendations: Bool { get { discovery.canEnterSongRecommendations } set { discovery.canEnterSongRecommendations = newValue } }
    public internal(set) var fmPlayback: MusicFMPlaybackSnapshot? { get { discovery.fmPlayback } set { discovery.fmPlayback = newValue } }
    public internal(set) var isChangingSimilarMode: Bool { get { discovery.isChangingSimilarMode } set { discovery.isChangingSimilarMode = newValue } }
    public internal(set) var isChangingQueueRecommendations: Bool { get { discovery.isChangingQueueRecommendations } set { discovery.isChangingQueueRecommendations = newValue } }
    public internal(set) var activeHomeFM: MusicHomeAction? { get { discovery.activeHomeFM } set { discovery.activeHomeFM = newValue } }
}

@MainActor
public final class MusicMetadataState: ObservableObject {
    @Published public internal(set) var lyricState = "idle"
    @Published public internal(set) var lyricLines: [MusicLyricLine] = []
    @Published public internal(set) var artworkURL: URL?
    @Published public internal(set) var track: MusicRemoteTrack?
    @Published internal var occurrenceID: String?
}

@MainActor
public final class MusicNoticeState: ObservableObject {
    @Published public var error: String?
    @Published public internal(set) var queueNotice: String?
}

/// Settings have their own view projection. Progress persistence and queue
/// revisions must not invalidate a settings form.
public struct MusicSettingsProjection: Equatable {
    let revision: Int
    let mode: MusicPlaybackMode
    let qualities, qualityOrder, spatial, spatialOrder: [String]
    let lyrics, translation: Bool

    public init(_ state: MusicPlaybackState) {
        revision = state.settingsRevision
        mode = state.mode
        qualities = state.qualityEnabled
        qualityOrder = state.qualityOrder
        spatial = state.spatialEnabled
        spatialOrder = state.spatialOrder
        lyrics = state.lyricsEnabled
        translation = state.showTranslation
    }
}

/// Only visual queue facts, not a storage revision or persisted position.
public struct MusicQueueProjection: Equatable {
    let current, next, previous, collection, sourceTitle: String?
    let mode: MusicPlaybackMode
    let total: Int
    let canNext, canPrevious: Bool

    public init(_ state: MusicPlaybackState) {
        current = state.currentId
        next = state.nextPreviewID
        previous = state.previousPreviewID
        collection = state.sourceCollectionID
        sourceTitle = state.queueSourceTitle
        mode = state.mode
        total = state.total
        canNext = state.canNext
        canPrevious = state.canPrevious
    }
}

public extension MusicViewModel {
    var cacheClearChanges: AnyPublisher<Void, Never> { cacheClearEvents.eraseToAnyPublisher() }
}
#endif
