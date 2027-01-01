import Foundation
import MeowContracts
import MeowDebug

public enum RuntimeHTTPError: LocalizedError, Sendable, Equatable, CancellationErrorRepresentable {
    case cancelled, timeout, closed, connectionFailed(Int), invalidRequest, invalidResponse, remote(String)
    public var isCancellationError: Bool { self == .cancelled || self == .remote("CANCELLED") }
    public var isHostUnreachable: Bool {
        switch self { case .connectionFailed(NSURLErrorCannotConnectToHost), .connectionFailed(NSURLErrorCannotFindHost): return true; default: return false }
    }
    public var isConnectionLost: Bool { self == .connectionFailed(NSURLErrorNetworkConnectionLost) }
    public var disconnected: Bool { isHostUnreachable || isConnectionLost }

    public var errorDescription: String? {
        switch self {
        case .cancelled: return "运行器请求已取消"
        case .timeout: return "本地运行器请求超时"
        case .closed: return "本地运行器已关闭"
        case .connectionFailed(let code):
            switch code {
            case NSURLErrorCannotConnectToHost: return "无法连接本地运行器（错误码 \(code)）"
            case NSURLErrorNetworkConnectionLost: return "本地运行器连接中断（错误码 \(code)）"
            default: return "本地运行器通信失败（错误码 \(code)）"
            }
        case .invalidRequest: return "运行器请求无效"
        case .invalidResponse: return "运行器响应无效"
        case .remote(let code): return "运行器拒绝请求：\(code)"
        }
    }
}

/// Reborrow through the module owner so that publication and shutdown gates are observed again.
public func runtimeRead<T: Sendable>(idempotent: Bool, _ operation: @Sendable () async throws -> T) async throws -> T {
    do { return try await operation() }
    catch let error as RuntimeHTTPError where idempotent && error.disconnected {
        try Task.checkCancellation()
        return try await operation()
    }
}

public enum RuntimeHTTPChannel: Sendable {
    case rpc
    case image
}

/// One HTTP client with ordinary and extended-deadline transports. Business modules
/// borrow it; only its App owner closes and drains the URLSessions.
public final class RuntimeHTTPClient: @unchecked Sendable {
    private static let protocolName = "runtime.http.v1"
    // Zero can select URL loading defaults. Keep both transport deadlines far
    // beyond an idle subscription; the connection owns the short admission timer.
    private static let eventTransportTimeout: TimeInterval = 365 * 24 * 60 * 60
    let baseURL: URL
    let timeout: TimeInterval
    private let state: RuntimeHTTPState
    let session: URLSession
    private let imageSession: URLSession?
    private let eventConfiguration: URLSessionConfiguration
    private let delegateQueue: OperationQueue?
    private let onHostUnreachable: (@Sendable () -> Void)?
    private let transportReporter: (@Sendable (Int, Bool) -> Void)?
    private let healthLock = NSLock()
    private var suspectedLostHandler: (@Sendable () -> Void)?
    private var healthVerifier: (@Sendable () async -> RuntimeSession.ForegroundHealthResult)?

    public convenience init(baseURL: URL, timeout: TimeInterval = 30) throws {
        try self.init(baseURL: baseURL, timeout: timeout, configuration: .ephemeral)
    }

    init(baseURL: URL, timeout: TimeInterval = 30,
         configuration: URLSessionConfiguration, delegateQueue: OperationQueue? = nil) throws {
        guard let components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = components.host, !host.isEmpty,
              timeout.isFinite, timeout > 0 else { throw RuntimeHTTPError.invalidRequest }
        self.baseURL = baseURL
        self.timeout = timeout
        self.delegateQueue = delegateQueue
        self.onHostUnreachable = nil
        transportReporter = nil
        suspectedLostHandler = nil; healthVerifier = nil
        state = RuntimeHTTPState(hasImageSession: true)
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = timeout
        configuration.httpMaximumConnectionsPerHost = 64
        // Each read owns its complete deadline so a single call can extend it.
        configuration.timeoutIntervalForResource = 0
        eventConfiguration = configuration.copy() as! URLSessionConfiguration
        eventConfiguration.timeoutIntervalForRequest = Self.eventTransportTimeout
        eventConfiguration.timeoutIntervalForResource = Self.eventTransportTimeout
        let imageConfiguration = configuration.copy() as! URLSessionConfiguration
        imageConfiguration.timeoutIntervalForRequest = 0
        session = URLSession(configuration: configuration, delegate: RuntimeHTTPDelegate(state: state, isImage: false),
                             delegateQueue: delegateQueue)
        imageSession = URLSession(configuration: imageConfiguration, delegate: RuntimeHTTPDelegate(state: state, isImage: true),
                                  delegateQueue: delegateQueue)
    }

    /// The caller owns extended or unlimited deadlines; URLSession must not
    /// impose the ordinary request timeout on this transport.
    private init(rulesFor parent: RuntimeHTTPClient) {
        baseURL = parent.baseURL
        timeout = 0
        delegateQueue = parent.delegateQueue
        onHostUnreachable = { [weak parent] in parent?.notifyHostUnreachable() }
        transportReporter = { [weak parent] code, allowProbe in parent?.reportTransportErrorCode(code, allowSuspectedLostProbe: allowProbe) }
        suspectedLostHandler = nil; healthVerifier = nil
        state = RuntimeHTTPState(hasImageSession: false)
        let configuration = parent.eventConfiguration.copy() as! URLSessionConfiguration
        configuration.httpMaximumConnectionsPerHost = 64
        configuration.timeoutIntervalForRequest = 0
        configuration.timeoutIntervalForResource = 0
        eventConfiguration = parent.eventConfiguration
        session = URLSession(configuration: configuration, delegate: RuntimeHTTPDelegate(state: state, isImage: false),
                             delegateQueue: delegateQueue)
        imageSession = nil
    }

    /// Borrowers must replace a retired endpoint, even while its accepted requests drain.
    public var isClosed: Bool { admissionError != nil }
    var admissionError: RuntimeHTTPError? { state.admissionError }
    public var endpointURL: URL { baseURL }

    /// Observes irreversible client revocation, not HTTP drain or executor exit.
    /// Cancelling a borrower only removes its wait; it never closes this client.
    public func waitUntilClosed() async throws {
        try await state.waitUntilClosed()
    }

    public func describe(timeout: TimeInterval? = nil, isHealthProbe: Bool = false) async throws -> RuntimeValue {
        try await request(method: "GET", path: "/v1/describe", timeout: timeout, isHealthProbe: isHealthProbe)
    }

    func setConnectionHealthHandlers(onSuspectedLost: @escaping @Sendable () -> Void,
                                     verifier: @escaping @Sendable () async -> RuntimeSession.ForegroundHealthResult) {
        healthLock.withLock { suspectedLostHandler = onSuspectedLost; healthVerifier = verifier }
    }
    public func verifyHealthAfterConnectionLost() async -> RuntimeSession.ForegroundHealthResult {
        let verifier = healthLock.withLock { healthVerifier }
        guard let verifier else { return .unavailable }
        return await verifier()
    }
    func reportTransportErrorCode(_ code: Int, allowSuspectedLostProbe: Bool = true) {
        if let transportReporter { transportReporter(code, allowSuspectedLostProbe); return }
        let error = RuntimeHTTPError.connectionFailed(code)
        if error.isHostUnreachable { notifyHostUnreachable() }
        else if error.isConnectionLost && allowSuspectedLostProbe {
            let handler = healthLock.withLock { suspectedLostHandler }
            if let handler { handler() } else { notifyHostUnreachable() }
        }
    }

    /// The relative reference is both the public image identity and cache key.
    public static func metadataImageURL(_ path: String) -> URL? {
        guard metadataImageProvider(path) != nil else { return nil }
        return URL(string: path)
    }

    private static let uploadAllowedCharacters = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
    )

    private static func metadataImageProvider(_ path: String) -> RuntimeModule? {
        if path.hasPrefix("/v1/tmdb/images/"), path.count > "/v1/tmdb/images/".count { return .tmdb }
        if path.hasPrefix("/v1/douban/images/"), path.count > "/v1/douban/images/".count { return .douban }
        return nil
    }

    public func readMetadataImage(_ reference: URL) async throws -> Data {
        guard reference.baseURL == nil, reference.scheme == nil,
              let provider = Self.metadataImageProvider(reference.absoluteString) else { throw RuntimeHTTPError.invalidRequest }
        return try await readTrustedImage(reference, provider: provider)
    }

    public static func sourceImageURL(_ path: String) -> URL? {
        guard path.hasPrefix("/v1/source/images/"), path.count > "/v1/source/images/".count else { return nil }
        return URL(string: path)
    }

    public func readSourceImage(_ reference: String) async throws -> Data {
        guard let url = Self.sourceImageURL(reference) else { throw RuntimeHTTPError.invalidRequest }
        return try await readTrustedImage(url, provider: .source)
    }

    private func readTrustedImage(_ reference: URL, provider: RuntimeModule) async throws -> Data {
        guard !Task.isCancelled else { throw RuntimeHTTPError.cancelled }
        let requestID = UUID().uuidString.lowercased()
        var request = URLRequest(url: URL(string: reference.absoluteString, relativeTo: baseURL)!.absoluteURL,
                                 cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpShouldHandleCookies = false
        request.setValue(requestID, forHTTPHeaderField: "X-Meow-Request-Id")
        request.setValue("image/*", forHTTPHeaderField: "Accept")
        let debugEnabled = DebugRuntime.isEnabled
        let debugOp = debugEnabled ? (DebugTraceContext.current.opId ?? DebugTraceContext.nextOpID()) : nil
        let debugTrace = debugEnabled ? DebugTraceContext.current.traceId : nil
        if let debugOp { request.setValue(debugOp, forHTTPHeaderField: "X-Meow-Debug-Op") }
        if let debugTrace { request.setValue(debugTrace, forHTTPHeaderField: "X-Meow-Debug-Trace") }
        let started = debugEnabled ? DispatchTime.now().uptimeNanoseconds : 0
        let read = RuntimeHTTPImageRead(provider: provider, state: state, expectedRequestID: requestID) { [weak self] code in
            self?.reportTransportErrorCode(code)
        }
        let outgoing = request
        let data: Data = try await withTaskCancellationHandler(operation: { try await withCheckedThrowingContinuation { continuation in
                state.start(continuation: continuation) {
                    let transport = imageSession ?? session
                    let task = transport.dataTask(with: outgoing)
                    task.delegate = read
                    read.install(task, continuation: continuation, timeout: timeout)
                    task.resume()
                }
            } }, onCancel: { read.cancel() })
        guard !state.isTerminated else { throw RuntimeHTTPError.closed }
        if debugEnabled {
            let ms = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000.0
            DebugRuntime.log(.runtimeBridge, sub: "http.image", event: "response", level: .debug,
                             opId: debugOp, traceId: debugTrace, durationMs: ms, data: .object([
                                "path": .string(reference.absoluteString),
                                "provider": .string(provider.rawValue),
                                "bytes": .int(data.count)
                             ]))
        }
        return data
    }

    public func call(module: RuntimeModule, operation: String,
                     parameters: RuntimeValue = .object([:]), timeout: RuntimeCallTimeout = .standard,
                     channel: RuntimeHTTPChannel = .rpc,
                     onDispatch: (@Sendable () throws -> Void)? = nil) async throws -> RuntimeValue {
        guard !operation.isEmpty else {
            throw RuntimeHTTPError.invalidRequest
        }
        let body: Data
        do { body = try RuntimeJSON.encode(parameters) }
        catch { throw RuntimeHTTPError.invalidRequest }
        let effectiveTimeout: TimeInterval?
        switch timeout {
        case .standard: effectiveTimeout = self.timeout
        case .unlimited: effectiveTimeout = nil
        case .seconds(let seconds):
            guard seconds.isFinite, seconds > 0 else { throw RuntimeHTTPError.invalidRequest }
            effectiveTimeout = seconds
        }
        let path = "/v1/\(module.rawValue)/\(operation)"
        if case .rpc = channel, effectiveTimeout == nil || effectiveTimeout! > self.timeout {
            let transport = try state.rulesClient { RuntimeHTTPClient(rulesFor: self) }
            let value = try await transport.request(method: "POST", path: path,
                                                    body: body, module: module, timeout: effectiveTimeout,
                                                    onDispatch: onDispatch, isHealthProbe: false)
            guard !state.isTerminated else { throw RuntimeHTTPError.closed }
            return value
        }
        return try await request(method: "POST", path: path,
                                 body: body, module: module,
                                 timeout: effectiveTimeout,
                                 onDispatch: onDispatch,
                                 channel: channel, isHealthProbe: false)
    }

    public func settingsChanged(_ change: RuntimeSettingsChange) async throws {
        let body = try RuntimeJSON.encode(change.runtimeValue)
        let value = try await request(method: "POST", path: "/v1/settings/changed", body: body)
        guard value == .object(["notified": .bool(true)]) else { throw RuntimeHTTPError.invalidResponse }
    }

    /// Observes snapshots without owning the business session or the App runtime.
    /// The module identifier is independent of the finite RPC module registry.
    public func events(moduleID: String, sessionID: UUID, after: Int64 = 0) throws -> RuntimeHTTPEvents {
        guard !Task.isCancelled else { throw RuntimeHTTPError.cancelled }
        guard let first = moduleID.utf8.first, (97...122).contains(first),
              moduleID.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }),
              after >= -1, after <= 9_007_199_254_740_991 else { throw RuntimeHTTPError.invalidRequest }
        let requestID = UUID().uuidString.lowercased(), id = UUID()
        let url = URL(string: "/v1/\(moduleID)/events/\(sessionID.uuidString.lowercased())?after=\(after)",
                      relativeTo: baseURL)!.absoluteURL
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData,
                                 timeoutInterval: Self.eventTransportTimeout)
        request.httpShouldHandleCookies = false
        request.setValue(requestID, forHTTPHeaderField: "X-Meow-Request-Id")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if DebugRuntime.isEnabled {
            let op = DebugTraceContext.current.opId ?? DebugTraceContext.nextOpID()
            request.setValue(op, forHTTPHeaderField: "X-Meow-Debug-Op")
            if let trace = DebugTraceContext.current.traceId {
                request.setValue(trace, forHTTPHeaderField: "X-Meow-Debug-Trace")
            }
            DebugRuntime.log(.runtimeBridge, sub: "http.events", event: "open", opId: op, data: .object([
                "requestId": .string(requestID),
                "module": .string(moduleID),
                "sessionId": .string(sessionID.uuidString.lowercased()),
                "after": .integer(after)
            ]))
        }
        let state = state
        let events = RuntimeHTTPEvents(sessionID: sessionID, after: after, expectedRequestID: requestID,
                                       isClientTerminated: { state.isTerminated },
                                       onTransportErrorCode: { [weak self] code in self?.reportTransportErrorCode(code) }) { state.endEvents(id) }
        try state.startEvents(id, events.connection)
        events.connection.start(request: request, configuration: eventConfiguration, admissionTimeout: timeout)
        return events
    }

    public func upload(module: RuntimeModule, installationID: String, sourceRevision: Int,
                       source: Data, basename: String? = nil) async throws -> RuntimeValue {
        guard sourceRevision > 0, sourceRevision <= 9_007_199_254_740_991 else {
            throw RuntimeHTTPError.invalidRequest
        }
        guard let id = installationID.addingPercentEncoding(withAllowedCharacters: Self.uploadAllowedCharacters),
              let name = (basename ?? "").addingPercentEncoding(withAllowedCharacters: Self.uploadAllowedCharacters) else {
            throw RuntimeHTTPError.invalidRequest
        }
        let query = basename == nil ? "" : "?basename=\(name)"
        return try await request(method: "PUT",
            path: "/v1/\(module.rawValue)/sources/\(id)/\(sourceRevision)\(query)",
            body: source, raw: true, module: module)
    }

    public func close() async {
        invalidate()
        await waitForDrain()
    }

    func waitForDrain() async {
        await state.acceptedRulesClient?.waitForDrain()
        await state.waitForInvalidation()
    }

    // End admission and SSE now, without revoking receipts for already dispatched calls.
    func retire() {
        if state.stopAdmission(.connectionFailed(NSURLErrorNetworkConnectionLost)) {
            session.finishTasksAndInvalidate()
            imageSession?.finishTasksAndInvalidate()
        }
    }

    func invalidate() {
        if state.stopAdmission(.closed) {
            session.invalidateAndCancel()
            imageSession?.invalidateAndCancel()
        }
    }

    func notifyHostUnreachable() {
        if let onHostUnreachable { onHostUnreachable() }
        else { retire() }
    }

    private func request(method: String, path: String, body: Data? = nil, raw: Bool = false,
                         module: RuntimeModule? = nil, timeout: TimeInterval? = nil,
                         onDispatch: (@Sendable () throws -> Void)? = nil,
                         channel: RuntimeHTTPChannel = .rpc, isHealthProbe: Bool = false) async throws -> RuntimeValue {
        guard !Task.isCancelled else { throw RuntimeHTTPError.cancelled }
        if let admissionError { throw admissionError }
        guard let url = URL(string: path, relativeTo: baseURL)?.absoluteURL else {
            throw RuntimeHTTPError.invalidRequest
        }
        let requestID = UUID().uuidString.lowercased()
        let deadline: TimeInterval
        switch channel {
        case .rpc: deadline = timeout ?? self.timeout
        case .image: deadline = timeout ?? 0
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: deadline)
        request.httpMethod = method
        request.httpBody = body
        request.httpShouldHandleCookies = false
        request.setValue("close", forHTTPHeaderField: "Connection")
        request.setValue(requestID, forHTTPHeaderField: "X-Meow-Request-Id")
        let debugEnabled = DebugRuntime.isEnabled
        let debugOp = debugEnabled ? (DebugTraceContext.current.opId ?? DebugTraceContext.nextOpID()) : nil
        let debugTrace = debugEnabled ? DebugTraceContext.current.traceId : nil
        if let debugOp { request.setValue(debugOp, forHTTPHeaderField: "X-Meow-Debug-Op") }
        if let debugTrace { request.setValue(debugTrace, forHTTPHeaderField: "X-Meow-Debug-Trace") }
        let started = debugEnabled ? DispatchTime.now().uptimeNanoseconds : 0
        if let body {
            request.setValue(raw ? "application/octet-stream" : "application/json", forHTTPHeaderField: "Content-Type")
            request.setValue(String(body.count), forHTTPHeaderField: "Content-Length")
        }
        let outgoingRequest = request
        let owner = RuntimeHTTPRequest()
        let state = state
        let (data, response): (Data, HTTPURLResponse)
        do {
            (data, response) = try await withTaskCancellationHandler(operation: { try await withCheckedThrowingContinuation { continuation in
                    state.start(continuation: continuation) {
                        do { try onDispatch?() }
                        catch { continuation.resume(throwing: error); return }
                        let transport: URLSession
                        switch channel {
                        case .rpc: transport = session
                        case .image: transport = imageSession ?? session
                        }
                        let task = transport.dataTask(with: outgoingRequest) { data, response, error in
                            let cancellation = owner.finish()
                            if state.isTerminated { continuation.resume(throwing: RuntimeHTTPError.closed) }
                            else if let cancellation { continuation.resume(throwing: cancellation) }
                            else if let error {
                                let code = (error as NSError).code
                                if code == NSURLErrorTimedOut {
                                    continuation.resume(throwing: RuntimeHTTPError.timeout)
                                } else if code == NSURLErrorCancelled {
                                    continuation.resume(throwing: RuntimeHTTPError.cancelled)
                                } else {
                                    if RuntimeHTTPError.connectionFailed(code).disconnected {
                                        self.reportTransportErrorCode(code, allowSuspectedLostProbe: !isHealthProbe)
                                    }
                                    continuation.resume(throwing: RuntimeHTTPError.connectionFailed(code))
                                }
                            } else if let data, let response = response as? HTTPURLResponse {
                                continuation.resume(returning: (data, response))
                            } else { continuation.resume(throwing: RuntimeHTTPError.invalidResponse) }
                        }
                        owner.install(task, timeout: deadline)
                        task.resume()
                    }
            } }, onCancel: { owner.cancel() })
        } catch {
            if debugEnabled {
                let ms = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000.0
                DebugRuntime.logError(.runtimeBridge, sub: module?.rawValue ?? "http", event: "rpc.transport_error",
                                      error: error, opId: debugOp, traceId: debugTrace, durationMs: ms, data: .object([
                                        "method": .string(method),
                                        "path": .string(path)
                                      ]))
            }
            throw error
        }
        // A successfully completed resource-acquisition response transfers a
        // lease to its owner. Late cancellation must not hide that receipt.
        guard !state.isTerminated else { throw RuntimeHTTPError.closed }
        let result = Result { try Self.value(data: data, response: response, module: module, expectedRequestID: requestID) }
        if debugEnabled {
            let ms = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000.0
            let reqText: DebugJSONValue = raw
                ? .string("<binary \(body?.count ?? 0) bytes>")
                : (body.flatMap { String(data: $0, encoding: .utf8) }.map(DebugJSONValue.string) ?? .null)
            let respText: DebugJSONValue = String(data: data, encoding: .utf8).map(DebugJSONValue.string)
                ?? .string("<binary \(data.count) bytes>")
            switch result {
            case .success:
                DebugRuntime.log(.runtimeBridge, sub: module?.rawValue ?? "http", event: "rpc.ok", level: .debug,
                                 opId: debugOp, traceId: debugTrace, durationMs: ms, data: .object([
                                    "method": .string(method),
                                    "path": .string(path),
                                    "status": .int(response.statusCode),
                                    "request": reqText,
                                    "response": respText
                                 ]))
            case .failure(let error):
                let rejectionCode: String?
                if let runtimeError = error as? RuntimeHTTPError, case .remote(let code) = runtimeError { rejectionCode = code }
                else { rejectionCode = nil }
                DebugRuntime.log(.runtimeBridge, sub: module?.rawValue ?? "http",
                                 event: rejectionCode == nil ? "rpc.error" : "rpc.rejected",
                                 level: rejectionCode == nil ? .error : .warn,
                                 opId: debugOp, traceId: debugTrace, durationMs: ms, data: .object([
                                    "method": .string(method),
                                    "path": .string(path),
                                    "status": .int(response.statusCode),
                                    "request": reqText,
                                    "response": respText
                                 ]),
                                 error: DebugErrorPayload(error: error, code: rejectionCode ?? String(describing: error)))
            }
        }
        guard !state.isTerminated else { throw RuntimeHTTPError.closed }
        return try result.get()
    }

    fileprivate static func value(data: Data, response: HTTPURLResponse,
                                  module: RuntimeModule?, imageFailure: Bool = false, expectedRequestID: String) throws -> RuntimeValue {
        guard response.value(forHTTPHeaderField: "X-Meow-Request-Id") == expectedRequestID else { throw RuntimeHTTPError.invalidResponse }
        guard response.value(forHTTPHeaderField: "Content-Type") == "application/json",
              ([200, 400, 401, 403, 404, 413, 415].contains(response.statusCode) ||
                imageFailure && response.statusCode == 502),
              let decoded = try? RuntimeJSON.envelope(data), case .object(let fields) = decoded,
              case .bool(let ok)? = fields["ok"],
              case .string(let contract)? = fields["contract"] else { throw RuntimeHTTPError.invalidResponse }
        guard contract == protocolName || (module != nil && contract == module!.contract) else {
            throw RuntimeHTTPError.invalidResponse
        }
        if ok {
            guard contract == (module?.contract ?? protocolName), response.statusCode == 200,
                  let value = fields["value"] else {
                throw RuntimeHTTPError.invalidResponse
            }
            return value
        }
        guard case .string(let code)? = fields["code"], !code.isEmpty else {
            throw RuntimeHTTPError.invalidResponse
        }
        throw RuntimeHTTPError.remote(code)
    }

    deinit { retire() }
}

private final class RuntimeHTTPRequest: @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionDataTask?
    private var cancellation: RuntimeHTTPError?
    private var timer: DispatchWorkItem?
    func install(_ task: URLSessionDataTask, timeout: TimeInterval) {
        lock.lock()
        self.task = task
        let timer = timeout > 0 ? DispatchWorkItem { [weak self] in self?.cancel(.timeout) } : nil
        self.timer = timer
        let cancelled = cancellation != nil
        lock.unlock()
        if let timer { DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timer) }
        if cancelled { task.cancel() }
    }
    func cancel(_ reason: RuntimeHTTPError = .cancelled) {
        lock.lock()
        if cancellation == nil { cancellation = reason }
        let task = task
        lock.unlock()
        task?.cancel()
    }
    func finish() -> RuntimeHTTPError? {
        lock.lock()
        defer { lock.unlock() }
        timer?.cancel(); timer = nil
        task = nil
        return cancellation
    }
}

private final class RuntimeHTTPState: @unchecked Sendable {
    private let lock = NSLock()
    private var rejection: RuntimeHTTPError?
    private var rpcInvalidated = false
    private var imageInvalidated: Bool
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var closureWaiters: [UUID: CheckedContinuation<Void, Error>] = [:]
    private var events: [UUID: RuntimeHTTPEventConnection] = [:]
    private var rulesTransport: RuntimeHTTPClient?
    init(hasImageSession: Bool = true) {
        imageInvalidated = !hasImageSession
    }
    private var isFullyInvalidated: Bool { rpcInvalidated && imageInvalidated }
    var admissionError: RuntimeHTTPError? { lock.withLock { rejection } }
    var isTerminated: Bool { admissionError == .closed }
    var acceptedRulesClient: RuntimeHTTPClient? {
        lock.lock(); defer { lock.unlock() }
        return rulesTransport
    }
    func rulesClient(create: () -> RuntimeHTTPClient) throws -> RuntimeHTTPClient {
        lock.lock(); defer { lock.unlock() }
        if let rejection { throw rejection }
        if let rulesTransport { return rulesTransport }
        let client = create()
        rulesTransport = client
        return client
    }
    func start<T>(continuation: CheckedContinuation<T, Error>, body: () -> Void) {
        lock.lock()
        if let rejection { lock.unlock(); continuation.resume(throwing: rejection); return }
        body()
        lock.unlock()
    }
    func stopAdmission(_ reason: RuntimeHTTPError) -> Bool {
        lock.lock()
        // Explicit shutdown may supersede retirement, but never the reverse.
        guard rejection == nil || (reason == .closed && rejection != .closed) else { lock.unlock(); return false }
        rejection = reason
        let pending = Array(closureWaiters.values)
        closureWaiters.removeAll()
        let active = Array(events.values)
        let rules = rulesTransport
        lock.unlock()
        if reason == .closed { rules?.invalidate() } else { rules?.retire() }
        for connection in active { connection.cancel(reason) }
        for waiter in pending { waiter.resume() }
        return true
    }
    func waitUntilClosed() async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.lock()
                if Task.isCancelled { lock.unlock(); continuation.resume(throwing: CancellationError()); return }
                if rejection != nil { lock.unlock(); continuation.resume(); return }
                closureWaiters[id] = continuation
                lock.unlock()
            }
        } onCancel: { self.cancelClosureWait(id) }
        try Task.checkCancellation()
    }
    private func cancelClosureWait(_ id: UUID) {
        lock.lock()
        let waiter = closureWaiters.removeValue(forKey: id)
        lock.unlock()
        waiter?.resume(throwing: CancellationError())
    }
    func startEvents(_ id: UUID, _ connection: RuntimeHTTPEventConnection) throws {
        lock.lock(); defer { lock.unlock() }
        if let rejection { throw rejection }
        events[id] = connection
    }
    func endEvents(_ id: UUID) {
        lock.lock()
        events.removeValue(forKey: id)
        let pending = isFullyInvalidated && events.isEmpty ? waiters : []
        if isFullyInvalidated && events.isEmpty { waiters.removeAll() }
        lock.unlock()
        for waiter in pending { waiter.resume() }
    }
    func waitForInvalidation() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if isFullyInvalidated && events.isEmpty { lock.unlock(); continuation.resume(); return }
            waiters.append(continuation)
            lock.unlock()
        }
    }
    func didInvalidate(isImage: Bool) {
        lock.lock()
        if isImage { imageInvalidated = true } else { rpcInvalidated = true }
        let fullyInvalidated = isFullyInvalidated
        let pending = fullyInvalidated && events.isEmpty ? waiters : []
        if fullyInvalidated && events.isEmpty { waiters.removeAll() }
        lock.unlock()
        for waiter in pending { waiter.resume() }
    }
}

/// A task delegate on the same owner session: cancellation and failure stop the read,
/// but its continuation settles only in didComplete, never at cancel().
private final class RuntimeHTTPImageRead: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let provider: RuntimeModule
    private let state: RuntimeHTTPState
    private let expectedRequestID: String
    private let onTransportErrorCode: @Sendable (Int) -> Void
    private var task: URLSessionDataTask?
    private var continuation: CheckedContinuation<Data, Error>?
    private var response: HTTPURLResponse?
    private var bytes = Data()
    private var failure: Error?
    private var timer: DispatchWorkItem?
    init(provider: RuntimeModule, state: RuntimeHTTPState, expectedRequestID: String,
         onTransportErrorCode: @escaping @Sendable (Int) -> Void) {
        self.provider = provider; self.state = state; self.expectedRequestID = expectedRequestID
        self.onTransportErrorCode = onTransportErrorCode
    }
    func install(_ task: URLSessionDataTask, continuation: CheckedContinuation<Data, Error>, timeout: TimeInterval) {
        lock.lock()
        self.task = task; self.continuation = continuation
        let timer = DispatchWorkItem { [weak self] in self?.expire() }
        self.timer = timer
        lock.unlock()
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timer)
    }
    func cancel() { lock.lock(); let task = task; if failure == nil { failure = RuntimeHTTPError.cancelled }; lock.unlock(); task?.cancel() }
    private func expire() {
        lock.lock()
        guard continuation != nil else { lock.unlock(); return }
        if failure == nil { failure = RuntimeHTTPError.timeout }
        let task = task
        lock.unlock()
        task?.cancel()
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        lock.lock()
        if let response = response as? HTTPURLResponse {
            self.response = response
            let type = response.mimeType?.lowercased() ?? ""
            if response.value(forHTTPHeaderField: "X-Meow-Request-Id") != expectedRequestID {
                failure = RuntimeHTTPError.invalidResponse
            } else if response.statusCode == 200 && type.hasPrefix("image/") {
                // Native ImageIO still validates and decodes the complete image.
            } else if type != "application/json" || response.statusCode == 200 {
                failure = RuntimeHTTPError.invalidResponse
            }
        } else { failure = RuntimeHTTPError.invalidResponse }
        let allow = failure == nil
        lock.unlock()
        completionHandler(allow ? .allow : .cancel)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        guard failure == nil else { lock.unlock(); return }
        bytes.append(data)
        lock.unlock()
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        guard let continuation else { lock.unlock(); return }
        self.continuation = nil; self.task = nil
        timer?.cancel(); timer = nil
        let result: Result<Data, Error>
        var transportErrorCode: Int?
        if let failure { result = .failure(failure) }
        else if let error {
            let code = (error as NSError).code
            if code == NSURLErrorTimedOut {
                result = .failure(RuntimeHTTPError.timeout)
            } else if code == NSURLErrorCancelled {
                result = .failure(RuntimeHTTPError.cancelled)
            } else {
                if RuntimeHTTPError.connectionFailed(code).disconnected { transportErrorCode = code }
                result = .failure(RuntimeHTTPError.connectionFailed(code))
            }
        } else if let response {
            result = Result {
                guard !bytes.isEmpty else { throw RuntimeHTTPError.invalidResponse }
                if response.statusCode != 200 {
                    _ = try RuntimeHTTPClient.value(data: bytes, response: response,
                                                    module: provider, imageFailure: true,
                                                    expectedRequestID: expectedRequestID)
                    throw RuntimeHTTPError.invalidResponse
                }
                return bytes
            }
        } else { result = .failure(RuntimeHTTPError.invalidResponse) }
        bytes.removeAll()
        lock.unlock()
        let finalResult: Result<Data, Error> = state.isTerminated ? .failure(RuntimeHTTPError.closed) : result
        if let code = transportErrorCode { onTransportErrorCode(code) }
        continuation.resume(with: finalResult)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        lock.lock(); failure = RuntimeHTTPError.invalidResponse; lock.unlock()
        completionHandler(nil)
    }
}

private final class RuntimeHTTPDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    let state: RuntimeHTTPState
    let isImage: Bool
    init(state: RuntimeHTTPState, isImage: Bool) {
        self.state = state
        self.isImage = isImage
    }
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
    func urlSession(_ session: URLSession, didBecomeInvalidWithError error: Error?) {
        state.didInvalidate(isImage: isImage)
    }
}
