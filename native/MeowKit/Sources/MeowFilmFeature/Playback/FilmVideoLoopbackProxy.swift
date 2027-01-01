import Foundation
import Network
import os

/// Minimal loopback HTTP range server backed by `FilmVideoDiskCache`.
/// Each opened entity has one stable local URL; changing its upstream does not change identity.
public final class FilmVideoLoopbackProxy: @unchecked Sendable {
    private struct Source: Sendable { let entity: FilmVideoDiskCache.Entity; var url: URL; var headers: [String: String] }
    private final class SendWaiter: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Void, Error>?
        func install(_ continuation: CheckedContinuation<Void, Error>) {
            let cancelled = lock.withLock { () -> Bool in
                if self.continuation == nil { self.continuation = continuation; return false }
                return true
            }
            if cancelled { continuation.resume(throwing: CancellationError()) }
        }
        func resume(_ error: Error? = nil) {
            let continuation = lock.withLock { () -> CheckedContinuation<Void, Error>? in
                let value = self.continuation
                self.continuation = nil
                return value
            }
            guard let continuation else { return }
            if let error { continuation.resume(throwing: error) }
            else { continuation.resume() }
        }
    }
    private final class ActiveConnection: @unchecked Sendable {
        let id: UUID
        let connection: NWConnection
        var task: Task<Void, Never>?
        var pendingSend: SendWaiter?
        var dead = false
        var finished = false
        init(id: UUID, connection: NWConnection) { self.id = id; self.connection = connection }
    }
    private let cache: FilmVideoDiskCache
    private let lock = NSLock()
    private var listener: NWListener?
    private var startTask: Task<URL, Error>?
    private var startID: UUID?
    private var sources: [String: Source] = [:]
    private var activeConnections: [UUID: ActiveConnection] = [:]
    private var stopped = false
    private let drainGroup = DispatchGroup()
    public private(set) var baseURL: URL?
    private var boundPort: NWEndpoint.Port?
    private var listenerAlive = false
    private var hasStarted = false

    public init(cache: FilmVideoDiskCache) {
        self.cache = cache
        Task { [weak self, cache] in
            await cache.setOnUpstreamSwapped { [weak self] entity, url, headers in
                self?.lock.withLock { self?.sources[entity.id] = Source(entity: entity, url: url, headers: headers) }
            }
        }
    }

    /// Starts on 127.0.0.1 and returns its ephemeral port URL.
    @discardableResult public func start() async throws -> URL {
        let candidateID = UUID()
        let task = try lock.withLock { () throws -> (Task<URL, Error>, Bool) in
            if stopped { throw ProxyError.closed }
            if listenerAlive, let baseURL { return (Task { baseURL }, false) }
            if let startTask { return (startTask, false) }
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
            let listener = try NWListener(using: parameters)
            listener.newConnectionHandler = { [weak self] connection in self?.serve(connection) }
            self.listener = listener
            let task = Task<URL, Error> {
                try await withCheckedThrowingContinuation { continuation in
                    let once = OSAllocatedUnfairLock(initialState: false)
                    listener.stateUpdateHandler = { [weak self] state in
                        let claim: () -> Bool = { once.withLock { resumed in guard !resumed else { return false }; resumed = true; return true } }
                        switch state {
                        case .ready:
                            guard claim() else { return }
                            guard let port = listener.port, let url = URL(string: "http://127.0.0.1:\(port.rawValue)") else {
                                continuation.resume(throwing: ProxyError.noPort); return
                            }
                            self?.lock.withLock {
                                guard let self, self.listener === listener else { return }
                                self.baseURL = url; self.boundPort = port; self.listenerAlive = true; self.hasStarted = true
                            }
                            continuation.resume(returning: url)
                        case .failed(let error):
                            self?.lock.withLock {
                                guard let self, self.listener === listener else { return }
                                listener.cancel(); self.listener = nil; self.baseURL = nil; self.listenerAlive = false
                            }
                            if claim() { continuation.resume(throwing: error) }
                        case .cancelled:
                            self?.lock.withLock {
                                guard let self, self.listener === listener else { return }
                                self.listener = nil; self.baseURL = nil; self.listenerAlive = false
                            }
                            if claim() { continuation.resume(throwing: ProxyError.closed) }
                        default: break
                        }
                    }
                    listener.start(queue: DispatchQueue(label: "meowfilm.film.loopback", qos: .utility))
                }
            }
            startTask = task
            startID = candidateID
            return (task, true)
        }
        do {
            let url = try await task.0.value
            if task.1 { lock.withLock { if startID == candidateID { startTask = nil; startID = nil } } }
            return url
        } catch {
            if task.1 { lock.withLock { if startID == candidateID { startTask = nil; startID = nil } } }
            throw error
        }
    }

    public func activate(entity: FilmVideoDiskCache.Entity, positionBytes: Int64) async throws {
        guard lock.withLock({ sources[entity.id] }) != nil else { return }
        try await cache.updatePlaybackWindow(for: entity, positionBytes: positionBytes)
    }

    public func rebindIfNeeded() async throws {
        let state = lock.withLock { (stopped, hasStarted, listenerAlive, boundPort) }
        guard !state.0, state.1, !state.2 else { return }
        let preferred = state.3
        do { try await bindListener(port: preferred ?? .any) }
        catch { if preferred != nil { try await bindListener(port: .any) } else { throw error } }
    }

    private func bindListener(port: NWEndpoint.Port) async throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: port)
        let fresh = try NWListener(using: parameters)
        fresh.newConnectionHandler = { [weak self] connection in self?.serve(connection) }
        lock.withLock { listener = fresh }
        try await withCheckedThrowingContinuation { continuation in
            let once = OSAllocatedUnfairLock(initialState: false)
            fresh.stateUpdateHandler = { [weak self] state in
                let shouldResume = once.withLock { value in guard !value else { return false }; value = true; return true }
                switch state {
                case .ready:
                    guard shouldResume, let bound = fresh.port else { return }
                    self?.lock.withLock { self?.listenerAlive = true; self?.boundPort = bound; self?.baseURL = URL(string: "http://127.0.0.1:\(bound.rawValue)") }
                    continuation.resume()
                case .failed(let error):
                    self?.lock.withLock {
                        guard let self, self.listener === fresh else { return }
                        fresh.cancel(); self.listener = nil; self.baseURL = nil; self.listenerAlive = false
                    }
                    if shouldResume { continuation.resume(throwing: error) }
                case .cancelled:
                    self?.lock.withLock {
                        guard let self, self.listener === fresh else { return }
                        self.listener = nil; self.baseURL = nil; self.listenerAlive = false
                    }
                    if shouldResume { continuation.resume(throwing: ProxyError.closed) }
                default: break
                }
            }
            fresh.start(queue: DispatchQueue(label: "meowfilm.film.loopback", qos: .utility))
        }
    }

    /// Registers (or hot-swaps) the upstream for a known entity and returns its local URL.
    public func open(_ entity: FilmVideoDiskCache.Entity, upstream: URL, headers: [String: String] = [:]) async throws -> URL {
        let base = try await start()
        lock.withLock { sources[entity.id] = Source(entity: entity, url: upstream, headers: headers) }
        await cache.setUpstream(for: entity, url: upstream, headers: headers)
        return base.appendingPathComponent(entity.id)
    }

    /// Binds the session's stable route identity to an entity and installs its current upstream.
    public func bind(routeKey: String, entity: FilmVideoDiskCache.Entity, upstream: URL, headers: [String: String] = [:]) async throws -> URL {
        try await cache.bind(routeKey: routeKey, to: entity)
        let localURL = try await open(entity, upstream: upstream, headers: headers)
        try await cache.updatePlaybackWindow(for: entity, positionBytes: 0)
        return localURL
    }

    /// Updates the active window for a session route; subsequent ranges prefetch ahead and retain behind.
    public func updatePlayback(routeKey: String, positionBytes: Int64) async throws {
        guard let entity = try await cache.entity(forRouteKey: routeKey) else { return }
        try await cache.updatePlaybackWindow(for: entity, positionBytes: positionBytes)
    }

    private enum ProxyError: Error { case noPort, closed }

    /// Same entity identity preserves the local URL and cached blocks while replacing credentials/URL.
    public func update(_ entity: FilmVideoDiskCache.Entity, upstream: URL, headers: [String: String] = [:]) {
        lock.withLock { sources[entity.id] = Source(entity: entity, url: upstream, headers: headers) }
        Task { await cache.setUpstream(for: entity, url: upstream, headers: headers) }
    }

    /// Stops accepting requests and waits for already accepted reads to finish.
    public func close() async {
        let snapshot = lock.withLock { () -> (NWListener?, [UUID]) in
            stopped = true
            listenerAlive = false
            startTask?.cancel()
            startTask = nil
            startID = nil
            baseURL = nil
            let active = Array(activeConnections.keys)
            let current = listener
            listener = nil
            return (current, active)
        }
        snapshot.0?.cancel()
        for id in snapshot.1 { finish(id) }
        await withCheckedContinuation { continuation in
            drainGroup.notify(queue: .global(qos: .utility)) { continuation.resume() }
        }
        await cache.close()
    }

    private func serve(_ connection: NWConnection) {
        let id = UUID()
        let entry = ActiveConnection(id: id, connection: connection)
        let accepted = lock.withLock { () -> Bool in
            guard !stopped else { return false }
            drainGroup.enter()
            activeConnections[id] = entry
            return true
        }
        guard accepted else { connection.cancel(); return }
        connection.stateUpdateHandler = { [weak self, weak entry] state in
            guard let self, let entry else { return }
            switch state {
            case .failed, .cancelled:
                let state = self.lock.withLock { () -> (Task<Void, Never>?, SendWaiter?, Bool) in
                    guard self.activeConnections[entry.id] === entry else { return (nil, nil, true) }
                    entry.dead = true
                    return (entry.task, entry.pendingSend, entry.task == nil)
                }
                state.0?.cancel()
                state.1?.resume(CancellationError())
                if state.2 { self.finish(entry.id) }
            default: break
            }
        }
        connection.start(queue: DispatchQueue(label: "meowfilm.film.request", qos: .utility))
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self, weak entry] data, _, _, error in
            guard let self, let entry else { return }
            guard error == nil, let data, let request = String(data: data, encoding: .utf8),
                  let path = request.components(separatedBy: " ").dropFirst().first,
                  let id = path.split(separator: "?").first.map(String.init)?.trimmingCharacters(in: CharacterSet(charactersIn: "/")),
                  let source = self.source(id), !self.isConnectionDead(entry.id) else { self.finish(entry.id); return }
            let lines = request.components(separatedBy: "\r\n")
            let method = lines[0].components(separatedBy: " ").first ?? ""
            let rangeHeader = lines.first(where: { $0.lowercased().hasPrefix("range:") })
            let range = rangeHeader.map { String($0.dropFirst("range:".count)).trimmingCharacters(in: .whitespaces).lowercased() }
            var start: Int64 = 0
            var end = source.entity.totalBytes - 1
            var valid = method == "GET" || method == "HEAD"
            if let range {
                let parts = range.hasPrefix("bytes=") ? range.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false) : []
                valid = valid && parts.count == 2
                if parts.count == 2, parts[0].isEmpty {
                    if let suffix = Int64(parts[1]), suffix > 0 { start = max(0, source.entity.totalBytes - suffix) }
                    else { valid = false }
                } else if parts.count == 2 {
                    if let parsedStart = Int64(parts[0]), parsedStart >= 0 { start = parsedStart }
                    else { valid = false }
                    if !parts[1].isEmpty {
                        if let parsedEnd = Int64(parts[1]), parsedEnd >= 0 { end = parsedEnd } else { valid = false }
                    }
                }
            }
            valid = valid && start < source.entity.totalBytes && end >= start && start >= 0
            let safeEnd = min(end, source.entity.totalBytes - 1)
            let requestValid = valid
            let requestStart = start
            let requestEnd = safeEnd
            let requestHasRange = range != nil
            let requestMethod = method
            let requestSource = source
            let task = Task {
                defer { self.finish(entry.id) }
                if !requestValid {
                    let response = Data("HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */\(requestSource.entity.totalBytes)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
                    try? await self.send(response, on: connection, id: entry.id)
                    return
                }
                let length = requestEnd - requestStart + 1
                var headersSent = false
                do {
                    var initial = Data()
                    if requestMethod == "GET" {
                        let count = Int(min(Int64(FilmVideoDiskCache.blockSize), length))
                        initial = try await self.cache.read(requestSource.entity, url: requestSource.url, headers: requestSource.headers, offset: requestStart, length: count)
                    }
                    let partial = requestHasRange
                    let contentRange = partial ? "Content-Range: bytes \(requestStart)-\(requestEnd)/\(requestSource.entity.totalBytes)\r\n" : ""
                    let status = partial ? "206 Partial Content" : "200 OK"
                    let header = "HTTP/1.1 \(status)\r\nAccept-Ranges: bytes\r\nContent-Length: \(length)\r\n\(contentRange)Content-Type: \(requestSource.entity.contentType)\r\nConnection: close\r\n\r\n"
                    try await self.send(Data(header.utf8), on: connection, id: entry.id)
                    headersSent = true
                    if requestMethod == "GET" {
                        var offset = requestStart
                        if !initial.isEmpty { try await self.send(initial, on: connection, id: entry.id); offset += Int64(initial.count) }
                        while offset <= requestEnd {
                            try Task.checkCancellation()
                            guard let current = self.source(id) else { throw ProxyError.closed }
                            let count = Int(min(Int64(FilmVideoDiskCache.blockSize), requestEnd - offset + 1))
                            let body = try await self.cache.read(current.entity, url: current.url, headers: current.headers, offset: offset, length: count)
                            guard !body.isEmpty else { break }
                            try await self.send(body, on: connection, id: entry.id)
                            offset += Int64(body.count)
                        }
                    }
                } catch {
                    if error is CancellationError || Task.isCancelled || (error as? URLError)?.code == .cancelled
                        || headersSent || self.isConnectionDead(entry.id) || self.isStopped { return }
                    let response: Data
                    if error is FilmVideoDiskCache.UpstreamExpiredError || error is FilmVideoDiskCache.UpstreamStatusError {
                        response = Data("HTTP/1.1 410 Gone\r\nX-MeowFilm-Error: MEDIA_URL_EXPIRED\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
                    } else {
                        response = Data("HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
                    }
                    try? await self.send(response, on: connection, id: entry.id)
                }
            }
            self.install(task, for: entry)
        }
    }

    private var isStopped: Bool { lock.withLock { stopped } }

    private func isConnectionDead(_ id: UUID) -> Bool {
        lock.withLock { activeConnections[id]?.dead ?? true }
    }

    private func install(_ task: Task<Void, Never>, for entry: ActiveConnection) {
        let cancel = lock.withLock { () -> Bool in
            guard activeConnections[entry.id] === entry, !entry.finished, !entry.dead else { return true }
            entry.task = task
            return false
        }
        if cancel { task.cancel(); finish(entry.id) }
    }

    private func finish(_ id: UUID) {
        let result = lock.withLock { () -> (ActiveConnection, Task<Void, Never>?, SendWaiter?)? in
            guard let entry = activeConnections[id], !entry.finished else { return nil }
            entry.finished = true
            activeConnections.removeValue(forKey: id)
            let task = entry.task
            let waiter = entry.pendingSend
            entry.task = nil
            entry.pendingSend = nil
            return (entry, task, waiter)
        }
        guard let (entry, task, waiter) = result else { return }
        task?.cancel()
        waiter?.resume(CancellationError())
        entry.connection.stateUpdateHandler = nil
        entry.connection.cancel()
        drainGroup.leave()
    }

    private func source(_ id: String) -> Source? { lock.withLock { sources[id] } }

    private func send(_ data: Data, on connection: NWConnection, id: UUID) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let waiter = SendWaiter()
            waiter.install(continuation)
            let accepted = lock.withLock { () -> Bool in
                guard let entry = activeConnections[id], !entry.finished, !entry.dead, !stopped else { return false }
                entry.pendingSend = waiter
                return true
            }
            guard accepted else { waiter.resume(CancellationError()); return }
            connection.send(content: data, completion: .contentProcessed { error in
                self.lock.withLock {
                    if let entry = self.activeConnections[id], entry.pendingSend === waiter { entry.pendingSend = nil }
                }
                waiter.resume(error)
            })
        }
    }
}
