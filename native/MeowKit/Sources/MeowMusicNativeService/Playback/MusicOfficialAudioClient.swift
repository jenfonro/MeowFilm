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
    public func latestMeasured(for source: MusicSongSource) async throws -> (selection: MusicPlaybackSelection, delivery: MusicAudioDelivery)? {
        guard !closed else { throw MusicServiceError.closed }
        guard let platform = MusicAccountPlatform(rawValue: source.platform) else { return nil }
        let account = try await accountSessions.acquireSession(platform: platform, authenticated: false)
        let scope = account.scope ?? "guest:" + source.platform
        guard let record = try urlCache.latestMeasured(scope: scope, platform: source.platform, nativeID: source.nativeID) else { return nil }
        let selection = MusicPlaybackSelection(installationId: "official:" + (account.scope ?? platform.rawValue),
            generation: account.generation, siteId: source.platform, sourceKey: source.sourceKey, quality: record.requestedQuality)
        return (selection, record.delivery)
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
        var audio: MusicAudioDeliveryResult?
        if let cached = try urlCache.value(for: key) {
            var delivery = storedDelivery(cached)
            var rejectedFile = false
            if !MusicAudioHeaderProbe.isMeasured(delivery) {
                do {
                    if let measured = try await MusicAudioHeaderProbe.probe(url: cached.url) {
                        delivery = measured
                        try urlCache.updateMeasured(scope: key.scope, platform: key.platform,
                            nativeID: key.nativeID, quality: key.quality, delivery: measured)
                    }
                } catch {
                    let failure = MusicServiceError.sanitized(error)
                    switch failure {
                    case .invalidMediaCandidate, .requestRejected, .upstreamFailed, .previewOnly:
                        try urlCache.reject(cached.url, for: key)
                        rejectedFile = true
                    default:
                        throw error
                    }
                }
            }
            if !rejectedFile {
                audio = .init(url: cached.url, expiresAt: cached.expiresAt, fileCachePolicy: cached.full == true,
                    delivery: delivery, duration: cached.duration ?? delivery?.duration)
            }
        }
        if audio == nil {
            let catalog = platformCatalog
            var fresh: MusicAudioDeliveryResult
            do {
                fresh = try await accountSessions.perform(account: account) {
                    try await catalog.officialAudio(platform: account.platform, nativeID: source.nativeID, quality: selection.quality)
                }
            } catch let error as MusicServiceError where error == .authRequired {
                if account.status.phase == .signedOut { throw MusicServiceError.permissionDenied }
                throw error
            }
            guard fresh.url != rejecting else { throw MusicServiceError.invalidMediaCandidate }
            if !MusicAudioHeaderProbe.isMeasured(fresh.delivery) {
                if let measured = try await MusicAudioHeaderProbe.probe(url: fresh.url, headers: fresh.headers) {
                    fresh = .init(url: fresh.url, headers: fresh.headers, expiresAt: fresh.expiresAt,
                        fileCachePolicy: fresh.fileCachePolicy, delivery: measured,
                        playbackAuthorization: fresh.playbackAuthorization, duration: fresh.duration ?? measured.duration)
                }
            }
            try urlCache.put(.init(url: fresh.url, full: fresh.fileCachePolicy, actualQuality: fresh.delivery?.quality,
                bitrate: fresh.delivery?.bitrate, sampleRate: fresh.delivery?.sampleRate,
                duration: fresh.duration ?? fresh.delivery?.duration,
                expiresAtMs: fresh.expiresAt.map { $0.timeIntervalSince1970 * 1000 }), for: key)
            audio = fresh
        }
        guard let audio else { throw MusicServiceError.audioUnavailable }
        try await accountSessions.check(account)
        let authorization = authorizations[account.platform] ?? MusicQueueAuthorization()
        authorizations[account.platform] = authorization
        return .init(url: audio.url, headers: audio.headers, expiresAt: audio.expiresAt, fileCachePolicy: audio.fileCachePolicy,
            delivery: audio.delivery, playbackAuthorization: authorization, duration: audio.duration)
    }
    private func storedDelivery(_ cached: MusicCachedAudio) -> MusicAudioDelivery? {
        guard let quality = cached.actualQuality, !quality.isEmpty else { return nil }
        return MusicAudioDelivery(quality: quality, evidence: .officialResponse, bitrate: cached.bitrate,
            sampleRate: cached.sampleRate, duration: cached.duration)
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
            delivery: storedDelivery(value), playbackAuthorization: authorization, duration: value.duration)
    }
    public func revoke(platform: MusicAccountPlatform) async throws {
        let pending = work.filter { $0.value.platform == platform }
        for entry in pending.values { entry.cancel() }
        try urlCache.clear(platform: platform)
        for (id, entry) in pending where !MusicDomainWork.runIDs.contains(id) { await entry.drain() }
    }
    public func updateMeasuredDelivery(platform: MusicAccountPlatform, nativeID: String, quality: String, delivery: MusicAudioDelivery) async {
        let account: MusicAccountSnapshot
        do { account = try await accountSessions.acquireSession(platform: platform, authenticated: false) }
        catch { return }
        let scope = account.scope ?? "guest:" + platform.rawValue
        do { try urlCache.updateMeasured(scope: scope, platform: platform.rawValue, nativeID: nativeID, quality: quality, delivery: delivery) }
        catch { DebugRuntime.logError(.storage, sub: "music.audio", event: "updateMeasured.failed", error: error) }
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
