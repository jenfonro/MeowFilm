import Foundation
import MeowDebug

/// A single-consumer observation. Intermediate snapshots may be coalesced; at most
/// one completed snapshot waits for the consumer. Reconnect uses a new observation.
public struct RuntimeHTTPEvents: AsyncSequence, Sendable {
    public typealias Element = RuntimeValue
    private let stream: AsyncThrowingStream<RuntimeValue, Error>
    private let lifetime: RuntimeHTTPEventLifetime
    let connection: RuntimeHTTPEventConnection

    init(sessionID: UUID, after: Int64? = nil, expectedRequestID: String,
         isClientTerminated: @escaping @Sendable () -> Bool = { false },
         onTransportErrorCode: (@Sendable (Int) -> Void)? = nil,
         drained: @escaping @Sendable () -> Void) {
        let (stream, continuation) = AsyncThrowingStream<RuntimeValue, Error>.makeStream(bufferingPolicy: .bufferingNewest(1))
        self.stream = stream
        connection = RuntimeHTTPEventConnection(sessionID: sessionID, after: after,
                                                expectedRequestID: expectedRequestID,
                                                continuation: continuation,
                                                isClientTerminated: isClientTerminated,
                                                onTransportErrorCode: onTransportErrorCode,
                                                drained: drained)
        lifetime = RuntimeHTTPEventLifetime(connection)
        continuation.onTermination = { [weak connection] termination in
            if case .cancelled = termination { connection?.cancel() }
        }
    }

    /// Waits for the subscription's actual URLSession invalidation, not merely cancel().
    public func cancel() async {
        connection.cancel()
        await connection.waitForDrain()
    }

    public func makeAsyncIterator() -> Iterator {
        Iterator(iterator: stream.makeAsyncIterator(), lifetime: lifetime,
                 iteration: RuntimeHTTPEventLifetime(connection))
    }

    public struct Iterator: AsyncIteratorProtocol {
        fileprivate var iterator: AsyncThrowingStream<RuntimeValue, Error>.Iterator
        fileprivate let lifetime: RuntimeHTTPEventLifetime
        fileprivate let iteration: RuntimeHTTPEventLifetime

        public mutating func next() async throws -> RuntimeValue? {
            let connection = lifetime.connection
            do {
                return try await withTaskCancellationHandler {
                    guard !Task.isCancelled else { throw RuntimeHTTPError.cancelled }
                    try connection.checkCancellation()
                    let value = try await iterator.next()
                    guard !Task.isCancelled else { throw RuntimeHTTPError.cancelled }
                    try connection.checkCancellation()
                    return value
                } onCancel: { connection.cancel() }
            } catch {
                connection.cancel()
                await connection.waitForDrain()
                if Task.isCancelled { throw RuntimeHTTPError.cancelled }
                throw error
            }
        }
    }
}

fileprivate final class RuntimeHTTPEventLifetime: @unchecked Sendable {
    let connection: RuntimeHTTPEventConnection
    init(_ connection: RuntimeHTTPEventConnection) { self.connection = connection }
    deinit { connection.cancel() }
}

final class RuntimeHTTPEventConnection: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let after: Int64?
    private let expectedRequestID: String
    private let continuation: AsyncThrowingStream<RuntimeValue, Error>.Continuation
    private let isClientTerminated: @Sendable () -> Bool
    private let onDrain: @Sendable () -> Void
    private let onTransportErrorCode: (@Sendable (Int) -> Void)?
    private var parser: RuntimeHTTPEventParser
    private var session: URLSession?
    private var failure: RuntimeHTTPError?
    private var cancellation: RuntimeHTTPError?
    private var drained = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var responseAccepted = false
    private var received = false
    private var admissionTimer: DispatchWorkItem?

    init(sessionID: UUID, after: Int64? = nil, expectedRequestID: String,
         continuation: AsyncThrowingStream<RuntimeValue, Error>.Continuation,
         isClientTerminated: @escaping @Sendable () -> Bool = { false },
         onTransportErrorCode: (@Sendable (Int) -> Void)? = nil,
         drained: @escaping @Sendable () -> Void) {
        self.after = after
        self.expectedRequestID = expectedRequestID
        self.continuation = continuation
        self.isClientTerminated = isClientTerminated
        self.onTransportErrorCode = onTransportErrorCode
        onDrain = drained
        parser = RuntimeHTTPEventParser(sessionID: sessionID)
    }

    func start(request: URLRequest, configuration: URLSessionConfiguration, admissionTimeout: TimeInterval = 0) {
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        let task = session.dataTask(with: request)
        let timer = admissionTimeout > 0 ? DispatchWorkItem { [weak self] in self?.admissionTimedOut() } : nil
        lock.lock()
        self.session = session
        let cancelled = failure != nil
        if !cancelled { admissionTimer = timer }
        lock.unlock()
        if cancelled {
            session.invalidateAndCancel()
        } else {
            if let timer { DispatchQueue.global().asyncAfter(deadline: .now() + admissionTimeout, execute: timer) }
            task.resume()
        }
    }

    private func admissionTimedOut() {
        lock.lock()
        guard !drained, !responseAccepted, failure == nil else { lock.unlock(); return }
        failure = .timeout
        admissionTimer = nil
        let session = session
        lock.unlock()
        logAdmission("admission_timeout", level: .warn)
        session?.invalidateAndCancel()
    }

    private func logAdmission(_ event: String, level: DebugLogLevel) {
        guard DebugRuntime.isEnabled else { return }
        DebugRuntime.log(.runtimeBridge, sub: "http.events", event: event, level: level,
                         data: .object(["requestId": .string(expectedRequestID)]))
    }

    func cancel(_ error: RuntimeHTTPError = .cancelled) {
        lock.lock()
        if !drained && failure == nil { failure = error }
        if cancellation == nil { cancellation = error }
        admissionTimer?.cancel(); admissionTimer = nil
        let session = session
        lock.unlock()
        session?.invalidateAndCancel()
    }

    func checkCancellation() throws {
        lock.lock(); let cancellation = cancellation; lock.unlock()
        if let cancellation { throw cancellation }
    }

    func waitForDrain() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if drained { lock.unlock(); continuation.resume(); return }
            waiters.append(continuation)
            lock.unlock()
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        completionHandler(acceptResponse(response) ? .allow : .cancel)
    }

    private func acceptResponse(_ response: URLResponse?) -> Bool {
        lock.lock()
        guard !drained, failure == nil else { lock.unlock(); return false }
        if responseAccepted { lock.unlock(); return true }
        guard let response = response as? HTTPURLResponse,
              response.statusCode == 200,
              response.value(forHTTPHeaderField: "X-Meow-Request-Id") == expectedRequestID,
              response.mimeType?.lowercased() == "text/event-stream",
              response.value(forHTTPHeaderField: "Content-Encoding") == nil ||
                response.value(forHTTPHeaderField: "Content-Encoding")?.lowercased() == "identity" else {
            lock.unlock()
            cancel(.invalidResponse)
            return false
        }
        responseAccepted = true
        admissionTimer?.cancel(); admissionTimer = nil
        lock.unlock()
        logAdmission("accepted", level: .info)
        return true
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        // An initial SSE comment can open an idle stream without yielding a snapshot.
        let (active, accepted) = lock.withLock { (!drained && failure == nil, responseAccepted) }
        guard active, accepted || acceptResponse(dataTask.response) else { return }
        do {
            for byte in data {
                if let snapshot = try parser.feed(byte) {
                    received = true
                    if case .terminated = continuation.yield(snapshot) { cancel(); return }
                }
            }
        } catch { cancel(.invalidResponse) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        cancel(.invalidResponse)
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        var transportErrorCode: Int?
        lock.lock()
        if failure == nil {
            if let error {
                let code = (error as NSError).code
                if code == NSURLErrorTimedOut {
                    failure = .timeout
                } else if code == NSURLErrorCancelled {
                    failure = .cancelled
                } else {
                    failure = .connectionFailed(code)
                    if RuntimeHTTPError.connectionFailed(code).disconnected { transportErrorCode = code }
                }
            } else {
                if !responseAccepted || (!received && after == nil) || parser.incomplete {
                    failure = .invalidResponse
                } else if isClientTerminated() {
                    failure = .closed
                } else {
                    failure = .connectionFailed(NSURLErrorNetworkConnectionLost)
                }
            }
        }
        admissionTimer?.cancel(); admissionTimer = nil
        lock.unlock()
        if let code = transportErrorCode { onTransportErrorCode?(code) }
        session.finishTasksAndInvalidate()
    }

    func urlSession(_ session: URLSession, didBecomeInvalidWithError error: Error?) {
        lock.lock()
        guard !drained else { lock.unlock(); return }
        drained = true
        admissionTimer?.cancel(); admissionTimer = nil
        let failure = failure ?? (isClientTerminated() ? .closed : .connectionFailed(NSURLErrorNetworkConnectionLost)), pending = waiters
        waiters.removeAll()
        self.session = nil
        lock.unlock()
        continuation.finish(throwing: failure)
        onDrain()
        for waiter in pending { waiter.resume() }
    }
}

/// No line strings or history: protocol fields are matched incrementally and
/// unknown/comment bytes discarded. Only the current JSON snapshot is retained;
/// the existing JSON value contract has no arbitrary byte quota.
struct RuntimeHTTPEventParser {
    private static let fields: [[UInt8]] = [Array("id".utf8), Array("event".utf8), Array("data".utf8)]
    private static let snapshot = Array("snapshot".utf8)
    private let sessionID: UUID
    private var data = Data()
    private var candidates = 7, fieldLength = 0, field = -1, eventOffset = 0, bom = 0
    private var id: Int64 = 0
    private var lineStarted = false, valueStarted = false, skipSpace = false, skipLF = false
    private var hasID = false, hasEvent = false, hasData = false, idDigit = false

    init(sessionID: UUID) { self.sessionID = sessionID }
    var incomplete: Bool { lineStarted || hasID || hasEvent || hasData || bom == 1 || bom == 2 }

    mutating func feed(_ byte: UInt8) throws -> RuntimeValue? {
        if bom < 3 {
            let prefix: [UInt8] = [0xef, 0xbb, 0xbf]
            if bom != 0 || byte == prefix[0] {
                guard byte == prefix[bom] else { throw RuntimeHTTPError.invalidResponse }
                bom += 1
                return nil
            }
            bom = 3
        }
        if skipLF { skipLF = false; if byte == 10 { return nil } }
        if byte == 10 || byte == 13 {
            skipLF = byte == 13
            return try endLine()
        }
        lineStarted = true
        if !valueStarted {
            if byte == 58 {
                field = -1
                for index in Self.fields.indices where candidates & (1 << index) != 0 && fieldLength == Self.fields[index].count {
                    field = index
                }
                valueStarted = true; skipSpace = true
                if field == 0 {
                    guard !hasID else { throw RuntimeHTTPError.invalidResponse }
                    id = 0; idDigit = false
                } else if field == 1 {
                    guard !hasEvent else { throw RuntimeHTTPError.invalidResponse }
                    eventOffset = 0
                } else if field == 2 {
                    if hasData { data.append(10) }
                    hasData = true
                }
                return nil
            }
            for index in Self.fields.indices {
                if fieldLength >= Self.fields[index].count || Self.fields[index][fieldLength] != byte {
                    candidates &= ~(1 << index)
                }
            }
            if candidates != 0 { fieldLength += 1 }
            return nil
        }
        if skipSpace { skipSpace = false; if byte == 32 { return nil } }
        if field == 0 {
            guard (48...57).contains(byte), id <= (9_007_199_254_740_991 - Int64(byte - 48)) / 10 else {
                throw RuntimeHTTPError.invalidResponse
            }
            id = id * 10 + Int64(byte - 48); idDigit = true
        } else if field == 1 {
            guard eventOffset < Self.snapshot.count, Self.snapshot[eventOffset] == byte else {
                throw RuntimeHTTPError.invalidResponse
            }
            eventOffset += 1
        } else if field == 2 { data.append(byte) }
        return nil
    }

    private mutating func endLine() throws -> RuntimeValue? {
        if lineStarted {
            if field == 0 { guard idDigit else { throw RuntimeHTTPError.invalidResponse }; hasID = true }
            if field == 1 { guard eventOffset == Self.snapshot.count else { throw RuntimeHTTPError.invalidResponse }; hasEvent = true }
            candidates = 7; fieldLength = 0; field = -1
            lineStarted = false; valueStarted = false; skipSpace = false
            return nil
        }
        if !hasID && !hasEvent && !hasData { return nil }
        guard hasID, hasEvent, hasData,
              let snapshot = try? RuntimeJSON.decode(data), case .object(let fields) = snapshot,
              case .string(let identity)? = fields["sessionId"], UUID(uuidString: identity) == sessionID,
              case .number(let sequence)? = fields["sequence"], sequence == Double(id) else {
            throw RuntimeHTTPError.invalidResponse
        }
        data = Data()
        hasID = false; hasEvent = false; hasData = false
        return snapshot
    }
}
