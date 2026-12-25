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
    private var drains: [UUID: @Sendable (MusicAccountPlatform) async throws -> Void] = [:]
    private var observers: [UUID: AsyncStream<MusicAccountChange>.Continuation] = [:]
    private var logins: [UUID: MusicAccountPlatform] = [:]
    private var backgroundRefreshes: [UUID: Task<Void, Never>] = [:]
    private static let owner = "music.accounts.v1"

    public init(database: SQLiteDatabase, cacheDatabase: SQLiteDatabase? = nil, platformClient: MusicPlatformClient,
                cacheLifecycle: (@Sendable (MusicNativeCacheLifecycleEvent) async -> Void)? = nil) {
        self.database = database; self.detailsStore = MusicAccountDetailsStore(database: cacheDatabase ?? database); self.client = platformClient; self.cacheLifecycle = cacheLifecycle

    }

    public func bindPlatformSessions() async throws {
        for platform in MusicAccountPlatform.allCases {
            try await publish(snapshot(platform: platform))
        }
    }

    private static func read(_ db: SQLiteConnection, platform: MusicAccountPlatform, cached: (generation: Int, membership: MusicAccountMembership)? = nil) throws -> MusicAccountSnapshot {
        try db.queryOne("SELECT generation, cookie, scope, validated_at_ms, profile_user_id, profile_display_name, profile_avatar FROM music_accounts WHERE platform=?",
                        [.text(platform.rawValue)]) { row in
            let userID = try row.optionalText(4), cookie = try row.optionalText(1)
            let generation = try row.integer(0)
            let membership = cached.flatMap { $0.generation == generation ? $0.membership : nil }
            let credential = try cookie.map {
                try AccountCredential(siteKey: platform.rawValue, userID: userID ?? "", cookie: $0)
            }
            return MusicAccountSnapshot(platform: platform, generation: generation, scope: try row.optionalText(2),
                validatedAt: try row.optionalDateFromMillis(3), userID: userID,
                profile: cookie == nil ? nil : .init(nickname: try row.optionalText(5) ?? "",
                    avatarURL: try row.optionalText(6).flatMap(URL.init(string:)), membership: membership ?? .init()), credential: credential)
        } ?? MusicAccountSnapshot(platform: platform, generation: 0, scope: nil, validatedAt: nil,
                                  userID: nil, profile: nil, credential: nil)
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

    public func snapshot(platform: MusicAccountPlatform) throws -> MusicAccountSnapshot {
        guard !closed else { throw MusicServiceError.closed }
        let raw = try database.readSync { try Self.read($0, platform: platform) }
        guard let scope = raw.scope, let userID = raw.userID,
              let details = try detailsStore.load(platform: platform, scope: scope, userID: userID) else { return raw }
        return MusicAccountSnapshot(platform: platform, generation: raw.generation, scope: scope, validatedAt: raw.validatedAt, userID: userID, profile: details.profile, credential: raw.credential)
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
    public func registerDrain(_ id: UUID, _ drain: @escaping @Sendable (MusicAccountPlatform) async throws -> Void) {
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
    private func drain(_ platform: MusicAccountPlatform) async throws {
        let active = Array(work.values).filter { $0.platform == platform }
        let sms = smsWork.values.filter { $0.platform == platform }
        for value in sms { value.task.cancel() }
        for operation in active { operation.cancel() }
        await client.retireRequests(platform: platform.rawValue)
        for operation in active { await operation.drain() }
        for value in sms { _ = await value.task.result }
        let retired = logins.filter { $0.value == platform }.map(\.key)
        for id in retired { logins.removeValue(forKey: id); try await cancelQRRequest(id, platform: platform) }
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
        let scope = credential.map { _ in UUID().uuidString.lowercased() }
        let nextGeneration = expected.generation + 1
        let nextMembership: MusicAccountMembership?
        if credential != nil, let profile {
            if profile.membership.vip == nil, expected.userID == credential?.userID,
               expected.profile?.membership.vip != nil {
                nextMembership = expected.profile?.membership
            } else { nextMembership = profile.membership }
        } else { nextMembership = nil }
        let current = try database.transactionSync { db in
            guard try db.ownerRevision(Self.owner) == expectedRevision else { throw SQLiteStorageError.conflict }
            let persisted = try Self.read(db, platform: platform)
            guard persisted.generation == expected.generation, persisted.scope == expected.scope else { throw SQLiteStorageError.conflict }
            try db.upsert("music_accounts", columns: ["platform", "generation", "cookie", "scope", "validated_at_ms",
                "profile_platform", "profile_user_id", "profile_display_name", "profile_avatar"], values: [
                    .text(platform.rawValue), .integer(nextGeneration), .optional(credential?.cookie),
                    .optional(scope), .optionalEpochMillis(validatedAt),
                    .optional(credential.map { _ in platform.rawValue }), .optional(credential?.userID),
                    .optional(credential.map { _ in profile?.nickname ?? "" }), .optional(profile?.avatarURL?.absoluteString)
                ], key: ["platform"])
            try db.commitOwnerRevision(Self.owner, expectedRevision: expectedRevision)
            return try Self.read(db, platform: platform)
        }
        try await drain(platform)
        if let scope = current.scope, let userID = current.userID, let profile, validatedAt != nil { try detailsStore.save(platform: platform, scope: scope, userID: userID, profile: profile, membership: nextMembership ?? profile.membership) } else { try detailsStore.clear(platform: platform) }
        let refreshed = try snapshot(platform: platform)
        try await publish(refreshed)
        for observer in observers.values { observer.yield(.init(previous: expected, current: refreshed)) }
        return refreshed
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
            let value = try await self.call(platform, operation, candidate: .object([
                "platform": .string(credential.siteKey), "userId": .string(credential.userID), "cookie": .string(credential.cookie)]))
            return try await self.verified(value, platform: platform)
        }
    }
    public func acquireSession(platform: MusicAccountPlatform, authenticated: Bool = true) async throws -> MusicAccountSnapshot {
        var value = try snapshot(platform: platform)
        if authenticated, value.credential == nil { throw MusicServiceError.authRequired }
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
    public func refreshProfile(platform: MusicAccountPlatform) async throws -> MusicAccountStatus {
        let baseline = try snapshot(platform: platform)
        guard baseline.credential != nil else { throw MusicServiceError.authRequired }
        let value = try await perform(account: baseline) { try await self.call(platform, "account.profile") }
        let profile = value[music: "profile"]
        let parsedMembership = Self.membership(from: value)
        let nextMembership = parsedMembership.vip == nil && baseline.profile?.membership.vip != nil
            ? baseline.profile!.membership : parsedMembership
        try check(baseline)
        _ = try database.transactionSync { db in
            let revision = try db.ownerRevision(Self.owner)
            let persisted = try Self.read(db, platform: platform)
            guard persisted.generation == baseline.generation, persisted.scope == baseline.scope else { throw SQLiteStorageError.conflict }
            try db.execute("UPDATE music_accounts SET validated_at_ms=?, profile_display_name=?, profile_avatar=? WHERE platform=?",
                           [.epochMillis(Date()), .text(profile[music: "displayName"].musicText), .optional(MusicArtworkURL.normalized(profile[music: "avatar"].musicText)?.absoluteString), .text(platform.rawValue)])
            try db.commitOwnerRevision(Self.owner, expectedRevision: revision)
            return try Self.read(db, platform: platform)
        }
        if let scope = baseline.scope, let userID = baseline.userID { try detailsStore.save(platform: platform, scope: scope, userID: userID, profile: .init(nickname: profile[music: "displayName"].musicText, avatarURL: MusicArtworkURL.normalized(profile[music: "avatar"].musicText), membership: nextMembership), membership: nextMembership) }
        let updated = try snapshot(platform: platform)
        if baseline.validatedAt == nil {
            for observer in observers.values { observer.yield(.init(previous: baseline, current: updated)) }
        } else {
            for observer in observersDetails.values { observer.yield(updated) }
        }
        return updated.status
    }
    public func scheduleBackgroundDetailsRefresh(platforms: [MusicAccountPlatform]) {
        guard !closed else { return }
        for platform in platforms {
            let id = UUID()
            let task = Task<Void, Never> { [weak self] in
                guard let self else { return }
                await self.refreshDetailsInBackground(platform: platform, id: id)
            }
            backgroundRefreshes[id] = task
        }
    }
    private func refreshDetailsInBackground(platform: MusicAccountPlatform, id: UUID) async {
        defer { backgroundRefreshes.removeValue(forKey: id) }
        guard !closed else { return }
        var baseline: MusicAccountSnapshot?
        do {
            let acquired = try await acquireSession(platform: platform, authenticated: true)
            baseline = acquired
            let baseline = acquired
            guard let _ = baseline.credential, let scope = baseline.scope, let userID = baseline.userID else { return }
            if let cached = try detailsStore.load(platform: platform, scope: scope, userID: userID) {
                let now = Date()
                let membership = cached.profile.membership
                let profileValid = cached.profileExpiresAt.map { $0 > now } == true
                let rightsValid: Bool
                if membership.vip == true { rightsValid = (membership.recheckAt ?? membership.expiresAt).map { $0 > now } == true }
                else { rightsValid = membership.checkedAt.map { now.timeIntervalSince($0) < 24 * 3600 } == true }
                if membership.retryAt.map({ $0 > now }) == true || (profileValid && rightsValid) { return }
            }
            let response = try await perform(account: baseline) { try await self.call(platform, "account.profile") }
            guard !closed else { return }
            let raw = response[music: "profile"]
            let membership = Self.membership(from: response)
            let profile = MusicAccountProfile(nickname: raw[music: "displayName"].musicText, avatarURL: MusicArtworkURL.normalized(raw[music: "avatar"].musicText), membership: membership)
            try check(baseline)
            _ = try database.transactionSync { db in
                let persisted = try Self.read(db, platform: platform)
                guard persisted.generation == baseline.generation, persisted.scope == baseline.scope else { throw SQLiteStorageError.conflict }
                try db.execute("UPDATE music_accounts SET validated_at_ms=?,profile_display_name=?,profile_avatar=? WHERE platform=?", [.epochMillis(Date()), .text(profile.nickname), .optional(profile.avatarURL?.absoluteString), .text(platform.rawValue)])
            }
            try detailsStore.save(platform: platform, scope: scope, userID: userID, profile: profile, membership: membership)
            let updated = try snapshot(platform: platform)
            if baseline.validatedAt == nil {
                for observer in observers.values { observer.yield(.init(previous: baseline, current: updated)) }
            } else {
                for observer in observersDetails.values { observer.yield(updated) }
            }
        } catch {
            guard !closed else { return }
            if let expected = baseline {
                do {
                    let current = try snapshot(platform: platform)
                    if current.scope == expected.scope, let scope = current.scope, let userID = current.userID {
                        try detailsStore.saveFailureCooldown(platform: platform, scope: scope, userID: userID, errorCode: String(describing: error), retryAt: Date().addingTimeInterval(6 * 3600))
                    }
                } catch { DebugRuntime.logError(.storage, sub: "music.accounts", event: "failureCooldown", error: error) }
            }
        }
    }
    public func invalidate(_ account: MusicAccountSnapshot) async throws {
        _ = try await replace(platform: account.platform, credential: account.credential,
                              profile: account.profile, validatedAt: nil, expected: account)
    }
    public func signOut(platform: MusicAccountPlatform) async throws {
        _ = try await replace(platform: platform, credential: nil, profile: nil, validatedAt: nil, expected: snapshot(platform: platform))
    }
    public func createQR(platform: MusicAccountPlatform) async throws -> MusicLoginChallenge {
        let id = UUID(); logins[id] = platform
        do {
            let value = try await perform(platform: platform) {
                try await self.call(platform, "qr.create", ["challengeId": .string(id.uuidString.lowercased())], candidate: .null)
            }
            let image: Data
            if let text = value[music: "imageBase64"].stringValue {
                guard let bytes = Data(base64Encoded: text) else { throw MusicServiceError.upstreamInvalid }; image = bytes
            } else { image = try MusicLoginQRCode.encode(value[music: "url"].musicRequiredText()) }
            guard logins[id] == platform else { throw MusicServiceError.staleResult }
            guard let expires = MusicWireCodec.date(value[music: "expiresAt"]) else { throw MusicServiceError.upstreamInvalid }
            return .init(id: id, platform: platform, image: image, expiresAt: expires)
        } catch {
            logins.removeValue(forKey: id)
            try await cancelQRRequest(id, platform: platform); throw error
        }
    }
    public func pollQR(challengeID: UUID) async throws -> MusicLoginProgress {
        guard let platform = logins[challengeID] else { throw MusicServiceError.staleResult }
        let baseline = try snapshot(platform: platform)
        let value = try await perform(platform: platform) {
            try await self.call(platform, "qr.poll", ["challengeId": .string(challengeID.uuidString.lowercased())], candidate: .null)
        }
        guard logins[challengeID] == platform else { throw MusicServiceError.staleResult }
        switch try value[music: "status"].musicRequiredText() {
        case "waiting": return .waiting
        case "confirming": return .scanned
        case "authenticated":
            let verified = try verified(value[music: "account"], platform: platform)
            logins.removeValue(forKey: challengeID)
            _ = try await replace(platform: platform, credential: verified.credential, profile: verified.profile, validatedAt: Date(), expected: baseline)
            return .confirmed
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
        let pendingRefreshes = Array(backgroundRefreshes.values)
        for task in pendingRefreshes { task.cancel() }
        for platform in MusicAccountPlatform.allCases { try await drain(platform) }
        for task in pendingRefreshes { await task.value }
        backgroundRefreshes.removeAll()
        for observer in observers.values { observer.finish() }
        for observer in observersDetails.values { observer.finish() }
        observersDetails.removeAll()
        observers.removeAll()
        await cacheLifecycle?(.closed)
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
