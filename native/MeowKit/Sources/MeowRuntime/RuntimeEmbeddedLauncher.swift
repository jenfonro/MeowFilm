import Foundation
import Darwin
import MeowDebug

public enum RuntimeLaunchError: Error, Sendable, Equatable {
    case payloadUnavailable, alreadyStarted, descriptorUnavailable
}

/// Code signing protects the embedded bundle; this checks its HTTP assembly.
public struct RuntimePayload: Sendable, Equatable {
    public let root: URL
    public let entry: URL

    public init(root: URL) throws {
        struct Manifest: Decodable {
            let schemaVersion: Int, status: String, product: String, entry: String
        }
        guard let data = try? Data(contentsOf: root.appendingPathComponent("runtime-manifest.json")),
              let manifest = try? JSONDecoder().decode(Manifest.self, from: data),
              manifest.schemaVersion == 1, manifest.status == "complete", manifest.product == "aggregate",
              Self.safe(manifest.entry) else {
            throw RuntimeLaunchError.payloadUnavailable
        }
        let entry = root.appendingPathComponent(manifest.entry, isDirectory: false)
        var directory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: entry.path, isDirectory: &directory), !directory.boolValue else {
            throw RuntimeLaunchError.payloadUnavailable
        }
        self.root = root; self.entry = entry
    }

    static func safe(_ path: String) -> Bool {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        return path.hasSuffix(".mjs") && !path.hasPrefix("/") &&
            parts.allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }
}

/// Serializes sessions on the sole embedded Node executor for this process.
public final class RuntimeEmbeddedSupervisor: @unchecked Sendable {
    private let payload: @Sendable () throws -> RuntimePayload
    private let start: RuntimeEmbeddedLauncher.Start
    private let stackSize: Int
    private let commands = DispatchQueue(label: "meowfilm.runtime.supervisor")
    private let lock = NSLock()
    private var channel: RuntimeSupervisorChannel?
    private var exited = false
    private var activeSessionID: String?
    private var onUnexpectedExit: (@Sendable () -> Void)?

    public init(payload: @escaping @Sendable () throws -> RuntimePayload,
                stackSize: Int = 8 * 1_024 * 1_024, start: @escaping RuntimeEmbeddedLauncher.Start) {
        self.payload = payload; self.stackSize = stackSize; self.start = start
    }

    public func startSession(sessionID: String, configurationLine: Data,
                             onUnexpectedExit: @escaping @Sendable () -> Void) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            commands.async { [self] in
                do {
                    let channel = try executorChannel()
                    let previous = lock.withLock { activeSessionID }
                    if let previous { try closeSession(previous, channel: channel) }
                    try lock.withLock {
                        guard !exited else { throw RuntimeHTTPError.closed }
                        activeSessionID = sessionID
                        self.onUnexpectedExit = onUnexpectedExit
                    }
                    let reply = try channel.exchange(configurationLine)
                    guard reply["protocol"] == .string("runtime.http.v1"), reply["error"] == nil,
                          case .string(let address)? = reply["baseUrl"], let url = URL(string: address),
                          let scheme = url.scheme, ["http", "https"].contains(scheme),
                          let host = url.host, !host.isEmpty else { throw RuntimeHTTPError.invalidResponse }
                    continuation.resume(returning: url)
                } catch { continuation.resume(throwing: error) }
            }
        }
    }

    public func stopSession(sessionID: String) async {
        await withCheckedContinuation { continuation in
            commands.async { [self] in
                let current = lock.withLock { (activeSessionID, channel) }
                if current.0 == sessionID, let channel = current.1 {
                    do { try closeSession(sessionID, channel: channel) }
                    catch { channel.requestClose(); channel.waitForClose() }
                }
                continuation.resume()
            }
        }
    }

    private func closeSession(_ sessionID: String, channel: RuntimeSupervisorChannel) throws {
        let reply = try channel.exchange(RuntimeJSON.encode(.object([
            "op": .string("close"), "sessionId": .string(sessionID)
        ])))
        guard reply["protocol"] == .string("runtime.http.v1"), reply["closed"] == .bool(true),
              reply["sessionId"] == .string(sessionID) else { throw RuntimeHTTPError.invalidResponse }
        let callback = lock.withLock {
            let callback = onUnexpectedExit
            activeSessionID = nil; onUnexpectedExit = nil
            return callback
        }
        callback?()
    }

    private func executorChannel() throws -> RuntimeSupervisorChannel {
        try lock.withLock {
            guard !exited else { throw RuntimeHTTPError.closed }
            if let channel { return channel }
            let payload = try payload()
            var descriptors: [Int32] = [-1, -1]
            guard socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0 else {
                throw RuntimeLaunchError.descriptorUnavailable
            }
            var enabled: Int32 = 1
            for descriptor in descriptors {
                _ = setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size))
            }
            let channel = RuntimeSupervisorChannel(descriptor: descriptors[0]) { [weak self] in self?.executorEnded() }
            self.channel = channel
            let arguments = ["node", payload.entry.path, "--meow-bootstrap-fd", String(descriptors[1])]
            let start = start
            let thread = Thread { [self] in
                let exitCode = start(arguments)
                DebugRuntime.log(.runtimeNode, sub: "node_mobile", event: "executor.exit",
                                 level: exitCode == 0 ? .info : .error,
                                 data: .object(["exitCode": .int(Int(exitCode))]))
                executorEnded()
                channel.shutdown()
            }
            thread.name = "meowfilm.runtime"
            thread.stackSize = stackSize
            channel.startReading()
            thread.start()
            return channel
        }
    }

    private func executorEnded() {
        let callback = lock.withLock {
            exited = true
            let callback = onUnexpectedExit
            onUnexpectedExit = nil; activeSessionID = nil
            return callback
        }
        callback?()
    }
}

/// A permanent sole reader owns descriptor closure and wakes the serial command writer.
private final class RuntimeSupervisorChannel: @unchecked Sendable {
    private let condition = NSCondition()
    private var descriptor: Int32
    private var finished = false
    private var response: Data?
    private var failure: RuntimeHTTPError?
    private let onClose: @Sendable () -> Void

    init(descriptor: Int32, onClose: @escaping @Sendable () -> Void) {
        self.descriptor = descriptor; self.onClose = onClose
    }

    func startReading() {
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            var pending = Data(), bytes = [UInt8](repeating: 0, count: 4096)
            let descriptor = condition.withLock { self.descriptor }
            defer {
                condition.lock()
                _ = Darwin.close(descriptor)
                self.descriptor = -1; finished = true
                if failure == nil { failure = .closed }
                condition.broadcast()
                condition.unlock()
                onClose()
            }
            while true {
                let count = Darwin.read(descriptor, &bytes, bytes.count)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { return }
                pending.append(contentsOf: bytes.prefix(count))
                while let newline = pending.firstIndex(of: 10) {
                    let line = Data(pending.prefix(upTo: newline))
                    pending.removeSubrange(...newline)
                    condition.lock()
                    if response != nil {
                        failure = .invalidResponse
                        _ = Darwin.shutdown(descriptor, SHUT_RDWR)
                        condition.broadcast(); condition.unlock(); return
                    }
                    response = line
                    condition.broadcast(); condition.unlock()
                }
            }
        }
    }

    func exchange(_ configuration: Data) throws -> RuntimeObject {
        condition.lock(); defer { condition.unlock() }
        if let failure { throw failure }
        var line = configuration; line.append(10)
        try line.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.write(descriptor, bytes.baseAddress! + offset, bytes.count - offset)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw RuntimeHTTPError.closed }
                offset += count
            }
        }
        while response == nil, failure == nil { condition.wait() }
        if let failure { throw failure }
        guard let data = response else { throw RuntimeHTTPError.closed }
        response = nil
        guard case .object(let reply) = try RuntimeJSON.decode(data) else { throw RuntimeHTTPError.invalidResponse }
        return reply
    }

    func shutdown() {
        condition.lock(); defer { condition.unlock() }
        if descriptor >= 0 { _ = Darwin.shutdown(descriptor, SHUT_RDWR) }
    }

    func requestClose() {
        condition.lock(); defer { condition.unlock() }
        if descriptor >= 0 { _ = Darwin.shutdown(descriptor, SHUT_WR) }
    }

    func waitForClose() {
        condition.lock(); defer { condition.unlock() }
        while !finished { condition.wait() }
    }
}

/// A launcher owns one session; the supervisor owns the process-wide executor.
public final class RuntimeEmbeddedLauncher: @unchecked Sendable {
    public typealias Start = @Sendable (_ arguments: [String]) -> Int32
    private let supervisor: RuntimeEmbeddedSupervisor
    private let dataDirectory: URL
    private let debugHandshake: DebugNodeHandshake?
    private let sessionID = UUID().uuidString.lowercased()
    private let lock = NSLock()
    private var started = false
    private var closed = false
    private var running = false
    private var client: RuntimeHTTPClient?
    private var endpoint: URL?
    private var pendingStart: Task<URL, Error>?
    private var exitWaiters: [CheckedContinuation<Void, Never>] = []

    public init(supervisor: RuntimeEmbeddedSupervisor, dataDirectory: URL,
                debugHandshake: DebugNodeHandshake? = nil) {
        self.supervisor = supervisor; self.dataDirectory = dataDirectory
        self.debugHandshake = debugHandshake
    }

    public convenience init(payload: @escaping @Sendable () throws -> RuntimePayload, dataDirectory: URL,
                debugHandshake: DebugNodeHandshake? = nil, stackSize: Int = 8 * 1_024 * 1_024,
                start: @escaping Start) {
        self.init(supervisor: RuntimeEmbeddedSupervisor(payload: payload, stackSize: stackSize, start: start),
                  dataDirectory: dataDirectory, debugHandshake: debugHandshake)
    }

    public func connect() async throws -> RuntimeHTTPClient {
        if let existing = try reserveLaunch() { return try await connect(to: existing) }
        var fields: RuntimeObject = [
            "sessionId": .string(sessionID), "dataRoot": .string(dataDirectory.path)
        ]
        if let debugHandshake, debugHandshake.enabled {
            fields["debug"] = .object([
                "enabled": .bool(true),
                "sessionId": .string(debugHandshake.sessionId),
                "sessionDir": .string(debugHandshake.sessionDir),
                "inlineLimit": .number(Double(debugHandshake.inlineLimit)),
                "eventBytesLimit": .number(Double(debugHandshake.eventBytesLimit)),
                "modules": .array(debugHandshake.modules.map(RuntimeValue.string))
            ])
        }
        do {
            let configuration = try RuntimeJSON.encode(.object(fields))
            let baseURL = try await startSession(configuration).value
            recordEndpoint(baseURL)
            return try await connect(to: baseURL)
        } catch {
            await close()
            throw error
        }
    }

    private func startSession(_ configuration: Data) throws -> Task<URL, Error> {
        try lock.withLock {
            guard !closed else { throw RuntimeHTTPError.closed }
            let task = Task { [self] in
                try await supervisor.startSession(sessionID: sessionID, configurationLine: configuration,
                    onUnexpectedExit: { [weak self] in self?.runtimeExited() })
            }
            pendingStart = task
            return task
        }
    }

    private func connect(to baseURL: URL) async throws -> RuntimeHTTPClient {
        let client = try RuntimeHTTPClient(baseURL: baseURL)
        do {
            try Self.verifyDescription(try await client.describe())
            guard publish(client) else { throw RuntimeHTTPError.closed }
            DebugRuntime.current?.session.updateRuntimeEndpoint(baseURL)
            DebugRuntime.log(.runtimeBridge, sub: "launcher", event: "handshake.ready", data: .object([
                "baseUrl": .string(baseURL.absoluteString)
            ]))
            return client
        } catch {
            await client.close()
            DebugRuntime.logError(.runtimeBridge, sub: "launcher", event: "handshake.failed", error: error)
            if error as? RuntimeHTTPError == .invalidResponse || !canReconnect { await close() }
            throw error
        }
    }

    private var canReconnect: Bool {
        lock.lock(); defer { lock.unlock() }
        return !closed && running && endpoint != nil
    }

    private func recordEndpoint(_ endpoint: URL) {
        lock.lock(); defer { lock.unlock() }
        self.endpoint = endpoint
    }

    public func close() async {
        let state = beginClose()
        guard state.first else { await waitForExit(); return }
        state.client?.invalidate()
        await state.client?.close()
        _ = await state.pendingStart?.result
        if state.started { await supervisor.stopSession(sessionID: sessionID) }
        runtimeExited()
    }

    public func waitForExit() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if !running { lock.unlock(); continuation.resume(); return }
            exitWaiters.append(continuation)
            lock.unlock()
        }
    }

    private static func verifyDescription(_ value: RuntimeValue) throws {
        guard value["protocol"].stringValue == "runtime.http.v1",
              let modules = value["modules"].arrayValue else { throw RuntimeHTTPError.invalidResponse }
        let required: [(RuntimeModule, String)] = [
            (.music, "0.8.0"), (.cat, "0.2.0"), (.source, "0.3.0"), (.pan, "0.1.0"),
            (.tmdb, "0.1.0"), (.douban, "0.1.0"), (.film, "0.1.0"),
            (.netease, "0.1.0"), (.musicPlatform, "0.1.0")
        ]
        for (module, version) in required {
            guard let item = modules.first(where: { $0["id"].stringValue == module.rawValue }),
                  item["version"].stringValue == version,
                  item["contract"].stringValue == module.contract else { throw RuntimeHTTPError.invalidResponse }
        }
    }

    private func reserveLaunch() throws -> URL? {
        lock.lock(); defer { lock.unlock() }
        guard !closed else { throw RuntimeHTTPError.closed }
        if started {
            guard running, client == nil || client?.isClosed == true, let endpoint else { throw RuntimeLaunchError.alreadyStarted }
            return endpoint
        }
        started = true
        running = true
        return nil
    }

    private func publish(_ client: RuntimeHTTPClient, endpoint: URL? = nil) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !closed, running else { return false }
        self.client = client
        if let endpoint { self.endpoint = endpoint }
        return true
    }

    private func beginClose() -> (first: Bool, started: Bool, client: RuntimeHTTPClient?, pendingStart: Task<URL, Error>?) {
        lock.lock(); defer { lock.unlock() }
        guard !closed else { return (false, started, client, pendingStart) }
        closed = true
        return (true, started, client, pendingStart)
    }

    private func runtimeExited() {
        lock.lock()
        running = false; closed = true
        let client = client
        let waiters = exitWaiters
        exitWaiters.removeAll()
        lock.unlock()
        client?.invalidate()
        for waiter in waiters { waiter.resume() }
    }

    /// Contiguous, writable C argv storage, valid for the duration of `body`.
    public static func withCArguments<T>(_ arguments: [String],
        _ body: (Int32, UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) -> T) -> T {
        let lengths = arguments.map { $0.utf8.count + 1 }
        let storage = UnsafeMutablePointer<CChar>.allocate(capacity: max(1, lengths.reduce(0, +)))
        let argv = UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>.allocate(capacity: arguments.count + 1)
        defer { storage.deallocate(); argv.deallocate() }
        var cursor = storage
        for (index, argument) in arguments.enumerated() {
            argv[index] = cursor
            argument.withCString { _ = strcpy(cursor, $0) }
            cursor += lengths[index]
        }
        argv[arguments.count] = nil
        return body(Int32(arguments.count), argv)
    }
}
