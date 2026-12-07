import Foundation
import MeowMusicPlatform

public actor MusicSourceResolutionService: MusicDomainService {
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
    public nonisolated let scripts: NativeMusicScriptService?
    public nonisolated let audioFileCache: NativeMusicAudioFileCache?
    public nonisolated let presentationCache: MusicNativePresentationCache?
    let queue: MusicQueueService
    let sourceSessionStore = MusicNativeSourceSessionStore()
    let sourceDiscovery: MusicNativePersistentSourceDiscoveryCache
    var sourceDiscoveryPersistTask: Task<Void, Never>?
    var sourceDiscoveryPersistPending = false
    var sourceDiscoveryObservationOrder: UInt64 = 0
    var sourceDiscoveryLatest: [String: [String: MusicSearchObservation]] = [:]

    public init(database: MusicNativeLibraryDatabase, songs: MusicSongRepositoryService, accounts: MusicAccountContentPort? = nil, platformClient: MusicPlatformClient, scripts: NativeMusicScriptService? = nil, audioFileCache: NativeMusicAudioFileCache? = nil, presentationCache: MusicNativePresentationCache? = nil, queue: MusicQueueService, sourceDiscovery: MusicNativePersistentSourceDiscoveryCache, enabledPlatforms: Set<MusicPublicBrowsePlatform> = Set(MusicPublicBrowsePlatform.allCases)) {
        self.database = database; self.songs = songs; runID = songs.runID
        self.enabledPlatforms = enabledPlatforms
        self.accounts = accounts; publicPlatforms = MusicNativePlatforms(client: platformClient)
        self.scripts = scripts; self.audioFileCache = audioFileCache; self.presentationCache = presentationCache
        self.queue = queue; self.sourceDiscovery = sourceDiscovery
    }

    public func close() async throws {
        guard !closed else { return }
        if let session = await sourceSessionStore.resetAll() { await session.close() }
        await requests.close()
        await flushSourceDiscoveryPersist()
        closed = true
    }
}
