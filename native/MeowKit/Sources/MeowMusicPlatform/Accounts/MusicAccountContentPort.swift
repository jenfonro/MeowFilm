import Foundation
import MeowRuntime
import MeowStorage

/// Catalog and account content, independent from login, transfer and feedback.
public actor MusicAccountContentPort {
    private let sessions: MusicAccountSessionService
    private let providers: [MusicAccountPlatform: MusicNodeAccountProvider]
    private let registration = UUID()
    private var registered = false
    private var urlCache: MusicNativeAccountURLCache
    private var chorusCache: MusicAccountChorusCache
    private var authorizations: [MusicAccountPlatform: MusicQueueAuthorization] = [:]
    private var queues: [UUID: MusicAccountSnapshot] = [:]
    private var syncs: [UUID: MusicAccountSnapshot] = [:]
    private var home: (MusicNativeHomeBinding, MusicAccountSnapshot)?
    private var cacheScope: (MusicNativeCacheScope, [MusicAccountSnapshot])?

    public init(sessions: MusicAccountSessionService, platformClient: MusicPlatformClient, cacheDatabase: SQLiteDatabase) {
        self.sessions = sessions
        providers = Dictionary(uniqueKeysWithValues: MusicAccountPlatform.allCases.map {
            ($0, MusicNodeAccountProvider(platform: $0, client: platformClient))
        })
        urlCache = MusicNativeAccountURLCache(database: cacheDatabase)
        chorusCache = MusicAccountChorusCache(database: cacheDatabase)
    }
    private func bind() async {
        guard !registered else { return }
        registered = true
        await sessions.registerDrain(registration) { [weak self] platform in try await self?.retire(platform) }
    }
    private func retire(_ platform: MusicAccountPlatform) async throws {
        authorizations.removeValue(forKey: platform)?.revoke()
        queues = queues.filter { $0.value.platform != platform }
        syncs = syncs.filter { $0.value.platform != platform }
        if home?.1.platform == platform { home?.0.authorization.revoke(); home = nil }
        cacheScope?.0.authorization.revoke(); cacheScope = nil
        await providers[platform]!.clearContent()
        try urlCache.clear(platform: platform)
        try chorusCache.clear(platform: platform)
    }
    private func account(_ platform: MusicAccountPlatform, authenticated: Bool = true) async throws -> MusicAccountSnapshot {
        await bind()
        var value = try await sessions.snapshot(platform: platform)
        if authenticated, value.credential != nil, value.validatedAt == nil {
            _ = try await sessions.validate(platform: platform)
            value = try await sessions.snapshot(platform: platform)
        }
        if authenticated, value.validatedAt == nil { throw MusicServiceError.authRequired }
        try await sessions.check(value)
        return value
    }
    private func read<T: Sendable>(_ account: MusicAccountSnapshot,
                                   _ operation: @escaping @Sendable (MusicNodeAccountProvider) async throws -> T) async throws -> T {
        let provider = providers[account.platform]!
        do {
            let value = try await sessions.perform(platform: account.platform) { try await operation(provider) }
            try await sessions.check(account)
            return value
        } catch {
            if let failure = error as? MusicServiceError, failure.isAuthenticationFailure,
               account.validatedAt != nil {
                try await sessions.invalidate(account)
            }
            throw error
        }
    }
    private func tracks(_ rows: [RuntimeValue], cursor: String? = nil, dailyStyle: MusicDailyStyleSelection? = nil) throws -> MusicNativeTrackPage {
        .init(items: try rows.map(MusicPlatformDTO.nativeTrack), total: rows.count, cursor: cursor, dailyStyle: dailyStyle)
    }
    public func nativeRecommendations(platform: MusicAccountPlatform, kind: String, cursor: String?) async throws -> MusicNativeTrackPage {
        let account = try await account(platform)
        let value = try await read(account) { try await $0.recommendations(kind: kind, page: cursor.flatMap(Int.init) ?? 1) }
        return try tracks(value.rows, cursor: value.nextPage.map(String.init), dailyStyle: value.dailyStyle)
    }
    public func nativeCollections(platform: MusicAccountPlatform, cursor: String?) async throws -> MusicAccountCollectionPage {
        let account = try await account(platform)
        let rows = try await read(account) { try await $0.collectionRows() }
        return .init(items: rows.map { .init(id: $0[music: "id"].musicText, title: $0[music: "title"].musicText,
            count: MusicPlatformDTO.optionalCount($0[music: "count"]), owned: $0[music: "owned"].musicBool) }, cursor: nil)
    }
    public func nativeTracks(platform: MusicAccountPlatform, collectionID: String, cursor: String?) async throws -> MusicNativeTrackPage {
        let account = try await account(platform)
        return try tracks(await read(account) { try await $0.tracks(collectionID: collectionID) })
    }
    public func candidatePlatforms() -> Set<MusicAccountPlatform> { Set(MusicAccountPlatform.allCases) }
    public func checkOfficialSource(_ platform: MusicAccountPlatform) async throws { _ = try await account(platform, authenticated: false) }
    public func nativeOptions(platform: MusicAccountPlatform, nativeID: String, sourceKey: String) async throws -> [MusicPlaybackOption] {
        let account = try await account(platform, authenticated: false)
        let qualities = try await read(account) { try await $0.capabilities(mid: nativeID) }
        return [.init(installationId: "official:" + (account.scope ?? platform.rawValue), generation: account.generation,
            siteId: platform.rawValue, sourceKey: sourceKey, qualities: qualities, title: platform.title + " 官方音源",
            version: "1", contentHash: musicSHA256Hex(account.scope ?? platform.rawValue))]
    }
    private func selected(_ platform: MusicAccountPlatform, selection: MusicPlaybackSelection) async throws -> MusicAccountSnapshot {
        let account = try await account(platform, authenticated: false)
        guard selection.siteId == platform.rawValue, selection.generation == account.generation,
              selection.installationId == "official:" + (account.scope ?? platform.rawValue) else { throw MusicServiceError.staleResult }
        return account
    }
    public func nativeResolve(platform: MusicAccountPlatform, nativeID: String, selection: MusicPlaybackSelection) async throws -> MusicNativeAudio {
        try await resolve(platform: platform, nativeID: nativeID, selection: selection, rejectedURL: nil)
    }
    private func resolve(platform: MusicAccountPlatform, nativeID: String, selection: MusicPlaybackSelection, rejectedURL: URL?) async throws -> MusicNativeAudio {
        let account = try await selected(platform, selection: selection)
        let key = MusicNativeAccountURLCache.Key(scope: account.scope ?? "guest:" + platform.rawValue,
            platform: platform.rawValue, nativeID: nativeID, quality: selection.quality)
        if let rejectedURL { urlCache.reject(rejectedURL, for: key, at: Date()) }
        let record: MusicCachedAudio
        if let cached = urlCache.value(for: key, at: Date()) { record = cached }
        else {
            let value = try await read(account) { try await $0.resolve(mid: nativeID, quality: selection.quality) }
            let audio = try MusicPlatformDTO.audio(value)
            record = .init(url: audio.url, full: value[music: "full"] == .null ? nil : value[music: "full"].musicBool,
                actualQuality: value[music: "actualQuality"] == .null ? nil : value[music: "actualQuality"].musicText,
                bitrate: value[music: "bitrate"].musicNumber, sampleRate: value[music: "sampleRate"].musicNumber,
                duration: value[music: "duration"].musicNumber, expiresAtMs: value[music: "expiresAt"].musicNumber)
            guard MusicNativeAccountURLCache.validateURL(record.url), record.url != rejectedURL else { throw MusicServiceError.invalidMediaCandidate }
            urlCache.put(record, for: key, at: Date())
        }
        try await sessions.check(account)
        let authorization = authorizations[platform] ?? MusicQueueAuthorization()
        authorizations[platform] = authorization
        return .init(url: record.url, expiresAt: record.expiresAt, fileCachePolicy: .init(allowed: record.full == true),
            delivery: record.actualQuality.map { .init(quality: $0, evidence: .officialResponse,
                bitrate: record.bitrate, sampleRate: record.sampleRate, duration: record.duration) },
            playbackAuthorization: authorizations[platform], duration: record.duration)
    }
    public func nativeRecoveryOptions(platform: MusicAccountPlatform, nativeID: String, selection: MusicPlaybackSelection) async throws -> [MusicPlaybackOption] {
        _ = try await selected(platform, selection: selection)
        return try await nativeOptions(platform: platform, nativeID: nativeID, sourceKey: selection.sourceKey)
    }
    public func nativeRefreshAudio(platform: MusicAccountPlatform, nativeID: String, selection: MusicPlaybackSelection, rejectedURL: URL) async throws -> MusicNativeAudio {
        try await resolve(platform: platform, nativeID: nativeID, selection: selection, rejectedURL: rejectedURL)
    }
    public func nativeChorus(nativeID: String, selection: MusicPlaybackSelection, recordingDuration: Double, actualDuration: Double, cachedOnly: Bool) async throws -> MusicChorusPoint? {
        guard let platform = MusicAccountPlatform(rawValue: selection.siteId), platform != .qq else { return nil }
        let account = try await selected(platform, selection: selection)
        let key = MusicAccountChorusCache.Key(scope: account.scope ?? "guest:" + platform.rawValue,
            platform: platform.rawValue, nativeID: nativeID, duration: recordingDuration)
        if let cached = chorusCache.value(key, actualDuration: actualDuration, at: Date()) { return cached }
        if cachedOnly { return nil }
        let point = try await read(account) { try await $0.chorus(nativeID: nativeID) }
        guard let point, point.fits(recordingDuration: recordingDuration, actualDuration: actualDuration) else { return nil }
        chorusCache.put(point, key: key, at: Date())
        return point
    }
    public func nativeHomeBinding() async throws -> MusicNativeHomeBinding {
        let account = try await account(.netease, authenticated: false)
        if let home, home.1 == account { return home.0 }
        let value = MusicNativeHomeBinding(scope: account.scope ?? "guest:wy", generation: account.generation, loggedIn: account.validatedAt != nil)
        home = (value, account)
        return value
    }
    public func checkNativeHomeBinding(_ binding: MusicNativeHomeBinding) async throws {
        guard let home, home.0 == binding else { throw MusicServiceError.staleResult }
        try binding.authorization.check(); try await sessions.check(home.1)
    }
    public func nativeHomePayload(_ request: MusicNativeHomeRequest, binding: MusicNativeHomeBinding) async throws -> Data {
        try await checkNativeHomeBinding(binding)
        let account = home!.1, sessions = sessions
        return try await read(account) { provider in
            try await provider.homePayload(request) { try await sessions.check(account) }
        }
    }
    public func nativeFMPreferenceScope(_ binding: MusicNativeHomeBinding) async throws -> String {
        try await checkNativeHomeBinding(binding); return binding.scope
    }
    public func nativeFM(_ action: MusicHomeAction, preview: Bool, unplaySongIds: [String] = [], binding: MusicNativeHomeBinding) async throws -> MusicNativeFMResponse {
        try await checkNativeHomeBinding(binding)
        let account = home!.1, sessions = sessions
        return try await read(account) { provider in
            try await provider.fm(action, preview: preview, unplaySongIds: unplaySongIds) { try await sessions.check(account) }
        }
    }
    public func nativeCacheScope() async throws -> MusicNativeCacheScope {
        await bind()
        var accounts: [MusicAccountSnapshot] = []
        for platform in MusicAccountPlatform.allCases { accounts.append(try await sessions.snapshot(platform: platform)) }
        if let cacheScope, cacheScope.1 == accounts { return cacheScope.0 }
        let value = MusicNativeCacheScope(scope: musicSHA256Hex(accounts.map { $0.scope ?? "guest:" + $0.platform.rawValue }.joined(separator: ":")))
        cacheScope = (value, accounts); return value
    }
    public func checkNativeCacheScope(_ value: MusicNativeCacheScope) async throws {
        guard let cacheScope, cacheScope.0 == value else { throw MusicServiceError.staleResult }
        try value.authorization.check()
        for account in cacheScope.1 { try await sessions.check(account) }
    }
    public func nativeHomeDisplayScope() async throws -> MusicNativeCacheScope { try await nativeCacheScope() }
    public func checkNativeHomeDisplayScope(_ value: MusicNativeCacheScope) async throws { try await checkNativeCacheScope(value) }
    public func beginAccountQueue(platform: MusicAccountPlatform) async throws -> MusicAccountQueueLease {
        let account = try await account(platform), lease = MusicAccountQueueLease(platform: platform)
        queues[lease.id] = account; return lease
    }
    public func checkAccountQueue(_ lease: MusicAccountQueueLease) async throws {
        try lease.authorization.check()
        guard let account = queues[lease.id] else { throw MusicServiceError.staleResult }
        try await sessions.check(account)
    }
    public func accountQueuePage(_ lease: MusicAccountQueueLease, kind: MusicAccountQueueKind, cursor: String?) async throws -> MusicNativeTrackPage {
        try await checkAccountQueue(lease)
        switch kind {
        case .collection(let id): return try await nativeTracks(platform: lease.platform, collectionID: id, cursor: cursor)
        case .recommendation(let kind): return try await nativeRecommendations(platform: lease.platform, kind: kind, cursor: cursor)
        }
    }
    public func endAccountQueue(_ lease: MusicAccountQueueLease) { queues.removeValue(forKey: lease.id); lease.revoke() }
    public func homeActionPage(_ lease: MusicAccountQueueLease, action: MusicHomeAction, cursor: String?) async throws -> MusicNativeTrackPage {
        try await checkAccountQueue(lease)
        let account = queues[lease.id]!, sessions = sessions
        let value = try await read(account) { provider in
            try await provider.homeAction(action) { try await sessions.check(account) }
        }
        return try tracks(value.rows, cursor: value.nextPage.map(String.init), dailyStyle: value.dailyStyle)
    }
    public func dailyStyleScope(_ lease: MusicAccountQueueLease) async throws -> String {
        try await checkAccountQueue(lease)
        return queues[lease.id]!.scope!
    }
    public func dailyStyleCategories(_ lease: MusicAccountQueueLease) async throws -> [MusicDailyStyleCategory] {
        try await checkAccountQueue(lease)
        let account = queues[lease.id]!, sessions = sessions
        return try await read(account) { provider in
            try await provider.dailyStyleCategories { try await sessions.check(account) }
        }
    }
    public func saveDailyStyle(_ lease: MusicAccountQueueLease, selection: MusicDailyStyleSelection) async throws -> MusicDailyStyleSave {
        try await checkAccountQueue(lease)
        let provider = providers[lease.platform]!
        let value = try await sessions.perform(platform: lease.platform) {
            try await provider.saveDailyStyle(selection, authorization: lease.authorization)
        }
        return .init(page: try tracks(value.songs.rows, dailyStyle: value.songs.dailyStyle),
                     saveConfirmed: value.saveConfirmed, selectionChanged: value.selectionChanged)
    }
    public func similarModeScope(_ lease: MusicAccountQueueLease) async throws -> String {
        try await dailyStyleScope(lease)
    }
    public func similarModeBatch(_ lease: MusicAccountQueueLease, request: MusicNativeSimilarModeRequest) async throws -> MusicNativeSimilarModeBatch {
        try await checkAccountQueue(lease)
        let account = queues[lease.id]!, sessions = sessions
        return try await read(account) { provider in
            try await provider.similarMode(request) { try await sessions.check(account) }
        }
    }
    public func beginLibrarySync(platform: MusicAccountPlatform) async throws -> MusicLibrarySyncSession {
        let account = try await account(platform)
        let value = MusicLibrarySyncSession(id: UUID(), platform: platform, accountID: account.userID!, scope: account.scope!)
        syncs[value.id] = account; return value
    }
    public func checkLibrarySync(_ session: MusicLibrarySyncSession) async throws {
        guard let account = syncs[session.id], account.scope == session.scope else { throw MusicServiceError.staleResult }
        try await sessions.check(account)
    }
    private func syncAuthorization(_ session: MusicLibrarySyncSession) throws -> MusicAccountSyncAuthorization {
        guard let account = syncs[session.id] else { throw MusicServiceError.staleResult }
        let sessions = sessions
        return .init { try await sessions.check(account) }
    }
    public func readLibrarySync(_ session: MusicLibrarySyncSession, kinds: [MusicLibrarySyncKind]) async throws -> MusicLibrarySyncSnapshot {
        try await checkLibrarySync(session)
        let authorization = try syncAuthorization(session)
        return try await read(syncs[session.id]!) { try await $0.syncRead(kinds: kinds, guard: authorization) }
    }
    public func readLibrarySubscriptions(_ session: MusicLibrarySyncSession) async throws -> MusicLibrarySyncSnapshot {
        try await checkLibrarySync(session)
        let authorization = try syncAuthorization(session)
        return try await read(syncs[session.id]!) { try await $0.syncReadSubscriptions(guard: authorization) }
    }
    public func writeLibrarySync(_ session: MusicLibrarySyncSession, mutation: MusicLibrarySyncMutation) async throws -> MusicLibrarySyncWriteResult {
        try await checkLibrarySync(session)
        let authorization = try syncAuthorization(session)
        let provider = providers[session.platform]!
        return try await sessions.perform(platform: session.platform) { try await provider.syncWrite(mutation, guard: authorization) }
    }
    public func endLibrarySync(_ session: MusicLibrarySyncSession) { syncs.removeValue(forKey: session.id) }
    public func clearAccountCaches() throws { try urlCache.clear(); try chorusCache.clear() }
    public func close() async throws {
        for platform in MusicAccountPlatform.allCases { try await retire(platform) }
        await sessions.unregisterDrain(registration)
    }
}
