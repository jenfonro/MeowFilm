import Foundation
import Network
import os

/// Minimal loopback HTTP range server backed by `FilmVideoDiskCache`.
/// Each opened entity has one stable local URL; changing its upstream does not change identity.
public final class FilmVideoLoopbackProxy: @unchecked Sendable {
    private struct Source { let entity: FilmVideoDiskCache.Entity; var url: URL; var headers: [String: String] }
    private final class RequestTask: @unchecked Sendable {
        private let lock = NSLock()
        private var task: Task<Void, Never>?
        private var cancelled = false
        func install(_ task: Task<Void, Never>) {
            let cancel = lock.withLock { () -> Bool in self.task = task; return cancelled }
            if cancel { task.cancel() }
        }
        func cancel() {
            let task = lock.withLock { () -> Task<Void, Never>? in cancelled = true; return self.task }
            task?.cancel()
        }
    }
    private let cache: FilmVideoDiskCache
    private let lock = NSLock()
    private var listener: NWListener?
    private var sources: [String: Source] = [:]
    private var stopped = false
    private let drainGroup = DispatchGroup()
    public private(set) var baseURL: URL?

    public init(cache: FilmVideoDiskCache) { self.cache = cache }

    /// Starts on 127.0.0.1 and returns its ephemeral port URL.
    @discardableResult public func start() async throws -> URL {
        if lock.withLock({ stopped }) { throw ProxyError.closed }
        if let url = lock.withLock({ baseURL }) { return url }
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in self?.serve(connection) }
        lock.withLock { self.listener = listener }
        return try await withCheckedThrowingContinuation { continuation in
            let once = OSAllocatedUnfairLock(initialState: false)
            listener.stateUpdateHandler = { [weak self] state in
                let claim: () -> Bool = { once.withLock { resumed in guard !resumed else { return false }; resumed = true; return true } }
                switch state {
                case .ready:
                    guard claim() else { return }
                    guard let port = listener.port, let url = URL(string: "http://127.0.0.1:\(port.rawValue)") else { continuation.resume(throwing: ProxyError.noPort); return }
                    self?.lock.withLock { self?.baseURL = url }
                    continuation.resume(returning: url)
                case .failed(let error):
                    guard claim() else { return }
                    continuation.resume(throwing: error)
                case .cancelled:
                    guard claim() else { return }
                    continuation.resume(throwing: ProxyError.closed)
                default: break
                }
            }
            listener.start(queue: DispatchQueue(label: "meowfilm.film.loopback", qos: .utility))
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
        let current = lock.withLock { () -> NWListener? in stopped = true; let value = listener; listener = nil; return value }
        current?.cancel()
        await withCheckedContinuation { continuation in
            drainGroup.notify(queue: .global(qos: .utility)) { continuation.resume() }
        }
        await cache.close()
    }

    private func serve(_ connection: NWConnection) {
        let accepted = lock.withLock { () -> Bool in guard !stopped else { return false }; drainGroup.enter(); return true }
        guard accepted else { connection.cancel(); return }
        let requestTask = RequestTask()
        connection.stateUpdateHandler = { state in
            if case .cancelled = state { requestTask.cancel() }
        }
        connection.start(queue: DispatchQueue(label: "meowfilm.film.request", qos: .utility))
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { data, _, _, error in
            guard error == nil, let data, let request = String(data: data, encoding: .utf8),
                  let path = request.components(separatedBy: " ").dropFirst().first,
                  let id = path.split(separator: "?").first.map(String.init)?.trimmingCharacters(in: CharacterSet(charactersIn: "/")),
                  let source = self.source(id) else { connection.cancel(); self.drainGroup.leave(); return }
            let lines = request.components(separatedBy: "\r\n")
            let method = lines[0].components(separatedBy: " ").first ?? "GET"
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
            if !valid {
                connection.send(content: Data("HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */\(source.entity.totalBytes)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8), completion: .contentProcessed { _ in connection.cancel(); self.drainGroup.leave() }); return
            }
            end = min(end, source.entity.totalBytes - 1)
            let length = end - start + 1
            let task = Task {
                var headersSent = false
                do {
                    let partial = range != nil
                    let contentRange = partial ? "Content-Range: bytes \(start)-\(end)/\(source.entity.totalBytes)\r\n" : ""
                    let status = partial ? "206 Partial Content" : "200 OK"
                    let header = "HTTP/1.1 \(status)\r\nAccept-Ranges: bytes\r\nContent-Length: \(length)\r\n\(contentRange)Content-Type: \(source.entity.contentType)\r\nConnection: close\r\n\r\n"
                    try await self.send(Data(header.utf8), on: connection)
                    headersSent = true
                    if method == "GET" {
                        var offset = start
                        while offset <= end {
                            try Task.checkCancellation()
                            guard let current = self.source(id) else { throw ProxyError.closed }
                            let count = Int(min(Int64(FilmVideoDiskCache.blockSize), end - offset + 1))
                            let body = try await self.cache.read(current.entity, url: current.url, headers: current.headers, offset: offset, length: count)
                            guard !body.isEmpty else { break }
                            try await self.send(body, on: connection)
                            offset += Int64(body.count)
                        }
                    }
                    connection.cancel(); self.drainGroup.leave()
                } catch {
                    guard !headersSent else {
                        connection.cancel()
                        self.drainGroup.leave()
                        return
                    }
                    let status = (error as? FilmVideoDiskCache.UpstreamStatusError)?.statusCode ?? 502
                    let title = status == 502 ? "Bad Gateway" : "Upstream Failure"
                    connection.send(content: Data("HTTP/1.1 \(status) \(title)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8), completion: .contentProcessed { _ in connection.cancel(); self.drainGroup.leave() })
                }
            }
            requestTask.install(task)
        }
    }

    private func source(_ id: String) -> Source? { lock.withLock { sources[id] } }

    private func send(_ data: Data, on connection: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume() }
            })
        }
    }
}
