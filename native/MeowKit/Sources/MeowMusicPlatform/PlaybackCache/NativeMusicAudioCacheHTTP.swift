import Foundation

struct NativeMusicAudioCacheHTTPRequest: Sendable {
    let url: URL
    let headers: [String: String]
    let rangeStart: Int64?
    let rangeEnd: Int64?
    init(url: URL, headers: [String: String] = [:], rangeStart: Int64? = nil, rangeEnd: Int64? = nil) {
        self.url = url; self.headers = headers; self.rangeStart = rangeStart; self.rangeEnd = rangeEnd
    }
}

struct NativeMusicAudioCacheHTTPResponse: Sendable {
    let url: URL
    let status: Int
    let headers: [String: String]
}

struct NativeMusicAudioCacheHTTPContentInfo: Sendable {
    let start: Int64
    let total: Int64?
    let rangeRejected: Bool
    let mime: String
}

public enum NativeMusicAudioCacheFailure: Error { case miss }
private enum NativeMusicAudioCacheSegmentControl: Error { case preempted }

enum NativeMusicAudioCacheHTTPPolicy {
    static let maximumBytes: Int64 = 256 * 1024 * 1024
    static let transferIdle: TimeInterval = 120
    static let transferMaximum: TimeInterval = 30 * 60
    static let maxRedirects = 10

    static func permits(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty else { return false }
        return true
    }

    private static let managedHeaders: Set<String> = ["host", "content-length", "accept-encoding", "range"]
    private static let crossOriginAllowedHeaders: Set<String> = ["user-agent", "range", "accept", "accept-encoding"]
    private static let rejectedContentTypes: Set<String> = [
        "text/html", "text/plain", "application/json",
        "application/vnd.apple.mpegurl", "application/x-mpegurl", "audio/mpegurl", "audio/x-mpegurl"
    ]

    static func request(_ value: NativeMusicAudioCacheHTTPRequest,
                        allowURLCredentials: Bool = true) throws -> URLRequest {
        guard permits(value.url),
              var parts = URLComponents(url: value.url, resolvingAgainstBaseURL: false) else {
            throw NativeMusicAudioCacheFailure.miss
        }
        let user = parts.user
        let password = parts.password
        parts.fragment = nil
        parts.user = nil
        parts.password = nil
        guard let requestURL = parts.url else { throw NativeMusicAudioCacheFailure.miss }
        var request = URLRequest(url: requestURL, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData,
                                 timeoutInterval: transferIdle)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.allHTTPHeaderFields = [
            "Accept": "audio/*, application/octet-stream, application/mp4, */*",
            "Accept-Encoding": "identity"
        ]
        var hasAuthorization = false
        for (name, header) in value.headers {
            let key = name.trimmingCharacters(in: .whitespaces).lowercased()
            if key.isEmpty || managedHeaders.contains(key) ||
                header.utf8.contains(where: { $0 == 0 || $0 == 10 || $0 == 13 }) { continue }
            if key == "authorization" { hasAuthorization = true }
            request.setValue(header, forHTTPHeaderField: key)
        }
        if let rangeStart = value.rangeStart {
            let header = value.rangeEnd.map { "bytes=\(rangeStart)-\($0)" } ?? "bytes=\(rangeStart)-"
            request.setValue(header, forHTTPHeaderField: "Range")
        }
        if allowURLCredentials, !hasAuthorization, let user, !user.isEmpty {
            let encoded = Data("\(user):\(password ?? "")".utf8).base64EncodedString()
            request.setValue("Basic \(encoded)", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    static func redirect(_ response: HTTPURLResponse, proposed: URLRequest,
                         count: Int, origin: URL, headers: [String: String] = [:],
                         rangeStart: Int64? = nil, rangeEnd: Int64? = nil) throws -> URLRequest {
        guard (1...maxRedirects).contains(count), [301, 302, 303, 307, 308].contains(response.statusCode),
              let destination = proposed.url, permits(destination) else {
            throw NativeMusicAudioCacheFailure.miss
        }
        let sameOrigin: Bool = {
            func port(_ url: URL) -> Int? {
                if let p = url.port { return p }
                return url.scheme?.lowercased() == "https" ? 443 : url.scheme?.lowercased() == "http" ? 80 : nil
            }
            return origin.scheme?.lowercased() == destination.scheme?.lowercased()
                && origin.host?.lowercased() == destination.host?.lowercased()
                && port(origin) == port(destination)
        }()
        var forwarded = headers
        var target = destination
        if !sameOrigin {
            forwarded = forwarded.filter { key, _ in
                crossOriginAllowedHeaders.contains(key.trimmingCharacters(in: .whitespaces).lowercased())
            }
            if var components = URLComponents(url: destination, resolvingAgainstBaseURL: false) {
                components.user = nil
                components.password = nil
                guard let sanitized = components.url else { throw NativeMusicAudioCacheFailure.miss }
                target = sanitized
            }
        }
        return try request(.init(url: target, headers: forwarded, rangeStart: rangeStart, rangeEnd: rangeEnd),
                           allowURLCredentials: sameOrigin)
    }

    static func configuration() -> URLSessionConfiguration {
        let value = URLSessionConfiguration.ephemeral
        value.httpCookieStorage = nil; value.httpShouldSetCookies = false
        value.urlCredentialStorage = nil; value.urlCache = nil
        value.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        value.timeoutIntervalForRequest = transferIdle
        value.timeoutIntervalForResource = transferMaximum
        return value
    }

    static func contentInfo(_ response: NativeMusicAudioCacheHTTPResponse,
                            requestedStart: Int64?) throws -> NativeMusicAudioCacheHTTPContentInfo {
        guard [200, 206].contains(response.status), permits(response.url) else {
            throw NativeMusicAudioCacheFailure.miss
        }
        var headers: [String: String] = [:]
        for (key, value) in response.headers {
            headers[key.lowercased()] = value
        }
        guard headers["content-encoding"] == nil || headers["content-encoding"]?.lowercased() == "identity" else {
            throw NativeMusicAudioCacheFailure.miss
        }
        let rawType = headers["content-type"] ?? ""
        let type = rawType.split(separator: ";", maxSplits: 1).first.map {
            $0.trimmingCharacters(in: .whitespaces).lowercased()
        } ?? ""
        guard !rejectedContentTypes.contains(type) && !type.contains("mpegurl") else {
            throw NativeMusicAudioCacheFailure.miss
        }
        let mime = type.isEmpty ? "application/octet-stream" : type
        let acceptRanges = headers["accept-ranges"]?.trimmingCharacters(in: .whitespaces).lowercased()
        if response.status == 200 {
            let total: Int64?
            if let raw = headers["content-length"] {
                guard let count = positiveLength(raw) else { throw NativeMusicAudioCacheFailure.miss }
                total = count
            } else {
                total = nil
            }
            let rejected = acceptRanges == "none" || (requestedStart ?? 0) > 0
            return .init(start: 0, total: total, rangeRejected: rejected, mime: mime)
        }
        guard let range = headers["content-range"], range.lowercased().hasPrefix("bytes ") else {
            throw NativeMusicAudioCacheFailure.miss
        }
        let parts = range.dropFirst(6).split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, let total = positiveLength(String(parts[1])) else {
            throw NativeMusicAudioCacheFailure.miss
        }
        let bounds = parts[0].split(separator: "-", omittingEmptySubsequences: false)
        guard bounds.count == 2,
              let first = Int64(bounds[0].trimmingCharacters(in: .whitespaces)),
              let last = Int64(bounds[1].trimmingCharacters(in: .whitespaces)),
              first >= 0, last >= first, last < total else {
            throw NativeMusicAudioCacheFailure.miss
        }
        if let requestedStart, first != requestedStart {
            throw NativeMusicAudioCacheFailure.miss
        }
        return .init(start: first, total: total, rangeRejected: false, mime: mime)
    }

    private static func positiveLength(_ raw: String) -> Int64? {
        guard let count = Int64(raw.trimmingCharacters(in: .whitespaces)),
              count > 0, count <= maximumBytes else { return nil }
        return count
    }
}

struct URLSessionNativeMusicAudioCacheTransport: Sendable {
    func transfer(_ request: NativeMusicAudioCacheHTTPRequest,
                  into sink: NativeMusicAudioCacheSink) async throws {
        while true {
            try Task.checkCancellation()
            try sink.checkReceivingAuthorization()
            guard let segment = try sink.nextSegment() else {
                try sink.finishBodyIfComplete()
                return
            }
            let segmentRequest = NativeMusicAudioCacheHTTPRequest(
                url: request.url, headers: request.headers,
                rangeStart: segment.rangeStart, rangeEnd: segment.rangeEnd
            )
            let prepared = try NativeMusicAudioCacheHTTPPolicy.request(segmentRequest)
            let operation = NativeMusicAudioCacheHTTPTransfer(request: segmentRequest, sink: sink)
            sink.registerActiveSegmentCancel { operation.preempt() }
            do {
                try await withTaskCancellationHandler {
                    try Task.checkCancellation()
                    try sink.checkReceivingAuthorization()
                    try await operation.run(prepared)
                } onCancel: { operation.cancel() }
                sink.registerActiveSegmentCancel(nil)
            } catch NativeMusicAudioCacheSegmentControl.preempted {
                sink.registerActiveSegmentCancel(nil)
                continue
            } catch {
                sink.registerActiveSegmentCancel(nil)
                throw error
            }
        }
    }
}

private final class NativeMusicAudioCacheHTTPTransfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let request: NativeMusicAudioCacheHTTPRequest
    private let sink: NativeMusicAudioCacheSink
    private var session: URLSession?
    private var continuation: CheckedContinuation<Void, Error>?
    private var finished = false
    private var finishError: Error?
    private var receivedResponse = false
    private var redirects = 0
    private var responseTask: Task<Void, Never>?
    private var startOffset: Int64 = 0
    private var writeCursor: Int64 = 0
    private var stopAt: Int64?

    private func applyPlacement(_ placement: (start: Int64, stopAt: Int64?)) -> Bool {
        lock.lock()
        startOffset = placement.start
        writeCursor = placement.start
        stopAt = placement.stopAt
        let alreadyFinished = finished
        lock.unlock()
        return alreadyFinished
    }

    init(request: NativeMusicAudioCacheHTTPRequest, sink: NativeMusicAudioCacheSink) {
        self.request = request; self.sink = sink
    }

    func run(_ request: URLRequest) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            lock.lock()
            guard !finished else {
                let finishError = self.finishError
                lock.unlock()
                if let finishError { continuation.resume(throwing: finishError) }
                else { continuation.resume() }
                return
            }
            self.continuation = continuation
            let configuration = NativeMusicAudioCacheHTTPPolicy.configuration()
            let queue = OperationQueue()
            queue.maxConcurrentOperationCount = 1
            let session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
            self.session = session
            let task = session.dataTask(with: request)
            lock.unlock()
            task.resume()
        }
    }

    func cancel() { finish(NativeMusicAudioCacheFailure.miss, cancelSink: true) }
    func preempt() { finish(NativeMusicAudioCacheSegmentControl.preempted, cancelSink: false) }

    private func finish(_ error: Error?, cancelSink: Bool) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        finishError = error
        let continuation = self.continuation, session = self.session, responseTask = self.responseTask
        self.continuation = nil; self.session = nil; self.responseTask = nil
        lock.unlock()
        responseTask?.cancel()
        session?.invalidateAndCancel()
        if let error {
            if cancelSink { sink.cancel() }
            continuation?.resume(throwing: error)
        } else { continuation?.resume() }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        lock.lock()
        guard !finished, !receivedResponse, let response = response as? HTTPURLResponse,
              let url = response.url else {
            lock.unlock(); completionHandler(.cancel); cancel(); return
        }
        if self.request.rangeStart != nil, ![200, 206].contains(response.statusCode) {
            // Upstream rejected the preempted range request (416 / 403 / other);
            // resume the sequential capture instead of failing the whole sink.
            lock.unlock()
            completionHandler(.cancel)
            if sink.rejectRange() {
                finish(NativeMusicAudioCacheSegmentControl.preempted, cancelSink: false)
            } else {
                finish(NativeMusicAudioCacheFailure.miss, cancelSink: true)
            }
            return
        }
        receivedResponse = true
        var headers: [String: String] = [:]
        for (key, value) in response.allHeaderFields {
            if let key = key as? String, let value = value as? String {
                headers[key] = value
            }
        }
        let metadata = NativeMusicAudioCacheHTTPResponse(url: url, status: response.statusCode, headers: headers)
        let requestedStart = self.request.rangeStart
        responseTask = Task { [sink] in
            do {
                let placement = try await sink.acceptSegment(metadata, requestedStart: requestedStart)
                try Task.checkCancellation()
                let alreadyFinished = self.applyPlacement(placement)
                if alreadyFinished {
                    completionHandler(.cancel)
                    return
                }
                completionHandler(.allow)
            } catch {
                completionHandler(.cancel)
                // A preempted range read is only an optimisation over the initial
                // sequential transfer: when upstream refuses it, keep the capture
                // and continue with full sequential reads.
                if requestedStart != nil, sink.rejectRange() {
                    self.finish(NativeMusicAudioCacheSegmentControl.preempted, cancelSink: false)
                } else {
                    self.finish(error, cancelSink: true)
                }
            }
        }
        lock.unlock()
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        if finished { lock.unlock(); return }
        let cursor = writeCursor
        let limit = stopAt
        let slice: Data
        if let limit, cursor + Int64(data.count) > limit {
            let keep = max(0, Int(limit - cursor))
            slice = data.prefix(keep)
        } else {
            slice = data
        }
        writeCursor = cursor + Int64(slice.count)
        let reachedLimit = limit.map { writeCursor >= $0 } ?? false
        lock.unlock()
        do {
            let segmentDone = try sink.writeSegment(slice, at: cursor)
            if segmentDone || reachedLimit {
                finish(nil, cancelSink: false)
            }
        } catch {
            finish(error, cancelSink: true)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let alreadyFinished = finished
        let start = startOffset
        let finalCursor = writeCursor
        lock.unlock()
        if alreadyFinished { return }
        guard error == nil else { finish(error, cancelSink: true); return }
        do {
            try sink.finishSegment(start: start, writtenEnd: finalCursor, wasFullRange: request.rangeStart == nil && request.rangeEnd == nil)
            finish(nil, cancelSink: false)
        } catch {
            finish(error, cancelSink: true)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        lock.lock()
        redirects += 1
        let count = redirects
        let allowed = !finished && !receivedResponse && count <= NativeMusicAudioCacheHTTPPolicy.maxRedirects
        lock.unlock()
        guard allowed else { completionHandler(nil); cancel(); return }
        do {
            completionHandler(try NativeMusicAudioCacheHTTPPolicy.redirect(
                response, proposed: request, count: count, origin: self.request.url, headers: self.request.headers,
                rangeStart: self.request.rangeStart, rangeEnd: self.request.rangeEnd
            ))
        } catch { completionHandler(nil); finish(error, cancelSink: true) }
    }
}
