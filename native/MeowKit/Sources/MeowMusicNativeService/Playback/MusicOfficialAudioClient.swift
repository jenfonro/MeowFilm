import Foundation
import MeowDebug
import MeowMusicPlatform
import MeowRuntime

public struct MusicSharedAudioCookieLease: Sendable, Equatable {
    public let platform: MusicAccountPlatform
    public let accountID: String
    public let cookie: String
    public let vipExpiresAtMs: Int64
    public let ownerUsername: String
    public let cookieHashPrefix: String

    public init(
        platform: MusicAccountPlatform,
        accountID: String,
        cookie: String,
        vipExpiresAtMs: Int64,
        ownerUsername: String
    ) {
        self.platform = platform
        self.accountID = accountID
        self.cookie = cookie
        self.vipExpiresAtMs = vipExpiresAtMs
        self.ownerUsername = ownerUsername
        self.cookieHashPrefix = String(musicSHA256Hex(cookie).prefix(16))
    }

    public var cacheScope: String { "shared:\(platform.rawValue):\(cookieHashPrefix)" }
    public var installationID: String { "official:shared:\(platform.rawValue):\(cookieHashPrefix)" }

    public func isValid(at nowMs: Int64) -> Bool {
        !cookie.isEmpty && vipExpiresAtMs > nowMs
    }

    var candidateValue: RuntimeValue {
        .object([
            "platform": .string(platform.rawValue),
            "userId": .string(accountID),
            "cookie": .string(cookie)
        ])
    }
}

public actor MusicOfficialAudioClient {
    private func audioSession(_ platform: MusicAccountPlatform) async throws -> MusicAccountSnapshot {
        try await accountSessions.acquireSession(platform: platform, authenticated: false)
    }

    public let accountSessions: MusicAccountSessionService
    private let platformCatalog: MusicPlatformCatalog
    private var urlCache: MusicNativeAccountURLCache
    private struct Work: Sendable {
        let platform: MusicAccountPlatform
        let cancel: @Sendable () -> Void
        let drain: @Sendable () async -> Void
    }
    private var work: [UUID: Work] = [:]
    private var sharedWork: [UUID: Work] = [:]
    private var sharedLeases: [MusicAccountPlatform: MusicSharedAudioCookieLease] = [:]
    private var closed = false
    private var authorizations: [MusicAccountPlatform: MusicQueueAuthorization] = [:]
    private var sharedAuthorizations: [MusicAccountPlatform: MusicQueueAuthorization] = [:]
    private var sharedExpiryTask: Task<Void, Never>?

    public init(accountSessions: MusicAccountSessionService, platformCatalog: MusicPlatformCatalog,
                urlCache: MusicNativeAccountURLCache) {
        self.accountSessions = accountSessions
        self.platformCatalog = platformCatalog
        self.urlCache = urlCache
    }

    private func hasActiveOwnVIP(_ account: MusicAccountSnapshot, nowMs: Int64) -> Bool {
        guard account.isSignedIn,
              let membership = account.profile?.membership,
              membership.vip == true,
              let expiresAt = membership.expiresAt else { return false }
        return Int64((expiresAt.timeIntervalSince1970 * 1000.0).rounded()) > nowMs
    }

    private func validSharedLease(for platform: MusicAccountPlatform, at nowMs: Int64 = SyncOutboxWriter.nowMillis()) -> MusicSharedAudioCookieLease? {
        guard let lease = sharedLeases[platform], lease.isValid(at: nowMs) else { return nil }
        return lease
    }

    private func isSharedLeaseStillValid(platform: MusicAccountPlatform, cookieHashPrefix: String, at nowMs: Int64 = SyncOutboxWriter.nowMillis()) -> Bool {
        guard let lease = sharedLeases[platform] else { return false }
        return lease.cookieHashPrefix == cookieHashPrefix && lease.isValid(at: nowMs)
    }

    /// Updates the in-memory shared VIP lease pool.
    /// Any removed, changed, or expired platform immediately cancels its in-flight shared requests
    /// and clears its `"shared:"` prefix URL cache without touching own-account requests or sessions.
    public func updateSharedLeases(_ leases: [MusicSharedAudioCookieLease]) async throws {
        let nowMs = SyncOutboxWriter.nowMillis()
        var next: [MusicAccountPlatform: MusicSharedAudioCookieLease] = [:]
        for lease in leases where lease.isValid(at: nowMs) {
            if let existing = next[lease.platform] {
                if lease.vipExpiresAtMs > existing.vipExpiresAtMs {
                    next[lease.platform] = lease
                }
            } else {
                next[lease.platform] = lease
            }
        }
        var changedPlatforms: [MusicAccountPlatform] = []
        for platform in MusicAccountPlatform.allCases {
            if sharedLeases[platform] != next[platform] {
                changedPlatforms.append(platform)
            }
        }
        sharedLeases = next
        for platform in changedPlatforms {
            try await revokeShared(platform: platform)
        }
        scheduleSharedExpiryTimer()
    }

    private func scheduleSharedExpiryTimer() {
        sharedExpiryTask?.cancel()
        sharedExpiryTask = nil
        guard !closed, let earliestMs = sharedLeases.values.map(\.vipExpiresAtMs).min() else { return }
        let nowMs = SyncOutboxWriter.nowMillis()
        let delayMs = max(0, earliestMs - nowMs)
        sharedExpiryTask = Task { [weak self] in
            if delayMs > 0 {
                do { try await Task.sleep(for: .milliseconds(delayMs)) } catch { return }
            }
            guard !Task.isCancelled else { return }
            await self?.evictExpiredSharedLeases()
        }
    }

    private func evictExpiredSharedLeases() async {
        guard !closed else { return }
        let nowMs = SyncOutboxWriter.nowMillis()
        let expired = sharedLeases.compactMap { (platform, lease) -> MusicAccountPlatform? in
            lease.isValid(at: nowMs) ? nil : platform
        }
        for platform in expired {
            sharedLeases.removeValue(forKey: platform)
            try? await revokeShared(platform: platform)
        }
        scheduleSharedExpiryTimer()
    }

    public func clearSharedLeases() async throws {
        sharedExpiryTask?.cancel()
        sharedExpiryTask = nil
        sharedLeases.removeAll()
        let pending = sharedWork
        for entry in pending.values { entry.cancel() }
        for auth in sharedAuthorizations.values { auth.revoke() }
        sharedAuthorizations.removeAll()
        try urlCache.clearShared(platform: nil)
        for (id, entry) in pending where !MusicDomainWork.runIDs.contains(id) { await entry.drain() }
    }

    private func revokeShared(platform: MusicAccountPlatform) async throws {
        let pending = sharedWork.filter { $0.value.platform == platform }
        for entry in pending.values { entry.cancel() }
        sharedAuthorizations.removeValue(forKey: platform)?.revoke()
        try urlCache.clearShared(platform: platform)
        for (id, entry) in pending where !MusicDomainWork.runIDs.contains(id) { await entry.drain() }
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

    private func performShared<T: Sendable>(platform: MusicAccountPlatform,
        _ operation: @escaping @Sendable (isolated MusicOfficialAudioClient) async throws -> T) async throws -> T {
        guard !closed else { throw MusicServiceError.closed }
        let id = UUID()
        let task = Task {
            try await MusicDomainWork.run(id) { try await operation(self) }
        }
        sharedWork[id] = .init(platform: platform, cancel: { task.cancel() }, drain: { _ = await task.result })
        defer { sharedWork.removeValue(forKey: id) }
        return try await task.value
    }

    public func options(_ source: MusicSongSource) async throws -> [MusicPlaybackOption] {
        guard let platform = MusicAccountPlatform(rawValue: source.platform) else { return [] }
        let account = try await audioSession(platform)
        let nowMs = SyncOutboxWriter.nowMillis()
        if !hasActiveOwnVIP(account, nowMs: nowMs), let lease = validSharedLease(for: platform, at: nowMs) {
            return try await performShared(platform: platform) { service in
                try await service.readSharedOptions(source, platform: platform, lease: lease)
            }
        }
        return try await perform(platform: platform) { service in try await service.readOptions(source) }
    }

    public func latestMeasured(for source: MusicSongSource) async throws -> (selection: MusicPlaybackSelection, delivery: MusicAudioDelivery)? {
        guard !closed else { throw MusicServiceError.closed }
        guard let platform = MusicAccountPlatform(rawValue: source.platform) else { return nil }
        let account = try await audioSession(platform)
        let nowMs = SyncOutboxWriter.nowMillis()
        if !hasActiveOwnVIP(account, nowMs: nowMs), let lease = validSharedLease(for: platform, at: nowMs) {
            guard let record = try urlCache.latestMeasured(scope: lease.cacheScope, platform: source.platform, nativeID: source.nativeID) else { return nil }
            let selection = MusicPlaybackSelection(installationId: lease.installationID,
                generation: 0, siteId: source.platform, sourceKey: source.sourceKey, quality: record.requestedQuality)
            return (selection, record.delivery)
        }
        let scope = account.scope ?? "guest:" + source.platform
        guard let record = try urlCache.latestMeasured(scope: scope, platform: source.platform, nativeID: source.nativeID) else { return nil }
        let selection = MusicPlaybackSelection(installationId: "official:" + (account.scope ?? platform.rawValue),
            generation: account.generation, siteId: source.platform, sourceKey: source.sourceKey, quality: record.requestedQuality)
        return (selection, record.delivery)
    }

    private func readSharedOptions(_ source: MusicSongSource, platform: MusicAccountPlatform, lease: MusicSharedAudioCookieLease) async throws -> [MusicPlaybackOption] {
        guard isSharedLeaseStillValid(platform: platform, cookieHashPrefix: lease.cookieHashPrefix) else {
            throw MusicServiceError.staleResult
        }
        let qualities = try await platformCatalog.officialOptions(platform: platform, nativeID: source.nativeID, candidate: lease.candidateValue)
        guard isSharedLeaseStillValid(platform: platform, cookieHashPrefix: lease.cookieHashPrefix) else {
            throw MusicServiceError.staleResult
        }
        return [.init(installationId: lease.installationID, generation: 0,
            siteId: source.platform, sourceKey: source.sourceKey, qualities: qualities,
            title: platform.title + " 共享 VIP", version: "1", contentHash: musicSHA256Hex(lease.cacheScope))]
    }

    private func readOptions(_ source: MusicSongSource) async throws -> [MusicPlaybackOption] {
        guard let platform = MusicAccountPlatform(rawValue: source.platform) else { return [] }
        let account = try await audioSession(platform)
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
        let account = try await audioSession(platform)
        guard selection.generation == account.generation,
              selection.installationId == "official:" + (account.scope ?? platform.rawValue) else { throw MusicServiceError.staleResult }
        return account
    }

    public func resolve(_ source: MusicSongSource, selection: MusicPlaybackSelection, rejecting: URL? = nil) async throws -> MusicAudioDeliveryResult {
        guard let platform = MusicAccountPlatform(rawValue: source.platform) else { throw MusicServiceError.unsupported }
        if selection.installationId.hasPrefix("official:shared:") {
            return try await performShared(platform: platform) { service in
                try await service.resolveSharedAudio(source, platform: platform, selection: selection, rejecting: rejecting)
            }
        }
        return try await perform(platform: platform) { service in
            try await service.resolveAudio(source, selection: selection, rejecting: rejecting)
        }
    }

    private func resolveSharedAudio(_ source: MusicSongSource, platform: MusicAccountPlatform, selection: MusicPlaybackSelection, rejecting: URL?) async throws -> MusicAudioDeliveryResult {
        guard let lease = validSharedLease(for: platform), selection.installationId == lease.installationID else {
            throw MusicServiceError.staleResult
        }
        let key = MusicNativeAccountURLCache.Key(scope: lease.cacheScope,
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
                        if isSharedLeaseStillValid(platform: platform, cookieHashPrefix: lease.cookieHashPrefix) {
                            try urlCache.updateMeasured(scope: key.scope, platform: key.platform,
                                nativeID: key.nativeID, quality: key.quality, delivery: measured)
                        }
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
            var fresh = try await platformCatalog.officialAudio(
                platform: platform, nativeID: source.nativeID, quality: selection.quality, candidate: lease.candidateValue
            )
            guard fresh.url != rejecting else { throw MusicServiceError.invalidMediaCandidate }
            if !MusicAudioHeaderProbe.isMeasured(fresh.delivery) {
                if let measured = try await MusicAudioHeaderProbe.probe(url: fresh.url, headers: fresh.headers) {
                    fresh = .init(url: fresh.url, headers: fresh.headers, expiresAt: fresh.expiresAt,
                        fileCachePolicy: fresh.fileCachePolicy, delivery: measured,
                        playbackAuthorization: fresh.playbackAuthorization, duration: fresh.duration ?? measured.duration)
                }
            }
            // G2: Re-verify lease validity BEFORE writing to urlCache so late results never repopulate cleared cache.
            guard isSharedLeaseStillValid(platform: platform, cookieHashPrefix: lease.cookieHashPrefix) else {
                throw MusicServiceError.staleResult
            }
            try urlCache.put(.init(url: fresh.url, full: fresh.fileCachePolicy, actualQuality: fresh.delivery?.quality,
                bitrate: fresh.delivery?.bitrate, sampleRate: fresh.delivery?.sampleRate,
                duration: fresh.duration ?? fresh.delivery?.duration,
                expiresAtMs: fresh.expiresAt.map { $0.timeIntervalSince1970 * 1000 }), for: key)
            audio = fresh
        }
        // G2: Re-verify lease validity BEFORE delivering result to player.
        guard let audio, isSharedLeaseStillValid(platform: platform, cookieHashPrefix: lease.cookieHashPrefix) else {
            throw MusicServiceError.staleResult
        }
        let authorization = sharedAuthorizations[platform] ?? MusicQueueAuthorization()
        sharedAuthorizations[platform] = authorization
        return .init(url: audio.url, headers: audio.headers, expiresAt: audio.expiresAt, fileCachePolicy: audio.fileCachePolicy,
            delivery: audio.delivery, playbackAuthorization: authorization, duration: audio.duration)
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
        let account = try await audioSession(platform)
        let nowMs = SyncOutboxWriter.nowMillis()
        if !hasActiveOwnVIP(account, nowMs: nowMs), let lease = validSharedLease(for: platform, at: nowMs) {
            let key = MusicNativeAccountURLCache.Key(scope: lease.cacheScope,
                platform: source.platform, nativeID: source.nativeID, quality: quality)
            guard let value = try urlCache.value(for: key),
                  isSharedLeaseStillValid(platform: platform, cookieHashPrefix: lease.cookieHashPrefix) else { return nil }
            let authorization = sharedAuthorizations[platform] ?? MusicQueueAuthorization()
            sharedAuthorizations[platform] = authorization
            return .init(url: value.url, expiresAt: value.expiresAt, fileCachePolicy: value.full == true,
                delivery: storedDelivery(value), playbackAuthorization: authorization, duration: value.duration)
        }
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
        do { account = try await audioSession(platform) }
        catch { return }
        let nowMs = SyncOutboxWriter.nowMillis()
        let scope: String
        if !hasActiveOwnVIP(account, nowMs: nowMs), let lease = validSharedLease(for: platform, at: nowMs) {
            scope = lease.cacheScope
        } else {
            scope = account.scope ?? "guest:" + platform.rawValue
        }
        do { try urlCache.updateMeasured(scope: scope, platform: platform.rawValue, nativeID: nativeID, quality: quality, delivery: delivery) }
        catch { DebugRuntime.logError(.storage, sub: "music.audio", event: "updateMeasured.failed", error: error) }
    }

    public func debugCacheStats() throws -> DebugJSONValue { try urlCache.debugStats() }

    public func close() async {
        closed = true
        sharedExpiryTask?.cancel()
        sharedExpiryTask = nil
        let pending = work
        let pendingShared = sharedWork
        for entry in pending.values { entry.cancel() }
        for entry in pendingShared.values { entry.cancel() }
        for (id, entry) in pending where !MusicDomainWork.runIDs.contains(id) { await entry.drain() }
        for (id, entry) in pendingShared where !MusicDomainWork.runIDs.contains(id) { await entry.drain() }
        for authorization in authorizations.values { authorization.revoke() }
        authorizations.removeAll()
        for authorization in sharedAuthorizations.values { authorization.revoke() }
        sharedAuthorizations.removeAll()
        sharedLeases.removeAll()
    }

    public func clear() throws { try urlCache.clearAll() }
}
