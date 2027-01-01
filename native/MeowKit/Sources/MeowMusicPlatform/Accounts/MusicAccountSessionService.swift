import Foundation
import CoreImage
import MeowStorage
import MeowRuntime
import MeowDebug

struct MusicAccountVerified: Sendable { let credential: AccountCredential; let profile: MusicAccountProfile }

/// The durable account/session owner. A receipt is observable only after old
/// native work, published runtime sessions and official caches have drained.
public actor MusicAccountSessionService {
    private let database: SQLiteDatabase
    private let detailsStore: MusicAccountDetailsStore
    public nonisolated let client: MusicPlatformClient
    private var smsWork: [UUID: (platform: MusicAccountPlatform, task: Task<RuntimeValue, Error>)] = [:]
    private let cacheLifecycle: (@Sendable (MusicNativeCacheLifecycleEvent) async -> Void)?
    private var closed = false
    private var observersDetails: [UUID: AsyncStream<MusicAccountSnapshot>.Continuation] = [:]
    private var transitions = Set<MusicAccountPlatform>()
    private var work: [UUID: (platform: MusicAccountPlatform, cancel: @Sendable () -> Void, drain: @Sendable () async -> Void)] = [:]
    private var drains: [UUID: @Sendable (MusicAccountPlatform, MusicAccountDrainReason) async throws -> Void] = [:]
    private var observers: [UUID: AsyncStream<MusicAccountChange>.Continuation] = [:]
    private var logins: [UUID: MusicAccountPlatform] = [:]
    private var cachedSnapshots: [MusicAccountPlatform: MusicAccountSnapshot] = [:]
    private var onShareableAccountsChanged: (@Sendable () async -> Void)?
    private static let owner = "music.accounts.v1"

    public func setOnShareableAccountsChanged(_ handler: (@Sendable () async -> Void)?) {
        onShareableAccountsChanged = handler
    }

    private func notifyShareableAccountsChanged() {
        guard let handler = onShareableAccountsChanged else { return }
        Task { await handler() }
    }

    public init(database: SQLiteDatabase, cacheDatabase: SQLiteDatabase? = nil, platformClient: MusicPlatformClient,
                cacheLifecycle: (@Sendable (MusicNativeCacheLifecycleEvent) async -> Void)? = nil) {
        self.database = database; self.detailsStore = MusicAccountDetailsStore(database: cacheDatabase ?? database); self.client = platformClient; self.cacheLifecycle = cacheLifecycle

    }

    public func bindPlatformSessions() async throws {
        for platform in MusicAccountPlatform.allCases {
            try await publish(snapshot(platform: platform))
        }
    }

    public func synchronizePlatformSessions(using runtime: RuntimeHTTPClient) async throws -> [String: String?] {
        var refreshed: [String: String?] = [:]
        for platform in MusicAccountPlatform.allCases {
            let value = try snapshot(platform: platform)
            let session: RuntimeValue? = value.credential.map { credential in
                .object(["platform": .string(credential.siteKey), "userId": .string(credential.userID),
                         "cookie": .string(credential.cookie), "scope": .string(value.scope!),
                         "generation": .number(Double(value.generation))])
            }
            let receipt = try await runtime.call(module: .musicPlatform, operation: "session.update", parameters: .object([
                "platform": .string(platform.rawValue), "session": session ?? .null
            ]))
            guard receipt[music: "published"].musicBool else { throw MusicServiceError.upstreamFailed }
            refreshed[platform.rawValue] = value.scope
        }
        return refreshed
    }

    private static func read(_ db: SQLiteConnection, platform: MusicAccountPlatform, cached: (generation: Int, membership: MusicAccountMembership)? = nil) throws -> MusicAccountSnapshot {
        try db.queryOne("SELECT generation, cookie, scope, validated_at_ms, profile_user_id, profile_display_name, profile_avatar, share_enabled FROM music_accounts WHERE platform=?",
                        [.text(platform.rawValue)]) { row in
            let userID = try row.optionalText(4), cookie = try row.optionalText(1)
            let generation = try row.integer(0)
            let shareEnabled = try row.bool(7)
            let membership = cached.flatMap { $0.generation == generation ? $0.membership : nil }
            let credential = try cookie.map {
                try AccountCredential(siteKey: platform.rawValue, userID: userID ?? "", cookie: $0)
            }
            return MusicAccountSnapshot(platform: platform, generation: generation, scope: try row.optionalText(2),
                validatedAt: try row.optionalDateFromMillis(3), userID: userID,
                profile: cookie == nil ? nil : .init(nickname: try row.optionalText(5) ?? "",
                    avatarURL: try row.optionalText(6).flatMap(URL.init(string:)), membership: membership ?? .init()),
                credential: credential, shareEnabled: cookie == nil ? false : shareEnabled)
        } ?? MusicAccountSnapshot(platform: platform, generation: 0, scope: nil, validatedAt: nil,
                                  userID: nil, profile: nil, credential: nil, shareEnabled: false)
    }

    private static func membership(from value: RuntimeValue) -> MusicAccountMembership {
        let raw = value[music: "entitlements"][music: "membership"]
        let vip: Bool?
        if case .bool(let flag) = raw[music: "vip"] { vip = flag } else { vip = nil }
        return .init(vip: vip, tier: raw[music: "tier"].musicText,
                     expiresAt: MusicWireCodec.date(raw[music: "expiresAt"]),
                     checkedAt: Date(), recheckAt: MusicWireCodec.date(raw[music: "recheckAt"]),
                     verificationDeferred: raw[music: "verificationDeferred"].musicBool,
                     errorCode: raw[music: "errorCode"].musicText.isEmpty ? nil : raw[music: "errorCode"].musicText,
                     audioLevels: raw[music: "audioLevels"].musicArray.compactMap(\.stringValue))
    }

    private func loadSnapshotFromStorage(platform: MusicAccountPlatform) throws -> MusicAccountSnapshot {
        let raw = try database.readSync { try Self.read($0, platform: platform) }
        let resolved: MusicAccountSnapshot
        if let scope = raw.scope, let userID = raw.userID,
           let details = try detailsStore.load(platform: platform, scope: scope, userID: userID) {
            resolved = MusicAccountSnapshot(platform: platform, generation: raw.generation, scope: scope,
                validatedAt: raw.validatedAt, userID: userID, profile: details.profile,
                credential: raw.credential, shareEnabled: raw.shareEnabled)
        } else {
            resolved = raw
        }
        cachedSnapshots[platform] = resolved
        return resolved
    }

    public func snapshot(platform: MusicAccountPlatform) throws -> MusicAccountSnapshot {
        guard !closed else { throw MusicServiceError.closed }
        if let cached = cachedSnapshots[platform] { return cached }
        return try loadSnapshotFromStorage(platform: platform)
    }

    public func shareEnabled(platform: MusicAccountPlatform) throws -> Bool {
        try snapshot(platform: platform).shareEnabled
    }

    public func setShareEnabled(_ enabled: Bool, platform: MusicAccountPlatform, skipIfDirtyAfterSeq: Int64? = nil) async throws -> MusicAccountStatus {
        guard !closed else { throw MusicServiceError.closed }
        let baseline = try snapshot(platform: platform)
        guard baseline.credential != nil else { throw MusicServiceError.authRequired }
        if baseline.shareEnabled == enabled { return baseline.status }
        let updatedRow: MusicAccountSnapshot?
        do {
            updatedRow = try database.transactionSync { db -> MusicAccountSnapshot? in
                if let seqLimit = skipIfDirtyAfterSeq,
                   let maxDirty = try db.queryOne(
                       "SELECT MAX(seq) FROM sync_outbox_events WHERE domain = 'music_accounts' AND entity_key = ?",
                       [.text(platform.rawValue)],
                       map: { try $0.optionalInt64(0) }
                   ) ?? nil,
                   maxDirty > seqLimit {
                    return nil
                }
                let revision = try db.ownerRevision(Self.owner)
                let persisted = try Self.read(db, platform: platform)
                guard persisted.generation == baseline.generation, persisted.scope == baseline.scope, persisted.credential != nil else {
                    throw SQLiteStorageError.conflict
                }
                try db.execute("UPDATE music_accounts SET share_enabled=? WHERE platform=?", [.bool(enabled), .text(platform.rawValue)])
                try db.commitOwnerRevision(Self.owner, expectedRevision: revision)
                try SyncOutboxWriter.recordUpsert(db, domain: "music_accounts", entityKey: platform.rawValue)
                return try Self.read(db, platform: platform)
            }
        } catch {
            cachedSnapshots.removeValue(forKey: platform)
            throw error
        }
        guard let updatedRow else {
            return try loadSnapshotFromStorage(platform: platform).status
        }
        let updated = MusicAccountSnapshot(
            platform: platform, generation: updatedRow.generation, scope: updatedRow.scope,
            validatedAt: updatedRow.validatedAt, userID: updatedRow.userID,
            profile: baseline.profile ?? updatedRow.profile,
            credential: updatedRow.credential, shareEnabled: updatedRow.shareEnabled
        )
        cachedSnapshots[platform] = updated
        SyncOutboxWriter.notifyReady(domain: "music_accounts")
        for observer in observersDetails.values { observer.yield(updated) }
        notifyShareableAccountsChanged()
        return updated.status
    }

    /// Collects strictly eligible shareable VIP accounts by exact `(platform, account_scope, user_id)` detail match
    /// (`share_enabled == 1 && rights_vip == true && rights_expires_at_ms > nowMs`).
    public func shareableVIPAccounts(now: Date = Date()) throws -> [(platform: MusicAccountPlatform, userID: String, nickname: String, cookie: String, vipExpiresAtMs: Int64)] {
        guard !closed else { throw MusicServiceError.closed }
        let nowMs = Int64((now.timeIntervalSince1970 * 1000.0).rounded())
        var result: [(platform: MusicAccountPlatform, userID: String, nickname: String, cookie: String, vipExpiresAtMs: Int64)] = []
        for platform in MusicAccountPlatform.allCases {
            let snap = try snapshot(platform: platform)
            guard snap.shareEnabled, let cred = snap.credential, let userID = snap.userID, !userID.isEmpty,
                  let membership = snap.profile?.membership, membership.vip == true,
                  let expiresAt = membership.expiresAt else { continue }
            let expiresMs = Int64((expiresAt.timeIntervalSince1970 * 1000.0).rounded())
            guard expiresMs > nowMs else { continue }
            let label = snap.profile?.nickname.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            result.append((platform: platform, userID: userID, nickname: label.isEmpty ? platform.title : label, cookie: cred.cookie, vipExpiresAtMs: expiresMs))
        }
        return result
    }

    /// Applies a remotely synced personal account record without writing back to `sync_outbox_events`.
    /// Same `user_id` retains the synced `shareEnabled`; different `user_id` or sign-out forces `share_enabled = 0`.
    /// When `skipIfDirtyAfterSeq` is non-nil, the check runs inside the SQLite write transaction to prevent TOCTOU overwrites.
    public func applyRemoteAccount(
        platform: MusicAccountPlatform,
        userID: String?,
        cookie: String?,
        nickname: String,
        avatarURL: URL?,
        shareEnabled: Bool,
        skipIfDirtyAfterSeq: Int64? = nil
    ) async throws {
        guard !closed else { throw MusicServiceError.closed }
        try await SyncOutboxWriter.withApplyingRemote {
            let baseline = try self.snapshot(platform: platform)
            guard let userID, !userID.isEmpty, let cookie, !cookie.isEmpty else {
                if baseline.credential != nil {
                    _ = try await self.replaceWithReceipt(
                        platform: platform, credential: nil, profile: nil, validatedAt: nil,
                        expected: baseline, preserveShareEnabled: false,
                        skipIfDirtyAfterSeq: skipIfDirtyAfterSeq
                    )
                }
                return
            }
            let cred = try AccountCredential(siteKey: platform.rawValue, userID: userID, cookie: cookie)
            let sameUser = baseline.userID == userID
            let targetShare = sameUser ? shareEnabled : false
            if let existing = baseline.credential, existing.userID == cred.userID, existing.cookie == cred.cookie {
                if baseline.shareEnabled != targetShare {
                    _ = try await self.setShareEnabled(targetShare, platform: platform, skipIfDirtyAfterSeq: skipIfDirtyAfterSeq)
                }
                return
            }
            _ = try await self.replaceWithReceipt(
                platform: platform,
                credential: cred,
                profile: .init(nickname: nickname, avatarURL: avatarURL),
                validatedAt: nil,
                expected: baseline,
                preserveShareEnabled: targetShare,
                skipIfDirtyAfterSeq: skipIfDirtyAfterSeq
            )
        }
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
    private func removeObserver(_ id: UUID) { observers.removeValue(forKey: id); observersDetails.removeValue(forKey: id) }
    public func profileDetailsChanges() -> AsyncStream<MusicAccountSnapshot> {
        let id = UUID()
        return AsyncStream { continuation in
            observersDetails[id] = continuation
            continuation.onTermination = { [weak self] _ in Task { await self?.removeObserver(id) } }
            if closed { continuation.finish() }
        }
    }
    public func registerDrain(_ id: UUID, _ drain: @escaping @Sendable (MusicAccountPlatform, MusicAccountDrainReason) async throws -> Void) {
        drains[id] = drain
    }
    public func unregisterDrain(_ id: UUID) { drains.removeValue(forKey: id) }

    func perform<T: Sendable>(platform: MusicAccountPlatform,
                              _ operation: @escaping @Sendable () async throws -> T) async throws -> T {
        guard !closed, !transitions.contains(platform) else { throw MusicServiceError.busy }
        let id = UUID(), task = Task { try await operation() }
        work[id] = (platform, { task.cancel() }, { _ = await task.result })
        defer { work.removeValue(forKey: id) }
        return try await task.value
    }
    private func drain(_ platform: MusicAccountPlatform, reason: MusicAccountDrainReason) async throws -> Bool {
        let active = Array(work.values).filter { $0.platform == platform }
        let sms = smsWork.values.filter { $0.platform == platform }
        for value in sms { value.task.cancel() }
        for operation in active { operation.cancel() }
        await client.retireRequests(platform: platform.rawValue)
        for operation in active { await operation.drain() }
        _ = await entitlementChecks[platform]?.result
        for value in sms { _ = await value.task.result }
        var runtimeOk = true
        var drainFailure: Error?
        func record(_ error: Error) {
            let failure = MusicServiceError.sanitized(error)
            if [.runtimeConnectionFailed, .runtimeLaunchFailed, .closed].contains(failure) {
                runtimeOk = false
                NSLog("Music account runtime unavailable: %@", failure.rawValue)
            } else if drainFailure == nil { drainFailure = error }
        }
        let retired = logins.filter { $0.value == platform }.map(\.key)
        for id in retired {
            logins.removeValue(forKey: id)
            do { try await cancelQRRequest(id, platform: platform) } catch { record(error) }
        }
        do { try await client.publish(platform: platform.rawValue, session: nil) } catch { record(error) }
        do { try await client.drain() } catch { record(error) }
        for operation in Array(drains.values) {
            do { try await operation(platform, reason) } catch { if drainFailure == nil { drainFailure = error } }
        }
        await cacheLifecycle?(.accountChanged)
        if let drainFailure { throw drainFailure }
        return runtimeOk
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
        try await replaceWithReceipt(platform: platform, credential: credential, profile: profile, validatedAt: validatedAt, expected: expected).snapshot
    }

    @discardableResult
    func replaceWithReceipt(platform: MusicAccountPlatform, credential: AccountCredential?, profile: MusicAccountProfile?,
                 validatedAt: Date?, expected: MusicAccountSnapshot, preserveShareEnabled: Bool? = nil,
                 skipIfDirtyAfterSeq: Int64? = nil) async throws -> (snapshot: MusicAccountSnapshot, runtimePublished: Bool) {
        try check(expected)
        let expectedRevision = try database.readSync { try $0.ownerRevision(Self.owner) }
        transitions.insert(platform)
        defer { transitions.remove(platform) }
        let sameUser = credential != nil && expected.scope != nil && expected.userID == credential?.userID
        let scope = credential.map { _ in sameUser ? expected.scope! : UUID().uuidString.lowercased() }
        let nextGeneration = expected.generation + 1
        // F8: Local sign-out or switching to a different user_id MUST reset share_enabled = 0 in the same SQLite transaction.
        let nextShareEnabled: Bool
        if credential == nil || !sameUser {
            nextShareEnabled = false
        } else {
            nextShareEnabled = preserveShareEnabled ?? expected.shareEnabled
        }
        let nextMembership: MusicAccountMembership?
        if credential != nil, let profile {
            if profile.membership.vip == nil, expected.userID == credential?.userID,
               expected.profile?.membership.vip != nil {
                nextMembership = expected.profile?.membership
            } else { nextMembership = profile.membership }
        } else { nextMembership = nil }
        let committed: MusicAccountSnapshot?
        do {
            committed = try database.transactionSync { db -> MusicAccountSnapshot? in
                if let seqLimit = skipIfDirtyAfterSeq,
                   let maxDirty = try db.queryOne(
                       "SELECT MAX(seq) FROM sync_outbox_events WHERE domain = 'music_accounts' AND entity_key = ?",
                       [.text(platform.rawValue)],
                       map: { try $0.optionalInt64(0) }
                   ) ?? nil,
                   maxDirty > seqLimit {
                    return nil
                }
                guard try db.ownerRevision(Self.owner) == expectedRevision else { throw SQLiteStorageError.conflict }
                let persisted = try Self.read(db, platform: platform)
                guard persisted.generation == expected.generation, persisted.scope == expected.scope else { throw SQLiteStorageError.conflict }
                try db.upsert("music_accounts", columns: ["share_enabled", "platform", "generation", "cookie", "scope", "validated_at_ms",
                    "profile_platform", "profile_user_id", "profile_display_name", "profile_avatar"], values: [
                        .bool(nextShareEnabled), .text(platform.rawValue), .integer(nextGeneration), .optional(credential?.cookie),
                        .optional(scope), .optionalEpochMillis(validatedAt),
                        .optional(credential.map { _ in platform.rawValue }), .optional(credential?.userID),
                        .optional(credential.map { _ in profile?.nickname ?? "" }), .optional(profile?.avatarURL?.absoluteString)
                    ], key: ["platform"])
                try db.commitOwnerRevision(Self.owner, expectedRevision: expectedRevision)
                if credential == nil {
                    try SyncOutboxWriter.recordDelete(db, domain: "music_accounts", entityKey: platform.rawValue)
                } else {
                    try SyncOutboxWriter.recordUpsert(db, domain: "music_accounts", entityKey: platform.rawValue)
                }
                return try Self.read(db, platform: platform)
            }
        } catch {
            cachedSnapshots.removeValue(forKey: platform)
            throw error
        }
        guard let current = committed else {
            return (try loadSnapshotFromStorage(platform: platform), true)
        }
        cachedSnapshots[platform] = current
        SyncOutboxWriter.notifyReady(domain: "music_accounts")
        let drainReason: MusicAccountDrainReason
        if let credential, let scope { drainReason = sameUser ? .credentialRefresh(userID: credential.userID, scope: scope) : .signedIn(userID: credential.userID, scope: scope) } else { drainReason = .signedOut }
        var runtimeOk = false
        var drainFailure: Error?
        do { runtimeOk = try await drain(platform, reason: drainReason) } catch { drainFailure = error }
        let refreshed: MusicAccountSnapshot
        if let scope = current.scope, let userID = current.userID, let profile, validatedAt != nil {
            try detailsStore.save(platform: platform, scope: scope, userID: userID, profile: profile, membership: nextMembership ?? profile.membership)
            refreshed = try loadSnapshotFromStorage(platform: platform)
        } else {
            try detailsStore.clear(platform: platform)
            refreshed = current
            cachedSnapshots[platform] = refreshed
        }
        do { try await publish(refreshed) } catch {
            let failure = MusicServiceError.sanitized(error)
            if [.runtimeConnectionFailed, .runtimeLaunchFailed, .closed].contains(failure) { runtimeOk = false } else if drainFailure == nil { drainFailure = error }
        }
        for observer in observers.values { observer.yield(.init(previous: expected, current: refreshed)) }
        notifyShareableAccountsChanged()
        if let drainFailure { throw drainFailure }
        return (refreshed, runtimeOk)
    }
    private func call(_ platform: MusicAccountPlatform, _ operation: String, _ parameters: RuntimeObject = [:],
                      candidate: RuntimeValue? = nil) async throws -> RuntimeValue {
        try await client.request(platform: platform.rawValue, operation: operation, parameters: parameters, candidate: candidate)
    }
    private func verified(_ value: RuntimeValue, platform: MusicAccountPlatform) throws -> MusicAccountVerified {
        .init(credential: try AccountCredential(siteKey: platform.rawValue,
            userID: value[music: "userId"].musicRequiredText(), cookie: value[music: "cookie"].musicRequiredText()),
            profile: .init(nickname: value[music: "profile"][music: "displayName"].musicText,
                avatarURL: MusicArtworkURL.normalized(value[music: "profile"][music: "avatar"].musicText),
                membership: Self.membership(from: value)))
    }
    func verify(_ credential: AccountCredential, platform: MusicAccountPlatform, operation: String = "account.verify") async throws -> MusicAccountVerified {
        try await perform(platform: platform) {
            let value = try await self.call(platform, operation, ["expectedUserId": .string(credential.userID)], candidate: .object([
                "platform": .string(credential.siteKey), "userId": .string(credential.userID), "cookie": .string(credential.cookie)]))
            return try await self.verified(value, platform: platform)
        }
    }
    public func acquireSession(platform: MusicAccountPlatform, authenticated: Bool = true, requireValidated: Bool = false) async throws -> MusicAccountSnapshot {
        let value = try snapshot(platform: platform)
        if authenticated, value.credential == nil { throw MusicServiceError.authRequired }
        if requireValidated && value.validatedAt == nil { throw MusicServiceError.verificationRequired }
        try check(value); return value
    }
    public func perform<T: Sendable>(account: MusicAccountSnapshot, _ operation: @escaping @Sendable () async throws -> T) async throws -> T {
        try check(account)
        do {
            let value = try await perform(platform: account.platform, operation)
            try check(account); return value
        } catch {
            if let failure = error as? MusicServiceError, failure.isAuthenticationFailure, account.validatedAt != nil {
                try await invalidate(account)
            }
            throw error
        }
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
        let value = try await verify(credential, platform: platform, operation: "account.refresh")
        return try await replace(platform: platform, credential: value.credential, profile: value.profile,
                                 validatedAt: Date(), expected: baseline).status
    }
    private var entitlementChecks: [MusicAccountPlatform: Task<Void, Error>] = [:]

    public func checkEntitlementsIfNeeded(_ key: String) async {
        guard let platform = MusicAccountPlatform(rawValue: key), !closed, !transitions.contains(platform),
              entitlementChecks[platform] == nil else { return }
        let account: MusicAccountSnapshot
        do { account = try snapshot(platform: platform) }
        catch {
            DebugRuntime.logError(.musicPlayback, sub: "accounts", event: "entitlements.snapshot", error: error)
            return
        }
        guard account.credential != nil, account.validatedAt != nil else { return }
        let rights = account.profile?.membership
        let now = Date()
        guard rights?.vip == nil || rights?.verificationDeferred == true ||
              rights?.recheckAt.map({ $0 <= now }) == true || rights?.expiresAt.map({ $0 <= now }) == true else { return }
        let refresh = Task {
            try check(account)
            let value = try await perform(platform: platform) { try await self.call(platform, "account.profile") }
            _ = try applyProfile(value, baseline: account)
        }
        entitlementChecks[platform] = refresh
        let result = await refresh.result
        // Authentication settlement drains this platform. Never include the settlement in its own drain.
        entitlementChecks[platform] = nil
        guard case .failure(let error) = result else { return }
        if let failure = error as? MusicServiceError, failure.isAuthenticationFailure {
            do { try await invalidate(account) }
            catch { DebugRuntime.logError(.musicPlayback, sub: "accounts", event: "entitlements.invalidate", error: error) }
        } else {
            DebugRuntime.logError(.musicPlayback, sub: "accounts", event: "entitlements.refresh", error: error)
        }
    }

    public func refreshProfile(platform: MusicAccountPlatform) async throws -> MusicAccountStatus {
        let baseline = try snapshot(platform: platform)
        guard baseline.credential != nil else { throw MusicServiceError.authRequired }
        if baseline.validatedAt == nil { return try await validate(platform: platform) }
        let value = try await perform(account: baseline) { try await self.call(platform, "account.profile") }
        return try applyProfile(value, baseline: baseline)
    }
    private func applyProfile(_ value: RuntimeValue, baseline: MusicAccountSnapshot) throws -> MusicAccountStatus {
        let platform = baseline.platform
        let profile = value[music: "profile"]
        let parsedMembership = Self.membership(from: value)
        let nextMembership = parsedMembership.vip == nil && baseline.profile?.membership.vip != nil
            ? baseline.profile!.membership : parsedMembership
        try check(baseline)
        do {
            _ = try database.transactionSync { db in
                let revision = try db.ownerRevision(Self.owner)
                let persisted = try Self.read(db, platform: platform)
                guard persisted.generation == baseline.generation, persisted.scope == baseline.scope else { throw SQLiteStorageError.conflict }
                try db.execute("UPDATE music_accounts SET validated_at_ms=?, profile_display_name=?, profile_avatar=? WHERE platform=?",
                               [.epochMillis(Date()), .text(profile[music: "displayName"].musicText), .optional(MusicArtworkURL.normalized(profile[music: "avatar"].musicText)?.absoluteString), .text(platform.rawValue)])
                try db.commitOwnerRevision(Self.owner, expectedRevision: revision)
                return try Self.read(db, platform: platform)
            }
        } catch {
            cachedSnapshots.removeValue(forKey: platform)
            throw error
        }
        if let scope = baseline.scope, let userID = baseline.userID { try detailsStore.save(platform: platform, scope: scope, userID: userID, profile: .init(nickname: profile[music: "displayName"].musicText, avatarURL: MusicArtworkURL.normalized(profile[music: "avatar"].musicText), membership: nextMembership), membership: nextMembership) }
        let updated = try loadSnapshotFromStorage(platform: platform)
        if baseline.validatedAt == nil {
            for observer in observers.values { observer.yield(.init(previous: baseline, current: updated)) }
        } else {
            for observer in observersDetails.values { observer.yield(updated) }
        }
        notifyShareableAccountsChanged()
        return updated.status
    }
    public func invalidate(_ account: MusicAccountSnapshot) async throws {
        _ = try await replace(platform: account.platform, credential: account.credential, profile: account.profile, validatedAt: nil, expected: account)
    }
    public func signOut(platform: MusicAccountPlatform) async throws {
        _ = try await replace(platform: platform, credential: nil, profile: nil, validatedAt: nil, expected: snapshot(platform: platform))
    }
    public func createQR(platform: MusicAccountPlatform) async throws -> MusicLoginChallenge {
        let id = UUID(); logins[id] = platform
        do {
            let value = try await perform(platform: platform) { try await self.call(platform, "qr.create", ["challengeId": .string(id.uuidString.lowercased())], candidate: .null) }
            let image: Data
            if let text = value[music: "imageBase64"].stringValue { guard let bytes = Data(base64Encoded: text) else { throw MusicServiceError.upstreamInvalid }; image = bytes }
            else { image = try MusicLoginQRCode.encode(value[music: "url"].musicRequiredText()) }
            guard logins[id] == platform, let expires = MusicWireCodec.date(value[music: "expiresAt"]) else { throw MusicServiceError.staleResult }
            return .init(id: id, platform: platform, image: image, expiresAt: expires)
        } catch { logins.removeValue(forKey: id); try await cancelQRRequest(id, platform: platform); throw error }
    }
    public func pollQR(challengeID: UUID) async throws -> MusicLoginProgress {
        guard let platform = logins[challengeID] else { throw MusicServiceError.staleResult }; let baseline = try snapshot(platform: platform)
        let value = try await perform(platform: platform) { try await self.call(platform, "qr.poll", ["challengeId": .string(challengeID.uuidString.lowercased())], candidate: .null) }
        guard logins[challengeID] == platform else { throw MusicServiceError.staleResult }
        switch try value[music: "status"].musicRequiredText() {
        case "waiting": return .waiting
        case "confirming": return .scanned
        case "authenticated": let verified = try verified(value[music: "account"], platform: platform); logins.removeValue(forKey: challengeID); _ = try await replace(platform: platform, credential: verified.credential, profile: verified.profile, validatedAt: Date(), expected: baseline); return .confirmed
        case "expired", "refused": logins.removeValue(forKey: challengeID); return .expired
        default: throw MusicServiceError.upstreamInvalid
        }
    }
    private func cancelQRRequest(_ id: UUID, platform: MusicAccountPlatform) async throws {
        let client = client
        try await Task.detached {
            _ = try await client.request(platform: platform.rawValue, operation: "qr.cancel",
                parameters: ["challengeId": .string(id.uuidString.lowercased())], candidate: .null)
        }.value
    }
    public func cancelQR(challengeID: UUID) async throws {
        guard let platform = logins.removeValue(forKey: challengeID) else { return }
        try await cancelQRRequest(challengeID, platform: platform)
    }
    private func sms(platform: MusicAccountPlatform, operation: String, parameters: RuntimeObject, attemptID: UUID) async throws -> RuntimeValue {
        guard smsWork[attemptID] == nil else { throw MusicServiceError.busy }
        let task = Task { try await self.call(platform, operation, parameters, candidate: .null) }
        smsWork[attemptID] = (platform, task)
        defer { smsWork.removeValue(forKey: attemptID) }
        return try await perform(platform: platform) { try await task.value }
    }
    public func sendSMS(platform: MusicAccountPlatform, countryCode: String, phone: String, attemptID: UUID) async throws -> MusicSMSSendReceipt {
        let value = try await sms(platform: platform, operation: "sms.send", parameters: ["phone": .string(phone), "countryCode": .string(countryCode)], attemptID: attemptID)
        guard value[music: "confirmed"].musicBool, let interval = value[music: "retryAfterSeconds"].musicNumber else { throw MusicServiceError.upstreamInvalid }
        return .init(retryAt: Date().addingTimeInterval(interval))
    }
    public func verifySMS(platform: MusicAccountPlatform, countryCode: String, phone: String, code: String, attemptID: UUID) async throws -> MusicAccountStatus {
        let baseline = try snapshot(platform: platform)
        let value = try await sms(platform: platform, operation: "sms.login", parameters: ["phone": .string(phone),
            "countryCode": .string(countryCode), "captcha": .string(code)], attemptID: attemptID)
        let verified = try verified(value, platform: platform)
        return try await replace(platform: platform, credential: verified.credential, profile: verified.profile, validatedAt: Date(), expected: baseline).status
    }
    public func cancelSMS(attemptID: UUID) async {
        guard let value = smsWork[attemptID] else { return }; value.task.cancel(); _ = await value.task.result
    }
    public func close() async throws {
        guard !closed else { return }
        closed = true
        cachedSnapshots.removeAll()
        var failure: Error?
        for platform in MusicAccountPlatform.allCases {
            do { _ = try await drain(platform, reason: .closing) } catch { if failure == nil { failure = error } }
        }
        for observer in observers.values { observer.finish() }
        for observer in observersDetails.values { observer.finish() }
        observersDetails.removeAll()
        observers.removeAll()
        await cacheLifecycle?(.closed)
        if let failure { throw failure }
    }
}

enum MusicLoginQRCode {
    private static let context = CIContext(options: [.cacheIntermediates: false])

    static func encode(_ address: String) throws -> Data {
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { throw MusicServiceError.unavailable }
        filter.setValue(Data(address.utf8), forKey: "inputMessage"); filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let image = filter.outputImage?.transformed(by: .init(scaleX: 8, y: 8)),
              let bytes = context.pngRepresentation(of: image, format: .RGBA8,
                  colorSpace: CGColorSpaceCreateDeviceRGB()) else { throw MusicServiceError.unavailable }
        return bytes
    }
}
