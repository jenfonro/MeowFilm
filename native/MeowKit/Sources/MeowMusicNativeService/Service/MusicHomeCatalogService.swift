import Foundation
import MeowMusicPlatform

public actor MusicHomeCatalogService: MusicDomainService {
    let database: MusicNativeLibraryDatabase
    public nonisolated let songs: MusicSongRepositoryService
    public nonisolated let enabledPlatforms: Set<MusicPublicBrowsePlatform>
    let runID: String
    let requests = MusicNativeRequests()
    var closed = false
    var activeSongWriter: MusicNativeLibraryDatabase.Writer?
    var cachedState: (revision: Int, state: MusicDomainState)?
    var sessionPosition: (occurrenceID: String?, seconds: Double) = (nil, 0)
    public nonisolated let accounts: MusicAccountContentPort?
    let publicPlatforms: MusicNativePlatforms
    public nonisolated let sessions: MusicAccountSessionService
    let sourceDiscovery: MusicNativePersistentSourceDiscoveryCache
    var sourceDiscoveryPersistTask: Task<Void, Never>?
    var sourceDiscoveryPersistPending = false
    var sourceDiscoveryObservationOrder: UInt64 = 0
    var sourceDiscoveryLatest: [String: [String: MusicSearchObservation]] = [:]
    let homeSnapshot: MusicNativeHomeSnapshotStorage?
    var homeCache: (source: MusicPublicBrowsePlatform, scope: String, revision: Int, expires: Date, page: MusicNativePublicBrowseDiscovery)?
    var homeDisplay: (source: MusicPublicBrowsePlatform, page: MusicNativePublicBrowseDiscovery)?
    var homeDisplayPrepared = false
    var homeLoad: MusicNativeHomeLoad?
    var homeFirstRead: MusicNativeHomeFirstRead?
    var homeSource: (platform: MusicPublicBrowsePlatform, revision: Int)?
    var homeObservers: [UUID: AsyncStream<Void>.Continuation] = [:]
    var anonymousHomeBindings: [MusicPublicBrowsePlatform: MusicNativeHomeBinding] = [:]
    var lastHomeScope: String?
    var lastHomeObservation: MusicNativeCacheScope?
    var lastHomeRefreshObservation: MusicNativeCacheScope?

    public init(database: MusicNativeLibraryDatabase, songs: MusicSongRepositoryService, accounts: MusicAccountContentPort? = nil, platformClient: MusicPlatformClient, sessions: MusicAccountSessionService, sourceDiscovery: MusicNativePersistentSourceDiscoveryCache, homeSnapshot: MusicNativeHomeSnapshotStorage? = nil, enabledPlatforms: Set<MusicPublicBrowsePlatform> = Set(MusicPublicBrowsePlatform.allCases)) {
        self.database = database; self.songs = songs; runID = songs.runID
        self.enabledPlatforms = enabledPlatforms
        self.accounts = accounts; publicPlatforms = MusicNativePlatforms(client: platformClient)
        self.sessions = sessions
        self.sourceDiscovery = sourceDiscovery
        self.homeSnapshot = homeSnapshot
    }

    public func close() async throws {
        guard !closed else { return }
        if let read = homeFirstRead { _ = await read.task.result }
        for observer in homeObservers.values { observer.finish() }
        homeObservers.removeAll()
        await requests.close()
        await flushSourceDiscoveryPersist()
        closed = true
    }
}
