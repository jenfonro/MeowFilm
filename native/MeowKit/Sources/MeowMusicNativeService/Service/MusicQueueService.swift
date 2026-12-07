import Foundation
import MeowMusicPlatform

public actor MusicQueueService: MusicDomainService {
    let database: MusicNativeLibraryDatabase
    public nonisolated let songs: MusicSongRepositoryService
    public nonisolated let enabledPlatforms: Set<MusicPublicBrowsePlatform>
    let runID: String
    let requests = MusicNativeRequests()
    var liveQueue: MusicQueueState?
    var liveHistory: MusicHistoryState?
    var closed = false
    var activeSongWriter: MusicNativeLibraryDatabase.Writer?
    var cachedState: (revision: Int, state: MusicDomainState)?
    var sessionPosition: (occurrenceID: String?, seconds: Double) = (nil, 0)
    public nonisolated let accounts: MusicAccountContentPort?
    let publicPlatforms: MusicNativePlatforms
    public nonisolated let scripts: NativeMusicScriptService?
    public nonisolated let audioFileCache: NativeMusicAudioFileCache?
    public nonisolated let presentationCache: MusicNativePresentationCache?
    struct Attempt: Sendable {
        let id: String, occurrence: String, sourceKey: String
        var selection: MusicPlaybackSelection
        var scriptSource: MusicScriptSource? = nil
        var ready = false, started = false, ended = false, endedConsumed = false
        var isPlaying = false
        var recovery: MusicNativePlaybackRecoveryPin? = nil
        var authorization: MusicQueueAuthorization? = nil
        var latestFact: MusicPlaybackFact? = nil
    }
    var attempt: Attempt?
    var preparedSources: [String: MusicNativePreparedSource] = [:]
    var preparedCacheSources: [String: MusicNativePreparedCacheSource] = [:]
    var spent = Set<String>()
    var audioCacheAttempt: MusicNativeAudioCacheAttempt?
    var audioCacheTask: Task<Void, Never>?
    var audioCacheCaptures: [UUID: Task<Void, Never>] = [:]
    let scriptAudioCacheScope = MusicNativeCacheScope(scope: "script-history")
    var lastAudioCacheScope: String?
    var publicQueueSources: [UUID: (collectionID: String, authorization: MusicQueueAuthorization, reader: MusicNativePublicBrowseQueueRead)] = [:]
    var similarMode = MusicNativeSimilarRuntime()
    var fmPlayback: MusicNativeFMSession?
    var fmQueues: [UUID: (MusicHomeAction, MusicQueueAuthorization, MusicNativeFMRead)] = [:]
    let playbackFeedback = MusicNativeFeedbackController()
    let feedbackDispatcher: MusicPlaybackFeedbackDispatcher
    var playbackFeedbackAdmission: MusicNativeFeedbackAdmission?
    var feedbackClosing = false
    var queueFeedbackOrigins: [String: MusicNativeQueueFeedbackOrigin] = [:]
    let catalog: MusicHomeCatalogService
    let historyDayFormatter: DateFormatter = {
        let formatter = DateFormatter(); formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.dateFormat = "yyyy-MM-dd"; return formatter
    }()

    public init(database: MusicNativeLibraryDatabase, songs: MusicSongRepositoryService, accounts: MusicAccountContentPort? = nil, platformClient: MusicPlatformClient, scripts: NativeMusicScriptService? = nil, audioFileCache: NativeMusicAudioFileCache? = nil, presentationCache: MusicNativePresentationCache? = nil, catalog: MusicHomeCatalogService, feedbackDispatcher: MusicPlaybackFeedbackDispatcher, enabledPlatforms: Set<MusicPublicBrowsePlatform> = Set(MusicPublicBrowsePlatform.allCases)) {
        self.database = database; self.songs = songs; runID = songs.runID
        self.enabledPlatforms = enabledPlatforms
        self.accounts = accounts; publicPlatforms = MusicNativePlatforms(client: platformClient)
        self.scripts = scripts; self.audioFileCache = audioFileCache; self.presentationCache = presentationCache
        self.catalog = catalog; self.feedbackDispatcher = feedbackDispatcher
    }

    public func close() async throws {
        guard !closed else { return }
        await prepareForClose()
        clearPreparedSources(); retireAudioCacheAttempt(); clearFMPlayback(); clearSimilarRuntime()
        for entry in publicQueueSources.values {
            entry.authorization.revoke()
            await entry.reader.close()
        }
        publicQueueSources.removeAll()
        for entry in fmQueues.values {
            entry.1.revoke()
            await entry.2.close()
        }
        fmQueues.removeAll()
        for capture in audioCacheCaptures.values { capture.cancel(); await capture.value }
        await drainSimilarWork()
        await playbackFeedback.flush()
        try await feedbackDispatcher.flushPendingPlaybackFeedback()
        await requests.close()
        closed = true
    }
}
