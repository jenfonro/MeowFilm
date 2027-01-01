import Foundation
import MeowDebug
import MeowMusicPlatform
import MeowRuntime
import MeowStorage

/// Owns domain services; database, runtime, account and file-cache lifetimes belong to the application host.
public actor MusicNativeApplication {
    public nonisolated let platformClient: MusicPlatformClient
    public nonisolated let platformCatalog: MusicPlatformCatalog
    public nonisolated let chorusCache: MusicChorusCache
    public nonisolated let presentationCache: MusicNativePresentationCache
    public nonisolated let audioFileCache: NativeMusicAudioFileCache?
    public nonisolated let accountSessions: MusicAccountSessionService
    public nonisolated let accountTransfers: MusicAccountTransferService
    public nonisolated let songs: MusicSongService
    public nonisolated let preferences: MusicPreferencesService
    public nonisolated let exclusions: MusicExclusionService
    public nonisolated let matcher: MusicSongMatcher
    public nonisolated let queue: MusicQueueService
    public nonisolated let history: MusicHistoryService
    public nonisolated let collections: MusicCollectionService
    public nonisolated let sync: MusicLibrarySyncService
    public nonisolated let homeSnapshot: MusicHomeSnapshotStore
    public nonisolated let catalog: MusicCatalogService
    public nonisolated let recommendations: MusicRecommendationService
    public nonisolated let officialAudio: MusicOfficialAudioClient
    public nonisolated let playbackSession: MusicPlaybackSessionService
    public nonisolated let resolver: MusicSourceResolver
    public nonisolated let feedback: MusicFeedbackService
    public nonisolated let lyrics: MusicLyricService
    public nonisolated let scripts: NativeMusicScriptService
    private let cacheDatabase: SQLiteDatabase
    private let drainID = UUID()
    private var started = false
    private var closed = false

    public init(dataDatabase: SQLiteDatabase, cacheDatabase: SQLiteDatabase,
                connection: @escaping @Sendable () async throws -> RuntimeHTTPClient,
                accountSessions: MusicAccountSessionService, accountTransfers: MusicAccountTransferService,
                audioFileCache: NativeMusicAudioFileCache?, presentationCache: MusicNativePresentationCache) {
        let platformClient = accountSessions.client
        let platformCatalog = MusicPlatformCatalog(client: platformClient)
        let songs = MusicSongService(dataDatabase: dataDatabase)
        let preferences = MusicPreferencesService(dataDatabase: dataDatabase, songs: songs)
        let exclusions = MusicExclusionService(dataDatabase: dataDatabase, songs: songs)
        let matcher = MusicSongMatcher(cacheDatabase: cacheDatabase, songs: songs, preferences: preferences, catalog: platformCatalog)
        let historyStore = MusicHistoryStore(dataDatabase: dataDatabase)
        let queue = MusicQueueService(dataDatabase: dataDatabase, songs: songs, preferences: preferences, historyStore: historyStore)
        let history = MusicHistoryService(dataDatabase: dataDatabase, songs: songs, queue: queue, store: historyStore)
        let sync = MusicLibrarySyncService(dataDatabase: dataDatabase, songs: songs, accountSessions: accountSessions,
            platformClient: platformClient, matcher: matcher)
        let collections = MusicCollectionService(dataDatabase: dataDatabase, songs: songs, preferences: preferences,
            queue: queue, history: history, sync: sync)
        let homeSnapshot = MusicHomeSnapshotStore(cacheDatabase: cacheDatabase)
        let catalog = MusicCatalogService(songs: songs, preferences: preferences, matcher: matcher,
            platformCatalog: platformCatalog, accountSessions: accountSessions, homeSnapshot: homeSnapshot,
            searchStore: MusicSearchStore(database: cacheDatabase, songs: songs, preferences: preferences))
        let recommendations = MusicRecommendationService(songs: songs, preferences: preferences, queue: queue,
            platformCatalog: platformCatalog, accountSessions: accountSessions)
        let officialAudio = MusicOfficialAudioClient(accountSessions: accountSessions, platformCatalog: platformCatalog,
            urlCache: .init(database: cacheDatabase))
        let chorusCache = MusicChorusCache(database: cacheDatabase)
        let playbackSession = MusicPlaybackSessionService(songs: songs, preferences: preferences, exclusions: exclusions, queue: queue,
            history: history, officialAudio: officialAudio, accountSessions: accountSessions, platformCatalog: platformCatalog,
            chorusCache: chorusCache, audioFileCache: audioFileCache, presentationCache: presentationCache,
            recommendations: recommendations)
        let scripts = NativeMusicScriptService(dataDatabase: dataDatabase, connection: connection)
        self.platformClient = platformClient
        self.platformCatalog = platformCatalog
        self.accountSessions = accountSessions
        self.accountTransfers = accountTransfers
        self.audioFileCache = audioFileCache
        self.presentationCache = presentationCache
        self.songs = songs
        self.preferences = preferences
        self.exclusions = exclusions
        self.matcher = matcher
        self.queue = queue
        self.history = history
        self.sync = sync
        self.collections = collections
        self.homeSnapshot = homeSnapshot
        self.catalog = catalog
        self.recommendations = recommendations
        self.officialAudio = officialAudio
        self.chorusCache = chorusCache
        self.playbackSession = playbackSession
        self.scripts = scripts
        self.cacheDatabase = cacheDatabase
        resolver = MusicSourceResolver(songs: songs, preferences: preferences, exclusions: exclusions, matcher: matcher,
            queue: queue, playbackSession: playbackSession, officialAudio: officialAudio, scripts: scripts)
        feedback = MusicFeedbackService(dataDatabase: dataDatabase, accountSessions: accountSessions,
            platformClient: platformClient, preferences: preferences, songs: songs, queue: queue,
            recommendations: recommendations, playbackSession: playbackSession)
        lyrics = MusicLyricService(platformCatalog: platformCatalog, scripts: scripts, presentationCache: presentationCache,
            songs: songs, preferences: preferences)
    }

    public func prepareStartup() async throws {
        guard !closed else { throw MusicServiceError.closed }
        guard !started else { return }
        await audioFileCache?.bindPresentationCache(presentationCache)
        await accountSessions.registerDrain(drainID) { [recommendations, sync, playbackSession, feedback, officialAudio,
                                                       chorusCache, audioFileCache, homeSnapshot, catalog] platform, reason in
            await recommendations.revoke(platform: platform)
            var failure: Error?
            do { try await sync.handleAccountTransition(platform: platform, reason: reason) } catch { failure = error }
            do { try await playbackSession.revoke(platform: platform) } catch { if failure == nil { failure = error } }
            do { try await feedback.revoke(platform: platform) } catch { if failure == nil { failure = error } }
            do { try await officialAudio.revoke(platform: platform) } catch { if failure == nil { failure = error } }
            do { try await chorusCache.clear(platform: platform) } catch { if failure == nil { failure = error } }
            do { try await audioFileCache?.clearOfficial(platform: platform) } catch { if failure == nil { failure = error } }
            do { try await homeSnapshot.clear(platform: platform) } catch { if failure == nil { failure = error } }
            do { try await catalog.clearCachedHome(platform: platform) } catch { if failure == nil { failure = error } }
            if let failure { throw failure }
        }
        await scripts.start()
        await scripts.setOnRemoved { [weak resolver] id in try await resolver?.scriptRemoved(id) }
        await scripts.setOnSourceInvalidated { [weak resolver] id in try await resolver?.scriptInvalidated(id) }
        preferences.setHomeSourceInvalidation { [weak catalog] in try await catalog?.clearCachedHome() }
        preferences.setPlaybackPolicyInvalidation { [weak playbackSession, weak resolver] disabledOfficial, sourcePolicyChanged in
            for platform in disabledOfficial {
                await playbackSession?.revokeOfficialSourceDisabled(platform: platform)
            }
            if sourcePolicyChanged {
                await resolver?.sourceConfigurationChanged()
            }
        }
        exclusions.setRevocationHandler { [weak playbackSession] event in
            await playbackSession?.revoke(exclusion: event)
        }
        try await feedback.prepare()
        _ = try preferences.homeSourceSelectionSync()
        _ = try preferences.metadataPreferencesSync()
        _ = try preferences.playbackPreferencesSync()
        _ = try exclusions.sourceExclusionsSync()
        // Home snapshots are reconstructable cache data. A cache open failure
        // must not take the durable data store (accounts/library/history) down;
        // once the cache is available, query failures still propagate.
        if cacheDatabase.isAvailable {
            try await catalog.searchStore.purge()
            _ = try await catalog.restoredHome()
        }
        started = true
        // Runtime publication is deliberately detached from local startup.  The
        // account snapshot is pushed once the runtime connection becomes ready;
        // reconnects are handled by the client publication queue.
        let sessions = accountSessions
        await platformClient.setRequestHandler { [weak sessions] platform in
            await sessions?.checkEntitlementsIfNeeded(platform)
        }
        await platformClient.setSessionSyncHandler { runtime in
            try await sessions.synchronizePlatformSessions(using: runtime)
        }
        Task {
            do { try await sessions.bindPlatformSessions() }
            catch { DebugRuntime.logError(.musicPlayback, sub: "accounts", event: "bindPlatformSessions", error: error) }
        }
    }

    public func clearCaches() async throws {
        if let audioFileCache { try await audioFileCache.clear() }
        else { try await presentationCache.clear() }
        try await officialAudio.clear()
        try await chorusCache.clearAll()
        try await matcher.clear()
        try await catalog.searchStore.purge(all: true)
        await resolver.clear()
        try await homeSnapshot.clear()
        try await catalog.clearCachedHome()
    }

    public func debugCacheStats() async throws -> DebugJSONValue {
        .object(["presentation": try await presentationCache.debugStats(),
            "audioFiles": try await audioFileCache?.debugCacheStats() ?? .null,
            "accountURLs": try await officialAudio.debugCacheStats(), "chorus": try await chorusCache.debugStats(),
            "sourceDiscovery": try await matcher.debugStats(), "home": try await homeSnapshot.debugStats()])
    }

    public func close() async throws {
        guard !closed else { return }
        closed = true
        await accountSessions.unregisterDrain(drainID)
        await resolver.close()
        await recommendations.close()
        await sync.close()
        try await playbackSession.close()
        try await feedback.close()
        await lyrics.close()
        await catalog.close()
        await matcher.close()
        try await scripts.close()
        await officialAudio.close()
        try await platformClient.drain()
        try await history.close()
        try await queue.close()
        try await songs.close()
    }
}

/// Tracks actual nested domain tasks so an account invalidation can drain siblings without awaiting its own caller.
enum MusicDomainWork {
    @TaskLocal static var runIDs: Set<UUID> = []
    static func run<T>(_ id: UUID, operation: () async throws -> T) async rethrows -> T {
        try await $runIDs.withValue(runIDs.union([id]), operation: operation)
    }
}
