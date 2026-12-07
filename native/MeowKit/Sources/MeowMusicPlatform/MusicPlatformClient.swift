import Foundation
import MeowDebug
import MeowRuntime

/// Borrows the app runtime; account owners publish only durable sessions.
public actor MusicPlatformClient {
    private let connect: @Sendable () async throws -> RuntimeHTTPClient
    private var connection: RuntimeHTTPClient?
    private var connecting: Task<RuntimeHTTPClient, Error>?
    private var prepareSession: (@Sendable (String) async throws -> Void)?
    private var publications: [String: Task<Void, Error>] = [:]
    private var scopes: [String: String] = [:]
    private var work: [UUID: (platform: String, writing: Bool, task: Task<RuntimeValue, Error>)] = [:]
    private var closed = false
    private var closing: Task<Void, Error>?
    private static let writes: Set<String> = [
        "dailyStyle.save", "sync.write", "feedback.send", "feedback.upload", "vip.checkIn", "sms.send"
    ]
    public init(connection: @escaping @Sendable () async throws -> RuntimeHTTPClient) { connect = connection }
    private func runtime() async throws -> RuntimeHTTPClient {
        guard !closed else { throw MusicServiceError.closed }
        if let connection { return connection }
        if let connecting { return try await connecting.value }
        let task = Task { try await connect() }
        connecting = task
        defer { connecting = nil }
        let value = try await task.value
        connection = value
        return value
    }
    public func bindSessions(_ prepare: @escaping @Sendable (String) async throws -> Void) { prepareSession = prepare }
    public func contentRevision(platform: String) async throws -> String? {
        guard !closed else { throw MusicServiceError.closed }
        try await prepareSession?(platform)
        if let publication = publications[platform] { try await publication.value }
        return scopes[platform]
    }
    public func publish(platform: String, session: RuntimeValue?, authorize: (@Sendable () throws -> Void)? = nil) async throws {
        guard !closed else { throw MusicServiceError.closed }
        let previous = publications[platform]
        let task = Task { [self] in
            if let previous { _ = await previous.result }
            try authorize?()
            if session == nil, connection == nil, connecting == nil { return }
            let runtime = try await runtime()
            let receipt = try await runtime.call(module: .musicPlatform, operation: "session.update", parameters: .object([
                "platform": .string(platform), "session": session ?? .null
            ]), onDispatch: { try authorize?() })
            guard receipt[music: "published"].musicBool else { throw MusicServiceError.upstreamFailed }
        }
        publications[platform] = task
        try await task.value
        scopes[platform] = session?[music: "scope"].musicText
    }
    public func request(platform: String, operation: String, parameters: RuntimeObject = [:],
                        candidate: RuntimeValue? = nil,
                        authorize: (@Sendable () throws -> Void)? = nil) async throws -> RuntimeValue {
        guard !closed else { throw MusicServiceError.closed }
        try Task.checkCancellation()
        if candidate == nil {
            try await prepareSession?(platform)
            if let publication = publications[platform] { try await publication.value }
        }
        let runtime = try await runtime()
        var fields: RuntimeObject = ["platform": .string(platform), "operation": .string(operation), "params": .object(parameters)]
        if let candidate { fields["candidate"] = candidate }
        let payload = RuntimeValue.object(fields)
        let timeout: RuntimeCallTimeout = platform == "wy" && operation == "sync.prepare" ? .seconds(60) : .standard
        let task = Task { try await runtime.call(module: .musicPlatform, operation: "request", parameters: payload,
            timeout: timeout, preservingAcceptedReceipt: Self.writes.contains(operation), onDispatch: { try authorize?() }) }
        let id = UUID()
        work[id] = (platform, Self.writes.contains(operation), task)
        defer { work.removeValue(forKey: id) }
        do { return try await task.value }
        catch {
            if Self.writes.contains(operation), operation != "sms.send" {
                if let remote = error as? RuntimeHTTPError, case .remote(let code) = remote {
                    return .object(["status": .string("notSent"), "errorCode": .string(code)])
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
        let runtime = try await runtime()
        var parameters: RuntimeObject = [:]
        if let platform { parameters["platform"] = .string(platform) }
        _ = try await runtime.call(module: .musicPlatform, operation: "cache.clear", parameters: .object(parameters))
    }
    public func revoke() async throws {
        for platform in ["wy", "tx", "kg", "kw", "mg"] { try await publish(platform: platform, session: nil) }
    }
    func drainPublications() async throws {
        for publication in Array(publications.values) { try await publication.value }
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
            prepareSession = nil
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
                case "QUALITY_UNAVAILABLE": return .qualityDisabled
                case "FORBIDDEN": return .permissionDenied
                case "TRIAL_ONLY": return .previewOnly
                case "STORAGE_ERROR": return .storageFailed
                case "STORAGE_CONFLICT": return .storageConflict
                case "VERIFICATION_REQUIRED", "SIGNATURE_REQUIRED": return .verificationRequired
                case "NOT_FOUND": return .notFound
                case "LIMIT": return .limit
                case "UNSUPPORTED": return .unsupported
                default: return MusicServiceError(rawValue: code) ?? .upstreamFailed
                }
            }
        }
        return .upstreamFailed
    }
}
public extension RuntimeValue {
    subscript(music key: String) -> RuntimeValue {
        if case .object(let fields) = self { return fields[key] ?? .null }
        return .null
    }
    var musicText: String { if case .string(let value) = self { return value }; return "" }
    var musicNumber: Double? { if case .number(let value) = self { return value }; return nil }
    var musicBool: Bool { if case .bool(let value) = self { return value }; return false }
    var musicArray: [RuntimeValue] { if case .array(let values) = self { return values }; return [] }
    func musicRequiredText() throws -> String {
        guard case .string(let value) = self, !value.isEmpty else { throw MusicServiceError.upstreamInvalid }
        return value
    }
    func musicRequiredArray() throws -> [RuntimeValue] {
        guard case .array(let values) = self else { throw MusicServiceError.upstreamInvalid }
        return values
    }
    func musicData() throws -> Data { try RuntimeJSON.encode(self) }
}
