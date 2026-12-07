import Foundation
import MeowStorage
import MeowRuntime

public struct MusicAccountSnapshot: Equatable, Sendable {
    public let platform: MusicAccountPlatform
    public let generation: Int
    public let scope: String?
    public let validatedAt: Date?
    public let userID: String?
    public let profile: MusicAccountProfile?
    let credential: AccountCredential?
    public var status: MusicAccountStatus {
        .init(platform: platform, phase: credential == nil ? .signedOut : validatedAt == nil ? .requiresValidation : .signedIn,
              nickname: profile?.nickname ?? "", canLogin: true, profile: profile,
              playbackFeedbackAvailable: validatedAt != nil)
    }
}

public struct MusicAccountChange: Equatable, Sendable {
    public let previous: MusicAccountSnapshot
    public let current: MusicAccountSnapshot
}

/// The durable account/session owner. A receipt is observable only after old
/// native work, published runtime sessions and official caches have drained.
public actor MusicAccountSessionService {
    private let database: SQLiteDatabase
    let client: MusicPlatformClient
    private let providers: [MusicAccountPlatform: MusicNodeAccountProvider]
    private let cacheLifecycle: (@Sendable (MusicNativeCacheLifecycleEvent) async -> Void)?
    private var closed = false
    private var transitions = Set<MusicAccountPlatform>()
    private var work: [UUID: (platform: MusicAccountPlatform, cancel: @Sendable () -> Void, drain: @Sendable () async -> Void)] = [:]
    private var drains: [UUID: @Sendable (MusicAccountPlatform) async throws -> Void] = [:]
    private var observers: [UUID: AsyncStream<MusicAccountChange>.Continuation] = [:]
    private var logins: [UUID: MusicAccountPlatform] = [:]
    private static let owner = "music.accounts.v1"

    public init(database: SQLiteDatabase, platformClient: MusicPlatformClient,
                cacheLifecycle: (@Sendable (MusicNativeCacheLifecycleEvent) async -> Void)? = nil) {
        self.database = database; self.client = platformClient; self.cacheLifecycle = cacheLifecycle
        providers = Dictionary(uniqueKeysWithValues: MusicAccountPlatform.allCases.map {
            ($0, MusicNodeAccountProvider(platform: $0, client: platformClient))
        })
    }

    public func bindPlatformSessions() async throws {
        for platform in MusicAccountPlatform.allCases {
            try await publish(snapshot(platform: platform))
        }
    }

    private static func read(_ db: SQLiteConnection, platform: MusicAccountPlatform) throws -> MusicAccountSnapshot {
        try db.queryOne("SELECT generation, cookie, scope, validated_at_ms, profile_user_id, profile_display_name, profile_avatar FROM music_accounts WHERE platform=?",
                        [.text(platform.rawValue)]) { row in
            let userID = try row.optionalText(4), cookie = try row.optionalText(1)
            let credential = try cookie.map {
                try AccountCredential(siteKey: platform.rawValue, userID: userID ?? "", cookie: $0)
            }
            return MusicAccountSnapshot(platform: platform, generation: try row.integer(0), scope: try row.optionalText(2),
                validatedAt: try row.optionalDateFromMillis(3), userID: userID,
                profile: cookie == nil ? nil : .init(nickname: try row.optionalText(5) ?? "",
                    avatarURL: try row.optionalText(6).flatMap(URL.init(string:))), credential: credential)
        } ?? MusicAccountSnapshot(platform: platform, generation: 0, scope: nil, validatedAt: nil,
                                  userID: nil, profile: nil, credential: nil)
    }

    public func snapshot(platform: MusicAccountPlatform) throws -> MusicAccountSnapshot {
        guard !closed else { throw MusicServiceError.closed }
        return try database.readSync { try Self.read($0, platform: platform) }
    }
    public func statuses() throws -> [MusicAccountStatus] {
        try MusicAccountPlatform.allCases.map { try snapshot(platform: $0).status }
    }
    public func status(platform: MusicAccountPlatform) throws -> MusicAccountStatus { try snapshot(platform: platform).status }
    public func check(_ snapshot: MusicAccountSnapshot) throws {
        let current = try self.snapshot(platform: snapshot.platform)
        guard !transitions.contains(snapshot.platform), current.generation == snapshot.generation, current.scope == snapshot.scope else {
            throw MusicServiceError.staleResult
        }
    }
    public func accountChanges() -> AsyncStream<MusicAccountChange> {
        let id = UUID()
        return AsyncStream { continuation in
            observers[id] = continuation
            continuation.onTermination = { [weak self] _ in Task { await self?.removeObserver(id) } }
            if closed { continuation.finish() }
        }
    }
    private func removeObserver(_ id: UUID) { observers.removeValue(forKey: id) }
    func registerDrain(_ id: UUID, _ drain: @escaping @Sendable (MusicAccountPlatform) async throws -> Void) {
        drains[id] = drain
    }
    func unregisterDrain(_ id: UUID) { drains.removeValue(forKey: id) }

    func perform<T: Sendable>(platform: MusicAccountPlatform,
                              _ operation: @escaping @Sendable () async throws -> T) async throws -> T {
        guard !closed, !transitions.contains(platform) else { throw MusicServiceError.busy }
        let id = UUID(), task = Task { try await operation() }
        work[id] = (platform, { task.cancel() }, { _ = await task.result })
        defer { work.removeValue(forKey: id) }
        return try await task.value
    }
    private func drain(_ platform: MusicAccountPlatform) async throws {
        let active = Array(work.values).filter { $0.platform == platform }
        for operation in active { operation.cancel() }
        await client.retireRequests(platform: platform.rawValue)
        for operation in active { await operation.drain() }
        let retired = logins.filter { $0.value == platform }.map(\.key)
        for id in retired { logins.removeValue(forKey: id); await providers[platform]!.cancelQR(id) }
        try await client.publish(platform: platform.rawValue, session: nil)
        try await client.drain()
        for drain in Array(drains.values) { try await drain(platform) }
        try await client.clear(platform: platform.rawValue)
        await cacheLifecycle?(.accountChanged)
    }
    private func publish(_ snapshot: MusicAccountSnapshot) async throws {
        let session: RuntimeValue? = snapshot.credential.map { credential in
            .object(["platform": .string(credential.siteKey), "userId": .string(credential.userID),
                     "cookie": .string(credential.cookie), "scope": .string(snapshot.scope!),
                     "generation": .number(Double(snapshot.generation))])
        }
        try await client.publish(platform: snapshot.platform.rawValue, session: session)
    }

    /// Shared by both transfer flows; expected is the actual durable baseline,
    /// not a second in-memory revision or an IPC ticket.
    @discardableResult
    func replace(platform: MusicAccountPlatform, credential: AccountCredential?, profile: MusicAccountProfile?,
                 validatedAt: Date?, expected: MusicAccountSnapshot) async throws -> MusicAccountSnapshot {
        try check(expected)
        let expectedRevision = try database.readSync { try $0.ownerRevision(Self.owner) }
        transitions.insert(platform)
        defer { transitions.remove(platform) }
        try await drain(platform)
        let scope = credential.map { _ in UUID().uuidString.lowercased() }
        let current = try database.transactionSync { db in
            guard try db.ownerRevision(Self.owner) == expectedRevision else { throw SQLiteStorageError.conflict }
            guard try Self.read(db, platform: platform) == expected else { throw SQLiteStorageError.conflict }
            try db.upsert("music_accounts", columns: ["platform", "generation", "cookie", "scope", "validated_at_ms",
                "profile_platform", "profile_user_id", "profile_display_name", "profile_avatar"], values: [
                    .text(platform.rawValue), .integer(expected.generation + 1), .optional(credential?.cookie),
                    .optional(scope), .optionalEpochMillis(validatedAt),
                    .optional(credential.map { _ in platform.rawValue }), .optional(credential?.userID),
                    .optional(credential.map { _ in profile?.nickname ?? "" }), .optional(profile?.avatarURL?.absoluteString)
                ], key: ["platform"])
            try db.commitOwnerRevision(Self.owner, expectedRevision: expectedRevision)
            return try Self.read(db, platform: platform)
        }
        try await publish(current)
        for observer in observers.values { observer.yield(.init(previous: expected, current: current)) }
        return current
    }
    func verify(_ credential: AccountCredential, platform: MusicAccountPlatform) async throws -> MusicAccountVerified {
        let provider = providers[platform]!
        return try await perform(platform: platform) { try await provider.verify(credential) }
    }
    public func loginCookie(platform: MusicAccountPlatform, userID: String, cookie: String) async throws -> MusicAccountStatus {
        let baseline = try snapshot(platform: platform)
        let value = try await verify(AccountCredential(siteKey: platform.rawValue, userID: userID, cookie: cookie), platform: platform)
        return try await replace(platform: platform, credential: value.credential, profile: value.profile,
                                 validatedAt: Date(), expected: baseline).status
    }
    public func validate(platform: MusicAccountPlatform) async throws -> MusicAccountStatus {
        let baseline = try snapshot(platform: platform)
        guard let credential = baseline.credential else { throw MusicServiceError.authRequired }
        let value = try await verify(credential, platform: platform)
        return try await replace(platform: platform, credential: value.credential, profile: value.profile,
                                 validatedAt: Date(), expected: baseline).status
    }
    public func refreshCredential(platform: MusicAccountPlatform) async throws -> MusicAccountStatus {
        let baseline = try snapshot(platform: platform)
        guard let credential = baseline.credential else { throw MusicServiceError.authRequired }
        let provider = providers[platform]!
        let value = try await perform(platform: platform) { try await provider.refresh(credential) }
        return try await replace(platform: platform, credential: value.credential, profile: value.profile,
                                 validatedAt: Date(), expected: baseline).status
    }
    public func refreshProfile(platform: MusicAccountPlatform) async throws -> MusicAccountStatus {
        let baseline = try snapshot(platform: platform)
        guard baseline.credential != nil else { throw MusicServiceError.authRequired }
        let provider = providers[platform]!
        let value = try await perform(platform: platform) { try await provider.accountProfile() }
        try check(baseline)
        let current = try database.transactionSync { db in
            let revision = try db.ownerRevision(Self.owner)
            guard try Self.read(db, platform: platform) == baseline else { throw SQLiteStorageError.conflict }
            try db.execute("UPDATE music_accounts SET validated_at_ms=?, profile_display_name=?, profile_avatar=? WHERE platform=?",
                           [.epochMillis(Date()), .text(value.profile.nickname), .optional(value.profile.avatarURL?.absoluteString), .text(platform.rawValue)])
            try db.commitOwnerRevision(Self.owner, expectedRevision: revision)
            return try Self.read(db, platform: platform)
        }
        for observer in observers.values { observer.yield(.init(previous: baseline, current: current)) }
        return current.status
    }
    public func logout(platform: MusicAccountPlatform) async throws {
        _ = try await replace(platform: platform, credential: nil, profile: nil, validatedAt: nil,
                              expected: snapshot(platform: platform))
    }
    public func invalidate(_ account: MusicAccountSnapshot) async throws {
        _ = try await replace(platform: account.platform, credential: account.credential,
                              profile: account.profile, validatedAt: nil, expected: account)
    }
    public func createQR(platform: MusicAccountPlatform) async throws -> MusicLoginChallenge {
        let id = UUID(), provider = providers[platform]!
        logins[id] = platform
        do { return try await perform(platform: platform) { try await provider.createQR(id: id) } }
        catch { logins.removeValue(forKey: id); throw error }
    }
    public func pollQR(challengeID: UUID) async throws -> MusicLoginProgress {
        guard let platform = logins[challengeID] else { throw MusicServiceError.staleResult }
        let baseline = try snapshot(platform: platform), provider = providers[platform]!
        let value = try await perform(platform: platform) { try await provider.pollQR(id: challengeID) }
        guard logins[challengeID] == platform else { throw MusicServiceError.staleResult }
        if let verified = value.verified {
            logins.removeValue(forKey: challengeID)
            _ = try await replace(platform: platform, credential: verified.credential, profile: verified.profile,
                                  validatedAt: Date(), expected: baseline)
        } else if value.progress == .expired { logins.removeValue(forKey: challengeID) }
        return value.progress
    }
    public func cancelQR(challengeID: UUID) async {
        guard let platform = logins.removeValue(forKey: challengeID) else { return }
        await providers[platform]!.cancelQR(challengeID)
    }
    public func sendSMS(platform: MusicAccountPlatform, countryCode: String, phone: String, attemptID: UUID) async throws -> MusicSMSSendReceipt {
        let provider = providers[platform]!
        return try await perform(platform: platform) { try await provider.sendSMS(countryCode: countryCode, phone: phone, attemptID: attemptID) }
    }
    public func verifySMS(platform: MusicAccountPlatform, countryCode: String, phone: String, code: String, attemptID: UUID) async throws -> MusicAccountStatus {
        let baseline = try snapshot(platform: platform), provider = providers[platform]!
        let value = try await perform(platform: platform) { try await provider.loginSMS(countryCode: countryCode, phone: phone, code: code, attemptID: attemptID) }
        return try await replace(platform: platform, credential: value.credential, profile: value.profile,
                                 validatedAt: Date(), expected: baseline).status
    }
    public func cancelSMS(attemptID: UUID) async {
        for provider in providers.values { await provider.cancelSMS(attemptID) }
    }
    public func close() async throws {
        guard !closed else { return }
        closed = true
        for platform in MusicAccountPlatform.allCases { try await drain(platform) }
        for observer in observers.values { observer.finish() }
        observers.removeAll()
        await cacheLifecycle?(.closed)
    }
}
