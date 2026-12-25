// SPDX-License-Identifier: GPL-3.0-only
#if os(iOS)
import Foundation
import MeowDebug
import MeowMusicNativeService
import MeowMusicPlatform
import MeowPlayback
import MeowStorage
import MeowUI

/// Composition and product lifetime; business actions belong to the exposed owners.
@MainActor
public final class MusicFeature {
    public let services: MusicNativeApplication
    public let accounts: MusicAccountAccessStore
    public let library: MusicLibraryController
    public let queue: MusicQueueController
    public let sourceSession: MusicSourceSessionController
    public let playback: MusicPlaybackController
    public let metadata: MusicMetadataController
    public let presentation: MusicPlayerPresentationController
    public let appearance: MusicAppearancePreferencesStore
    public let artworkImages: MusicArtworkImages
    public let searchPreferences: MusicSearchPreferencesStore
    public let searchHistory: SearchHistoryStore
    public let searchResultsCache = MusicSearchResultsCache.make()
    public let channelSelection = MusicChannelSelection()
    private var closed = false

    public init(services: MusicNativeApplication, transport: MusicPlaybackCoordinator,
                appearance: MusicAppearancePreferencesStore, artworkImages: MusicArtworkImages? = nil) {
        self.services = services
        self.appearance = appearance
        let artworkImages = artworkImages ?? .init()
        self.artworkImages = artworkImages
        library = .init(service: services.collections)
        queue = .init(services: services)
        let searchCache = searchResultsCache
        accounts = .init(sessions: services.accountSessions, library: library, queue: queue,
            invalidateSearch: { await searchCache.invalidate() })
        sourceSession = .init(services: services, queue: queue, transport: transport)
        playback = .init(services: services, queue: queue, sourceSession: sourceSession, accounts: accounts, transport: transport)
        metadata = .init(services: services, queue: queue, playback: playback, accounts: accounts,
            appearance: appearance, images: artworkImages)
        presentation = .init(playback: playback, queue: queue, sourceSession: sourceSession, metadata: metadata,
            library: library, accounts: accounts, appearance: appearance)
        searchPreferences = .init(service: services.preferences)
        searchHistory = .init()
        queue.bind(playback: playback, accounts: accounts)
        sourceSession.bind(playback: playback, accounts: accounts)
        playback.bind(metadata: metadata)
        artworkImages.bind(songs: services.songs)
    }

    @MainActor public func preloadLocalSettings() async {
        await searchPreferences.reload()
        _ = try? await services.preferences.homeSourceSelection()
        try? await accounts.load()
    }

    public func load() async throws {
        guard !closed else { throw MusicServiceError.closed }
        try await services.prepareStartup()
        try await accounts.load()
        await searchHistory.bind(database: services.songs.dataDatabase)
        try await channelSelection.bind(database: services.songs.dataDatabase)
        try await library.load()
        try await queue.load()
        playback.restoreCurrentIfIdle()
        metadata.selectCurrent(restoreOnly: true)
    }

    public func reloadAfterSettingsImport(modeChanged: Bool) async throws {
        guard !closed else { throw MusicServiceError.closed }
        await searchPreferences.reload()
        await appearance.reload()
        await searchResultsCache.invalidate()
        await services.resolver.sourceConfigurationChanged()
        try await library.load()
        try await queue.refresh()
        if modeChanged, queue.preferences.mode != .loop {
            let activeSessionID: UUID? =
                (queue.fmPlayback?.continueEnabled == true ? queue.fmPlayback?.id : nil)
                ?? (queue.similarMode.flatMap { $0.active && $0.continueEnabled ? $0.id : nil })
                ?? (queue.queueRecommendations.flatMap { $0.active && $0.continueEnabled ? $0.id : nil })
            if let sessionID = activeSessionID {
                _ = try? await services.recommendations.setContinue(false, sessionID: sessionID)
                try await queue.refresh()
            }
        }
        metadata.reloadPreferences()
    }

    public func prepareForClose() { playback.prepareForClose() }
    public func close() async throws {
        guard !closed else { return }
        prepareForClose()
        var firstError: Error?
        do { try await playback.close() }
        catch { firstError = error }
        await sourceSession.close()
        await metadata.close()
        await library.close()
        queue.close()
        accounts.close()
        presentation.close()
        await searchPreferences.close()
        do { try await searchHistory.close() }
        catch { if firstError == nil { firstError = error } }
        await channelSelection.close()
        await searchResultsCache.invalidate()
        await metadata.clearMemoryCache()
        closed = true
        if let firstError { throw firstError }
    }

    public func debugClearMemoryCaches() async {
        await searchResultsCache.invalidate()
        await metadata.clearMemoryCache()
        artworkImages.debugClearMemoryCache()
    }

    public func debugCacheStats() async -> DebugJSONValue {
        let stats = await searchResultsCache.stats()
        return .object([
            "lyricMemoryCache": await metadata.debugCacheStats(),
            "searchResultsCache": .object(["entryCount": .int(stats.entryCount), "inFlightCount": .int(stats.inFlightCount),
                "totalCost": .int(stats.totalCost), "capacity": stats.capacity.map(DebugJSONValue.int) ?? .null,
                "maximumCost": .int(stats.maximumCost)])
        ])
    }
}
#endif
