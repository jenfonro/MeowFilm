import Foundation
import MeowDebug
import MeowMusicPlatform

public actor MusicOfficialAudioClient {
    public let accountSessions: MusicAccountSessionService
    private let platformCatalog: MusicPlatformCatalog
    private var urlCache: MusicNativeAccountURLCache
    private struct Work: Sendable {
        let platform: MusicAccountPlatform
        let cancel: @Sendable () -> Void
        let drain: @Sendable () async -> Void
    }
    private var work: [UUID: Work] = [:]
    private var closed = false
    private var authorizations: [MusicAccountPlatform: MusicQueueAuthorization] = [:]

    public init(accountSessions: MusicAccountSessionService, platformCatalog: MusicPlatformCatalog,
                urlCache: MusicNativeAccountURLCache) {
        self.accountSessions = accountSessions
        self.platformCatalog = platformCatalog
        self.urlCache = urlCache
    }
    private func perform<T: Sendable>(platform: MusicAccountPlatform,
        _ operation: @escaping @Sendable (isolated MusicOfficialAudioClient) async throws -> T) async throws -> T {
        guard !closed else { throw MusicServiceError.closed }
        let id = UUID()
        let task = Task {
            try await MusicDomainWork.run(id) { try await operation(self) }
        }
        work[id] = .init(platform: platform, cancel: { task.cancel() }, drain: { _ = await task.result })
        defer { work.removeValue(forKey: id) }
        return try await task.value
    }
    public func options(_ source: MusicSongSource) async throws -> [MusicPlaybackOption] {
        guard let platform = MusicAccountPlatform(rawValue: source.platform) else { return [] }
        return try await perform(platform: platform) { service in try await service.readOptions(source) }
    }
    private func readOptions(_ source: MusicSongSource) async throws -> [MusicPlaybackOption] {
        guard let platform = MusicAccountPlatform(rawValue: source.platform) else { return [] }
        let account = try await accountSessions.acquireSession(platform: platform, authenticated: false)
        let catalog = platformCatalog
        let qualities = try await accountSessions.perform(account: account) {
            try await catalog.officialOptions(platform: platform, nativeID: source.nativeID)
        }
        return [.init(installationId: "official:" + (account.scope ?? platform.rawValue), generation: account.generation,
            siteId: source.platform, sourceKey: source.sourceKey, qualities: qualities,
            title: platform.title + " 官方音源", version: "1", contentHash: musicSHA256Hex(account.scope ?? platform.rawValue))]
    }
    private func account(_ selection: MusicPlaybackSelection) async throws -> MusicAccountSnapshot {
        guard let platform = MusicAccountPlatform(rawValue: selection.siteId) else { throw MusicServiceError.unsupported }
        let account = try await accountSessions.acquireSession(platform: platform, authenticated: false)
        guard selection.generation == account.generation,
              selection.installationId == "official:" + (account.scope ?? platform.rawValue) else { throw MusicServiceError.staleResult }
        return account
    }
    public func resolve(_ source: MusicSongSource, selection: MusicPlaybackSelection, rejecting: URL? = nil) async throws -> MusicAudioDeliveryResult {
        guard let platform = MusicAccountPlatform(rawValue: source.platform) else { throw MusicServiceError.unsupported }
        return try await perform(platform: platform) { service in
            try await service.resolveAudio(source, selection: selection, rejecting: rejecting)
        }
    }
    private func resolveAudio(_ source: MusicSongSource, selection: MusicPlaybackSelection, rejecting: URL?) async throws -> MusicAudioDeliveryResult {
        let account = try await account(selection)
        let key = MusicNativeAccountURLCache.Key(scope: account.scope ?? "guest:" + source.platform,
            platform: source.platform, nativeID: source.nativeID, quality: selection.quality)
        if let rejecting { try urlCache.reject(rejecting, for: key) }
        let audio: MusicAudioDeliveryResult
        if let cached = try urlCache.value(for: key) {
            audio = .init(url: cached.url, expiresAt: cached.expiresAt, fileCachePolicy: cached.full == true,
                delivery: cached.actualQuality.flatMap { $0.isEmpty ? nil : $0 }.map { .init(quality: $0, evidence: .officialResponse,
                    bitrate: cached.bitrate, sampleRate: cached.sampleRate, duration: cached.duration) }, duration: cached.duration)
        } else {
            let catalog = platformCatalog
            do {
                audio = try await accountSessions.perform(account: account) {
                    try await catalog.officialAudio(platform: account.platform, nativeID: source.nativeID, quality: selection.quality)
                }
            } catch let error as MusicServiceError where error == .authRequired {
                if account.status.phase == .signedOut { throw MusicServiceError.permissionDenied }
                throw error
            }
            guard audio.url != rejecting else { throw MusicServiceError.invalidMediaCandidate }
            try urlCache.put(.init(url: audio.url, full: audio.fileCachePolicy, actualQuality: audio.delivery?.quality,
                bitrate: audio.delivery?.bitrate, sampleRate: audio.delivery?.sampleRate, duration: audio.duration,
                expiresAtMs: audio.expiresAt.map { $0.timeIntervalSince1970 * 1000 }), for: key)
        }
        try await accountSessions.check(account)
        let authorization = authorizations[account.platform] ?? MusicQueueAuthorization()
        authorizations[account.platform] = authorization
        return .init(url: audio.url, headers: audio.headers, expiresAt: audio.expiresAt, fileCachePolicy: audio.fileCachePolicy,
            delivery: audio.delivery, playbackAuthorization: authorization, duration: audio.duration)
    }
    public func cached(_ source: MusicSongSource, quality: String) async throws -> MusicAudioDeliveryResult? {
        guard let platform = MusicAccountPlatform(rawValue: source.platform) else { return nil }
        let account = try await accountSessions.acquireSession(platform: platform, authenticated: false)
        let key = MusicNativeAccountURLCache.Key(scope: account.scope ?? "guest:" + source.platform,
            platform: source.platform, nativeID: source.nativeID, quality: quality)
        guard let value = try urlCache.value(for: key) else { return nil }
        let authorization = authorizations[platform] ?? MusicQueueAuthorization()
        authorizations[platform] = authorization
        return .init(url: value.url, expiresAt: value.expiresAt, fileCachePolicy: value.full == true,
            delivery: value.actualQuality.flatMap { $0.isEmpty ? nil : $0 }.map { .init(quality: $0, evidence: .officialResponse,
                bitrate: value.bitrate, sampleRate: value.sampleRate, duration: value.duration) },
            playbackAuthorization: authorization, duration: value.duration)
    }
    public func revoke(platform: MusicAccountPlatform) async throws {
        let pending = work.filter { $0.value.platform == platform }
        for entry in pending.values { entry.cancel() }
        try urlCache.clear(platform: platform)
        for (id, entry) in pending where !MusicDomainWork.runIDs.contains(id) { await entry.drain() }
    }
    public func updateMeasuredDelivery(_ candidate: MusicPlaybackCandidate, delivery: MusicAudioDelivery) async {
        guard let platform = MusicAccountPlatform(rawValue: candidate.resolvedSelection.siteId), let account = try? await accountSessions.acquireSession(platform: platform, authenticated: false), let scope = account.scope else { return }
        try? urlCache.updateMeasured(scope: scope, platform: platform.rawValue, nativeID: candidate.resolvedSelection.sourceKey, quality: candidate.requestedQuality, delivery: delivery)
    }
    public func debugCacheStats() throws -> DebugJSONValue { try urlCache.debugStats() }
    public func close() async {
        closed = true
        let pending = work
        for entry in pending.values { entry.cancel() }
        for (id, entry) in pending where !MusicDomainWork.runIDs.contains(id) { await entry.drain() }
        for authorization in authorizations.values { authorization.revoke() }
        authorizations.removeAll()
    }
    public func clear() throws { try urlCache.clearAll() }
}
