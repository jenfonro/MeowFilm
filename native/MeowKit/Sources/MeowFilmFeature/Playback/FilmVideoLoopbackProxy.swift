import Foundation
import Network
import os

/// Minimal loopback HTTP range server backed by `FilmVideoDiskCache`.
/// Each opened entity has one stable local URL; changing its upstream does not change identity.
public final class FilmVideoLoopbackProxy: @unchecked Sendable {
    private struct Source: Sendable { let entity: FilmVideoDiskCache.Entity; var url: URL?; var headers: [String: String] }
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
        var entityID: String?
        var task: Task<Void, Never>?
        var pendingSend: SendWaiter?
        var dead = false
        var finished = false
        init(id: UUID, connection: NWConnection) { self.id = id; self.connection = connection }
    }
    private let requestQueue = DispatchQueue(label: "meowfilm.film.request", qos: .userInitiated)
    private let cache: FilmVideoDiskCache
    private let lock = NSLock()
    private var listener: NWListener?
    private var startTask: Task<URL, Error>?
    private var foregroundHealthTask: Task<ForegroundHealthResult, Never>?
    private var foregroundHealthID: UUID?
    private var startID: UUID?
    private var sources: [String: Source] = [:]
    private var activeConnections: [UUID: ActiveConnection] = [:]
    private var stopped = false
    private let drainGroup = DispatchGroup()
    public enum ForegroundHealthResult: Sendable, Equatable {
        case notStarted, healthy, reboundSamePort, reboundNewPort(URL), failed
    }

    public private(set) var baseURL: URL?
    private let healthSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.timeoutIntervalForRequest = 1
        return URLSession(configuration: configuration)
    }()
    private var boundPort: NWEndpoint.Port?
    private var listenerAlive = false
    private var hasStarted = false
    private var onUpstreamUnrecoverable: [String: @Sendable (String) async -> Bool] = [:]
    private var inflightRecoveries: [String: Task<Bool, Never>] = [:]
    private var unrecoverableFailed: Set<String> = []

    public init(cache: FilmVideoDiskCache) {
        self.cache = cache
        Task { [weak self, cache] in
            await cache.setOnUpstreamSwapped { [weak self] entity, url, headers in
                self?.lock.withLock { self?.sources[entity.id] = Source(entity: entity, url: url, headers: headers) }
            }
        }
    }

    private static func makeLoopbackParameters(port: NWEndpoint.Port) -> NWParameters {
        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        let parameters = NWParameters(tls: nil, tcp: tcpOptions)
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: port)
        return parameters
    }

    /// Starts on 127.0.0.1 and returns its ephemeral port URL.
    @discardableResult public func start() async throws -> URL {
        let pendingHealth = lock.withLock { foregroundHealthTask }
        if let pendingHealth { _ = await pendingHealth.value }
        let candidateID = UUID()
        let task = try lock.withLock { () throws -> (Task<URL, Error>, Bool) in
            if stopped { throw ProxyError.closed }
            if listenerAlive, let baseURL { return (Task { baseURL }, false) }
            if let startTask { return (startTask, false) }
            let parameters = Self.makeLoopbackParameters(port: .any)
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
                        case .waiting(let error):
                            self?.lock.withLock {
                                guard let self, self.listener === listener else { return }
                                listener.cancel(); self.listener = nil; self.baseURL = nil; self.listenerAlive = false
                            }
                            if claim() { continuation.resume(throwing: error) }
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
                    listener.start(queue: self.requestQueue)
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

    public func totalBytes(forEntityID entityID: String) -> Int64? {
        lock.withLock { sources[entityID]?.entity.totalBytes }
    }

    public func entity(forEntityID entityID: String) -> FilmVideoDiskCache.Entity? {
        lock.withLock { sources[entityID]?.entity }
    }

    public func isRecovering(entityID: String) -> Bool {
        lock.withLock { inflightRecoveries[entityID] != nil }
    }

    public func activate(entityID: String, positionBytes: Int64) async throws {
        guard let entity = lock.withLock({ sources[entityID]?.entity }) else { return }
        try await cache.updatePlaybackWindow(for: entity, positionBytes: positionBytes)
    }

    public func currentURL(forEntityID entityID: String) -> URL? {
        lock.withLock { baseURL?.appendingPathComponent(entityID) }
    }

    public func ensureHealthyOnForeground() async -> ForegroundHealthResult {
        let (task, id): (Task<ForegroundHealthResult, Never>, UUID) = lock.withLock {
            if let foregroundHealthTask, let foregroundHealthID { return (foregroundHealthTask, foregroundHealthID) }
            let id = UUID()
            let task = Task { [weak self] in await self?.checkForegroundHealth() ?? .failed }
            foregroundHealthTask = task
            foregroundHealthID = id
            return (task, id)
        }
        let result = await task.value
        lock.withLock { if foregroundHealthID == id { foregroundHealthTask = nil; foregroundHealthID = nil } }
        return result
    }

    private func checkForegroundHealth() async -> ForegroundHealthResult {
        let initial = lock.withLock { (stopped, hasStarted, listenerAlive, boundPort, baseURL, startTask) }
        guard !initial.0 else { return .failed }
        guard initial.1 || initial.5 != nil else { return .notStarted }
        if let starting = initial.5 { _ = try? await starting.value }
        let current = lock.withLock { (stopped, listenerAlive, boundPort, baseURL) }
        guard !current.0 else { return .failed }
        if current.1, let base = current.3, await probe(base) {
            return .healthy
        }

        let snapshot = lock.withLock { () -> (NWListener?, [UUID], Bool, NWEndpoint.Port?) in
            let oldListener = listener
            listener = nil
            listenerAlive = false
            baseURL = nil
            return (oldListener, Array(activeConnections.keys), stopped, boundPort)
        }
        snapshot.0?.cancel()
        for id in snapshot.1 { finish(id) }
        guard !snapshot.2 else { return .failed }
        do {
            if let preferred = snapshot.3 {
                do { try await bindListener(port: preferred) }
                catch {
                    guard !lock.withLock({ stopped }) else { return .failed }
                    try await bindListener(port: .any)
                }
            } else {
                try await bindListener(port: .any)
            }
            let stoppedAfterBind = lock.withLock { stopped }
            guard !stoppedAfterBind else {
                let listener = lock.withLock { () -> NWListener? in
                    let value = self.listener
                    self.listener = nil; self.listenerAlive = false; self.baseURL = nil
                    return value
                }
                listener?.cancel()
                return .failed
            }
            guard let rebound = lock.withLock({ baseURL }), let bound = lock.withLock({ boundPort }) else { return .failed }
            if let priorPort = snapshot.3, priorPort == bound { return .reboundSamePort }
            return .reboundNewPort(rebound)
        } catch { return .failed }
    }

    private func probe(_ baseURL: URL) async -> Bool {
        var request = URLRequest(url: baseURL.appendingPathComponent("__health"))
        request.httpMethod = "HEAD"
        request.timeoutInterval = 1
        do {
            let (_, response) = try await healthSession.data(for: request)
            return (response as? HTTPURLResponse)?.statusCode == 204
        } catch { return false }
    }

    private func bindListener(port: NWEndpoint.Port) async throws {
        let parameters = Self.makeLoopbackParameters(port: port)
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
                case .waiting(let error):
                    self?.lock.withLock {
                        guard let self, self.listener === fresh else { return }
                        fresh.cancel(); self.listener = nil; self.baseURL = nil; self.listenerAlive = false
                    }
                    if shouldResume { continuation.resume(throwing: error) }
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
            fresh.start(queue: requestQueue)
        }
    }

    /// Registers (or hot-swaps) the upstream for a known entity and returns its local URL.
    public func open(_ entity: FilmVideoDiskCache.Entity, upstream: URL, headers: [String: String] = [:]) async throws -> URL {
        let base = try await start()
        lock.withLock {
            sources[entity.id] = Source(entity: entity, url: upstream, headers: headers)
            unrecoverableFailed.remove(entity.id)
        }
        await cache.setUpstream(for: entity, url: upstream, headers: headers)
        return base.appendingPathComponent(entity.id)
    }

    public func openPending(_ entity: FilmVideoDiskCache.Entity, completeToTail: Bool,
                            startPositionBytes: Int64 = 0,
                            onDownloadTriggered: (@Sendable (String) -> Void)? = nil,
                            onStandbyActivationNeeded: (@Sendable (String) async -> Bool)? = nil,
                            onUpstreamUnrecoverable: (@Sendable (String) async -> Bool)? = nil) async throws -> URL {
        let base = try await start()
        lock.withLock {
            sources[entity.id] = Source(entity: entity, url: nil, headers: [:])
            unrecoverableFailed.remove(entity.id)
        }
        if let onUpstreamUnrecoverable { setUpstreamUnrecoverableHandler(entityID: entity.id, handler: onUpstreamUnrecoverable) }
        await cache.openPending(entityID: entity.id, completeToTail: completeToTail,
                                onDownloadTriggered: onDownloadTriggered,
                                onStandbyActivationNeeded: onStandbyActivationNeeded)
        try await cache.updatePlaybackWindow(for: entity, positionBytes: startPositionBytes, completeToTail: completeToTail)
        return base.appendingPathComponent(entity.id)
    }

    public func setUpstreamUnrecoverableHandler(entityID: String,
        handler: (@Sendable (String) async -> Bool)?) {
        lock.withLock {
            if let handler {
                onUpstreamUnrecoverable[entityID] = handler
                unrecoverableFailed.remove(entityID)
            } else {
                onUpstreamUnrecoverable.removeValue(forKey: entityID)
            }
        }
    }

    public func swapUpstream(entityID: String, url: URL, headers: [String: String], displayURL: String? = nil) async {
        lock.withLock {
            if let current = sources[entityID] { sources[entityID] = Source(entity: current.entity, url: url, headers: headers) }
            unrecoverableFailed.remove(entityID)
        }
        await cache.swapUpstream(entityID: entityID, url: url, headers: headers, displayURL: displayURL ?? url.absoluteString)
    }

    public func closeEntity(_ entityID: String) {
        let matchingIDs = lock.withLock { () -> [UUID] in
            sources.removeValue(forKey: entityID)
            onUpstreamUnrecoverable.removeValue(forKey: entityID)
            unrecoverableFailed.remove(entityID)
            return activeConnections.values.compactMap { $0.entityID == entityID ? $0.id : nil }
        }
        for connectionID in matchingIDs { finish(connectionID) }
    }

    /// Binds the session's stable route identity to an entity and installs its current upstream.
    public func bind(routeKey: String, entity: FilmVideoDiskCache.Entity, upstream: URL, headers: [String: String] = [:]) async throws -> URL {
        try await cache.bind(routeKey: routeKey, to: entity)
        let localURL = try await open(entity, upstream: upstream, headers: headers)
        try await cache.updatePlaybackWindow(for: entity, positionBytes: 0)
        return localURL
    }

    private enum ProxyError: Error { case noPort, closed }

    /// Same entity identity preserves the local URL and cached blocks while replacing credentials/URL.
    public func update(_ entity: FilmVideoDiskCache.Entity, upstream: URL, headers: [String: String] = [:]) {
        lock.withLock { sources[entity.id] = Source(entity: entity, url: upstream, headers: headers) }
        Task { await cache.setUpstream(for: entity, url: upstream, headers: headers) }
    }

    /// Stops accepting requests and waits for already accepted reads to finish.
    public func close() async {
        let pendingHealth = lock.withLock { () -> Task<ForegroundHealthResult, Never>? in
            stopped = true
            return foregroundHealthTask
        }
        if let pendingHealth { _ = await pendingHealth.value }
        let snapshot = lock.withLock { () -> (NWListener?, [UUID], Task<URL, Error>?, [Task<Bool, Never>]) in
            listenerAlive = false
            let pendingStart = startTask
            pendingStart?.cancel()
            startTask = nil
            startID = nil
            baseURL = nil
            let active = Array(activeConnections.keys)
            let current = listener
            listener = nil
            let recoveries = Array(inflightRecoveries.values)
            inflightRecoveries.removeAll()
            sources.removeAll()
            onUpstreamUnrecoverable.removeAll()
            unrecoverableFailed.removeAll()
            return (current, active, pendingStart, recoveries)
        }
        snapshot.0?.cancel()
        for recovery in snapshot.3 { recovery.cancel() }
        _ = try? await snapshot.2?.value
        for id in snapshot.1 { finish(id) }
        await withCheckedContinuation { continuation in
            drainGroup.notify(queue: .global(qos: .utility)) { continuation.resume() }
        }
        await cache.close()
        healthSession.invalidateAndCancel()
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
            case .waiting, .failed, .cancelled:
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
        connection.start(queue: requestQueue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self, weak entry] data, _, _, error in
            guard let self, let entry else { return }
            guard error == nil, let data, let request = String(data: data, encoding: .utf8),
                  let path = request.components(separatedBy: " ").dropFirst().first,
                  !self.isConnectionDead(entry.id) else { self.finish(entry.id); return }
            let lines = request.components(separatedBy: "\r\n")
            let method = lines[0].components(separatedBy: " ").first ?? ""
            if path.split(separator: "?").first == "/__health" {
                let response = Data("HTTP/1.1 204 No Content\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
                Task { defer { self.finish(entry.id) }; try? await self.send(response, on: connection, id: entry.id) }
                return
            }
            guard let id = path.split(separator: "?").first.map(String.init)?.trimmingCharacters(in: CharacterSet(charactersIn: "/")),
                  let source = self.source(id) else { self.finish(entry.id); return }
            self.lock.withLock { entry.entityID = id }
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
                        initial = try await self.readWithRecovery(entityID: id, offset: requestStart, length: count)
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
                            let count = Int(min(Int64(FilmVideoDiskCache.blockSize), requestEnd - offset + 1))
                            let body = try await self.readWithRecovery(entityID: id, offset: offset, length: count)
                            guard !body.isEmpty else { break }
                            try await self.send(body, on: connection, id: entry.id)
                            offset += Int64(body.count)
                        }
                    }
                } catch {
                    if error is CancellationError || Task.isCancelled || (error as? URLError)?.code == .cancelled
                        || headersSent || self.isConnectionDead(entry.id) || self.isStopped { return }
                    let response: Data
                    if error is FilmVideoDiskCache.UpstreamExpiredError {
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

    private func readWithRecovery(entityID: String, offset: Int64, length: Int) async throws -> Data {
        while true {
            try Task.checkCancellation()
            guard let current = self.source(entityID) else { throw ProxyError.closed }
            do {
                return try await self.cache.read(current.entity, url: current.url, headers: current.headers, offset: offset, length: length)
            } catch is FilmVideoDiskCache.UpstreamExpiredError {
                try Task.checkCancellation()
                let recovered = await self.attemptUnrecoverableRecovery(entityID: entityID)
                guard recovered else { throw FilmVideoDiskCache.UpstreamExpiredError() }
                guard self.source(entityID) != nil, !self.cache.isUpstreamExpired(entityID: entityID) else {
                    throw CancellationError()
                }
                continue
            }
        }
    }

    private func attemptUnrecoverableRecovery(entityID: String) async -> Bool {
        let existingOrNew: (Task<Bool, Never>?, Bool) = lock.withLock {
            if unrecoverableFailed.contains(entityID) || stopped { return (nil, false) }
            if let existing = inflightRecoveries[entityID] { return (existing, false) }
            guard let handler = onUpstreamUnrecoverable[entityID] else { return (nil, false) }
            let task = Task<Bool, Never> { await handler(entityID) }
            inflightRecoveries[entityID] = task
            return (task, true)
        }
        guard let task = existingOrNew.0 else { return false }
        let recovered = await task.value
        if existingOrNew.1 {
            lock.withLock {
                if inflightRecoveries[entityID] == task { inflightRecoveries.removeValue(forKey: entityID) }
                if !recovered { unrecoverableFailed.insert(entityID) }
            }
        }
        return recovered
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
