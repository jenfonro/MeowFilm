#if os(iOS) || os(macOS)
import Foundation
import MeowAudio
import MeowContracts

/// Adapts local files, in-process growing byte sources, and rewritten HLS playlists to FFmpeg.
/// Remote HTTP audio uses `PlaybackHTTPStreamInput` directly.
final class PlaybackAudioInput: AudioByteInput, @unchecked Sendable {
    private static let pullBufferCapacity = 256 * 1024
    private static let pullChunkSize = 64 * 1024

    let formatHint: String?
    let loopbackRoot: String?
    private(set) var primaryURL: String?
    private let source: (any PlaybackByteSource)?
    private let playlist: Data?
    private let route: HLSLoopbackRoute?
    private let lock = NSLock()
    private let signal = DispatchSemaphore(value: 0)
    private var file: FileHandle?
    private var cancelled = false
    private var closed = false
    private var position: Int64 = 0
    private var length: Int64?

    // Single bounded pull buffer for `PlaybackByteSource` (no per-chunk Task dictionary).
    private final class PullWindow: Sendable {
        let offset: Int64
        init(offset: Int64) { self.offset = offset }
    }
    private var window: PullWindow?
    private var pullTask: Task<Void, Never>?
    private var pullOffset: Int64 = 0
    private var pullBuffer = Data()
    private var pullFailure: Error?
    private var pullEOF = false
    private var spaceWaiter: CheckedContinuation<Void, Never>?

    init(file url: URL) throws {
        do {
            let handle = try FileHandle(forReadingFrom: url)
            let total = Int64(try handle.seekToEnd())
            try handle.seek(toOffset: 0)
            self.file = handle
            self.length = total
        } catch { throw PlaybackNetworkError.transportFailed }
        source = nil; playlist = nil; route = nil
        formatHint = nil; loopbackRoot = nil
    }

    init(source: any PlaybackByteSource) {
        self.source = source
        file = nil; playlist = nil; route = nil
        formatHint = nil; loopbackRoot = nil
    }

    init(playlist: Data, route: HLSLoopbackRoute, url: URL) {
        self.playlist = playlist; self.route = route
        length = Int64(playlist.count)
        file = nil; source = nil
        formatHint = "hls"
        loopbackRoot = url.deletingLastPathComponent().absoluteString
        primaryURL = url.absoluteString
    }

    var isReadCancelled: Bool {
        lock.withLock { cancelled || closed }
    }

    func read(maximumBytes: Int) throws -> Data {
        try check()
        let count = min(maximumBytes, Self.pullChunkSize)
        if let playlist {
            return try lock.withLock {
                try checkLocked()
                let start = min(playlist.count, Int(position))
                let data = playlist.subdata(in: start..<min(playlist.count, start + count))
                position += Int64(data.count)
                return data
            }
        }
        if let source {
            let total = try ensureSourceLength(source)
            let offset = try lock.withLock {
                try checkLocked()
                return position
            }
            if offset >= total { return Data() }
            let requestCount = Int(min(Int64(count), total - offset))
            if let fast = try source.readAvailable(offset: offset, count: requestCount), !fast.isEmpty {
                guard fast.count <= count, Int64(fast.count) <= total - offset else {
                    throw PlaybackNetworkError.invalidResponse
                }
                let retired = try lock.withLock {
                    try checkLocked()
                    guard position == offset else { throw CancellationError() }
                    position = offset + Int64(fast.count)
                    return retireOutsideWindowLocked(position)
                }
                retired.0?.cancel()
                retired.1?.resume()
                return fast
            }
            return try readFromPullBuffer(source: source, offset: offset, count: requestCount, total: total)
        }
        return try lock.withLock {
            try checkLocked()
            guard let file else { throw PlaybackNetworkError.invalidResponse }
            let offset = position
            let data: Data
            do { data = try file.read(upToCount: count) ?? Data() }
            catch { throw PlaybackNetworkError.transportFailed }
            guard data.count <= count, length == nil || Int64(data.count) <= length! - offset else {
                throw PlaybackNetworkError.invalidResponse
            }
            position = offset + Int64(data.count)
            return data
        }
    }

    func seek(_ request: AudioByteSeek) throws -> Int64 {
        try check()
        if let source {
            _ = try ensureSourceLength(source)
        }
        var retiring: Task<Void, Never>?
        var waiter: CheckedContinuation<Void, Never>?
        defer {
            retiring?.cancel()
            waiter?.resume()
            if retiring != nil { signal.signal() }
        }
        return try lock.withLock {
            try checkLocked()
            switch request {
            case .size:
                guard let length else { throw AudioCoreError.seekFailed }
                return length
            case .offset(let offset, let origin):
                let start: Int64
                switch origin {
                case .start: start = 0
                case .current: start = position
                case .end:
                    guard let length else { throw AudioCoreError.seekFailed }
                    start = length
                }
                let (target, overflow) = start.addingReportingOverflow(offset)
                guard !overflow, target >= 0, length == nil || target <= length! else {
                    throw AudioCoreError.seekFailed
                }
                if let file {
                    do { try file.seek(toOffset: UInt64(target)) }
                    catch { throw AudioCoreError.seekFailed }
                }
                if source != nil { (retiring, waiter) = retireOutsideWindowLocked(target) }
                position = target
                return target
            }
        }
    }

    private func retireOutsideWindowLocked(_ target: Int64) -> (Task<Void, Never>?, CheckedContinuation<Void, Never>?) {
        if target >= pullOffset && target < pullOffset + Int64(pullBuffer.count) { return (nil, nil) }
        let retired = (pullTask, spaceWaiter)
        window = nil
        pullTask = nil
        spaceWaiter = nil
        pullBuffer.removeAll(keepingCapacity: true)
        pullOffset = target
        pullEOF = false
        pullFailure = nil
        return retired
    }

    func cancelReads() {
        let (retiring, waiter) = lock.withLock { () -> (Task<Void, Never>?, CheckedContinuation<Void, Never>?) in
            cancelled = true
            window = nil
            let task = pullTask
            pullTask = nil
            let w = spaceWaiter
            spaceWaiter = nil
            return (task, w)
        }
        retiring?.cancel()
        waiter?.resume()
        signal.signal()
    }

    func resumeReads() {
        lock.withLock {
            if !closed {
                cancelled = false
                pullFailure = nil
                pullEOF = false
            }
        }
    }

    func close() async throws {
        let (retiring, waiter, handle) = lock.withLock { () -> (Task<Void, Never>?, CheckedContinuation<Void, Never>?, FileHandle?) in
            closed = true
            cancelled = true
            window = nil
            let task = pullTask
            pullTask = nil
            let w = spaceWaiter
            spaceWaiter = nil
            pullBuffer.removeAll(keepingCapacity: false)
            let retiringFile = file
            file = nil
            return (task, w, retiringFile)
        }
        retiring?.cancel()
        waiter?.resume()
        signal.signal()
        source?.retire()
        route?.invalidate()
        await retiring?.value
        await route?.close()
        do { try handle?.close() } catch { throw PlaybackNetworkError.transportFailed }
    }

    private func ensureSourceLength(_ source: any PlaybackByteSource) throws -> Int64 {
        if let known = lock.withLock({ length }) {
            return known
        }
        let info: PlaybackByteInformation = try {
            var result: Result<PlaybackByteInformation, Error>?
            let sem = DispatchSemaphore(value: 0)
            let task = Task {
                do { result = .success(try await source.information()) }
                catch { result = .failure(error) }
                sem.signal()
            }
            while true {
                if isReadCancelled {
                    task.cancel()
                    throw CancellationError()
                }
                if sem.wait(timeout: .now() + .milliseconds(50)) == .success {
                    break
                }
            }
            return try result!.get()
        }()
        guard info.length > 0 else { throw PlaybackNetworkError.invalidResponse }
        lock.withLock { length = info.length }
        return info.length
    }

    private func readFromPullBuffer(
        source: any PlaybackByteSource,
        offset: Int64,
        count: Int,
        total: Int64
    ) throws -> Data {
        while true {
            var taskToCancel: Task<Void, Never>?
            var waiterToResume: CheckedContinuation<Void, Never>?
            let immediate: Data? = try lock.withLock {
                try checkLocked()
                guard position == offset else { throw CancellationError() }
                if let pullFailure {
                    self.pullFailure = nil
                    throw pullFailure
                }
                let bufferEnd = pullOffset + Int64(pullBuffer.count)
                if offset >= pullOffset && offset < bufferEnd {
                    let dropCount = Int(offset - pullOffset)
                    if dropCount > 0 {
                        pullBuffer.removeFirst(dropCount)
                        pullOffset = offset
                    }
                    let take = min(count, pullBuffer.count)
                    let out = pullBuffer.prefix(take)
                    pullBuffer.removeFirst(take)
                    pullOffset += Int64(take)
                    position = offset + Int64(take)
                    if pullBuffer.count < Self.pullBufferCapacity {
                        waiterToResume = spaceWaiter
                        spaceWaiter = nil
                    }
                    return Data(out)
                }
                if pullEOF && offset >= total {
                    return Data()
                }
                // Reposition pull worker if offset is outside current buffer window.
                if pullTask == nil || !pullBuffer.isEmpty || offset != pullOffset {
                    taskToCancel = pullTask
                    pullTask = nil
                    waiterToResume = spaceWaiter
                    spaceWaiter = nil
                    pullBuffer.removeAll(keepingCapacity: true)
                    pullOffset = offset
                    pullEOF = false
                    pullFailure = nil
                    let next = PullWindow(offset: offset)
                    window = next
                    pullTask = startPullTask(source: source, window: next, total: total)
                }
                return nil
            }
            taskToCancel?.cancel()
            waiterToResume?.resume()
            if let immediate {
                return immediate
            }
            signal.wait()
        }
    }

    private func startPullTask(
        source: any PlaybackByteSource,
        window: PullWindow,
        total: Int64
    ) -> Task<Void, Never> {
        Task { [weak self] in
            var cursor = window.offset
            while !Task.isCancelled {
                guard let self, !self.isReadCancelled else { return }
                guard let needsWait = self.lock.withLock({ self.window === window ? self.pullBuffer.count >= Self.pullBufferCapacity : nil }) else { return }
                if needsWait {
                    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                        let resumeNow = self.lock.withLock { () -> Bool in
                            if self.window !== window || self.cancelled || self.closed || self.pullBuffer.count < Self.pullBufferCapacity {
                                return true
                            }
                            self.spaceWaiter = continuation
                            return false
                        }
                        if resumeNow { continuation.resume() }
                    }
                    continue
                }
                if cursor >= total {
                    self.lock.withLock { if self.window === window { self.pullEOF = true } }
                    self.signal.signal()
                    return
                }
                let want = Int(min(Int64(Self.pullChunkSize), total - cursor))
                do {
                    let chunk = try await source.read(offset: cursor, count: want)
                    guard !Task.isCancelled else { return }
                    guard !chunk.isEmpty, chunk.count <= want, Int64(chunk.count) <= total - cursor else {
                        throw PlaybackNetworkError.invalidResponse
                    }
                    cursor += Int64(chunk.count)
                    self.lock.withLock {
                        guard self.window === window else { return }
                        self.pullBuffer.append(chunk)
                    }
                    self.signal.signal()
                } catch {
                    self.lock.withLock {
                        guard self.window === window else { return }
                        self.pullTask = nil
                        self.window = nil
                        if !(error is CancellationError) { self.pullFailure = error }
                    }
                    self.signal.signal()
                    return
                }
            }
        }
    }

    private func check() throws { if isReadCancelled { throw CancellationError() } }
    private func checkLocked() throws { if cancelled || closed { throw CancellationError() } }
}
#endif
