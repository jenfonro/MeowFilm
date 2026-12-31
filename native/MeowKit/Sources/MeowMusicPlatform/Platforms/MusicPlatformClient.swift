import Foundation
import MeowDebug
import MeowRuntime

/// Borrows the app runtime; account owners publish only durable sessions.
public actor MusicPlatformClient {
    private let connect: @Sendable () async throws -> RuntimeHTTPClient
    private var connection: RuntimeHTTPClient?
    private var connecting: Task<RuntimeHTTPClient, Error>?
    private var publishedConnectionID: ObjectIdentifier?
    private var syncTask: Task<[String: String?], Error>?
    private var syncTaskConnectionID: ObjectIdentifier?
    private var sessionSyncHandler: (@Sendable (RuntimeHTTPClient) async throws -> [String: String?])?
    private var requestHandler: (@Sendable (String) async -> Void)?
    public func setRequestHandler(_ handler: @escaping @Sendable (String) async -> Void) { requestHandler = handler }
    private var publications: [String: Task<Void, Error>] = [:]
    private var scopes: [String: String] = [:]
    private var work: [UUID: (platform: String, writing: Bool, task: Task<RuntimeValue, Error>)] = [:]
    private var closed = false
    private var closing: Task<Void, Error>?
    private static let writes: Set<String> = [
        "dailyStyle.save", "sync.write", "feedback.send", "feedback.upload", "vip.checkIn", "sms.send"
    ]
    public init(connection: @escaping @Sendable () async throws -> RuntimeHTTPClient) { connect = connection }
    private func syncSessionsIfNeeded(_ value: RuntimeHTTPClient) async throws {
        guard ObjectIdentifier(value) != publishedConnectionID, let handler = sessionSyncHandler else { return }
        let targetID = ObjectIdentifier(value)
        let sync: Task<[String: String?], Error>
        if let existing = syncTask, syncTaskConnectionID == targetID { sync = existing }
        else {
            sync = Task { try await handler(value) }
            syncTask = sync
            syncTaskConnectionID = targetID
        }
        do {
            let refreshed = try await sync.value
            if let connection, ObjectIdentifier(connection) == targetID {
                publishedConnectionID = targetID
                scopes = refreshed.compactMapValues { $0 }
            }
            if syncTaskConnectionID == targetID { syncTask = nil; syncTaskConnectionID = nil }
        } catch {
            if syncTaskConnectionID == targetID { syncTask = nil; syncTaskConnectionID = nil }
            throw error
        }
    }
    private func runtime() async throws -> RuntimeHTTPClient {
        guard !closed else { throw MusicServiceError.closed }
        if let connection, !connection.isClosed {
            try await syncSessionsIfNeeded(connection)
            guard self.connection === connection, !connection.isClosed else { return try await runtime() }
            return connection
        }
        connection = nil
        if let connecting {
            let value = try await connecting.value
            if connection == nil || connection?.isClosed == true { connection = value }
            try await syncSessionsIfNeeded(value)
            guard self.connection === value, !value.isClosed else { return try await runtime() }
            return value
        }
        let task = Task { try await connect() }
        connecting = task
        defer { connecting = nil }
        let value = try await task.value
        connection = value
        try await syncSessionsIfNeeded(value)
        guard self.connection === value, !value.isClosed else { return try await runtime() }
        return value
    }
    public func setSessionSyncHandler(_ handler: @escaping @Sendable (RuntimeHTTPClient) async throws -> [String: String?]) {
        sessionSyncHandler = handler
    }
    public func contentRevision(platform: String) async throws -> String? {
        guard !closed else { throw MusicServiceError.closed }
        if let publication = publications[platform] { try await publication.value }
        return scopes[platform]
    }
    public func publish(platform: String, session: RuntimeValue?, authorize: (@Sendable () throws -> Void)? = nil) async throws {
        guard !closed else { throw MusicServiceError.closed }
        let previous = publications[platform]
        let task = Task { [self] in
            if let previous { _ = await previous.result }
            try authorize?()
            if session == nil, (connection == nil || connection?.isClosed == true), connecting == nil { return }
            let runtime = try await runtime()
            let receipt = try await runtime.call(module: .musicPlatform, operation: "session.update", parameters: .object([
                "platform": .string(platform), "session": session ?? .null
            ]), onDispatch: { try authorize?() })
            guard receipt[music: "published"].musicBool else { throw MusicServiceError.upstreamFailed }
        }
        publications[platform] = task
        defer { if publications[platform] == task { publications.removeValue(forKey: platform) } }
        try await task.value
        scopes[platform] = session?[music: "scope"].musicText
    }
    public func request(platform: String, operation: String, parameters: RuntimeObject = [:],
                        candidate: RuntimeValue? = nil,
                        authorize: (@Sendable () throws -> Void)? = nil) async throws -> RuntimeValue {
        guard !closed else { throw MusicServiceError.closed }
        try Task.checkCancellation()
        if candidate == nil {
            if let publication = publications[platform] { try await publication.value }
        }
        if candidate == nil, !operation.hasPrefix("account."), let requestHandler {
            Task { await requestHandler(platform) }
        }
        var fields: RuntimeObject = ["platform": .string(platform), "operation": .string(operation), "params": .object(parameters)]
        if let candidate { fields["candidate"] = candidate }
        let payload = RuntimeValue.object(fields)
        let timeout: RuntimeCallTimeout
        if operation == "sync.read" { timeout = .seconds(120) }
        else if operation == "sync.write" { timeout = .seconds(60) }
        else { timeout = platform == "wy" && operation == "sync.prepare" ? .seconds(60) : .standard }
        let read = ["search", "home", "channels", "channel", "charts", "artistActivity", "playlist", "playlist.complete",
                    "playlists", "song", "songs", "album", "artist", "chart", "searchDiscovery", "searchHotPlayback", "lyrics",
                    "chorus", "audio.options", "audio", "account.profile", "sync.read", "similar", "recommendations",
                    "daily", "fm", "heartbeat", "queueRecommendations", "personalPlaylists", "dailyStyle.get"].contains(operation)
        let isSharedCandidateAudio = candidate != nil && (operation == "audio" || operation == "audio.options")
        let task = Task {
            try await runtimeRead(idempotent: read) {
                try await self.runtime().call(module: .musicPlatform, operation: "request", parameters: payload,
                                              timeout: timeout, onDispatch: { try authorize?() })
            }
        }
        let id = UUID()
        if !isSharedCandidateAudio {
            work[id] = (platform, Self.writes.contains(operation), task)
        }
        defer { if !isSharedCandidateAudio { work.removeValue(forKey: id) } }
        do {
            if isSharedCandidateAudio {
                return try await withTaskCancellationHandler {
                    try await task.value
                } onCancel: {
                    task.cancel()
                }
            }
            return try await task.value
        }
        catch {
            if Self.writes.contains(operation), operation != "sms.send" {
                if let remote = error as? RuntimeHTTPError, case .remote(let code) = remote {
                    return .object(["status": .string("notSent"), "errorCode": .string(code)])
                }
                if let service = error as? MusicServiceError,
                   [.cancelled, .authRequired, .sessionExpired, .accessUnavailable, .staleAccess, .staleResult, .targetChanged, .closed].contains(service) {
                    return .object(["status": .string("notSent"), "errorCode": .string(service.rawValue)])
                }
                return .object(["status": .string("unknown"), "errorCode": .string(Self.error(error).rawValue)])
            }
            if let remote = error as? RuntimeHTTPError, case .remote(let code) = remote {
                switch code {
                case "INVALID_CODE": throw MusicSMSFailure(reason: .requestRejected, detail: .invalidCode)
                case "INVALID_PHONE": throw MusicSMSFailure(reason: .invalidRequest, detail: .invalidPhone)
                case "ACCOUNT_SELECTION_REQUIRED": throw MusicSMSFailure(reason: .verificationRequired, detail: .accountSelectionRequired)
                default: break
                }
            }
            throw Self.error(error)
        }
    }
    public func retireRequests(platform: String) async {
        let pending = Array(work.values).filter { $0.platform == platform }
        for entry in pending where !entry.writing { entry.task.cancel() }
        for entry in pending { _ = await entry.task.result }
    }
    public func clear(platform: String? = nil) async throws {
        guard !closed else { throw MusicServiceError.closed }
        guard (connection != nil && connection?.isClosed == false) || connecting != nil else { return }
        let runtime = try await runtime()
        var parameters: RuntimeObject = [:]
        if let platform { parameters["platform"] = .string(platform) }
        _ = try await runtime.call(module: .musicPlatform, operation: "cache.clear", parameters: .object(parameters))
    }
    public func revoke() async throws {
        for platform in ["wy", "tx", "kg", "kw", "mg"] { try await publish(platform: platform, session: nil) }
    }
    func drainPublications() async throws {
        for publication in Array(publications.values) { _ = await publication.result }
    }
    public func drain() async throws {
        try await drainPublications()
        for entry in Array(work.values) { _ = await entry.task.result }
    }
    public func close() async throws {
        if let closing { return try await closing.value }
        let task = Task { [self] in
            for entry in work.values where !entry.writing { entry.task.cancel() }
            try await drain()
            try await revoke()
            closed = true
        }
        closing = task
        try await task.value
    }
    public static func error(_ error: Error) -> MusicServiceError {
        if let value = error as? MusicServiceError { return value }
        if error is CancellationError { return .cancelled }
        if let value = error as? RuntimeHTTPError {
            switch value {
            case .cancelled: return .cancelled
            case .closed: return .closed
            case .connectionFailed: return .runtimeConnectionFailed
            case .timeout: return .timeout
            case .invalidRequest: return .invalidRequest
            case .invalidResponse: return .invalidResponse
            case .remote(let code):
                switch code {
                case "CANCELLED": return .cancelled
                case "CLOSED": return .closed
                case "TIMEOUT": return .timeout
                case "AUTH_REQUIRED", "INVALID_CREDENTIALS": return .authRequired
                case "AUTH_EXPIRED": return .sessionExpired
                case "STALE_SESSION": return .staleResult
                case "INVALID_REQUEST": return .invalidRequest
                case "INVALID_RESPONSE", "REDIRECT_DENIED": return .upstreamInvalid
                case "NETWORK_ERROR": return .connectionFailed
                case "UPSTREAM_HTTP": return .upstreamFailed
                case "UPSTREAM_ERROR": return .requestRejected
                case "RATE_LIMITED": return .rateLimited
                case "MEDIA_UNAVAILABLE": return .audioUnavailable
                case "QUALITY_UNAVAILABLE": return .qualityUnavailable
                case "FORBIDDEN": return .permissionDenied
                case "TRIAL_ONLY": return .previewOnly
                case "NO_COPYRIGHT": return .noCopyright
                case "STORAGE_ERROR": return .storageFailed
                case "STORAGE_CONFLICT": return .storageConflict
                case "VERIFICATION_REQUIRED", "SIGNATURE_REQUIRED": return .verificationRequired
                case "INCOMPLETE_PAGE": return .incompletePage
                case "CONFIRMATION_EXPIRED": return .confirmationExpired
                case "CREATE_UNCONFIRMED": return .createUnconfirmed
                case "PENDING_TARGET_DISABLED": return .pendingTargetDisabled
                case "ACCOUNT_REBIND_REQUIRED": return .accountRebindRequired
                case "NOT_FOUND": return .notFound
                case "LIMIT": return .limit
                case "UNSUPPORTED": return .unsupported
                default: return MusicServiceError(rawValue: code) ?? .upstreamFailed
                }
            }
        }
        if error is RuntimeLaunchError { return .runtimeLaunchFailed }
        return MusicServiceError.sanitized(error)
    }
}
