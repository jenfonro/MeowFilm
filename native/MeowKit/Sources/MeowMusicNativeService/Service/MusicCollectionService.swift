import Foundation
import MeowMusicPlatform

public actor MusicCollectionService: MusicDomainService {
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
    let queue: MusicQueueService
    var sourceDiscoveryPersistTask: Task<Void, Never>?
    var sourceDiscoveryPersistPending = false
    var sourceDiscoveryObservationOrder: UInt64 = 0
    var sourceDiscoveryLatest: [String: [String: MusicSearchObservation]] = [:]
    var librarySyncRun: (id: UUID, cancel: @Sendable () -> Void, drain: @Sendable () async -> Void)?
    var automaticLibrarySyncRuntime = MusicNativeAutomaticSyncRuntime()
    let sourceDiscovery: MusicNativePersistentSourceDiscoveryCache

    public init(database: MusicNativeLibraryDatabase, songs: MusicSongRepositoryService, accounts: MusicAccountContentPort? = nil, platformClient: MusicPlatformClient, sessions: MusicAccountSessionService, queue: MusicQueueService, sourceDiscovery: MusicNativePersistentSourceDiscoveryCache, enabledPlatforms: Set<MusicPublicBrowsePlatform> = Set(MusicPublicBrowsePlatform.allCases)) {
        self.database = database; self.songs = songs; runID = songs.runID
        self.enabledPlatforms = enabledPlatforms
        self.accounts = accounts; publicPlatforms = MusicNativePlatforms(client: platformClient)
        self.sessions = sessions; self.queue = queue
        self.sourceDiscovery = sourceDiscovery
    }

    public func close() async throws {
        guard !closed else { return }
        invalidateAutomaticLibrarySync()
        librarySyncRun?.cancel()
        if let run = librarySyncRun { await run.drain() }
        if let task = automaticLibrarySyncRuntime.task { _ = await task.result }
        if let value = automaticLibrarySyncRuntime.settingsSync { _ = await value.task.result }
        for observer in automaticLibrarySyncRuntime.observers.values { observer.finish() }
        await requests.close()
        await flushSourceDiscoveryPersist()
        closed = true
    }
}
