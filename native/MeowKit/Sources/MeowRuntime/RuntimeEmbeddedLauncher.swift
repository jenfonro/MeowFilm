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

/// A private socketpair transfers trusted startup configuration.
/// EOF requests shutdown; business calls use ordinary HTTP.
public final class RuntimeEmbeddedLauncher: @unchecked Sendable {
    public typealias Start = @Sendable (_ arguments: [String]) -> Int32
    private let payload: @Sendable () throws -> RuntimePayload
    private let dataDirectory: URL
    private let stackSize: Int
    private let start: Start
    private let debugHandshake: DebugNodeHandshake?
    private let lock = NSLock()
    private var started = false
    private var closed = false
    private var running = false
    private var channel: RuntimeBootstrapChannel?
    private var client: RuntimeHTTPClient?
    private var endpoint: URL?
    private var exitWaiters: [CheckedContinuation<Void, Never>] = []

    public init(payload: @escaping @Sendable () throws -> RuntimePayload, dataDirectory: URL,
                debugHandshake: DebugNodeHandshake? = nil, stackSize: Int = 8 * 1_024 * 1_024,
                start: @escaping Start) {
        self.payload = payload; self.dataDirectory = dataDirectory
        self.stackSize = stackSize
        self.debugHandshake = debugHandshake; self.start = start
    }

    public func connect() async throws -> RuntimeHTTPClient {
        if let existing = try reserveLaunch() { return try await connect(to: existing) }
        var threadStarted = false
        defer { if !threadStarted { resetUnstarted() } }
        let payload: RuntimePayload
        do { payload = try self.payload() } catch { throw RuntimeLaunchError.payloadUnavailable }
        var descriptors: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0 else { throw RuntimeLaunchError.descriptorUnavailable }
        defer {
            if !threadStarted { for descriptor in descriptors { _ = Darwin.close(descriptor) } }
        }
        var enabled: Int32 = 1
        _ = setsockopt(descriptors[0], SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(descriptors[1], SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size))
        let sessionID = UUID().uuidString.lowercased()
        var fields: RuntimeObject = [
            "sessionId": .string(sessionID),
            "dataRoot": .string(dataDirectory.path)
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
        let configuration = try RuntimeJSON.encode(.object(fields))
        DebugRuntime.log(.runtimeBridge, sub: "launcher", event: "handshake.start", data: .object([
            "sessionId": .string(sessionID),
            "dataRoot": .string(dataDirectory.path),
            "debugAttached": .bool(debugHandshake?.enabled == true)
        ]))
        let channel = RuntimeBootstrapChannel(descriptor: descriptors[0]) { [weak self] in self?.bootstrapEnded() }
        guard admit(channel) else {
            throw RuntimeHTTPError.closed
        }
        // descriptors[1] belongs to the Node runtime from node_start on: its Socket closes it. No data paths enter argv.
        let bootstrapDescriptor = descriptors[1]
        let arguments = ["node", payload.entry.path, "--meow-bootstrap-fd", String(bootstrapDescriptor)]
        let start = start
        let thread = Thread { [self] in
            let exitCode = start(arguments)
            DebugRuntime.log(.runtimeNode, sub: "node_mobile", event: "executor.exit",
                             level: exitCode == 0 ? .info : .error,
                             data: .object(["exitCode": .int(Int(exitCode))]))
            channel.executorReturned()
            runtimeExited()
        }
        thread.name = "meowfilm.runtime"
        thread.stackSize = stackSize
        threadStarted = true
        thread.start()
        let baseURL: URL
        do { baseURL = try await channel.endpoint(configuration: configuration) }
        catch { await close(); throw error }
        recordEndpoint(baseURL)
        return try await connect(to: baseURL)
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

    private func resetUnstarted() {
        lock.lock(); defer { lock.unlock() }
        started = false
    }

    private func recordEndpoint(_ endpoint: URL) {
        lock.lock(); defer { lock.unlock() }
        self.endpoint = endpoint
    }

    public func close() async {
        let (channel, client) = stop()
        client?.invalidate()
        channel?.requestClose()
        await client?.close()
        await waitForExit()
        await channel?.waitForClose()
    }

    /// Only the return from the App's node_start confirms physical exit.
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
        return nil
    }

    private func admit(_ channel: RuntimeBootstrapChannel) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !closed else { return false }
        self.channel = channel
        running = true
        return true
    }

    private func publish(_ client: RuntimeHTTPClient, endpoint: URL? = nil) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !closed, running else { return false }
        self.client = client
        if let endpoint { self.endpoint = endpoint }
        return true
    }

    private func stop() -> (RuntimeBootstrapChannel?, RuntimeHTTPClient?) {
        lock.lock(); defer { lock.unlock() }
        closed = true
        return (channel, client)
    }

    private func bootstrapEnded() {
        let (_, client) = stop()
        client?.invalidate()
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

/// The sole reader retains its descriptor until EOF. Shutdown never closes a
/// descriptor under a blocked read. Only one readiness line is admitted.
private final class RuntimeBootstrapChannel: @unchecked Sendable {
    private let lock = NSLock()
    private var descriptor: Int32
    private var finished = false
    private var closeWaiters: [CheckedContinuation<Void, Never>] = []
    private let onClose: @Sendable () -> Void

    init(descriptor: Int32, onClose: @escaping @Sendable () -> Void) {
        self.descriptor = descriptor; self.onClose = onClose
    }

    func endpoint(configuration: Data) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                defer { disposeUnstarted(); onClose(); didClose() }
                let descriptor = currentDescriptor()
                var ready = false
                do {
                    var line = configuration
                    line.append(10)
                    try write(line, descriptor: descriptor)
                    var received = Data(), bytes = [UInt8](repeating: 0, count: 4096)
                    var searched = 0
                    while true {
                        let count = Darwin.read(descriptor, &bytes, bytes.count)
                        if count < 0, errno == EINTR { continue }
                        guard count > 0 else {
                            if !ready {
                                continuation.resume(throwing: received.isEmpty ? RuntimeHTTPError.closed : .invalidResponse)
                            }
                            return
                        }
                        guard !ready else { throw RuntimeHTTPError.invalidResponse }
                        received.append(contentsOf: bytes.prefix(count))
                        if let newline = received.dropFirst(searched).firstIndex(of: 10) {
                            guard newline == received.index(before: received.endIndex),
                                  case .object(let reply) = try RuntimeJSON.decode(received.prefix(upTo: newline)),
                                  reply["protocol"] == .string("runtime.http.v1"),
                                  case .string(let address)? = reply["baseUrl"],
                                  let url = URL(string: address),
                                  let scheme = url.scheme, ["http", "https"].contains(scheme),
                                  let host = url.host, !host.isEmpty else { throw RuntimeHTTPError.invalidResponse }
                            ready = true
                            received.removeAll()
                            continuation.resume(returning: url)
                        }
                        searched = received.count
                    }
                } catch {
                    requestClose()
                    if !ready { continuation.resume(throwing: error as? RuntimeHTTPError ?? RuntimeHTTPError.invalidResponse) }
                }
            }
        }
    }

    func requestClose() {
        lock.lock(); defer { lock.unlock() }
        if descriptor >= 0 { _ = Darwin.shutdown(descriptor, SHUT_WR) }
    }

    func executorReturned() {
        lock.lock(); defer { lock.unlock() }
        if descriptor >= 0 { _ = Darwin.shutdown(descriptor, SHUT_RDWR) }
    }

    func waitForClose() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if finished { lock.unlock(); continuation.resume(); return }
            closeWaiters.append(continuation)
            lock.unlock()
        }
    }

    private func didClose() {
        lock.lock()
        finished = true
        let waiters = closeWaiters
        closeWaiters.removeAll()
        lock.unlock()
        for waiter in waiters { waiter.resume() }
    }

    func disposeUnstarted() {
        lock.lock(); defer { lock.unlock() }
        if descriptor >= 0 { _ = Darwin.close(descriptor); descriptor = -1 }
    }

    private func currentDescriptor() -> Int32 {
        lock.lock(); defer { lock.unlock() }
        return descriptor
    }

    private func write(_ data: Data, descriptor: Int32) throws {
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.write(descriptor, bytes.baseAddress! + offset, bytes.count - offset)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw RuntimeHTTPError.closed }
                offset += count
            }
        }
    }
}
