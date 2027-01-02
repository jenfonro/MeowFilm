import Foundation
import CryptoKit
import Darwin
import MeowStorage
import os

private final class InflightOperation<Value: Sendable> {
    var task: Task<Void, Never>?
    private var waiters: [UUID: CheckedContinuation<Value, Error>] = [:]
    private var finished = false

    func addWaiter(_ id: UUID, continuation: CheckedContinuation<Value, Error>) {
        if finished { continuation.resume(throwing: CancellationError()); return }
        waiters[id] = continuation
    }

    func finish(with result: Result<Value, Error>) {
        guard !finished else { return }
        finished = true
        let pending = Array(waiters.values)
        waiters.removeAll()
        for continuation in pending { continuation.resume(with: result) }
    }

    func cancelWaiter(_ id: UUID) -> Bool {
        guard let continuation = waiters.removeValue(forKey: id) else { return false }
        continuation.resume(throwing: CancellationError())
        if !finished && waiters.isEmpty { finished = true; task?.cancel(); return true }
        return false
    }
}

private enum InflightKey: Hashable { case refresh(String), standby(String) }

fileprivate struct RangeStreamSegmentHeader: Sendable {
    let actualStart: Int64
    let actualEnd: Int64
    let total: Int64
    let contentType: String
}

fileprivate final class RangeStreamTaskDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private static let highWaterMark = 256 * 1024
    private static let lowWaterMark = 128 * 1024
    private static let chunkSize = FilmVideoDiskCache.streamChunkSize

    private struct DiskWriter {
        let fd: Int32
        var fileOffset: Int64
        var totalWrittenForBlock: Int64
        var segmentWritten: Int64
        let expectedSegmentBytes: Int64
        let queue: DispatchQueue
        let onWritten: @Sendable (Int64) -> Void
    }

    private struct State {
        var task: URLSessionDataTask?
        var isSuspended = false
        var cancelled = false
        var networkCompleted = false
        var networkError: Error?

        var headerResult: Result<RangeStreamSegmentHeader, Error>?
        var headerWaiter: CheckedContinuation<RangeStreamSegmentHeader, Error>?

        var chunks: [Data] = []
        var headIndex = 0
        var headOffset = 0
        var bufferedBytes = 0

        var chunkWaiter: (maxBytes: Int, continuation: CheckedContinuation<Data?, Error>)?

        var diskWriter: DiskWriter?
        var writeScheduled = false
        var writeError: Error?
        var completionResult: Result<Int64, Error>?
        var completionWaiter: CheckedContinuation<Int64, Error>?
    }

    private let expectedStart: Int64
    private let targetEnd: Int64
    private let expectedTotal: Int64?
    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    init(expectedStart: Int64, targetEnd: Int64, expectedTotal: Int64?) {
        self.expectedStart = expectedStart
        self.targetEnd = targetEnd
        self.expectedTotal = expectedTotal
        super.init()
    }

    func start(on session: URLSession, request: URLRequest) {
        let task = session.dataTask(with: request)
        task.delegate = self
        let shouldCancelImmediately = state.withLockUnchecked { s -> Bool in
            if s.cancelled { return true }
            s.task = task
            return false
        }
        if shouldCancelImmediately {
            task.cancel()
        } else {
            task.resume()
        }
    }

    func waitForHeaders() async throws -> RangeStreamSegmentHeader {
        try Task.checkCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let immediate = state.withLockUnchecked { s -> Result<RangeStreamSegmentHeader, Error>? in
                    if let result = s.headerResult { return result }
                    if s.cancelled { return .failure(CancellationError()) }
                    s.headerWaiter = continuation
                    return nil
                }
                if let immediate {
                    continuation.resume(with: immediate)
                }
            }
        } onCancel: {
            self.cancel()
        }
    }

    func attachDiskWriter(
        fd: Int32,
        fileOffset: Int64,
        totalWrittenForBlock: Int64,
        expectedSegmentBytes: Int64,
        writeQueue: DispatchQueue,
        onWritten: @escaping @Sendable (Int64) -> Void
    ) {
        let actions = state.withLockUnchecked { s -> (runDrain: Bool, runBarrier: Bool) in
            guard !s.cancelled, s.writeError == nil else { return (false, false) }
            s.diskWriter = DiskWriter(
                fd: fd,
                fileOffset: fileOffset,
                totalWrittenForBlock: totalWrittenForBlock,
                segmentWritten: 0,
                expectedSegmentBytes: expectedSegmentBytes,
                queue: writeQueue,
                onWritten: onWritten
            )
            if s.networkCompleted {
                return (false, true)
            }
            if s.bufferedBytes > 0 && !s.writeScheduled {
                s.writeScheduled = true
                return (true, false)
            }
            return (false, false)
        }
        if actions.runDrain {
            writeQueue.async { [weak self] in
                self?.drainDiskWriteLoop()
            }
        }
        if actions.runBarrier {
            writeQueue.async { [weak self] in
                self?.finishDiskWriteBarrier()
            }
        }
    }

    func waitForDiskWriteCompletion() async throws -> Int64 {
        try Task.checkCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let immediate = state.withLockUnchecked { s -> Result<Int64, Error>? in
                    if let result = s.completionResult { return result }
                    if s.cancelled { return .failure(CancellationError()) }
                    s.completionWaiter = continuation
                    return nil
                }
                if let immediate {
                    continuation.resume(with: immediate)
                }
            }
        } onCancel: {
            self.cancel()
        }
    }

    func nextChunk(maxBytes: Int = 64 * 1024) async throws -> Data? {
        guard maxBytes > 0 else { return nil }
        try Task.checkCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let immediate = state.withLockUnchecked { s -> Result<Data?, Error>? in
                    if s.cancelled {
                        return .failure(CancellationError())
                    }
                    if let error = s.networkError {
                        return .failure(error)
                    }
                    if let chunk = Self.dequeueLocked(&s, maxBytes: maxBytes) {
                        if s.isSuspended && s.bufferedBytes <= Self.lowWaterMark, let task = s.task {
                            s.isSuspended = false
                            task.resume()
                        }
                        return .success(chunk)
                    }
                    if s.networkCompleted {
                        return .success(nil)
                    }
                    s.chunkWaiter = (maxBytes, continuation)
                    return nil
                }
                if let immediate {
                    continuation.resume(with: immediate)
                }
            }
        } onCancel: {
            self.cancel()
        }
    }

    func cancel() {
        let waiters = state.withLockUnchecked { s -> (
            headerWaiter: CheckedContinuation<RangeStreamSegmentHeader, Error>?,
            chunkWaiter: CheckedContinuation<Data?, Error>?,
            completionWaiter: CheckedContinuation<Int64, Error>?
        ) in
            guard !s.cancelled else { return (nil, nil, nil) }
            s.cancelled = true
            let wasSuspended = s.isSuspended
            s.isSuspended = false
            if let task = s.task {
                s.task = nil
                task.cancel()
                if wasSuspended {
                    task.resume()
                }
            }
            let hw = s.headerWaiter
            s.headerWaiter = nil
            if s.headerResult == nil {
                s.headerResult = .failure(CancellationError())
            }
            let cw = s.chunkWaiter?.continuation
            s.chunkWaiter = nil
            let compW = s.completionWaiter
            s.completionWaiter = nil
            if s.completionResult == nil {
                s.completionResult = .failure(CancellationError())
            }
            s.chunks.removeAll()
            s.headIndex = 0
            s.headOffset = 0
            s.bufferedBytes = 0
            return (hw, cw, compW)
        }
        waiters.headerWaiter?.resume(throwing: CancellationError())
        waiters.chunkWaiter?.resume(throwing: CancellationError())
        waiters.completionWaiter?.resume(throwing: CancellationError())
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        let parsed: Result<RangeStreamSegmentHeader, Error>
        if let http = response as? HTTPURLResponse {
            if [401, 403, 410].contains(http.statusCode) {
                parsed = .failure(FilmVideoDiskCache.UpstreamStatusError(statusCode: http.statusCode))
            } else if http.statusCode != 206 {
                parsed = .failure(FilmVideoDiskCache.CacheError.rangeUnsupported)
            } else if let contentRange = http.value(forHTTPHeaderField: "Content-Range"),
                      let parts = contentRange.split(separator: " ").last?.split(separator: "/"),
                      parts.count == 2,
                      let total = Int64(parts[1]), total > 0,
                      expectedTotal == nil || expectedTotal == total {
                let effectiveTargetEnd = min(targetEnd, total - 1)
                let interval = parts[0].split(separator: "-")
                if interval.count == 2,
                   let actualStart = Int64(interval[0]),
                   let actualEnd = Int64(interval[1]),
                   actualStart == expectedStart,
                   actualEnd >= expectedStart,
                   actualEnd <= effectiveTargetEnd {
                    let contentType = http.value(forHTTPHeaderField: "Content-Type") ?? ""
                    parsed = .success(RangeStreamSegmentHeader(
                        actualStart: actualStart,
                        actualEnd: actualEnd,
                        total: total,
                        contentType: contentType
                    ))
                } else {
                    parsed = .failure(FilmVideoDiskCache.CacheError.rangeUnsupported)
                }
            } else {
                parsed = .failure(FilmVideoDiskCache.CacheError.rangeUnsupported)
            }
        } else {
            parsed = .failure(FilmVideoDiskCache.CacheError.rangeUnsupported)
        }

        let action = state.withLockUnchecked { s -> (CheckedContinuation<RangeStreamSegmentHeader, Error>?, URLSession.ResponseDisposition) in
            if s.cancelled {
                return (nil, .cancel)
            }
            if s.headerResult == nil {
                s.headerResult = parsed
            }
            let hw = s.headerWaiter
            s.headerWaiter = nil
            switch parsed {
            case .success:
                return (hw, .allow)
            case .failure:
                return (hw, .cancel)
            }
        }
        completionHandler(action.1)
        action.0?.resume(with: parsed)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !data.isEmpty else { return }
        let action = state.withLockUnchecked { s -> (
            chunkDelivery: (CheckedContinuation<Data?, Error>, Data)?,
            scheduleDiskDrain: DispatchQueue?
        ) in
            guard !s.cancelled, s.writeError == nil else { return (nil, nil) }
            s.chunks.append(data)
            s.bufferedBytes += data.count

            var chunkDelivery: (CheckedContinuation<Data?, Error>, Data)?
            if s.diskWriter == nil, let waiter = s.chunkWaiter {
                if let chunk = Self.dequeueLocked(&s, maxBytes: waiter.maxBytes) {
                    s.chunkWaiter = nil
                    chunkDelivery = (waiter.continuation, chunk)
                }
            }

            if !s.isSuspended && s.bufferedBytes >= Self.highWaterMark {
                s.isSuspended = true
                dataTask.suspend()
            }

            var scheduleQueue: DispatchQueue?
            if let writer = s.diskWriter, !s.writeScheduled {
                s.writeScheduled = true
                scheduleQueue = writer.queue
            }
            return (chunkDelivery, scheduleQueue)
        }
        if let (continuation, chunk) = action.chunkDelivery {
            continuation.resume(returning: chunk)
        }
        if let queue = action.scheduleDiskDrain {
            queue.async { [weak self] in
                self?.drainDiskWriteLoop()
            }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let action = state.withLockUnchecked { s -> (
            headerToResume: (CheckedContinuation<RangeStreamSegmentHeader, Error>, Result<RangeStreamSegmentHeader, Error>)?,
            chunkToResume: (CheckedContinuation<Data?, Error>, Result<Data?, Error>)?,
            diskBarrierQueue: DispatchQueue?
        ) in
            s.networkCompleted = true
            s.networkError = error
            s.isSuspended = false
            s.task = nil

            var headerToResume: (CheckedContinuation<RangeStreamSegmentHeader, Error>, Result<RangeStreamSegmentHeader, Error>)?
            if s.headerResult == nil {
                let err: Error = s.cancelled ? CancellationError() : (error ?? FilmVideoDiskCache.CacheError.rangeUnsupported)
                s.headerResult = .failure(err)
                if let hw = s.headerWaiter {
                    s.headerWaiter = nil
                    headerToResume = (hw, .failure(err))
                }
            }

            if let writer = s.diskWriter {
                return (headerToResume, nil, writer.queue)
            }

            var chunkToResume: (CheckedContinuation<Data?, Error>, Result<Data?, Error>)?
            if let cw = s.chunkWaiter {
                s.chunkWaiter = nil
                if s.cancelled {
                    chunkToResume = (cw.continuation, .failure(CancellationError()))
                } else if let error {
                    chunkToResume = (cw.continuation, .failure(error))
                } else if let chunk = Self.dequeueLocked(&s, maxBytes: cw.maxBytes) {
                    chunkToResume = (cw.continuation, .success(chunk))
                } else {
                    chunkToResume = (cw.continuation, .success(nil))
                }
            }
            return (headerToResume, chunkToResume, nil)
        }
        if let (hw, result) = action.headerToResume {
            hw.resume(with: result)
        }
        if let (cw, result) = action.chunkToResume {
            cw.resume(with: result)
        }
        if let queue = action.diskBarrierQueue {
            queue.async { [weak self] in
                self?.finishDiskWriteBarrier()
            }
        }
    }

    private func drainDiskWriteLoop() {
        while true {
            let step = state.withLockUnchecked { s -> (
                chunk: Data,
                fd: Int32,
                fileOffset: Int64,
                expectedSegmentBytes: Int64,
                segmentWritten: Int64,
                totalWrittenForBlock: Int64,
                onWritten: @Sendable (Int64) -> Void
            )? in
                guard !s.cancelled, s.writeError == nil, let writer = s.diskWriter else {
                    s.writeScheduled = false
                    return nil
                }
                guard let chunk = Self.dequeueLocked(&s, maxBytes: Self.chunkSize) else {
                    s.writeScheduled = false
                    return nil
                }
                if s.isSuspended && s.bufferedBytes <= Self.lowWaterMark, let task = s.task {
                    s.isSuspended = false
                    task.resume()
                }
                return (
                    chunk,
                    writer.fd,
                    writer.fileOffset,
                    writer.expectedSegmentBytes,
                    writer.segmentWritten,
                    writer.totalWrittenForBlock,
                    writer.onWritten
                )
            }
            guard let step else { return }

            let nextSegmentWritten = step.segmentWritten + Int64(step.chunk.count)
            if nextSegmentWritten > step.expectedSegmentBytes {
                failDiskWrite(FilmVideoDiskCache.CacheError.rangeUnsupported)
                return
            }

            do {
                try Self.pwriteAll(fd: step.fd, data: step.chunk, offset: step.fileOffset)
            } catch {
                failDiskWrite(error)
                return
            }

            let newTotalWritten = step.totalWrittenForBlock + Int64(step.chunk.count)
            let stillActive = state.withLockUnchecked { s -> Bool in
                guard !s.cancelled, s.writeError == nil, s.diskWriter != nil else { return false }
                s.diskWriter!.fileOffset += Int64(step.chunk.count)
                s.diskWriter!.segmentWritten = nextSegmentWritten
                s.diskWriter!.totalWrittenForBlock = newTotalWritten
                return true
            }
            guard stillActive else { return }
            step.onWritten(newTotalWritten)
        }
    }

    private func finishDiskWriteBarrier() {
        drainDiskWriteLoop()

        let completion = state.withLockUnchecked { s -> (CheckedContinuation<Int64, Error>, Result<Int64, Error>)? in
            let finalResult: Result<Int64, Error>
            if let existing = s.completionResult {
                finalResult = existing
            } else if let writeErr = s.writeError {
                finalResult = .failure(writeErr)
            } else if s.cancelled {
                finalResult = .failure(CancellationError())
            } else if let netErr = s.networkError {
                finalResult = .failure(netErr)
            } else if let writer = s.diskWriter {
                if writer.segmentWritten == writer.expectedSegmentBytes {
                    finalResult = .success(writer.segmentWritten)
                } else {
                    finalResult = .failure(FilmVideoDiskCache.CacheError.rangeUnsupported)
                }
            } else {
                finalResult = .failure(FilmVideoDiskCache.CacheError.rangeUnsupported)
            }
            s.completionResult = finalResult
            s.diskWriter = nil
            s.chunks.removeAll()
            s.headIndex = 0
            s.headOffset = 0
            s.bufferedBytes = 0
            guard let waiter = s.completionWaiter else { return nil }
            s.completionWaiter = nil
            return (waiter, finalResult)
        }
        if let (waiter, result) = completion {
            waiter.resume(with: result)
        }
    }

    private func failDiskWrite(_ error: Error) {
        let action = state.withLockUnchecked { s -> (
            firstError: Error,
            headerWaiter: CheckedContinuation<RangeStreamSegmentHeader, Error>?,
            completionWaiter: CheckedContinuation<Int64, Error>?
        ) in
            if s.writeError == nil {
                s.writeError = error
            }
            let firstError = s.writeError ?? error
            s.writeScheduled = false
            s.chunks.removeAll()
            s.headIndex = 0
            s.headOffset = 0
            s.bufferedBytes = 0
            if !s.cancelled {
                s.cancelled = true
                let wasSuspended = s.isSuspended
                s.isSuspended = false
                if let task = s.task {
                    s.task = nil
                    task.cancel()
                    if wasSuspended {
                        task.resume()
                    }
                }
            }
            let hw = s.headerWaiter
            s.headerWaiter = nil
            if s.headerResult == nil {
                s.headerResult = .failure(firstError)
            }
            let compW = s.completionWaiter
            s.completionWaiter = nil
            if s.completionResult == nil {
                s.completionResult = .failure(firstError)
            }
            return (firstError, hw, compW)
        }
        action.headerWaiter?.resume(throwing: action.firstError)
        action.completionWaiter?.resume(throwing: action.firstError)
    }

    private static func dequeueLocked(_ s: inout State, maxBytes: Int) -> Data? {
        guard s.bufferedBytes > 0, maxBytes > 0 else { return nil }
        var out = Data()
        var remaining = min(maxBytes, s.bufferedBytes)
        while remaining > 0, s.headIndex < s.chunks.count {
            let current = s.chunks[s.headIndex]
            let available = current.count - s.headOffset
            if available <= 0 {
                s.headIndex += 1
                s.headOffset = 0
                continue
            }
            let take = min(remaining, available)
            if out.isEmpty && s.headOffset == 0 && take == current.count {
                out = current
            } else {
                if out.isEmpty { out.reserveCapacity(min(maxBytes, s.bufferedBytes)) }
                let start = current.index(current.startIndex, offsetBy: s.headOffset)
                let end = current.index(start, offsetBy: take)
                out.append(current[start..<end])
            }
            s.headOffset += take
            s.bufferedBytes -= take
            remaining -= take
            if s.headOffset >= current.count {
                s.headIndex += 1
                s.headOffset = 0
            }
        }
        if s.headIndex >= s.chunks.count {
            s.chunks.removeAll(keepingCapacity: true)
            s.headIndex = 0
            s.headOffset = 0
        } else if s.headIndex >= 16 {
            s.chunks.removeFirst(s.headIndex)
            s.headIndex = 0
        }
        return out.isEmpty ? nil : out
    }

    private static func pwriteAll(fd: Int32, data: Data, offset: Int64) throws {
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            let count = raw.count
            while written < count {
                let n = Darwin.pwrite(fd, base.advanced(by: written), count - written, off_t(offset + Int64(written)))
                if n < 0 {
                    if errno == EINTR { continue }
                    throw FilmVideoDiskCache.fileError()
                }
                if n == 0 {
                    throw FilmVideoDiskCache.CacheError.incompleteBlock
                }
                written += n
            }
        }
    }
}

fileprivate final class ProgressiveBlockFlight: @unchecked Sendable {
    enum Phase {
        case starting
        case streaming(tempURL: URL, expectedLength: Int64)
        case committed(expectedLength: Int64)
        case failed(Error)
    }

    struct HeadersSnapshot: Sendable {
        let tempURL: URL?
        let expectedLength: Int64
        let isCommitted: Bool
    }

    private struct State {
        var phase: Phase = .starting
        var writtenBytes: Int64 = 0
        var leaseCount = 0
        var task: Task<Void, Never>?
        var cancelled = false
        var headersWaiters: [UUID: CheckedContinuation<HeadersSnapshot, Error>] = [:]
        var progressWaiters: [UUID: (minBytes: Int64, continuation: CheckedContinuation<Int64, Error>)] = [:]
        var completionWaiters: [UUID: CheckedContinuation<Void, Error>] = [:]
    }

    private let lock = OSAllocatedUnfairLock(uncheckedState: State())
    private let onAbandoned: @Sendable (ProgressiveBlockFlight) -> Void

    init(onAbandoned: @escaping @Sendable (ProgressiveBlockFlight) -> Void) {
        self.onAbandoned = onAbandoned
    }

    var writtenBytesSnapshot: Int64 {
        lock.withLockUnchecked { $0.writtenBytes }
    }

    func setTask(_ task: Task<Void, Never>) {
        let shouldCancel = lock.withLockUnchecked { s -> Bool in
            s.task = task
            return s.cancelled
        }
        if shouldCancel {
            task.cancel()
        }
    }

    func attachLease() {
        lock.withLockUnchecked { s in
            s.leaseCount += 1
        }
    }

    func tryAttachLease() -> Bool {
        lock.withLockUnchecked { s in
            guard !s.cancelled else { return false }
            if case .failed = s.phase { return false }
            s.leaseCount += 1
            return true
        }
    }

    func releaseLease() {
        let abandonedTask = lock.withLockUnchecked { s -> Task<Void, Never>? in
            guard s.leaseCount > 0 else { return nil }
            s.leaseCount -= 1
            guard s.leaseCount == 0 else { return nil }
            switch s.phase {
            case .starting, .streaming:
                s.cancelled = true
                return s.task
            case .committed, .failed:
                return nil
            }
        }
        if let abandonedTask {
            abandonedTask.cancel()
            onAbandoned(self)
        }
    }

    func markStreaming(tempURL: URL, expectedLength: Int64) {
        let waiters = lock.withLockUnchecked { s -> [CheckedContinuation<HeadersSnapshot, Error>] in
            guard case .starting = s.phase, !s.cancelled else { return [] }
            s.phase = .streaming(tempURL: tempURL, expectedLength: expectedLength)
            let pending = Array(s.headersWaiters.values)
            s.headersWaiters.removeAll()
            return pending
        }
        let snapshot = HeadersSnapshot(tempURL: tempURL, expectedLength: expectedLength, isCommitted: false)
        for waiter in waiters {
            waiter.resume(returning: snapshot)
        }
    }

    func advanceWritten(_ newWritten: Int64) {
        let ready = lock.withLockUnchecked { s -> (Int64, [CheckedContinuation<Int64, Error>]) in
            if newWritten > s.writtenBytes {
                s.writtenBytes = newWritten
            }
            let current = s.writtenBytes
            var woken: [CheckedContinuation<Int64, Error>] = []
            var remaining: [UUID: (minBytes: Int64, continuation: CheckedContinuation<Int64, Error>)] = [:]
            for (id, entry) in s.progressWaiters {
                if entry.minBytes <= current {
                    woken.append(entry.continuation)
                } else {
                    remaining[id] = entry
                }
            }
            s.progressWaiters = remaining
            return (current, woken)
        }
        for waiter in ready.1 {
            waiter.resume(returning: ready.0)
        }
    }

    func markCommitted(expectedLength: Int64) {
        let pending = lock.withLockUnchecked { s -> (
            finalWritten: Int64,
            headers: [CheckedContinuation<HeadersSnapshot, Error>],
            progress: [CheckedContinuation<Int64, Error>],
            completion: [CheckedContinuation<Void, Error>]
        ) in
            s.writtenBytes = max(s.writtenBytes, expectedLength)
            s.phase = .committed(expectedLength: expectedLength)
            let h = Array(s.headersWaiters.values); s.headersWaiters.removeAll()
            let p = s.progressWaiters.values.map(\.continuation); s.progressWaiters.removeAll()
            let c = Array(s.completionWaiters.values); s.completionWaiters.removeAll()
            return (s.writtenBytes, h, p, c)
        }
        let snapshot = HeadersSnapshot(tempURL: nil, expectedLength: expectedLength, isCommitted: true)
        for waiter in pending.headers { waiter.resume(returning: snapshot) }
        for waiter in pending.progress { waiter.resume(returning: pending.finalWritten) }
        for waiter in pending.completion { waiter.resume() }
    }

    func markFailed(_ error: Error) {
        let pending = lock.withLockUnchecked { s -> (
            headers: [CheckedContinuation<HeadersSnapshot, Error>],
            progress: [CheckedContinuation<Int64, Error>],
            completion: [CheckedContinuation<Void, Error>]
        ) in
            switch s.phase {
            case .committed, .failed:
                return ([], [], [])
            case .starting, .streaming:
                s.phase = .failed(error)
                let h = Array(s.headersWaiters.values); s.headersWaiters.removeAll()
                let p = s.progressWaiters.values.map(\.continuation); s.progressWaiters.removeAll()
                let c = Array(s.completionWaiters.values); s.completionWaiters.removeAll()
                return (h, p, c)
            }
        }
        for waiter in pending.headers { waiter.resume(throwing: error) }
        for waiter in pending.progress { waiter.resume(throwing: error) }
        for waiter in pending.completion { waiter.resume(throwing: error) }
    }

    func cancelAndFail(_ error: Error = CancellationError()) -> Task<Void, Never>? {
        let pending = lock.withLockUnchecked { s -> (
            task: Task<Void, Never>?,
            headers: [CheckedContinuation<HeadersSnapshot, Error>],
            progress: [CheckedContinuation<Int64, Error>],
            completion: [CheckedContinuation<Void, Error>]
        ) in
            s.cancelled = true
            switch s.phase {
            case .starting, .streaming:
                s.phase = .failed(error)
                let h = Array(s.headersWaiters.values); s.headersWaiters.removeAll()
                let p = s.progressWaiters.values.map(\.continuation); s.progressWaiters.removeAll()
                let c = Array(s.completionWaiters.values); s.completionWaiters.removeAll()
                return (s.task, h, p, c)
            case .committed, .failed:
                return (s.task, [], [], [])
            }
        }
        pending.task?.cancel()
        for waiter in pending.headers { waiter.resume(throwing: error) }
        for waiter in pending.progress { waiter.resume(throwing: error) }
        for waiter in pending.completion { waiter.resume(throwing: error) }
        return pending.task
    }

    func waitForHeaders() async throws -> HeadersSnapshot {
        try Task.checkCancellation()
        let waiterID = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let immediate = lock.withLockUnchecked { s -> Result<HeadersSnapshot, Error>? in
                    switch s.phase {
                    case .streaming(let tempURL, let expectedLength):
                        return .success(HeadersSnapshot(tempURL: tempURL, expectedLength: expectedLength, isCommitted: false))
                    case .committed(let expectedLength):
                        return .success(HeadersSnapshot(tempURL: nil, expectedLength: expectedLength, isCommitted: true))
                    case .failed(let error):
                        return .failure(error)
                    case .starting:
                        if s.cancelled { return .failure(CancellationError()) }
                        s.headersWaiters[waiterID] = continuation
                        return nil
                    }
                }
                if let immediate {
                    continuation.resume(with: immediate)
                }
            }
        } onCancel: {
            let waiter = self.lock.withLockUnchecked { $0.headersWaiters.removeValue(forKey: waiterID) }
            waiter?.resume(throwing: CancellationError())
        }
    }

    func waitForBytes(minBytes: Int64) async throws -> Int64 {
        try Task.checkCancellation()
        let waiterID = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let immediate = lock.withLockUnchecked { s -> Result<Int64, Error>? in
                    if s.writtenBytes >= minBytes {
                        return .success(s.writtenBytes)
                    }
                    switch s.phase {
                    case .committed(let expectedLength):
                        return .success(max(s.writtenBytes, expectedLength))
                    case .failed(let error):
                        return .failure(error)
                    case .starting, .streaming:
                        if s.cancelled { return .failure(CancellationError()) }
                        s.progressWaiters[waiterID] = (minBytes, continuation)
                        return nil
                    }
                }
                if let immediate {
                    continuation.resume(with: immediate)
                }
            }
        } onCancel: {
            let waiter = self.lock.withLockUnchecked { $0.progressWaiters.removeValue(forKey: waiterID)?.continuation }
            waiter?.resume(throwing: CancellationError())
        }
    }

    func waitForCompletion() async throws {
        try Task.checkCancellation()
        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let immediate = lock.withLockUnchecked { s -> Result<Void, Error>? in
                    switch s.phase {
                    case .committed:
                        return .success(())
                    case .failed(let error):
                        return .failure(error)
                    case .starting, .streaming:
                        if s.cancelled { return .failure(CancellationError()) }
                        s.completionWaiters[waiterID] = continuation
                        return nil
                    }
                }
                if let immediate {
                    continuation.resume(with: immediate)
                }
            }
        } onCancel: {
            let waiter = self.lock.withLockUnchecked { $0.completionWaiters.removeValue(forKey: waiterID) }
            waiter?.resume(throwing: CancellationError())
        }
    }
}

public struct FastStartAdmission: Sendable, Equatable {
    public let startBlock: Int
    public let completeToTail: Bool
    public let contiguousBytes: Int64
    public let isFullyCached: Bool

    public static let MiB: Int64 = 1_048_576
    public static let GiB: Int64 = 1_073_741_824

    public static func evaluate(totalBytes: Int64, blockSizeBytes: Int64, cachedBlocks: Set<Int>,
                                blockLengths: [Int: Int64] = [:],
                                headFileExists: Bool, tailFileExists: Bool,
                                historyPosition: Double?, historyDuration: Double?,
                                ended: Bool, allCachedFilesExist: Bool = true) -> FastStartAdmission? {
        guard totalBytes > 0, blockSizeBytes > 0, cachedBlocks.contains(0), headFileExists,
              let tail = Int(exactly: (totalBytes - 1) / blockSizeBytes),
              cachedBlocks.contains(tail), tailFileExists else { return nil }
        let start: Int
        if ended {
            start = 0
        } else if let pos = historyPosition, let dur = historyDuration,
                  pos.isFinite, dur.isFinite, pos > 0, dur > 0 {
            let ratio = min(1.0, max(0.0, pos / dur))
            let rawStartByte = floor(ratio * Double(totalBytes))
            let startByte = min(totalBytes - 1, max(0, Int64(rawStartByte)))
            start = min(tail, max(0, Int(startByte / blockSizeBytes)))
        } else {
            start = 0
        }
        var index = start
        var contiguousBytes: Int64 = 0
        while index <= tail && cachedBlocks.contains(index) {
            if let recorded = blockLengths[index], recorded > 0 {
                contiguousBytes += recorded
            } else {
                let blockStart = Int64(index) * blockSizeBytes
                contiguousBytes += min(blockSizeBytes, totalBytes - blockStart)
            }
            index += 1
        }
        let completeToTail = index > tail
        if completeToTail {
            return FastStartAdmission(startBlock: start, completeToTail: true, contiguousBytes: contiguousBytes, isFullyCached: allCachedFilesExist && cachedBlocks.count == tail + 1 && (0...tail).allSatisfy(cachedBlocks.contains))
        }
        let required: Int64
        if totalBytes <= 200 * MiB {
            required = max(4 * MiB, min(16 * MiB, Int64(floor(Double(totalBytes) * 0.15))))
        } else if totalBytes <= 2 * GiB {
            required = 24 * MiB
        } else if totalBytes <= 10 * GiB {
            required = 48 * MiB
        } else {
            required = 80 * MiB
        }
        guard contiguousBytes >= required else { return nil }
        return FastStartAdmission(startBlock: start, completeToTail: false, contiguousBytes: contiguousBytes, isFullyCached: allCachedFilesExist && cachedBlocks.count == tail + 1 && (0...tail).allSatisfy(cachedBlocks.contains))
    }
}

public struct FastStartCacheCandidate: Sendable, Equatable {
    public let entity: FilmVideoDiskCache.Entity
    public let binding: EpisodeCacheBinding
    public let admission: FastStartAdmission
}

public enum UpstreamMountResult: Sendable {
    case standby(URL, [String: String], String)
    case active(URL, [String: String], String)
    case expired
}

public struct EpisodeCacheBinding: Sendable, Equatable {
    public let targetID: String; public let episodeScope: String; public let entityID: String
    public let contentKind: String; public let season: Int; public let episode: Int; public let globalEpisode: Int
    public let candidateID: String; public let routeKey: String; public let qualityKey: String; public let panProvider: String
    public let sourceKey: String; public let sourceLabel: String; public let siteLabel: String; public let lineLabel: String
    public let filePath: String; public let fileName: String; public let displayURL: String; public let durationSec: Double; public let updatedAtMs: Int64
    public init(targetID: String, episodeScope: String, entityID: String, contentKind: String, season: Int = 0,
                episode: Int = 0, globalEpisode: Int = 0, candidateID: String, routeKey: String, qualityKey: String,
                panProvider: String, sourceKey: String, sourceLabel: String, siteLabel: String, lineLabel: String,
                filePath: String, fileName: String, displayURL: String, durationSec: Double, updatedAtMs: Int64 = 0) {
        self.targetID = targetID; self.episodeScope = episodeScope; self.entityID = entityID; self.contentKind = contentKind
        self.season = season; self.episode = episode; self.globalEpisode = globalEpisode; self.candidateID = candidateID
        self.routeKey = routeKey; self.qualityKey = qualityKey; self.panProvider = panProvider; self.sourceKey = sourceKey
        self.sourceLabel = sourceLabel; self.siteLabel = siteLabel; self.lineLabel = lineLabel; self.filePath = filePath
        self.fileName = fileName; self.displayURL = displayURL; self.durationSec = durationSec; self.updatedAtMs = updatedAtMs
    }
}

public struct ShortVideoPausedPosition: Sendable, Equatable {
    public let entityID: String?
    public let positionSec: Double
    public let durationSec: Double
    public init(entityID: String?, positionSec: Double, durationSec: Double) {
        self.entityID = entityID
        self.positionSec = positionSec
        self.durationSec = durationSec
    }
}

/// A process-owned, SQLite-indexed cache for range-addressable film files.
/// It is deliberately independent of the runtime and can outlive a runtime session.
public actor FilmVideoDiskCache {
    public static let smallBlockSize = 2 * 1024 * 1024
    public static let largeBlockSize = 8 * 1024 * 1024
    public static let largeBlockThresholdBytes: Int64 = 200 * 1024 * 1024
    public static func resolvedBlockSizeBytes(forTotalBytes totalBytes: Int64) -> Int {
        totalBytes > largeBlockThresholdBytes ? largeBlockSize : smallBlockSize
    }
    fileprivate static let streamChunkSize = 64 * 1024
    private static let progressiveAttachMaxAheadBytes: Int64 = 512 * 1024
    public static let shortVideoPrewarmBlocks = 7
    public struct Entity: Sendable, Equatable {
        public let id: String
        public let totalBytes: Int64
        public let blockSizeBytes: Int
        public let contentType: String
        public let headSHA256: String
        public let tailSHA256: String
        public init(
            id: String,
            totalBytes: Int64,
            blockSizeBytes: Int? = nil,
            contentType: String,
            headSHA256: String,
            tailSHA256: String
        ) {
            self.id = id
            self.totalBytes = totalBytes
            self.blockSizeBytes = blockSizeBytes ?? FilmVideoDiskCache.resolvedBlockSizeBytes(forTotalBytes: totalBytes)
            self.contentType = contentType
            self.headSHA256 = headSHA256
            self.tailSHA256 = tailSHA256
        }
    }
    public final class BlockStream: @unchecked Sendable {
        fileprivate enum Source {
            case cachedFile(fd: Int32, fileOffset: Int64, remaining: Int64)
            case progressive(fd: Int32, fileOffset: Int64, remaining: Int64, flight: ProgressiveBlockFlight)
            case passthrough(delegate: RangeStreamTaskDelegate, remaining: Int64)
        }

        private struct State {
            var source: Source?
            var closed = false
            var releasedOwner = false
        }

        private let lock: OSAllocatedUnfairLock<State>
        private weak var owner: FilmVideoDiskCache?
        private let readingBlockKey: BlockKey?
        private let passthroughID: UUID?
        private let entityID: String
        public let startOffset: Int64
        public let length: Int64

        fileprivate init(
            owner: FilmVideoDiskCache,
            entityID: String,
            startOffset: Int64,
            length: Int64,
            readingBlockKey: BlockKey? = nil,
            passthroughID: UUID? = nil,
            source: Source
        ) {
            self.owner = owner
            self.entityID = entityID
            self.startOffset = startOffset
            self.length = length
            self.readingBlockKey = readingBlockKey
            self.passthroughID = passthroughID
            self.lock = OSAllocatedUnfairLock(uncheckedState: State(source: source))
        }

        public func nextChunk(maxBytes: Int = 64 * 1024) async throws -> Data? {
            guard maxBytes > 0 else { return nil }
            try Task.checkCancellation()
            enum Step {
                case done
                case cached(fd: Int32, fileOffset: Int64, toRead: Int)
                case progressive(fd: Int32, fileOffset: Int64, remaining: Int64, flight: ProgressiveBlockFlight)
                case passthrough(delegate: RangeStreamTaskDelegate, toRead: Int)
            }
            let step: Step = lock.withLockUnchecked { s in
                guard !s.closed, let source = s.source else { return .done }
                switch source {
                case .cachedFile(let fd, let fileOffset, let remaining):
                    guard remaining > 0 else { return .done }
                    return .cached(fd: fd, fileOffset: fileOffset, toRead: Int(min(Int64(maxBytes), remaining)))
                case .progressive(let fd, let fileOffset, let remaining, let flight):
                    guard remaining > 0 else { return .done }
                    return .progressive(fd: fd, fileOffset: fileOffset, remaining: remaining, flight: flight)
                case .passthrough(let delegate, let remaining):
                    guard remaining > 0 else { return .done }
                    return .passthrough(delegate: delegate, toRead: Int(min(Int64(maxBytes), remaining)))
                }
            }
            switch step {
            case .done:
                return nil
            case .cached(let fd, let fileOffset, let toRead):
                do {
                    let data = try await FilmVideoDiskCache.preadChunk(fd: fd, offset: fileOffset, length: toRead)
                    lock.withLockUnchecked { s in
                        if case .cachedFile(let curFd, let curOff, let curRem) = s.source, !s.closed {
                            s.source = .cachedFile(fd: curFd, fileOffset: curOff + Int64(data.count), remaining: curRem - Int64(data.count))
                        }
                    }
                    return data
                } catch {
                    if let cacheError = error as? CacheError, case .incompleteBlock = cacheError {
                        owner?.invalidateMissingCoverage(entityID: entityID)
                    } else if (error as NSError).domain == NSPOSIXErrorDomain && (error as NSError).code == ENOENT {
                        owner?.invalidateMissingCoverage(entityID: entityID)
                    }
                    throw error
                }
            case .progressive(let fd, let fileOffset, let remaining, let flight):
                let availableEnd = try await flight.waitForBytes(minBytes: fileOffset + 1)
                try Task.checkCancellation()
                let isClosed = lock.withLockUnchecked { $0.closed }
                guard !isClosed else { throw CancellationError() }
                let availableBytes = availableEnd - fileOffset
                guard availableBytes > 0 else { throw CacheError.incompleteBlock }
                let toRead = Int(min(Int64(maxBytes), min(remaining, availableBytes)))
                let data = try await FilmVideoDiskCache.preadChunk(fd: fd, offset: fileOffset, length: toRead)
                lock.withLockUnchecked { s in
                    if case .progressive(let curFd, let curOff, let curRem, let curFlight) = s.source, !s.closed {
                        s.source = .progressive(fd: curFd, fileOffset: curOff + Int64(data.count), remaining: curRem - Int64(data.count), flight: curFlight)
                    }
                }
                return data
            case .passthrough(let delegate, let toRead):
                guard let data = try await delegate.nextChunk(maxBytes: toRead) else {
                    throw CacheError.incompleteBlock
                }
                lock.withLockUnchecked { s in
                    if case .passthrough(let curDelegate, let curRem) = s.source, !s.closed {
                        s.source = .passthrough(delegate: curDelegate, remaining: curRem - Int64(data.count))
                    }
                }
                return data
            }
        }

        private func closeResourcesSynchronously() -> (owner: FilmVideoDiskCache?, readingKey: BlockKey?, passthroughID: UUID?, shouldReleaseOwner: Bool) {
            let action = lock.withLockUnchecked { s -> (
                fdToClose: Int32?,
                flightToRelease: ProgressiveBlockFlight?,
                delegateToCancel: RangeStreamTaskDelegate?,
                shouldReleaseOwner: Bool
            ) in
                let src = s.source
                s.source = nil
                s.closed = true
                let releaseOwner = !s.releasedOwner
                s.releasedOwner = true
                switch src {
                case .cachedFile(let fd, _, _):
                    return (fd, nil, nil, releaseOwner)
                case .progressive(let fd, _, _, let flight):
                    return (fd, flight, nil, releaseOwner)
                case .passthrough(let delegate, _):
                    return (nil, nil, delegate, releaseOwner)
                case nil:
                    return (nil, nil, nil, releaseOwner)
                }
            }
            if let fd = action.fdToClose, fd >= 0 {
                _ = Darwin.close(fd)
            }
            action.delegateToCancel?.cancel()
            action.flightToRelease?.releaseLease()
            return (owner, readingBlockKey, passthroughID, action.shouldReleaseOwner)
        }

        public func close() async {
            let (owner, readingKey, passthroughID, shouldReleaseOwner) = closeResourcesSynchronously()
            guard shouldReleaseOwner, let owner else { return }
            await Task {
                await owner.releaseBlockStream(readingKey: readingKey, passthroughID: passthroughID)
            }.value
        }

        deinit {
            let (owner, readingKey, passthroughID, shouldReleaseOwner) = closeResourcesSynchronously()
            if shouldReleaseOwner, let owner {
                Task {
                    await owner.releaseBlockStream(readingKey: readingKey, passthroughID: passthroughID)
                }
            }
        }
    }
    public struct Statistics: Sendable, Equatable {
        public let limitBytes: Int64
        public let storedBytes: Int64
        public let entities: Int
        public let blocks: Int
    }
    public struct RefreshedDifferentEntity: Sendable, Equatable {
        public let entity: Entity
        public let url: URL
        public let headers: [String: String]
    }
    public struct UpstreamExpiredError: Error, Sendable {}
    public enum UpstreamRefreshOutcome: Sendable, Equatable {
        case refreshed(URL, [String: String]), expired, transientFailure
    }
    public typealias UpstreamRefreshHandler = @Sendable () async -> UpstreamRefreshOutcome
    private struct CoverageState: Sendable { var blocks: [String: Set<Int>] = [:]; var tails: [String: Int] = [:]; var totals: [String: Int64] = [:]; var blockSizes: [String: Int] = [:]; var enabled = false; var expired: Set<String> = []; var observer: (@Sendable (String) -> Void)? }
    nonisolated private let coverageByEntity = OSAllocatedUnfairLock(initialState: CoverageState())
    public struct UpstreamStatusError: Error, Sendable {
        public let statusCode: Int
        public init(statusCode: Int) { self.statusCode = statusCode }
    }

    public struct ShortVideoEvictionSnapshot: Sendable, Equatable {
        public let sessionID: String
        public let targetID: String
        public let currentEpisodeOrder: Int
        public let swipeDirection: Int
        public let entityEpisodeOrders: [String: Int]
        public let episodePausedPositions: [Int: ShortVideoPausedPosition]
        public init(
            sessionID: String,
            targetID: String,
            currentEpisodeOrder: Int,
            swipeDirection: Int,
            entityEpisodeOrders: [String: Int],
            episodePausedPositions: [Int: ShortVideoPausedPosition] = [:]
        ) {
            self.sessionID = sessionID
            self.targetID = targetID
            self.currentEpisodeOrder = currentEpisodeOrder
            self.swipeDirection = swipeDirection
            self.entityEpisodeOrders = entityEpisodeOrders
            self.episodePausedPositions = episodePausedPositions
        }
    }
    private var shortVideoContext: ShortVideoEvictionSnapshot?
    nonisolated private let shortVideoContextSnapshot = OSAllocatedUnfairLock<ShortVideoEvictionSnapshot?>(initialState: nil)
    private func setShortVideoContext(_ value: ShortVideoEvictionSnapshot?) {
        shortVideoContext = value
        shortVideoContextSnapshot.withLock { $0 = value }
    }
    private static func episodeOrder(globalEpisode: Int, season: Int, episode: Int, fallback: Int) -> Int {
        if globalEpisode > 0 { return globalEpisode }
        if season > 1 && episode > 0 { return (season - 1) * 10_000 + episode }
        if episode > 0 { return episode }
        return fallback > 0 ? fallback : 1
    }
    public func enterShortVideoSession(sessionID: String, targetID: String, currentEpisodeOrder: Int, swipeDirection: Int) async throws {
        if let existing = shortVideoContext, existing.sessionID == sessionID {
            let nextDirection = swipeDirection == 0 ? existing.swipeDirection : swipeDirection
            setShortVideoContext(ShortVideoEvictionSnapshot(
                sessionID: sessionID, targetID: targetID,
                currentEpisodeOrder: currentEpisodeOrder, swipeDirection: nextDirection,
                entityEpisodeOrders: existing.entityEpisodeOrders,
                episodePausedPositions: existing.episodePausedPositions
            ))
            return
        }
        let rows = try await database.read { db in try db.query("SELECT entity_id,season,episode,global_episode FROM film_video_episode_entities WHERE target_id=?", [.text(targetID)]) { (try $0.text(0), Int(try $0.int64(1)), Int(try $0.int64(2)), Int(try $0.int64(3))) } }
        var orders: [String: Int] = [:]
        for (id, season, episode, global) in rows { orders[id] = Self.episodeOrder(globalEpisode: global, season: season, episode: episode, fallback: currentEpisodeOrder) }
        if let existing = shortVideoContext, existing.sessionID == sessionID {
            for (id, order) in existing.entityEpisodeOrders { orders[id] = order }
            let nextDirection = swipeDirection == 0 ? existing.swipeDirection : swipeDirection
            setShortVideoContext(ShortVideoEvictionSnapshot(
                sessionID: sessionID, targetID: targetID,
                currentEpisodeOrder: currentEpisodeOrder, swipeDirection: nextDirection,
                entityEpisodeOrders: orders,
                episodePausedPositions: existing.episodePausedPositions
            ))
        } else {
            setShortVideoContext(ShortVideoEvictionSnapshot(
                sessionID: sessionID, targetID: targetID,
                currentEpisodeOrder: currentEpisodeOrder, swipeDirection: swipeDirection,
                entityEpisodeOrders: orders
            ))
        }
    }
    public func registerShortVideoEntity(
        sessionID: String, entityID: String, season: Int, episode: Int, globalEpisode: Int,
        fallbackEpisodeOrder: Int, swipeDirection: Int = 0, isCurrent: Bool,
        replacedEntityID: String? = nil
    ) {
        guard let context = shortVideoContext, context.sessionID == sessionID else { return }
        var orders = context.entityEpisodeOrders
        let resolvedOrder = Self.episodeOrder(globalEpisode: globalEpisode, season: season, episode: episode, fallback: fallbackEpisodeOrder)
        if isCurrent, let replacedEntityID, replacedEntityID != entityID, activeEntity?.id != replacedEntityID {
            orders.removeValue(forKey: replacedEntityID)
        }
        orders[entityID] = resolvedOrder
        let nextCurrentOrder = isCurrent ? resolvedOrder : context.currentEpisodeOrder
        let nextSwipeDirection = isCurrent ? (swipeDirection == 0 ? context.swipeDirection : swipeDirection) : context.swipeDirection
        setShortVideoContext(ShortVideoEvictionSnapshot(
            sessionID: context.sessionID, targetID: context.targetID,
            currentEpisodeOrder: nextCurrentOrder, swipeDirection: nextSwipeDirection,
            entityEpisodeOrders: orders,
            episodePausedPositions: context.episodePausedPositions
        ))
    }
    public func recordShortVideoPausedPosition(sessionID: UUID, episodeOrder: Int, entityID: String?, positionSec: Double, durationSec: Double) {
        let normalizedSessionID = sessionID.uuidString.lowercased()
        guard let context = shortVideoContext, context.sessionID.lowercased() == normalizedSessionID else { return }
        guard episodeOrder > 0, positionSec.isFinite, positionSec > 0.5,
              (!durationSec.isFinite || durationSec <= 0 || positionSec < durationSec - 1.5) else { return }
        var pausedPositions = context.episodePausedPositions
        pausedPositions[episodeOrder] = ShortVideoPausedPosition(
            entityID: entityID,
            positionSec: positionSec,
            durationSec: durationSec.isFinite && durationSec > 0 ? durationSec : 0
        )
        setShortVideoContext(ShortVideoEvictionSnapshot(
            sessionID: context.sessionID, targetID: context.targetID,
            currentEpisodeOrder: context.currentEpisodeOrder, swipeDirection: context.swipeDirection,
            entityEpisodeOrders: context.entityEpisodeOrders,
            episodePausedPositions: pausedPositions
        ))
    }
    public func clearShortVideoPausedPosition(sessionID: UUID, episodeOrder: Int) {
        let normalizedSessionID = sessionID.uuidString.lowercased()
        guard let context = shortVideoContext, context.sessionID.lowercased() == normalizedSessionID else { return }
        guard context.episodePausedPositions[episodeOrder] != nil else { return }
        var pausedPositions = context.episodePausedPositions
        pausedPositions.removeValue(forKey: episodeOrder)
        setShortVideoContext(ShortVideoEvictionSnapshot(
            sessionID: context.sessionID, targetID: context.targetID,
            currentEpisodeOrder: context.currentEpisodeOrder, swipeDirection: context.swipeDirection,
            entityEpisodeOrders: context.entityEpisodeOrders,
            episodePausedPositions: pausedPositions
        ))
    }
    public nonisolated func shortVideoPausedPosition(sessionID: UUID, episodeOrder: Int) -> ShortVideoPausedPosition? {
        let normalizedSessionID = sessionID.uuidString.lowercased()
        return shortVideoContextSnapshot.withLock { context in
            guard let context, context.sessionID.lowercased() == normalizedSessionID else { return nil }
            return context.episodePausedPositions[episodeOrder]
        }
    }
    private func removeShortVideoEntityReferences(entityID: String) {
        guard let context = shortVideoContext else { return }
        let hadOrder = context.entityEpisodeOrders[entityID] != nil
        let hadPaused = context.episodePausedPositions.values.contains { $0.entityID == entityID }
        guard hadOrder || hadPaused else { return }
        var orders = context.entityEpisodeOrders
        orders.removeValue(forKey: entityID)
        let pausedPositions = context.episodePausedPositions.filter { $0.value.entityID != entityID }
        setShortVideoContext(ShortVideoEvictionSnapshot(
            sessionID: context.sessionID, targetID: context.targetID,
            currentEpisodeOrder: context.currentEpisodeOrder, swipeDirection: context.swipeDirection,
            entityEpisodeOrders: orders,
            episodePausedPositions: pausedPositions
        ))
    }
    public func exitShortVideoSession(sessionID: String) { if shortVideoContext?.sessionID == sessionID { setShortVideoContext(nil) } }
    public nonisolated func shortVideoEvictionSnapshot() -> ShortVideoEvictionSnapshot? { shortVideoContextSnapshot.withLock { $0 } }

    fileprivate struct BlockKey: Hashable, Sendable { let entityID: String; let index: Int }
    private struct EvictionCandidate: Sendable {
        let key: BlockKey
        let filename: String
        let length: Int64
        let lastAccess: Int64
    }
    private static let fileQueue = DispatchQueue(label: "meowfilm.film.cache.files", qos: .userInitiated, attributes: .concurrent)
    private let database: SQLiteDatabase
    nonisolated private let directory: URL
    private let session: URLSession
    private let ownsSession: Bool
    private var limitBytes: Int64
    private var closed = false
    private var clearing = false
    private var activeReads = 0
    private var closeWaiters: [CheckedContinuation<Void, Never>] = []
    private var windowBounds: (entityID: String, first: Int, last: Int)?
    private var activeEntity: Entity?
    private var activePosition: Int64 = 0
    private var activeCenterBlock: Int?
    private var prefetchTask: Task<Void, Never>?
    private var prefetchTaskID: UUID?
    private var prefetchTaskIsWhole = false
    private var prefetchInFlight: Set<Int> = []
    private var warmedEntities: Set<String> = []
    private var warmingEntities: [String: Task<Void, Error>] = [:]
    private var readingBlocks: [BlockKey: Int] = [:]
    private var lastTouches: [BlockKey: ContinuousClock.Instant] = [:]
    private var cachedStoredBytes: Int64? = nil
    private var loadingStoredBytes: Task<Void, Error>?
    private var evicting = false
    private var evictionPending = false
    private var blockRemoval: (key: BlockKey, task: Task<Void, Error>)?
    private var inflightBlocks: [BlockKey: ProgressiveBlockFlight] = [:]
    private var activeBlockDownloadTasks: [UUID: (entityID: String, task: Task<Void, Never>)] = [:]
    private var activePassthroughDelegates: [UUID: (entityID: String, delegate: RangeStreamTaskDelegate)] = [:]
    private var inflightRefreshes: [String: InflightOperation<UpstreamRefreshOutcome>] = [:]
    private var inflightStandbyActivations: [String: InflightOperation<Bool>] = [:]
    private var refreshHandlers: [String: UpstreamRefreshHandler] = [:]
    private var refreshedDifferentEntities: [String: RefreshedDifferentEntity] = [:]
    private var onUpstreamSwapped: (@Sendable (Entity, URL, [String: String]) -> Void)?
    private enum BindingState {
        case pending
        case standbyDeferred
        case standby(URL, [String: String], String)
        case offlineComplete
        case active(URL, [String: String], String)
        case expired
    }
    private struct UpstreamBinding {
        let id: UUID
        var state: BindingState
        var completeToTail: Bool
        var waiters: [UUID: CheckedContinuation<UpstreamMountResult, Error>] = [:]
        var downloadTriggered = false
        var onDownloadTriggered: (@Sendable (String) -> Void)?
        var onStandbyActivationNeeded: (@Sendable (String) async -> Bool)?
    }
    private var upstreamBindings: [String: UpstreamBinding] = [:]

    public init(database: SQLiteDatabase, directory: URL, limitMb: Int = 1024, session: URLSession? = nil) throws {
        guard (0...1_048_576).contains(limitMb) else { throw CacheError.invalidLimit }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 120
        self.database = database; self.directory = directory
        self.session = session ?? URLSession(configuration: configuration)
        self.ownsSession = session == nil
        self.limitBytes = Int64(limitMb) * 1_048_576
        coverageByEntity.withLock { $0.enabled = limitMb > 0 }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var values = URLResourceValues(); values.isExcludedFromBackup = true
        var excludedDirectory = directory; try excludedDirectory.setResourceValues(values)
    }

    public nonisolated var isEnabledSnapshot: Bool { coverageByEntity.withLock { $0.enabled } }
    public nonisolated func hasBlock(entityID: String, index: Int) -> Bool { coverageByEntity.withLock { $0.blocks[entityID]?.contains(index) == true } }
    public nonisolated func blockSizeBytes(forEntityID entityID: String) -> Int? { coverageByEntity.withLock { $0.blockSizes[entityID] } }
    private nonisolated static func expectedBlockLength(totalBytes: Int64, blockSizeBytes: Int, blockIndex: Int) -> Int64 {
        let blockSize = Int64(blockSizeBytes)
        let start = Int64(blockIndex) * blockSize
        guard start >= 0, start < totalBytes else { return 0 }
        return min(blockSize, totalBytes - start)
    }
    private nonisolated static func expectedBlockLength(for entity: Entity, blockIndex: Int) -> Int64 {
        expectedBlockLength(totalBytes: entity.totalBytes, blockSizeBytes: entity.blockSizeBytes, blockIndex: blockIndex)
    }
    private nonisolated static func blockFileMatchesExpectedLength(_ file: URL, expectedLength: Int64) -> Bool {
        guard expectedLength > 0 else { return false }
        var info = stat()
        guard Darwin.lstat(file.path, &info) == 0 else { return false }
        return Int64(info.st_size) == expectedLength
    }
    private nonisolated func invalidateMissingCoverage(entityID: String) {
        let snapshot: (indices: Set<Int>, totalBytes: Int64?, blockSizeBytes: Int?) = coverageByEntity.withLock {
            ($0.blocks[entityID] ?? [], $0.totals[entityID], $0.blockSizes[entityID])
        }
        guard !snapshot.indices.isEmpty else { return }
        let missing = snapshot.indices.filter { index in
            let file = directory.appendingPathComponent("\(entityID)-\(index).block")
            if let totalBytes = snapshot.totalBytes, totalBytes > 0 {
                let blockSize = snapshot.blockSizeBytes ?? Self.resolvedBlockSizeBytes(forTotalBytes: totalBytes)
                return !Self.blockFileMatchesExpectedLength(
                    file,
                    expectedLength: Self.expectedBlockLength(totalBytes: totalBytes, blockSizeBytes: blockSize, blockIndex: index)
                )
            }
            return !FileManager.default.fileExists(atPath: file.path)
        }
        coverageByEntity.withLock { state in
            for index in missing { state.blocks[entityID]?.remove(index) }
            state.observer?(entityID)
        }
    }
    public nonisolated func isFullyCached(entityID: String) -> Bool {
        coverageByEntity.withLock { state in
            guard state.enabled,
                  let blocks = state.blocks[entityID],
                  let tail = state.tails[entityID],
                  let total = state.totals[entityID],
                  total > 0,
                  blocks.count == tail + 1 else { return false }
            return (0...tail).allSatisfy(blocks.contains)
        }
    }
    public nonisolated func isTailCached(entityID: String) -> Bool { coverageByEntity.withLock { state in guard let blocks = state.blocks[entityID], let tail = state.tails[entityID] else { return false }; return blocks.contains(tail) } }
    public nonisolated func isUpstreamExpired(entityID: String) -> Bool { coverageByEntity.withLock { $0.expired.contains(entityID) } }
    public nonisolated func setCoverageObserver(_ handler: (@Sendable (String) -> Void)?) { coverageByEntity.withLock { $0.observer = handler } }
    public nonisolated func contiguousBufferedTime(entityID: String, position: Double, duration: Double) -> Double? {
        guard duration.isFinite, duration > 0, position.isFinite, position >= 0 else { return nil }
        return coverageByEntity.withLock { state in
            guard let blocks = state.blocks[entityID], !blocks.isEmpty else { return nil }
            guard let totalBytes = state.totals[entityID], totalBytes > 0 else { return nil }
            let blockSize = state.blockSizes[entityID] ?? Self.resolvedBlockSizeBytes(forTotalBytes: totalBytes)
            let bytesPerSecond = Double(totalBytes) / duration
            let currentBlock = max(0, Int(position * bytesPerSecond / Double(blockSize)))
            guard blocks.contains(currentBlock) else { return nil }
            var last = currentBlock; while blocks.contains(last + 1) { last += 1 }
            let bufferedBytes = min(totalBytes, Int64(last + 1) * Int64(blockSize))
            let value = min(duration, Double(bufferedBytes) / bytesPerSecond)
            return value.isFinite ? value : duration
        }
    }
    public func setUpstreamRefreshHandler(for entity: Entity, handler: @escaping UpstreamRefreshHandler) { setUpstreamRefreshHandler(forEntityID: entity.id, handler: handler) }
    public func setUpstreamRefreshHandler(forEntityID entityID: String, handler: @escaping UpstreamRefreshHandler) { refreshHandlers[entityID] = handler }
    public func removeUpstreamRefreshHandler(entityID: String) { refreshHandlers.removeValue(forKey: entityID) }
    public func hasUpstreamRefreshHandler(entityID: String) -> Bool { refreshHandlers[entityID] != nil }
    public func consumeRefreshedDifferentEntity(forEntityID entityID: String) -> RefreshedDifferentEntity? {
        refreshedDifferentEntities.removeValue(forKey: entityID)
    }
    public func setOnUpstreamSwapped(_ handler: (@Sendable (Entity, URL, [String: String]) -> Void)?) { onUpstreamSwapped = handler }
    private func warmCoverage(_ entity: Entity) async throws {
        if warmedEntities.contains(entity.id) { return }
        guard !closed, !clearing else { throw CacheError.closed }
        if let pending = warmingEntities[entity.id] { return try await pending.value }
        let task = Task {
            defer { self.warmingEntities.removeValue(forKey: entity.id) }
            if let removal = self.blockRemoval, removal.key.entityID == entity.id { try await removal.task.value }
            let indices = try await self.database.read { db in
                try db.query("SELECT block_index FROM film_video_cache_blocks WHERE entity_id=?", [.text(entity.id)]) { try $0.integer(0) }
            }
            self.coverageByEntity.withLock {
                $0.blocks[entity.id] = Set(indices)
                $0.blockSizes[entity.id] = entity.blockSizeBytes
                $0.tails[entity.id] = Int((entity.totalBytes - 1) / Int64(entity.blockSizeBytes))
                $0.totals[entity.id] = entity.totalBytes
            }
            self.warmedEntities.insert(entity.id)
        }
        warmingEntities[entity.id] = task
        try await task.value
    }

    /// Fingerprint a byte-range resource using its length and the first/last 64 KiB.
    public func identify(_ url: URL, headers: [String: String] = [:]) async throws -> Entity {
        let head = try await Self.range(url, 0, 65_535, headers, session)
        guard let total = head.total, total > 0 else { throw CacheError.rangeUnsupported }
        let tailStart = max(0, total - 65_536)
        let tail = try await Self.range(url, tailStart, total - 1, headers, session)
        let headHash = SHA256.hash(data: head.data).map { String(format: "%02x", $0) }.joined()
        let tailHash = SHA256.hash(data: tail.data).map { String(format: "%02x", $0) }.joined()
        let fingerprint = "v1:\(total):\(headHash):\(tailHash)"
        let id = SHA256.hash(data: Data(fingerprint.utf8)).map { String(format: "%02x", $0) }.joined()
        let persistedBlockSize: Int? = try await database.read { db in
            try db.queryOne("SELECT block_size_bytes FROM film_video_cache_entities WHERE entity_id=?", [.text(id)]) {
                try $0.integer(0)
            }
        }
        let blockSizeBytes = persistedBlockSize ?? Self.resolvedBlockSizeBytes(forTotalBytes: total)
        let entity = Entity(id: id, totalBytes: total, blockSizeBytes: blockSizeBytes, contentType: head.type, headSHA256: headHash, tailSHA256: tailHash)
        coverageByEntity.withLock {
            $0.expired.remove(id)
            $0.blockSizes[id] = blockSizeBytes
        }
        return entity
    }

    /// Opens a streaming reader for the next block or passthrough segment starting at `offset`.
    /// Callers must invoke `await stream.close()` deterministically on every exit path.
    public func prepareBlockStream(
        _ entity: Entity,
        url: URL?,
        headers: [String: String] = [:],
        offset: Int64,
        maxLength: Int64
    ) async throws -> BlockStream {
        try Task.checkCancellation()
        guard !closed, !clearing else { throw CacheError.closed }
        guard offset >= 0, maxLength > 0, offset < entity.totalBytes else { throw CacheError.rangeUnsupported }
        let end = min(entity.totalBytes - 1, offset + maxLength - 1)
        activeReads += 1
        var transferredOwnership = false
        defer {
            if !transferredOwnership {
                finishRead()
            }
        }

        if limitBytes <= 0 {
            let (resolvedURL, resolvedHeaders) = try await upstreamForRead(entityID: entity.id, fallbackURL: url, fallbackHeaders: headers)
            guard !closed, !clearing else { throw CacheError.closed }
            let opened = try await openStreamSegmentWithRefresh(
                entity: entity,
                url: resolvedURL,
                headers: resolvedHeaders,
                cursor: offset,
                targetEnd: end
            )
            guard !closed, !clearing else {
                opened.delegate.cancel()
                throw CacheError.closed
            }
            let passthroughID = UUID()
            activePassthroughDelegates[passthroughID] = (entityID: entity.id, delegate: opened.delegate)
            let streamLength = opened.header.actualEnd - offset + 1
            transferredOwnership = true
            return BlockStream(
                owner: self,
                entityID: entity.id,
                startOffset: offset,
                length: streamLength,
                passthroughID: passthroughID,
                source: .passthrough(delegate: opened.delegate, remaining: streamLength)
            )
        }

        try await warmCoverage(entity)
        guard !closed, !clearing else { throw CacheError.closed }
        let blockSize = Int64(entity.blockSizeBytes)
        let index = Int(offset / blockSize)
        let blockStart = Int64(index) * blockSize
        let expectedLength = Self.expectedBlockLength(for: entity, blockIndex: index)
        let blockEnd = blockStart + expectedLength - 1
        let offsetInBlock = offset - blockStart
        let streamEnd = min(end, blockEnd)
        let streamLength = streamEnd - offset + 1
        let key = BlockKey(entityID: entity.id, index: index)
        let file = directory.appendingPathComponent("\(entity.id)-\(index).block")
        var repairedCorruptBlock = false

        while true {
            try Task.checkCancellation()
            guard !closed, !clearing else { throw CacheError.closed }
            if let removal = blockRemoval, removal.key == key {
                try await removal.task.value
                try Task.checkCancellation()
                guard !closed, !clearing else { throw CacheError.closed }
            }

            if hasBlock(entityID: entity.id, index: index) {
                readingBlocks[key, default: 0] += 1
                let openResult: Result<Int32, Error>
                do {
                    let fd = try await Self.openCachedBlockFile(file, expectedFileLength: expectedLength)
                    openResult = .success(fd)
                } catch {
                    openResult = .failure(error)
                }
                switch openResult {
                case .success(let fd):
                    do {
                        try await touch(key)
                    } catch {
                        _ = Darwin.close(fd)
                        let remaining = readingBlocks[key, default: 0] - 1
                        readingBlocks[key] = remaining <= 0 ? nil : remaining
                        throw error
                    }
                    transferredOwnership = true
                    return BlockStream(
                        owner: self,
                        entityID: entity.id,
                        startOffset: offset,
                        length: streamLength,
                        readingBlockKey: key,
                        source: .cachedFile(fd: fd, fileOffset: offsetInBlock, remaining: streamLength)
                    )
                case .failure(let error):
                    let remaining = readingBlocks[key, default: 0] - 1
                    readingBlocks[key] = remaining <= 0 ? nil : remaining
                    let isCorruptOrMissing: Bool = {
                        if let cacheError = error as? CacheError, case .incompleteBlock = cacheError { return true }
                        let nsError = error as NSError
                        return nsError.domain == NSPOSIXErrorDomain && nsError.code == ENOENT
                    }()
                    if isCorruptOrMissing && !repairedCorruptBlock {
                        repairedCorruptBlock = true
                        try await repairCorruptBlock(entityID: entity.id, index: index)
                        continue
                    }
                    if isCorruptOrMissing {
                        invalidateMissingCoverage(entityID: entity.id)
                    }
                    throw error
                }
            }

            let existingFlight = inflightBlocks[key]
            let canAttachExisting = existingFlight.map {
                $0.writtenBytesSnapshot + Self.progressiveAttachMaxAheadBytes >= offsetInBlock
            } ?? false
            if offsetInBlock > Self.progressiveAttachMaxAheadBytes && !canAttachExisting {
                let (resolvedURL, resolvedHeaders) = try await upstreamForRead(entityID: entity.id, fallbackURL: url, fallbackHeaders: headers)
                guard !closed, !clearing else { throw CacheError.closed }
                if hasBlock(entityID: entity.id, index: index) { continue }
                let opened = try await openStreamSegmentWithRefresh(
                    entity: entity,
                    url: resolvedURL,
                    headers: resolvedHeaders,
                    cursor: offset,
                    targetEnd: streamEnd
                )
                guard !closed, !clearing else {
                    opened.delegate.cancel()
                    throw CacheError.closed
                }
                let passthroughID = UUID()
                activePassthroughDelegates[passthroughID] = (entityID: entity.id, delegate: opened.delegate)
                let passthroughLen = opened.header.actualEnd - offset + 1
                transferredOwnership = true
                return BlockStream(
                    owner: self,
                    entityID: entity.id,
                    startOffset: offset,
                    length: passthroughLen,
                    passthroughID: passthroughID,
                    source: .passthrough(delegate: opened.delegate, remaining: passthroughLen)
                )
            }

            if isUpstreamExpired(entityID: entity.id) { throw UpstreamExpiredError() }
            let flight: ProgressiveBlockFlight
            if let existing = inflightBlocks[key], existing.tryAttachLease() {
                flight = existing
            } else {
                let (resolvedURL, resolvedHeaders) = try await upstreamForRead(entityID: entity.id, fallbackURL: url, fallbackHeaders: headers)
                guard !closed, !clearing else { throw CacheError.closed }
                if hasBlock(entityID: entity.id, index: index) { continue }
                if let existing = inflightBlocks[key], existing.tryAttachLease() {
                    flight = existing
                } else {
                    flight = startBlockFlight(entity: entity, url: resolvedURL, headers: resolvedHeaders, index: index)
                }
            }

            let snapshot: ProgressiveBlockFlight.HeadersSnapshot
            do {
                snapshot = try await flight.waitForHeaders()
            } catch {
                flight.releaseLease()
                throw error
            }
            if snapshot.isCommitted {
                flight.releaseLease()
                continue
            }
            guard let tempURL = snapshot.tempURL else {
                flight.releaseLease()
                continue
            }
            do {
                let fd = try await Self.openReadOnlyFile(tempURL)
                transferredOwnership = true
                return BlockStream(
                    owner: self,
                    entityID: entity.id,
                    startOffset: offset,
                    length: streamLength,
                    source: .progressive(fd: fd, fileOffset: offsetInBlock, remaining: streamLength, flight: flight)
                )
            } catch {
                let nsError = error as NSError
                if nsError.domain == NSPOSIXErrorDomain && nsError.code == ENOENT {
                    do {
                        try await flight.waitForCompletion()
                    } catch {
                        flight.releaseLease()
                        throw error
                    }
                    flight.releaseLease()
                    continue
                }
                flight.releaseLease()
                throw error
            }
        }
    }

    fileprivate func releaseBlockStream(readingKey: BlockKey?, passthroughID: UUID?) {
        if let readingKey {
            let remaining = readingBlocks[readingKey, default: 0] - 1
            readingBlocks[readingKey] = remaining <= 0 ? nil : remaining
        }
        if let passthroughID {
            activePassthroughDelegates.removeValue(forKey: passthroughID)
        }
        finishRead()
    }

    /// Associates a public route identity with the physical entity. A new entity replaces
    /// only that route mapping; blocks remain isolated by the fingerprinted entity id.
    public func bind(routeKey: String, to entity: Entity) async throws {
        guard !closed else { throw CacheError.closed }
        coverageByEntity.withLock { $0.expired.remove(entity.id) }
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        try await database.transaction { db in
            _ = try db.execute("INSERT INTO film_video_cache_entities(entity_id,total_bytes,block_size_bytes,head_sha256,tail_sha256,content_type,stored_bytes,created_at_ms,last_accessed_at_ms) VALUES(?,?,?,?,?,?,0,?,?) ON CONFLICT(entity_id) DO NOTHING", [.text(entity.id), .integer(entity.totalBytes), .integer(entity.blockSizeBytes), .text(entity.headSHA256), .text(entity.tailSHA256), .text(entity.contentType), .integer(now), .integer(now)])
            _ = try db.execute("INSERT INTO film_video_route_entities(route_key,entity_id,updated_at_ms) VALUES(?,?,?) ON CONFLICT(route_key) DO UPDATE SET entity_id=excluded.entity_id,updated_at_ms=excluded.updated_at_ms", [.text(routeKey), .text(entity.id), .integer(now)])
        }
    }

    public func openPending(entityID: String, completeToTail: Bool = false,
                            onDownloadTriggered: (@Sendable (String) -> Void)? = nil,
                            onStandbyActivationNeeded: (@Sendable (String) async -> Bool)? = nil) {
        coverageByEntity.withLock { $0.expired.remove(entityID) }
        upstreamBindings[entityID] = UpstreamBinding(
            id: UUID(),
            state: .pending,
            completeToTail: completeToTail,
            onDownloadTriggered: onDownloadTriggered,
            onStandbyActivationNeeded: onStandbyActivationNeeded
        )
    }

    public func hasPendingWaiters(entityID: String) -> Bool {
        guard let binding = upstreamBindings[entityID] else { return false }
        return !binding.waiters.isEmpty
    }

    public func installStandbyDeferred(entityID: String) {
        guard var binding = upstreamBindings[entityID] else { return }
        binding.state = .standbyDeferred
        upstreamBindings[entityID] = binding
    }

    public func installOfflineComplete(entityID: String) {
        guard var binding = upstreamBindings[entityID] else { return }
        binding.state = .offlineComplete
        let waiters = Array(binding.waiters.values); binding.waiters.removeAll()
        upstreamBindings[entityID] = binding
        for waiter in waiters { waiter.resume(returning: .expired) }
    }

    public func installStandbyUpstream(entityID: String, url: URL, headers: [String: String], displayURL: String) {
        resolveBinding(entityID: entityID, state: .standby(url, headers, displayURL), result: .standby(url, headers, displayURL))
        if upstreamBindings[entityID]?.completeToTail != true {
            prefetchSources[entityID] = (url, headers)
        }
    }

    public func activateUpstream(entityID: String, url: URL, headers: [String: String], displayURL: String) {
        resolveBinding(entityID: entityID, state: .active(url, headers, displayURL), result: .active(url, headers, displayURL))
        prefetchSources[entityID] = (url, headers)
    }

    public func swapUpstream(entityID: String, url: URL, headers: [String: String], displayURL: String = "") async {
        coverageByEntity.withLock { $0.expired.remove(entityID) }
        refreshedDifferentEntities.removeValue(forKey: entityID)
        if var binding = upstreamBindings[entityID] {
            binding.completeToTail = false
            upstreamBindings[entityID] = binding
        }
        activateUpstream(entityID: entityID, url: url, headers: headers, displayURL: displayURL)
        if let entity = activeEntity, entity.id == entityID {
            activeCenterBlock = nil
            try? await updatePlaybackWindow(for: entity, positionBytes: activePosition, completeToTail: false)
        }
    }

    public func failPendingUpstream(entityID: String, error: Error) {
        coverageByEntity.withLock { $0.expired.insert(entityID) }
        guard var binding = upstreamBindings[entityID] else { return }
        binding.state = .expired
        let waiters = Array(binding.waiters.values); binding.waiters.removeAll(); upstreamBindings[entityID] = binding
        for waiter in waiters { waiter.resume(throwing: error) }
    }

    public func cancelPendingWaiters(entityID: String) {
        guard var binding = upstreamBindings[entityID] else { return }
        let waiters = Array(binding.waiters.values); binding.waiters.removeAll(); upstreamBindings[entityID] = binding
        for waiter in waiters { waiter.resume(throwing: CancellationError()) }
    }

    public func clearPendingBinding(entityID: String) {
        cancelPendingWaiters(entityID: entityID)
        upstreamBindings.removeValue(forKey: entityID)
        if let standby = inflightStandbyActivations.removeValue(forKey: entityID) {
            standby.task?.cancel()
            standby.finish(with: .failure(CancellationError()))
        }
        coverageByEntity.withLock { $0.expired.remove(entityID) }
    }

    public func awaitUpstream(entityID: String) async throws -> UpstreamMountResult {
        try Task.checkCancellation()
        guard let binding = upstreamBindings[entityID] else { throw CacheError.closed }
        switch binding.state {
        case .standby(let url, let headers, let display): return .standby(url, headers, display)
        case .active(let url, let headers, let display): return .active(url, headers, display)
        case .expired, .offlineComplete, .standbyDeferred: return .expired
        case .pending: break
        }
        let waiterID = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if var current = self.upstreamBindings[entityID] {
                    switch current.state {
                    case .pending:
                        current.waiters[waiterID] = continuation
                        self.upstreamBindings[entityID] = current
                    case .standby(let url, let headers, let display):
                        continuation.resume(returning: .standby(url, headers, display))
                    case .active(let url, let headers, let display):
                        continuation.resume(returning: .active(url, headers, display))
                    case .expired, .offlineComplete, .standbyDeferred:
                        continuation.resume(returning: .expired)
                    }
                } else {
                    continuation.resume(throwing: CacheError.closed)
                }
            }
        } onCancel: { Task { await self.cancelPendingWaiter(entityID: entityID, id: waiterID) } }
    }

    private func cancelPendingWaiter(entityID: String, id: UUID) {
        guard var binding = upstreamBindings[entityID], let waiter = binding.waiters.removeValue(forKey: id) else { return }
        upstreamBindings[entityID] = binding; waiter.resume(throwing: CancellationError())
    }

    private func isPendingOrStandby(_ state: BindingState?) -> Bool {
        guard let state else { return false }
        switch state {
        case .pending, .standbyDeferred, .standby, .offlineComplete: return true
        case .active, .expired: return false
        }
    }

    private func markDownloadTriggered(entityID: String) {
        guard var binding = upstreamBindings[entityID], !binding.downloadTriggered else { return }
        binding.downloadTriggered = true
        let callback = binding.onDownloadTriggered
        upstreamBindings[entityID] = binding
        callback?(entityID)
    }

    private func resolveBinding(entityID: String, state: BindingState, result: UpstreamMountResult) {
        guard var binding = upstreamBindings[entityID] else {
            upstreamBindings[entityID] = UpstreamBinding(id: UUID(), state: state, completeToTail: false); return
        }
        binding.state = state
        let waiters = Array(binding.waiters.values); binding.waiters.removeAll(); upstreamBindings[entityID] = binding
        for waiter in waiters { waiter.resume(returning: result) }
    }

    public func upsertEpisodeEntity(_ binding: EpisodeCacheBinding, entity: Entity? = nil) async throws {
        guard !closed else { throw CacheError.closed }
        guard binding.targetID.hasPrefix("work:"), !binding.episodeScope.isEmpty else { return }
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        try await database.transaction { db in
            if let entity {
                _ = try db.execute("INSERT INTO film_video_cache_entities(entity_id,total_bytes,block_size_bytes,head_sha256,tail_sha256,content_type,stored_bytes,created_at_ms,last_accessed_at_ms) VALUES(?,?,?,?,?,?,0,?,?) ON CONFLICT(entity_id) DO NOTHING", [.text(entity.id), .integer(entity.totalBytes), .integer(entity.blockSizeBytes), .text(entity.headSHA256), .text(entity.tailSHA256), .text(entity.contentType), .integer(now), .integer(now)])
            }
            _ = try db.execute("INSERT INTO film_video_episode_entities(target_id,episode_scope,entity_id,content_kind,season,episode,global_episode,candidate_id,route_key,quality_key,pan_provider,source_key,source_label,site_label,line_label,file_path,file_name,display_url,duration_sec,updated_at_ms) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?) ON CONFLICT(target_id,episode_scope,entity_id) DO UPDATE SET candidate_id=excluded.candidate_id,route_key=excluded.route_key,quality_key=excluded.quality_key,pan_provider=excluded.pan_provider,source_key=excluded.source_key,source_label=excluded.source_label,site_label=excluded.site_label,line_label=excluded.line_label,file_path=excluded.file_path,file_name=excluded.file_name,display_url=excluded.display_url,duration_sec=excluded.duration_sec,updated_at_ms=excluded.updated_at_ms",
                [.text(binding.targetID),.text(binding.episodeScope),.text(binding.entityID),.text(binding.contentKind),.integer(Int64(binding.season)),.integer(Int64(binding.episode)),.integer(Int64(binding.globalEpisode)),.text(binding.candidateID),.text(binding.routeKey),.text(binding.qualityKey),.text(binding.panProvider),.text(binding.sourceKey),.text(binding.sourceLabel),.text(binding.siteLabel),.text(binding.lineLabel),.text(binding.filePath),.text(binding.fileName),.text(binding.displayURL),.real(max(0, binding.durationSec)),.integer(now)])
        }
    }

    public func findFastStartCandidate(targetID: String, contentKind: String, season: Int?, episode: Int?,
                                       globalEpisode: Int?, directCandidateID: String?, history: PlayerHistory?,
                                       preferences: FilmPlaybackPreferences,
                                       includePartialCandidates: Bool = true) async throws -> FastStartCacheCandidate? {
        guard !closed, !clearing, limitBytes > 0, targetID.hasPrefix("work:") else { return nil }
        let rows: [(EpisodeCacheBinding, Entity)]
        if let directCandidateID, !directCandidateID.isEmpty {
            let scope = "direct:\(directCandidateID)"
            rows = try await database.read { db in
                try db.query("SELECT b.target_id,b.episode_scope,b.entity_id,b.content_kind,b.season,b.episode,b.global_episode,b.candidate_id,b.route_key,b.quality_key,b.pan_provider,b.source_key,b.source_label,b.site_label,b.line_label,b.file_path,b.file_name,b.display_url,b.duration_sec,b.updated_at_ms,e.total_bytes,e.content_type,e.head_sha256,e.tail_sha256,e.block_size_bytes FROM film_video_episode_entities b JOIN film_video_cache_entities e ON e.entity_id=b.entity_id WHERE b.target_id=? AND b.episode_scope=? AND b.candidate_id=? ORDER BY b.updated_at_ms DESC", [.text(targetID), .text(scope), .text(directCandidateID)]) { c in
                    let binding = EpisodeCacheBinding(targetID: try c.text(0), episodeScope: try c.text(1), entityID: try c.text(2), contentKind: try c.text(3), season: Int(try c.int64(4)), episode: Int(try c.int64(5)), globalEpisode: Int(try c.int64(6)), candidateID: try c.text(7), routeKey: try c.text(8), qualityKey: try c.text(9), panProvider: try c.text(10), sourceKey: try c.text(11), sourceLabel: try c.text(12), siteLabel: try c.text(13), lineLabel: try c.text(14), filePath: try c.text(15), fileName: try c.text(16), displayURL: try c.text(17), durationSec: try c.double(18), updatedAtMs: try c.int64(19))
                    let entity = Entity(id: binding.entityID, totalBytes: try c.int64(20), blockSizeBytes: try c.integer(24), contentType: try c.text(21), headSHA256: try c.text(22), tailSHA256: try c.text(23))
                    return (binding, entity)
                }
            }
        } else {
            let positiveGlobal = globalEpisode.flatMap { $0 > 0 ? $0 : nil }
            let expectedSeason = contentKind == "movie" ? 0 : (season ?? 0)
            let expectedEpisode = contentKind == "movie" ? 0 : (episode ?? 0)
            let expectedScope = contentKind == "movie" ? "movie" : "tv:s\(expectedSeason):e\(expectedEpisode)"
            rows = try await database.read { db in
                try db.query("SELECT b.target_id,b.episode_scope,b.entity_id,b.content_kind,b.season,b.episode,b.global_episode,b.candidate_id,b.route_key,b.quality_key,b.pan_provider,b.source_key,b.source_label,b.site_label,b.line_label,b.file_path,b.file_name,b.display_url,b.duration_sec,b.updated_at_ms,e.total_bytes,e.content_type,e.head_sha256,e.tail_sha256,e.block_size_bytes FROM film_video_episode_entities b JOIN film_video_cache_entities e ON e.entity_id=b.entity_id WHERE b.target_id=? AND b.episode_scope=? AND b.content_kind=? AND b.season=? AND b.episode=? AND (? IS NULL OR b.global_episode=0 OR b.global_episode=?) ORDER BY b.updated_at_ms DESC", [.text(targetID), .text(expectedScope), .text(contentKind), .integer(Int64(expectedSeason)), .integer(Int64(expectedEpisode)), positiveGlobal.map { .integer(Int64($0)) } ?? .null, positiveGlobal.map { .integer(Int64($0)) } ?? .null]) { c in
                    let binding = EpisodeCacheBinding(targetID: try c.text(0), episodeScope: try c.text(1), entityID: try c.text(2), contentKind: try c.text(3), season: Int(try c.int64(4)), episode: Int(try c.int64(5)), globalEpisode: Int(try c.int64(6)), candidateID: try c.text(7), routeKey: try c.text(8), qualityKey: try c.text(9), panProvider: try c.text(10), sourceKey: try c.text(11), sourceLabel: try c.text(12), siteLabel: try c.text(13), lineLabel: try c.text(14), filePath: try c.text(15), fileName: try c.text(16), displayURL: try c.text(17), durationSec: try c.double(18), updatedAtMs: try c.int64(19))
                    let entity = Entity(id: binding.entityID, totalBytes: try c.int64(20), blockSizeBytes: try c.integer(24), contentType: try c.text(21), headSHA256: try c.text(22), tailSHA256: try c.text(23))
                    return (binding, entity)
                }
            }
        }
        var eligible: [FastStartCacheCandidate] = []
        for (binding, entity) in rows {
            guard entity.totalBytes > 0 else { continue }
            let blocks = try await database.read { db in
                try db.query("SELECT block_index,filename,byte_length FROM film_video_cache_blocks WHERE entity_id=?", [.text(entity.id)]) {
                    (Int(try $0.int64(0)), try $0.text(1), try $0.int64(2))
                }
            }
            let indices = Set(blocks.map(\.0))
            var blockLengths: [Int: Int64] = [:]
            blockLengths.reserveCapacity(blocks.count)
            for block in blocks { blockLengths[block.0] = block.2 }
            let head = blocks.first(where: { $0.0 == 0 }).map {
                Self.blockFileMatchesExpectedLength(directory.appendingPathComponent($0.1), expectedLength: Self.expectedBlockLength(for: entity, blockIndex: 0))
            } ?? false
            let tailIndex = Int((entity.totalBytes - 1) / Int64(entity.blockSizeBytes))
            let tail = blocks.first(where: { $0.0 == tailIndex }).map {
                Self.blockFileMatchesExpectedLength(directory.appendingPathComponent($0.1), expectedLength: Self.expectedBlockLength(for: entity, blockIndex: tailIndex))
            } ?? false
            if let admission = FastStartAdmission.evaluate(
                totalBytes: entity.totalBytes,
                blockSizeBytes: Int64(entity.blockSizeBytes),
                cachedBlocks: indices,
                blockLengths: blockLengths,
                headFileExists: head,
                tailFileExists: tail,
                historyPosition: history?.position,
                historyDuration: history?.duration,
                ended: history?.ended ?? false,
                allCachedFilesExist: blocks.allSatisfy {
                    Self.blockFileMatchesExpectedLength(directory.appendingPathComponent($0.1), expectedLength: Self.expectedBlockLength(for: entity, blockIndex: $0.0))
                }
            ) {
                if admission.isFullyCached || includePartialCandidates { eligible.append(FastStartCacheCandidate(entity: entity, binding: binding, admission: admission)) }
            }
        }
        let historyCandidateID = (history?.ended == false ? history?.candidateID : nil).flatMap { $0.isEmpty ? nil : $0 }
        return eligible.sorted { a, b in
            if a.admission.isFullyCached != b.admission.isFullyCached { return a.admission.isFullyCached }
            if let historyCandidateID {
                let aHistory = a.binding.candidateID == historyCandidateID
                let bHistory = b.binding.candidateID == historyCandidateID
                if aHistory != bHistory { return aHistory }
            }
            for dimension in preferences.ruleOrder {
                switch dimension {
                case .quality:
                    let aKey = FilmResourceQuality.normalizedKey(from: a.binding.qualityKey)
                    let bKey = FilmResourceQuality.normalizedKey(from: b.binding.qualityKey)
                    let aRank = FilmResourceQuality(rawValue: aKey).flatMap { FilmResourceQuality.allCases.firstIndex(of: $0) } ?? Int.max
                    let bRank = FilmResourceQuality(rawValue: bKey).flatMap { FilmResourceQuality.allCases.firstIndex(of: $0) } ?? Int.max
                    if aRank != bRank { return aRank < bRank }
                case .pan:
                    let aRank = preferences.panOrder.firstIndex { $0.rawValue == a.binding.panProvider } ?? Int.max
                    let bRank = preferences.panOrder.firstIndex { $0.rawValue == b.binding.panProvider } ?? Int.max
                    if aRank != bRank { return aRank < bRank }
                case .keyword:
                    if !preferences.keywords.isEmpty {
                        let aHay = "\(a.binding.fileName) \(a.binding.filePath) \(a.binding.lineLabel)".lowercased()
                        let bHay = "\(b.binding.fileName) \(b.binding.filePath) \(b.binding.lineLabel)".lowercased()
                        let aRank = preferences.keywords.firstIndex { aHay.contains($0.lowercased()) } ?? Int.max
                        let bRank = preferences.keywords.firstIndex { bHay.contains($0.lowercased()) } ?? Int.max
                        if aRank != bRank { return aRank < bRank }
                    }
                }
            }
            return a.binding.updatedAtMs > b.binding.updatedAtMs
        }.first
    }

    public func findFullyCachedEpisodeEntity(targetID: String, contentKind: String, season: Int?, episode: Int?, globalEpisode: Int?, directCandidateID: String? = nil, maxBytes: Int64) async throws -> (Entity, EpisodeCacheBinding)? {
        guard !closed, !clearing, limitBytes > 0, maxBytes > 0 else { return nil }
        let scope: String
        if let directCandidateID, !directCandidateID.isEmpty { scope = "direct:\(directCandidateID)" }
        else if contentKind == "movie" { scope = "movie" }
        else { scope = "tv:s\(season ?? 0):e\(episode ?? 0)" }
        let rows = try await database.read { db in
            try db.query("SELECT b.target_id,b.episode_scope,b.entity_id,b.content_kind,b.season,b.episode,b.global_episode,b.candidate_id,b.route_key,b.quality_key,b.pan_provider,b.source_key,b.source_label,b.site_label,b.line_label,b.file_path,b.file_name,b.display_url,b.duration_sec,b.updated_at_ms,e.total_bytes,e.content_type,e.head_sha256,e.tail_sha256,e.block_size_bytes FROM film_video_episode_entities b JOIN film_video_cache_entities e ON e.entity_id=b.entity_id WHERE b.target_id=? AND b.episode_scope=? AND b.content_kind=? AND e.total_bytes<=? ORDER BY b.updated_at_ms DESC", [.text(targetID), .text(scope), .text(contentKind), .integer(maxBytes)]) { c in
                let binding = EpisodeCacheBinding(targetID: try c.text(0), episodeScope: try c.text(1), entityID: try c.text(2), contentKind: try c.text(3), season: Int(try c.int64(4)), episode: Int(try c.int64(5)), globalEpisode: Int(try c.int64(6)), candidateID: try c.text(7), routeKey: try c.text(8), qualityKey: try c.text(9), panProvider: try c.text(10), sourceKey: try c.text(11), sourceLabel: try c.text(12), siteLabel: try c.text(13), lineLabel: try c.text(14), filePath: try c.text(15), fileName: try c.text(16), displayURL: try c.text(17), durationSec: try c.double(18), updatedAtMs: try c.int64(19))
                let entity = Entity(id: binding.entityID, totalBytes: try c.int64(20), blockSizeBytes: try c.integer(24), contentType: try c.text(21), headSHA256: try c.text(22), tailSHA256: try c.text(23))
                return (entity, binding)
            }
        }
        for (entity, binding) in rows {
            guard entity.totalBytes > 0 else { continue }
            try await warmCoverage(entity)
            guard isFullyCached(entityID: entity.id) else { continue }
            let tail = Int((entity.totalBytes - 1) / Int64(entity.blockSizeBytes))
            let entityID = entity.id
            let directory = self.directory
            let allFilesExist = try await Self.fileIO {
                (0...tail).allSatisfy { index in
                    Self.blockFileMatchesExpectedLength(
                        directory.appendingPathComponent("\(entityID)-\(index).block"),
                        expectedLength: Self.expectedBlockLength(for: entity, blockIndex: index)
                    )
                }
            }
            if allFilesExist { return (entity, binding) }
            invalidateMissingCoverage(entityID: entity.id)
        }
        return nil
    }

    public func prefetchBounded(_ entity: Entity, url: URL, headers: [String: String] = [:], maxBlocks: Int) async throws {
        try await warmCoverage(entity)
        guard limitBytes > 0, maxBlocks > 0 else { return }
        let tail = Int((entity.totalBytes - 1) / Int64(entity.blockSizeBytes))
        let end = min(tail, maxBlocks - 1)
        var downloadedNewBlock = false
        for index in 0...end {
            try Task.checkCancellation()
            if !hasBlock(entityID: entity.id, index: index),
               try await ensureBlock(entity, url: url, headers: headers, index: index) {
                downloadedNewBlock = true
            }
        }
        if downloadedNewBlock {
            try await evictIfNeeded()
        }
    }

    public func updateEpisodeDisplayURL(entityID: String, url: URL) async throws {
        guard !closed else { return }
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        try await database.transaction { db in
            _ = try db.execute("UPDATE film_video_episode_entities SET display_url=?,updated_at_ms=? WHERE entity_id=?", [.text(url.absoluteString), .integer(now), .text(entityID)])
        }
    }

    public func discardEntity(entityID: String) async throws {
        guard !closed else { return }
        if activeEntity?.id == entityID {
            let task = prefetchTask
            task?.cancel()
            activeEntity = nil
            activePosition = 0
            activeCenterBlock = nil
            windowBounds = nil
            prefetchTask = nil
            prefetchTaskID = nil
            prefetchTaskIsWhole = false
            prefetchInFlight.removeAll()
            await task?.value
        }
        cancelPendingWaiters(entityID: entityID)
        upstreamBindings.removeValue(forKey: entityID)
        prefetchSources.removeValue(forKey: entityID)
        refreshHandlers.removeValue(forKey: entityID)
        refreshedDifferentEntities.removeValue(forKey: entityID)
        warmedEntities.remove(entityID)
        for (key, flight) in inflightBlocks where key.entityID == entityID {
            inflightBlocks.removeValue(forKey: key)
            _ = flight.cancelAndFail(CancellationError())
        }
        for (_, entry) in activePassthroughDelegates where entry.entityID == entityID {
            entry.delegate.cancel()
        }
        let entityDownloadTasks = activeBlockDownloadTasks.values
            .filter { $0.entityID == entityID }
            .map(\.task)
        for task in entityDownloadTasks {
            task.cancel()
        }
        for task in entityDownloadTasks {
            await task.value
        }
        if let refresh = inflightRefreshes.removeValue(forKey: entityID) {
            refresh.task?.cancel()
            refresh.finish(with: .failure(CancellationError()))
        }
        if let standby = inflightStandbyActivations.removeValue(forKey: entityID) {
            standby.task?.cancel()
            standby.finish(with: .failure(CancellationError()))
        }
        let directory = directory
        try await Self.fileIO {
            let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                .filter { $0.lastPathComponent.hasPrefix(entityID + "-") && $0.pathExtension == "block" }
            for file in files {
                if Darwin.unlink(file.path) != 0 && errno != ENOENT { throw Self.fileError() }
            }
        }
        try await database.transaction { db in
            _ = try db.execute("DELETE FROM film_video_cache_entities WHERE entity_id=?", [.text(entityID)])
        }
        cachedStoredBytes = nil
        removeShortVideoEntityReferences(entityID: entityID)
        coverageByEntity.withLock {
            $0.blocks.removeValue(forKey: entityID)
            $0.tails.removeValue(forKey: entityID)
            $0.totals.removeValue(forKey: entityID)
            $0.blockSizes.removeValue(forKey: entityID)
            $0.expired.remove(entityID)
        }
    }

    public func entity(forRouteKey routeKey: String) async throws -> Entity? {
        try await database.read { db in
            try db.queryOne("SELECT e.entity_id,e.total_bytes,e.block_size_bytes,e.content_type,e.head_sha256,e.tail_sha256 FROM film_video_route_entities r JOIN film_video_cache_entities e ON e.entity_id=r.entity_id WHERE r.route_key=?", [.text(routeKey)]) { c in
                Entity(id: try c.text(0), totalBytes: try c.int64(1), blockSizeBytes: try c.integer(2), contentType: try c.text(3), headSHA256: try c.text(4), tailSHA256: try c.text(5))
            }
        }
    }

    private nonisolated static func computeWindowBounds(
        entity: Entity,
        center: Int,
        budget: Int64
    ) -> (tail: Int, whole: Bool, first: Int, last: Int)? {
        guard budget > 0, entity.totalBytes > 0 else { return nil }
        let blockSize = Int64(entity.blockSizeBytes)
        let tail = Int((entity.totalBytes - 1) / blockSize)
        let endpoints = min(entity.totalBytes, blockSize) +
            (tail == 0 ? 0 : entity.totalBytes - Int64(tail) * blockSize)
        if endpoints > budget {
            return nil
        }
        let whole = entity.totalBytes <= budget
        if whole {
            return (tail: tail, whole: true, first: 0, last: tail)
        }
        let blockBudget = max(Int64(2), budget / blockSize)
        let interior = blockBudget - 2
        if interior <= 0 || tail <= 1 {
            return (tail: tail, whole: false, first: 1, last: 0)
        }
        let back = min(interior, blockBudget / 4)
        var first = max(1, center - Int(back))
        let last = min(tail - 1, first + Int(interior) - 1)
        if last - first + 1 < Int(interior) {
            first = max(1, last - Int(interior) + 1)
        }
        return (tail: tail, whole: false, first: first, last: last)
    }

    /// Sets the active byte position and sliding retention window. For files larger than
    /// the budget, 25% of capacity trails playback and 75% leads it; entity head/tail remain pinned.
    public func updatePlaybackWindow(for entity: Entity, positionBytes: Int64, completeToTail: Bool = false) async throws {
        guard !closed, !clearing else { throw CacheError.closed }
        try await warmCoverage(entity)
        guard !closed, !clearing else { throw CacheError.closed }
        let blockSize = Int64(entity.blockSizeBytes)
        let position = min(max(0, positionBytes), entity.totalBytes - 1)
        let center = Int(position / blockSize)
        let budget = limitBytes
        let computed = Self.computeWindowBounds(entity: entity, center: center, budget: budget)
        let whole = computed?.whole == true
        let sliding = computed != nil && !whole
        let tail = computed?.tail ?? Int((entity.totalBytes - 1) / blockSize)
        let first = computed?.first ?? 1
        let last = computed?.last ?? 0
        let priorID = activeEntity?.id
        let priorCenter = activeCenterBlock
        let priorBounds = windowBounds
        let previous = prefetchTask
        let previousTaskID = prefetchTaskID
        let priorState = upstreamBindings[entity.id]?.state
        let effectiveCompleteToTail = completeToTail || (upstreamBindings[entity.id]?.completeToTail == true)
        if priorID == entity.id, priorCenter == center, previous?.isCancelled == false,
           !(effectiveCompleteToTail && isPendingOrStandby(priorState)) {
            activePosition = position
            return
        }
        let suppressPrefetch = isPrefetchSuppressed(entityID: entity.id, completeToTail: completeToTail)
        let shouldKeepWholePrefetch = whole && !suppressPrefetch && priorID == entity.id &&
            previous?.isCancelled == false && prefetchTaskIsWhole &&
            (center <= (priorCenter ?? center) || hasBlock(entityID: entity.id, index: center))
        let previousWindowLast = priorBounds?.entityID == entity.id ? priorBounds?.last : nil
        let withinKeepDistance = abs(Int64(center - (priorCenter ?? center))) * blockSize <= 64 * 1024 * 1024
        let shouldKeepSlidingPrefetch = sliding && !suppressPrefetch && priorID == entity.id &&
            previous?.isCancelled == false && !prefetchTaskIsWhole &&
            withinKeepDistance &&
            previousWindowLast.map { center >= (priorCenter ?? center) && center <= $0 } == true
        let shouldKeepPrefetch = shouldKeepWholePrefetch || shouldKeepSlidingPrefetch
        let shouldCancelPrevious = previous != nil && !shouldKeepPrefetch
        let shouldStartPrefetch = !suppressPrefetch && !shouldKeepPrefetch && (sliding || whole) && prefetchSources[entity.id] != nil
        activeEntity = entity; activePosition = position; activeCenterBlock = center
        if shouldCancelPrevious {
            if priorBounds?.entityID != entity.id { windowBounds = nil }
            previous?.cancel()
            await previous?.value
            if let previousTaskID { finishPrefetch(previousTaskID) }
            guard !closed, !clearing, activeEntity?.id == entity.id, activeCenterBlock == center, limitBytes == budget else { return }
        }
        let nextBounds: (entityID: String, first: Int, last: Int)? = sliding ? (entity.id, first, last) : (whole ? (entity.id, 0, tail) : nil)
        let skipPinUpdate = (sliding || whole) && windowBounds.map { current in
            guard let next = nextBounds else { return false }
            return current.entityID == next.entityID && current.first == next.first && current.last == next.last
        } == true
        windowBounds = nextBounds
        if !sliding && !whole {
            try await database.transaction { db in
                _ = try db.execute("UPDATE film_video_cache_blocks SET pinned=0 WHERE pinned=1")
            }
        } else if !skipPinUpdate {
            let windowStart = sliding ? first : 0
            let windowEnd = sliding ? last : tail
            try await database.transaction { db in
                _ = try db.execute(
                    "UPDATE film_video_cache_blocks SET pinned=0 WHERE pinned=1 AND (entity_id!=? OR (block_index!=0 AND block_index!=? AND NOT (block_index BETWEEN ? AND ?)))",
                    [.text(entity.id), .integer(tail), .integer(windowStart), .integer(windowEnd)]
                )
                _ = try db.execute(
                    "UPDATE film_video_cache_blocks SET pinned=1 WHERE entity_id=? AND +pinned=0 AND (block_index=0 OR block_index=? OR block_index BETWEEN ? AND ?)",
                    [.text(entity.id), .integer(tail), .integer(windowStart), .integer(windowEnd)]
                )
            }
        }
        guard !closed, !clearing, activeEntity?.id == entity.id, activeCenterBlock == center, limitBytes == budget else { return }
        if shouldStartPrefetch, prefetchTask == nil {
            let taskID = UUID()
            prefetchTaskID = taskID
            prefetchTaskIsWhole = whole
            prefetchInFlight.removeAll()
            prefetchTask = Task { [weak self] in
                let maxConcurrency = 3
                while !Task.isCancelled {
                    let aborted = await withTaskGroup(of: Bool.self) { group -> Bool in
                        var inflight = 0
                        while inflight < maxConcurrency, !Task.isCancelled,
                              let cache = self,
                              let index = await cache.claimNextPrefetchIndex(taskID: taskID, entityID: entity.id, whole: whole) {
                            inflight += 1
                            group.addTask { [weak cache] in
                                guard let cache else { return false }
                                let ok: Bool
                                if Task.isCancelled {
                                    ok = false
                                } else {
                                    ok = (try? await cache.prefetch(entity, index: index, whole: whole)) == true
                                }
                                await cache.releasePrefetchIndex(index, taskID: taskID)
                                return ok
                            }
                        }
                        while let succeeded = await group.next() {
                            inflight -= 1
                            if !succeeded || Task.isCancelled {
                                group.cancelAll()
                                return true
                            }
                            while inflight < maxConcurrency, !Task.isCancelled,
                                  let cache = self,
                                  let index = await cache.claimNextPrefetchIndex(taskID: taskID, entityID: entity.id, whole: whole) {
                                inflight += 1
                                group.addTask { [weak cache] in
                                    guard let cache else { return false }
                                    let ok: Bool
                                    if Task.isCancelled {
                                        ok = false
                                    } else {
                                        ok = (try? await cache.prefetch(entity, index: index, whole: whole)) == true
                                    }
                                    await cache.releasePrefetchIndex(index, taskID: taskID)
                                    return ok
                                }
                            }
                        }
                        return Task.isCancelled
                    }
                    guard let cache = self else { return }
                    if aborted || Task.isCancelled {
                        await cache.finishPrefetch(taskID)
                        return
                    }
                    if await cache.tryFinishPrefetch(taskID: taskID, entityID: entity.id, whole: whole) {
                        return
                    }
                }
                if let cache = self {
                    await cache.finishPrefetch(taskID)
                }
            }
        }
        try await evictIfNeeded()
    }

    private var prefetchSources: [String: (URL, [String: String])] = [:]
    public func setUpstream(for entity: Entity, url: URL, headers: [String: String] = [:]) async {
        coverageByEntity.withLock { $0.expired.remove(entity.id) }
        prefetchSources[entity.id] = (url, headers)
        if upstreamBindings[entity.id] != nil {
            resolveBinding(entityID: entity.id, state: .active(url, headers, url.absoluteString), result: .active(url, headers, url.absoluteString))
        }
        try? await warmCoverage(entity)
    }

    private func isPrefetchSuppressed(entityID: String, completeToTail: Bool = false) -> Bool {
        let effectiveCompleteToTail = completeToTail || (upstreamBindings[entityID]?.completeToTail == true)
        return isPendingOrStandby(upstreamBindings[entityID]?.state) && (effectiveCompleteToTail || prefetchSources[entityID] == nil)
    }

    private func isIndexInActiveWindow(_ index: Int, entity: Entity, whole: Bool) -> Bool {
        let tail = Int((entity.totalBytes - 1) / Int64(entity.blockSizeBytes))
        if whole {
            return index >= 0 && index <= tail
        }
        guard let bounds = windowBounds, bounds.entityID == entity.id else { return false }
        return index == 0 || index == tail || (bounds.first <= bounds.last && index >= bounds.first && index <= bounds.last)
    }

    private func nextPrefetchCandidateIndex(entityID: String, whole: Bool) -> Int? {
        guard !closed, !clearing,
              let entity = activeEntity, entity.id == entityID,
              let center = activeCenterBlock,
              !isUpstreamExpired(entityID: entityID),
              !isPrefetchSuppressed(entityID: entityID),
              prefetchSources[entityID] != nil else { return nil }
        let tail = Int((entity.totalBytes - 1) / Int64(entity.blockSizeBytes))
        let first: Int
        let last: Int
        if whole {
            first = 0
            last = tail
        } else {
            guard let bounds = windowBounds, bounds.entityID == entityID else { return nil }
            first = bounds.first
            last = min(tail, bounds.last)
        }
        func isCandidate(_ candidate: Int) -> Bool {
            guard candidate >= 0, candidate <= tail else { return false }
            guard whole || candidate == 0 || candidate == tail || (first <= last && candidate >= first && candidate <= last) else {
                return false
            }
            return !hasBlock(entityID: entityID, index: candidate) && !prefetchInFlight.contains(candidate)
        }
        let clampedCenter = min(max(0, center), tail)
        // Tier 1: Immediate forward [center, min(last, center + 2)]
        if clampedCenter == 0, isCandidate(0) {
            return 0
        }
        if first <= last {
            let immediateStart = max(first, clampedCenter)
            let immediateEnd = min(last, clampedCenter + 2)
            if immediateStart <= immediateEnd {
                for candidate in immediateStart...immediateEnd where isCandidate(candidate) {
                    return candidate
                }
            }
        }
        if clampedCenter == tail, isCandidate(tail) {
            return tail
        }
        // Tier 2: Fast-start endpoints 0 and tail
        if isCandidate(0) { return 0 }
        if isCandidate(tail) { return tail }
        // Tier 3: Remaining forward [center + 3, last]
        if first <= last {
            let forwardStart = max(first, clampedCenter + 3)
            if forwardStart <= last {
                for candidate in forwardStart...last where isCandidate(candidate) {
                    return candidate
                }
            }
        }
        // Tier 4: Backward fill (closest to playback position first)
        if first <= last {
            let backwardStart = min(last, clampedCenter - 1)
            if backwardStart >= first {
                for candidate in stride(from: backwardStart, through: first, by: -1) where isCandidate(candidate) {
                    return candidate
                }
            }
        }
        return nil
    }

    private func claimNextPrefetchIndex(taskID: UUID, entityID: String, whole: Bool) -> Int? {
        guard prefetchTaskID == taskID,
              let candidate = nextPrefetchCandidateIndex(entityID: entityID, whole: whole) else { return nil }
        prefetchInFlight.insert(candidate)
        return candidate
    }

    private func releasePrefetchIndex(_ index: Int, taskID: UUID) {
        guard prefetchTaskID == taskID else { return }
        prefetchInFlight.remove(index)
    }

    private func tryFinishPrefetch(taskID: UUID, entityID: String, whole: Bool) -> Bool {
        guard prefetchTaskID == taskID else { return true }
        if !Task.isCancelled, nextPrefetchCandidateIndex(entityID: entityID, whole: whole) != nil {
            return false
        }
        prefetchTask = nil
        prefetchTaskID = nil
        prefetchTaskIsWhole = false
        prefetchInFlight.removeAll()
        return true
    }

    private func prefetch(_ entity: Entity, index: Int, whole: Bool = false) async throws -> Bool {
        guard !closed, !clearing, activeEntity?.id == entity.id,
              !isUpstreamExpired(entityID: entity.id),
              !isPrefetchSuppressed(entityID: entity.id),
              isIndexInActiveWindow(index, entity: entity, whole: whole),
              let (fallbackURL, fallbackHeaders) = prefetchSources[entity.id] else { return false }
        if hasBlock(entityID: entity.id, index: index) { return true }
        activeReads += 1
        defer { finishRead() }
        let (url, headers) = try await upstreamForRead(entityID: entity.id, fallbackURL: fallbackURL, fallbackHeaders: fallbackHeaders)
        try await ensureBlock(entity, url: url, headers: headers, index: index)
        try await evictIfNeeded()
        return true
    }

    private func finishPrefetch(_ taskID: UUID) {
        guard prefetchTaskID == taskID else { return }
        prefetchTask = nil
        prefetchTaskID = nil
        prefetchTaskIsWhole = false
        prefetchInFlight.removeAll()
    }

    public func pausePrefetch(entityID: String) async {
        guard activeEntity?.id == entityID else { return }
        let task = prefetchTask
        let taskID = prefetchTaskID
        task?.cancel()
        await task?.value
        if let taskID { finishPrefetch(taskID) }
    }

    public func resumePrefetchIfNeeded(entityID: String) async {
        guard let entity = activeEntity, entity.id == entityID else { return }
        try? await updatePlaybackWindow(for: entity, positionBytes: activePosition)
    }

    public func endPlayback(entityID: String? = nil) async throws {
        guard !closed, !clearing else { return }
        if let entityID, activeEntity?.id != entityID { return }
        let previous = prefetchTask
        previous?.cancel()
        activeEntity = nil
        activePosition = 0
        activeCenterBlock = nil
        windowBounds = nil
        prefetchTask = nil
        prefetchTaskID = nil
        prefetchTaskIsWhole = false
        prefetchInFlight.removeAll()
        await previous?.value
        guard !closed, !clearing, activeEntity == nil else { return }
        try await database.transaction { db in
            _ = try db.execute("UPDATE film_video_cache_blocks SET pinned=0 WHERE pinned=1")
        }
        if limitBytes > 0 { try await evictIfNeeded() }
    }

    public func updateLimit(megabytes: Int) async throws {
        guard !closed else { throw CacheError.closed }
        guard (0...1_048_576).contains(megabytes) else { throw CacheError.invalidLimit }
        limitBytes = Int64(megabytes) * 1_048_576
        let enabled = limitBytes > 0
        coverageByEntity.withLock { $0.enabled = enabled }
        if limitBytes == 0 {
            let previous = prefetchTask
            let previousID = prefetchTaskID
            previous?.cancel()
            await previous?.value
            if let previousID { finishPrefetch(previousID) }
        }
        activeCenterBlock = nil
        if let entity = activeEntity {
            try await updatePlaybackWindow(for: entity, positionBytes: activePosition)
            return
        }
        try await database.transaction { db in
            _ = try db.execute("UPDATE film_video_cache_blocks SET pinned=0 WHERE pinned=1")
        }
        if limitBytes > 0 { try await evictIfNeeded() }
    }
    public func clear() async throws {
        guard !closed else { throw CacheError.closed }
        clearing = true
        prefetchTask?.cancel()
        for entityID in Array(upstreamBindings.keys) { cancelPendingWaiters(entityID: entityID) }
        let operationTasks = cancelInflightOperations()
        activeEntity = nil
        activeCenterBlock = nil
        windowBounds = nil
        let previous = prefetchTask
        let previousID = prefetchTaskID
        await previous?.value
        if let previousID { finishPrefetch(previousID) }
        prefetchTask = nil
        prefetchTaskID = nil
        prefetchTaskIsWhole = false
        prefetchInFlight.removeAll()
        for task in operationTasks { await task.value }
        await waitForReads()
        for task in Array(warmingEntities.values) { _ = try? await task.value }
        defer { clearing = false }
        try await database.transaction { db in
            _ = try db.execute("DELETE FROM film_video_route_entities")
            _ = try db.execute("DELETE FROM film_video_cache_entities")
        }
        cachedStoredBytes = 0
        warmedEntities.removeAll(); lastTouches.removeAll()
        coverageByEntity.withLock {
            $0.blocks.removeAll()
            $0.tails.removeAll()
            $0.totals.removeAll()
            $0.blockSizes.removeAll()
            $0.expired.removeAll()
        }
        setShortVideoContext(nil)
        let directory = directory
        try await Self.fileIO {
            let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            for file in files where file.pathExtension == "block" || file.pathExtension == "tmp" {
                if Darwin.unlink(file.path) != 0 && errno != ENOENT { throw Self.fileError() }
            }
        }
        prefetchSources.removeAll(); refreshHandlers.removeAll()
        upstreamBindings.removeAll(); refreshedDifferentEntities.removeAll()
    }
    public func statistics() async throws -> Statistics {
        let rows = try await database.read { db in try db.queryOne("SELECT COALESCE(SUM(stored_bytes),0), count(*), (SELECT count(*) FROM film_video_cache_blocks) FROM film_video_cache_entities") { c in
            (try c.int64(0), try c.integer(1), try c.integer(2))
        }!
        }
        return Statistics(limitBytes: limitBytes, storedBytes: rows.0, entities: rows.1, blocks: rows.2)
    }
    /// Waits for actor-serialized cache writes to finish before the owning database closes.
    public func close() async {
        closed = true
        let previous = prefetchTask
        previous?.cancel()
        for entityID in Array(upstreamBindings.keys) { cancelPendingWaiters(entityID: entityID) }
        let operationTasks = cancelInflightOperations()
        await previous?.value
        prefetchTask = nil
        prefetchTaskID = nil
        prefetchTaskIsWhole = false
        prefetchInFlight.removeAll()
        for task in operationTasks { await task.value }
        await waitForReads()
        for task in Array(warmingEntities.values) { _ = try? await task.value }
        if ownsSession { session.invalidateAndCancel() }
    }
    private func waitForReads() async {
        if activeReads > 0 {
            await withCheckedContinuation { closeWaiters.append($0) }
        }
    }
    private func finishRead() {
        activeReads -= 1
        if activeReads == 0 { let waiters = closeWaiters; closeWaiters.removeAll(); waiters.forEach { $0.resume() } }
    }

    private func upstreamForRead(entityID: String, fallbackURL: URL?, fallbackHeaders: [String: String]) async throws -> (URL, [String: String]) {
        guard let binding = upstreamBindings[entityID] else {
            guard let fallbackURL else { throw UpstreamExpiredError() }
            return (fallbackURL, fallbackHeaders)
        }
        switch binding.state {
        case .pending:
            let resolved = try await awaitUpstream(entityID: entityID)
            switch resolved {
            case .active(let url, let headers, _):
                markDownloadTriggered(entityID: entityID)
                return (url, headers)
            case .standby(let url, let headers, let displayURL):
                if let handler = upstreamBindings[entityID]?.onStandbyActivationNeeded {
                    return try await activateStandbyViaHandler(entityID: entityID, handler: handler)
                }
                activateUpstream(entityID: entityID, url: url, headers: headers, displayURL: displayURL)
                markDownloadTriggered(entityID: entityID)
                return (url, headers)
            case .expired:
                if let current = upstreamBindings[entityID],
                   let handler = current.onStandbyActivationNeeded {
                    switch current.state {
                    case .standbyDeferred, .offlineComplete, .standby:
                        return try await activateStandbyViaHandler(entityID: entityID, handler: handler)
                    default: break
                    }
                }
                throw UpstreamExpiredError()
            }
        case .active(let url, let headers, _):
            markDownloadTriggered(entityID: entityID)
            return (url, headers)
        case .standbyDeferred, .offlineComplete:
            guard let handler = binding.onStandbyActivationNeeded else { throw UpstreamExpiredError() }
            return try await activateStandbyViaHandler(entityID: entityID, handler: handler)
        case .standby(let url, let headers, let displayURL):
            if let handler = binding.onStandbyActivationNeeded {
                return try await activateStandbyViaHandler(entityID: entityID, handler: handler)
            }
            activateUpstream(entityID: entityID, url: url, headers: headers, displayURL: displayURL)
            markDownloadTriggered(entityID: entityID)
            return (url, headers)
        case .expired:
            throw UpstreamExpiredError()
        }
    }

    private func activateStandbyViaHandler(entityID: String, handler: @escaping @Sendable (String) async -> Bool) async throws -> (URL, [String: String]) {
        let operation: InflightOperation<Bool>
        if let existing = inflightStandbyActivations[entityID] {
            operation = existing
        } else {
            operation = InflightOperation<Bool>()
            inflightStandbyActivations[entityID] = operation
            operation.task = Task { [weak self, weak operation] in
                guard let self, let operation else { return }
                let activated = await handler(entityID)
                await self.finishStandbyOperation(entityID, operation: operation, result: .success(activated))
            }
        }
        let activated = try await awaitOperation(operation, key: .standby(entityID))
        guard activated else { throw UpstreamExpiredError() }
        guard let updated = upstreamBindings[entityID] else { throw CancellationError() }
        switch updated.state {
        case .active(let url, let headers, _):
            markDownloadTriggered(entityID: entityID)
            return (url, headers)
        case .expired:
            throw UpstreamExpiredError()
        default:
            throw CancellationError()
        }
    }

    private func finishStandbyOperation(_ entityID: String, operation: InflightOperation<Bool>, result: Result<Bool, Error>) {
        operation.finish(with: result)
        if inflightStandbyActivations[entityID] === operation { inflightStandbyActivations.removeValue(forKey: entityID) }
    }

    @discardableResult
    private func ensureBlock(_ entity: Entity, url: URL?, headers: [String: String], index: Int) async throws -> Bool {
        try Task.checkCancellation()
        guard !closed, !clearing else { throw CacheError.closed }
        let key = BlockKey(entityID: entity.id, index: index)
        if let removal = blockRemoval, removal.key == key {
            try await removal.task.value
            try Task.checkCancellation()
        }
        guard !closed, !clearing else { throw CacheError.closed }
        if hasBlock(entityID: entity.id, index: index) { return false }
        if isUpstreamExpired(entityID: entity.id) { throw UpstreamExpiredError() }
        guard let url else { throw UpstreamExpiredError() }
        let flight: ProgressiveBlockFlight
        if let existing = inflightBlocks[key], existing.tryAttachLease() {
            flight = existing
        } else {
            flight = startBlockFlight(entity: entity, url: url, headers: headers, index: index)
        }
        defer { flight.releaseLease() }
        try await flight.waitForCompletion()
        return true
    }

    private func startBlockFlight(
        entity: Entity,
        url: URL,
        headers: [String: String],
        index: Int
    ) -> ProgressiveBlockFlight {
        let key = BlockKey(entityID: entity.id, index: index)
        let flightID = UUID()
        let flight = ProgressiveBlockFlight { [weak self] abandoned in
            Task { [weak self] in
                await self?.removeAbandonedFlight(key: key, flight: abandoned)
            }
        }
        flight.attachLease()
        inflightBlocks[key] = flight
        let task = Task { [weak self, flight] in
            guard let self else { return }
            var committed = false
            do {
                try await self.downloadBlock(entity, url: url, headers: headers, index: index, flight: flight)
                committed = true
                await self.finishBlockFlight(key: key, flightID: flightID, flight: flight, error: nil)
            } catch {
                await self.finishBlockFlight(key: key, flightID: flightID, flight: flight, error: error)
            }
            if committed && !Task.isCancelled {
                try? await self.evictIfNeeded()
            }
        }
        flight.setTask(task)
        activeBlockDownloadTasks[flightID] = (entityID: entity.id, task: task)
        return flight
    }

    private func removeAbandonedFlight(key: BlockKey, flight: ProgressiveBlockFlight) {
        if inflightBlocks[key] === flight {
            inflightBlocks.removeValue(forKey: key)
        }
    }

    private func finishBlockFlight(key: BlockKey, flightID: UUID, flight: ProgressiveBlockFlight, error: Error?) {
        if let error {
            flight.markFailed(error)
        }
        if inflightBlocks[key] === flight {
            inflightBlocks.removeValue(forKey: key)
        }
        activeBlockDownloadTasks.removeValue(forKey: flightID)
    }

    private func finishRefreshOperation(_ entityID: String, operation: InflightOperation<UpstreamRefreshOutcome>, result: Result<UpstreamRefreshOutcome, Error>) {
        operation.finish(with: result)
        if inflightRefreshes[entityID] === operation { inflightRefreshes.removeValue(forKey: entityID) }
    }

    private func awaitOperation<Value: Sendable>(_ operation: InflightOperation<Value>, key: InflightKey) async throws -> Value {
        try Task.checkCancellation()
        guard !closed, !clearing else { throw CacheError.closed }
        let waiterID = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in operation.addWaiter(waiterID, continuation: continuation) }
        } onCancel: {
            Task { await self.cancelWaiter(waiterID, operation: operation, key: key) }
        }
    }

    private func cancelWaiter<Value: Sendable>(_ id: UUID, operation: InflightOperation<Value>, key: InflightKey) {
        guard operation.cancelWaiter(id) else { return }
        switch key {
        case .refresh(let entityID):
            if inflightRefreshes[entityID] === operation { inflightRefreshes.removeValue(forKey: entityID) }
        case .standby(let entityID):
            if inflightStandbyActivations[entityID] === operation { inflightStandbyActivations.removeValue(forKey: entityID) }
        }
    }

    private func cancelInflightOperations() -> [Task<Void, Never>] {
        let blockFlights = Array(inflightBlocks.values)
        let blockTasks = activeBlockDownloadTasks.values.map(\.task)
        let passthroughs = Array(activePassthroughDelegates.values)
        let refreshOperations = Array(inflightRefreshes.values)
        let standbyOperations = Array(inflightStandbyActivations.values)
        inflightBlocks.removeAll()
        inflightRefreshes.removeAll()
        inflightStandbyActivations.removeAll()
        for flight in blockFlights {
            _ = flight.cancelAndFail(CancellationError())
        }
        for task in blockTasks {
            task.cancel()
        }
        for entry in passthroughs {
            entry.delegate.cancel()
        }
        for operation in refreshOperations {
            operation.task?.cancel()
            operation.finish(with: Result<UpstreamRefreshOutcome, Error>.failure(CancellationError()))
        }
        for operation in standbyOperations {
            operation.task?.cancel()
            operation.finish(with: Result<Bool, Error>.failure(CancellationError()))
        }
        return blockTasks + refreshOperations.compactMap { $0.task } + standbyOperations.compactMap { $0.task }
    }

    private func openStreamSegment(
        url: URL,
        headers: [String: String],
        cursor: Int64,
        targetEnd: Int64,
        expectedTotal: Int64?
    ) async throws -> (delegate: RangeStreamTaskDelegate, header: RangeStreamSegmentHeader) {
        let hasAcceptEncoding = headers.keys.contains { $0.caseInsensitiveCompare("Accept-Encoding") == .orderedSame }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("bytes=\(cursor)-\(targetEnd)", forHTTPHeaderField: "Range")
        if !hasAcceptEncoding {
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        }
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        let delegate = RangeStreamTaskDelegate(expectedStart: cursor, targetEnd: targetEnd, expectedTotal: expectedTotal)
        delegate.start(on: session, request: request)
        do {
            let header = try await delegate.waitForHeaders()
            return (delegate, header)
        } catch {
            delegate.cancel()
            throw error
        }
    }

    private func openStreamSegmentWithRefresh(
        entity: Entity,
        url: URL,
        headers: [String: String],
        cursor: Int64,
        targetEnd: Int64
    ) async throws -> (delegate: RangeStreamTaskDelegate, header: RangeStreamSegmentHeader, url: URL, headers: [String: String]) {
        if isUpstreamExpired(entityID: entity.id) { throw UpstreamExpiredError() }
        do {
            let result = try await openStreamSegment(
                url: url,
                headers: headers,
                cursor: cursor,
                targetEnd: targetEnd,
                expectedTotal: entity.totalBytes
            )
            return (result.delegate, result.header, url, headers)
        } catch let status as UpstreamStatusError {
            guard [401, 403, 410].contains(status.statusCode) else { throw status }
            if let replacement = prefetchSources[entity.id], (replacement.0 != url || replacement.1 != headers) {
                do {
                    let result = try await openStreamSegment(
                        url: replacement.0,
                        headers: replacement.1,
                        cursor: cursor,
                        targetEnd: targetEnd,
                        expectedTotal: entity.totalBytes
                    )
                    return (result.delegate, result.header, replacement.0, replacement.1)
                } catch let retryStatus as UpstreamStatusError {
                    guard [401, 403, 410].contains(retryStatus.statusCode) else { throw retryStatus }
                }
            }
            switch await refreshUpstream(entity) {
            case .transientFailure:
                throw status
            case .expired:
                coverageByEntity.withLock { $0.expired.insert(entity.id) }
                throw UpstreamExpiredError()
            case .refreshed(let refreshedURL, let refreshedHeaders):
                do {
                    let result = try await openStreamSegment(
                        url: refreshedURL,
                        headers: refreshedHeaders,
                        cursor: cursor,
                        targetEnd: targetEnd,
                        expectedTotal: entity.totalBytes
                    )
                    return (result.delegate, result.header, refreshedURL, refreshedHeaders)
                } catch let retryStatus as UpstreamStatusError {
                    guard [401, 403, 410].contains(retryStatus.statusCode) else { throw retryStatus }
                    coverageByEntity.withLock { $0.expired.insert(entity.id) }
                    throw UpstreamExpiredError()
                }
            }
        }
    }

    private func downloadBlock(
        _ entity: Entity,
        url: URL,
        headers: [String: String],
        index: Int,
        flight: ProgressiveBlockFlight
    ) async throws {
        let name = "\(entity.id)-\(index).block"
        let target = directory.appendingPathComponent(name)
        let blockSize = Int64(entity.blockSizeBytes)
        let blockStart = Int64(index) * blockSize
        let blockEnd = min(entity.totalBytes - 1, blockStart + blockSize - 1)
        let expectedLength = blockEnd - blockStart + 1
        let temp = directory.appendingPathComponent(".\(UUID().uuidString).tmp")
        let writeQueue = DispatchQueue(label: "meowfilm.film.cache.block.write", qos: .userInitiated)

        var writeFd: Int32 = -1
        var tempCreated = false
        var renamed = false
        var activeDelegate: RangeStreamTaskDelegate?

        do {
            var cursor = blockStart
            var currentURL = url
            var currentHeaders = headers

            while cursor <= blockEnd {
                try Task.checkCancellation()
                let opened = try await openStreamSegmentWithRefresh(
                    entity: entity,
                    url: currentURL,
                    headers: currentHeaders,
                    cursor: cursor,
                    targetEnd: blockEnd
                )
                currentURL = opened.url
                currentHeaders = opened.headers
                let delegate = opened.delegate
                let header = opened.header
                activeDelegate = delegate

                if writeFd < 0 {
                    let fd = try await Self.fileIO {
                        let fd = Darwin.open(temp.path, O_CREAT | O_EXCL | O_RDWR, mode_t(0o600))
                        guard fd >= 0 else { throw Self.fileError() }
                        var values = URLResourceValues()
                        values.isExcludedFromBackup = true
                        var excludedTemp = temp
                        do {
                            try excludedTemp.setResourceValues(values)
                        } catch {
                            _ = Darwin.close(fd)
                            _ = Darwin.unlink(temp.path)
                            throw error
                        }
                        return fd
                    }
                    writeFd = fd
                    tempCreated = true
                    flight.markStreaming(tempURL: temp, expectedLength: expectedLength)
                }

                let segmentLength = header.actualEnd - header.actualStart + 1
                let writtenSoFar = cursor - blockStart
                delegate.attachDiskWriter(
                    fd: writeFd,
                    fileOffset: writtenSoFar,
                    totalWrittenForBlock: writtenSoFar,
                    expectedSegmentBytes: segmentLength,
                    writeQueue: writeQueue,
                    onWritten: { newTotalWritten in
                        flight.advanceWritten(newTotalWritten)
                    }
                )
                let segmentWritten = try await delegate.waitForDiskWriteCompletion()
                activeDelegate = nil
                guard segmentWritten == segmentLength else { throw CacheError.rangeUnsupported }
                cursor = header.actualEnd + 1
            }

            guard cursor - blockStart == expectedLength else { throw CacheError.incompleteBlock }
            try Task.checkCancellation()
            guard !closed, !clearing else { throw CacheError.closed }

            let fdToClose = writeFd
            writeFd = -1
            try await Self.fileIO {
                var info = stat()
                guard Darwin.fstat(fdToClose, &info) == 0 else {
                    let err = Self.fileError()
                    _ = Darwin.close(fdToClose)
                    throw err
                }
                guard Darwin.close(fdToClose) == 0 else { throw Self.fileError() }
                guard Int64(info.st_size) == expectedLength else { throw CacheError.incompleteBlock }
            }

            try await loadStoredBytes()
            try Task.checkCancellation()
            guard !closed, !clearing else { throw CacheError.closed }

            try await Self.fileIO {
                guard Darwin.rename(temp.path, target.path) == 0 else { throw Self.fileError() }
            }
            renamed = true

            let now = Int64(Date().timeIntervalSince1970 * 1000)
            let tail = Int((entity.totalBytes - 1) / blockSize)
            let bounds = windowBounds
            let shouldPin = bounds.map {
                $0.entityID == entity.id && (index == 0 || index == tail || ($0.first <= $0.last && index >= $0.first && index <= $0.last))
            } ?? false
            let inserted: Int
            do {
                inserted = try await database.transaction { db in
                    _ = try db.execute(
                        "INSERT INTO film_video_cache_entities(entity_id,total_bytes,block_size_bytes,head_sha256,tail_sha256,content_type,stored_bytes,created_at_ms,last_accessed_at_ms) VALUES(?,?,?,?,?,?,0,?,?) ON CONFLICT(entity_id) DO NOTHING",
                        [.text(entity.id), .integer(entity.totalBytes), .integer(entity.blockSizeBytes), .text(entity.headSHA256), .text(entity.tailSHA256), .text(entity.contentType), .integer(now), .integer(now)]
                    )
                    let inserted = try db.execute(
                        "INSERT OR IGNORE INTO film_video_cache_blocks(entity_id,block_index,filename,byte_length,pinned,last_accessed_at_ms) VALUES(?,?,?,?,?,?)",
                        [.text(entity.id), .integer(index), .text(name), .integer(expectedLength), .bool(shouldPin), .integer(now)]
                    )
                    if inserted > 0 {
                        _ = try db.execute(
                            "UPDATE film_video_cache_entities SET stored_bytes=stored_bytes+?,last_accessed_at_ms=? WHERE entity_id=?",
                            [.integer(expectedLength), .integer(now), .text(entity.id)]
                        )
                    }
                    return inserted
                }
            } catch {
                _ = try? await Self.fileIO {
                    _ = Darwin.unlink(target.path)
                }
                throw error
            }
            if inserted > 0, let stored = cachedStoredBytes {
                cachedStoredBytes = stored + expectedLength
            }
            lastTouches[BlockKey(entityID: entity.id, index: index)] = .now
            coverageByEntity.withLock { state in
                state.blocks[entity.id, default: []].insert(index)
                state.blockSizes[entity.id] = entity.blockSizeBytes
                state.tails[entity.id] = tail
                state.totals[entity.id] = entity.totalBytes
                state.observer?(entity.id)
            }
            flight.markCommitted(expectedLength: expectedLength)
        } catch {
            if let delegate = activeDelegate {
                activeDelegate = nil
                delegate.cancel()
            }
            let fdToClose = writeFd
            writeFd = -1
            let unlinkPath = (tempCreated && !renamed) ? temp.path : nil
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                writeQueue.async {
                    if fdToClose >= 0 {
                        _ = Darwin.close(fdToClose)
                    }
                    if let unlinkPath {
                        _ = Darwin.unlink(unlinkPath)
                    }
                    continuation.resume()
                }
            }
            throw error
        }
    }
    private func isCancellationError(_ error: Error) -> Bool {
        if Task.isCancelled || error is CancellationError { return true }
        if let urlError = error as? URLError, urlError.code == .cancelled { return true }
        let nsError = error as NSError
        return nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled
    }
    private func performRefresh(_ entity: Entity, handler: UpstreamRefreshHandler) async -> UpstreamRefreshOutcome {
        switch await handler() {
        case .expired: return .expired
        case .transientFailure: return .transientFailure
        case .refreshed(let replacementURL, let replacementHeaders):
            do {
                let identified = try await identify(replacementURL, headers: replacementHeaders)
                guard identified.id == entity.id, identified.totalBytes == entity.totalBytes else {
                    refreshedDifferentEntities[entity.id] = RefreshedDifferentEntity(
                        entity: identified, url: replacementURL, headers: replacementHeaders
                    )
                    return .expired
                }
                prefetchSources[entity.id] = (replacementURL, replacementHeaders)
                coverageByEntity.withLock { $0.expired.remove(entity.id) }
                onUpstreamSwapped?(entity, replacementURL, replacementHeaders)
                return .refreshed(replacementURL, replacementHeaders)
            } catch is UpstreamStatusError { return .expired }
            catch { return .transientFailure }
        }
    }

    private func refreshUpstream(_ entity: Entity) async -> UpstreamRefreshOutcome {
        if Task.isCancelled { return .transientFailure }
        guard !closed, !clearing else { return .transientFailure }
        let operation: InflightOperation<UpstreamRefreshOutcome>
        if let existing = inflightRefreshes[entity.id] {
            operation = existing
        } else {
            guard let handler = refreshHandlers[entity.id] else { return .expired }
            operation = InflightOperation<UpstreamRefreshOutcome>()
            inflightRefreshes[entity.id] = operation
            operation.task = Task { [weak self, weak operation] in
                guard let self, let operation else { return }
                let outcome = await self.performRefresh(entity, handler: handler)
                await self.finishRefreshOperation(entity.id, operation: operation, result: .success(outcome))
            }
        }
        do { return try await awaitOperation(operation, key: .refresh(entity.id)) }
        catch { return .transientFailure }
    }
    private func touch(_ key: BlockKey) async throws {
        let instant = ContinuousClock.now
        if let last = lastTouches[key], last.duration(to: instant) < .seconds(30) { return }
        lastTouches[key] = instant
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        do {
            try await database.transaction { db in
                _ = try db.execute("UPDATE film_video_cache_blocks SET last_accessed_at_ms=? WHERE entity_id=? AND block_index=?", [.integer(now), .text(key.entityID), .integer(key.index)])
                _ = try db.execute("UPDATE film_video_cache_entities SET last_accessed_at_ms=? WHERE entity_id=?", [.integer(now), .text(key.entityID)])
            }
        } catch {
            if lastTouches[key] == instant { lastTouches.removeValue(forKey: key) }
            throw error
        }
    }

    private func loadStoredBytes() async throws {
        guard cachedStoredBytes == nil else { return }
        if let loadingStoredBytes { return try await loadingStoredBytes.value }
        let task = Task {
            defer { self.loadingStoredBytes = nil }
            self.cachedStoredBytes = try await self.database.read { db in
                try db.queryOne("SELECT COALESCE(SUM(stored_bytes), 0) FROM film_video_cache_entities") { try $0.int64(0) }!
            }
        }
        loadingStoredBytes = task
        try await task.value
    }

    private func evictIfNeeded() async throws {
        guard !closed, !clearing, limitBytes > 0 else { return }
        if evicting {
            evictionPending = true
            return
        }
        activeReads += 1
        defer { finishRead() }
        try await loadStoredBytes()
        guard !closed, !clearing, limitBytes > 0 else { return }
        if evicting {
            evictionPending = true
            return
        }
        guard let stored = cachedStoredBytes, stored > limitBytes else { return }
        evicting = true
        defer {
            evicting = false
            evictionPending = false
        }
        repeat {
            evictionPending = false
            try await loadStoredBytes()
            guard !closed, !clearing, limitBytes > 0, let currentStored = cachedStoredBytes, currentStored > limitBytes else { break }
            try await evict()
        } while evictionPending && !closed && !clearing && limitBytes > 0 && (cachedStoredBytes.map { $0 > limitBytes } ?? true)
    }

    private func readEvictionPage(excluding excludedIDs: [String]?, after cursor: EvictionCandidate?, limit: Int = 64) async throws -> [EvictionCandidate] {
        var clauses = ["pinned=0"]
        var bindings: [SQLiteValue] = []
        if let cursor {
            clauses.append("(last_accessed_at_ms,entity_id,block_index)>(?,?,?)")
            bindings.append(.integer(cursor.lastAccess))
            bindings.append(.text(cursor.key.entityID))
            bindings.append(.integer(cursor.key.index))
        }
        if let excludedIDs, !excludedIDs.isEmpty {
            let placeholders = Array(repeating: "?", count: excludedIDs.count).joined(separator: ",")
            clauses.append("entity_id NOT IN (\(placeholders))")
            for id in excludedIDs { bindings.append(.text(id)) }
        }
        bindings.append(.integer(limit))
        let sql = "SELECT entity_id,block_index,filename,byte_length,last_accessed_at_ms FROM film_video_cache_blocks WHERE \(clauses.joined(separator: " AND ")) ORDER BY last_accessed_at_ms,entity_id,block_index LIMIT ?"
        let queryBindings = bindings
        return try await database.read { db in
            try db.query(sql, queryBindings) { c in
                EvictionCandidate(key: BlockKey(entityID: try c.text(0), index: try c.integer(1)), filename: try c.text(2), length: try c.int64(3), lastAccess: try c.int64(4))
            }
        }
    }

    private func evictCandidate(_ candidate: EvictionCandidate) async throws -> Bool {
        guard !closed, !clearing, limitBytes > 0, let stored = cachedStoredBytes, stored > limitBytes else { return false }
        guard (shortVideoContext == nil || candidate.key.entityID != activeEntity?.id),
              readingBlocks[candidate.key] == nil,
              inflightBlocks[candidate.key] == nil else { return true }
        if let warming = warmingEntities[candidate.key.entityID] { try await warming.value }
        guard !closed, !clearing, limitBytes > 0, let storedAfterWarm = cachedStoredBytes, storedAfterWarm > limitBytes else { return false }
        guard (shortVideoContext == nil || candidate.key.entityID != activeEntity?.id),
              readingBlocks[candidate.key] == nil,
              inflightBlocks[candidate.key] == nil else { return true }
        let task = Task {
            defer { self.blockRemoval = nil }
            try await self.removeBlock(candidate)
        }
        blockRemoval = (candidate.key, task)
        try await task.value
        guard !closed, !clearing, limitBytes > 0, let remaining = cachedStoredBytes else { return false }
        return remaining > limitBytes
    }

    private func evict() async throws {
        guard !closed, !clearing, limitBytes > 0, let initialStored = cachedStoredBytes, initialStored > limitBytes else { return }
        guard let initialContext = shortVideoContext else {
            var cursor: EvictionCandidate?
            while !closed, !clearing, limitBytes > 0, let stored = cachedStoredBytes, stored > limitBytes {
                let rows = try await readEvictionPage(excluding: nil, after: cursor)
                guard !rows.isEmpty else { return }
                for candidate in rows {
                    guard try await evictCandidate(candidate) else { return }
                }
                if rows.count < 64 { return }
                cursor = rows.last
            }
            return
        }

        var protectedSeriesIDs = Set(initialContext.entityEpisodeOrders.keys)
        if let activeID = activeEntity?.id { protectedSeriesIDs.insert(activeID) }

        // Stage 1: Evict other films in LRU order using keyset cursor pagination.
        if protectedSeriesIDs.count <= 500 {
            let excluded = Array(protectedSeriesIDs)
            var cursor: EvictionCandidate?
            while !closed, !clearing, limitBytes > 0, let stored = cachedStoredBytes, stored > limitBytes {
                let rows = try await readEvictionPage(excluding: excluded, after: cursor)
                guard !rows.isEmpty else { break }
                for candidate in rows {
                    guard try await evictCandidate(candidate) else { return }
                }
                if rows.count < 64 { break }
                cursor = rows.last
            }
        } else {
            var cursor: EvictionCandidate?
            while !closed, !clearing, limitBytes > 0, let stored = cachedStoredBytes, stored > limitBytes {
                let rows = try await readEvictionPage(excluding: nil, after: cursor)
                guard !rows.isEmpty else { break }
                for candidate in rows where !protectedSeriesIDs.contains(candidate.key.entityID) {
                    guard try await evictCandidate(candidate) else { return }
                }
                if rows.count < 64 { break }
                cursor = rows.last
            }
        }

        guard !closed, !clearing, limitBytes > 0, let remainingAfterStage1 = cachedStoredBytes, remainingAfterStage1 > limitBytes else { return }

        // Stage 2: Evict current series blocks by rolling-window distance and opposite swipe side.
        let context = shortVideoContext ?? initialContext
        let seriesIDs = Set(context.entityEpisodeOrders.keys)
        guard !seriesIDs.isEmpty else { return }
        let rows: [EvictionCandidate]
        if seriesIDs.count <= 500 {
            let idList = Array(seriesIDs)
            let placeholders = Array(repeating: "?", count: idList.count).joined(separator: ",")
            let bindings = idList.map(SQLiteValue.text)
            rows = try await database.read { db in
                try db.query("SELECT entity_id,block_index,filename,byte_length,last_accessed_at_ms FROM film_video_cache_blocks WHERE pinned=0 AND entity_id IN (\(placeholders))", bindings) { c in
                    EvictionCandidate(key: BlockKey(entityID: try c.text(0), index: try c.integer(1)), filename: try c.text(2), length: try c.int64(3), lastAccess: try c.int64(4))
                }
            }
        } else {
            rows = try await database.read { db in
                try db.query("SELECT entity_id,block_index,filename,byte_length,last_accessed_at_ms FROM film_video_cache_blocks WHERE pinned=0", []) { c in
                    EvictionCandidate(key: BlockKey(entityID: try c.text(0), index: try c.integer(1)), filename: try c.text(2), length: try c.int64(3), lastAccess: try c.int64(4))
                }
            }
        }
        let activeID = activeEntity?.id
        let current = context.currentEpisodeOrder
        let preferredSide = context.swipeDirection < 0 ? 1 : -1
        let seriesCandidates = rows.filter { candidate in
            candidate.key.entityID != activeID &&
            seriesIDs.contains(candidate.key.entityID) &&
            readingBlocks[candidate.key] == nil &&
            inflightBlocks[candidate.key] == nil
        }.sorted { lhs, rhs in
            let leftOrder = context.entityEpisodeOrders[lhs.key.entityID] ?? current
            let rightOrder = context.entityEpisodeOrders[rhs.key.entityID] ?? current
            let leftDistance = abs(leftOrder - current), rightDistance = abs(rightOrder - current)
            if leftDistance != rightDistance { return leftDistance > rightDistance }
            let leftPreferred = (leftOrder - current).signum() == preferredSide
            let rightPreferred = (rightOrder - current).signum() == preferredSide
            if leftPreferred != rightPreferred { return leftPreferred }
            if lhs.lastAccess != rhs.lastAccess { return lhs.lastAccess < rhs.lastAccess }
            if lhs.key.index != rhs.key.index { return lhs.key.index > rhs.key.index }
            return lhs.key.entityID < rhs.key.entityID
        }
        for candidate in seriesCandidates {
            guard try await evictCandidate(candidate) else { return }
        }
    }

    private func removeBlock(_ candidate: EvictionCandidate) async throws {
        let key = candidate.key, length = candidate.length
        let keepParentEntity = activeEntity?.id == key.entityID
        let (deleted, entityRemoved) = try await database.transaction { db in
            guard try db.execute("DELETE FROM film_video_cache_blocks WHERE entity_id=? AND block_index=? AND pinned=0 AND last_accessed_at_ms=?", [.text(key.entityID), .integer(key.index), .integer(candidate.lastAccess)]) > 0 else { return (false, false) }
            _ = try db.execute("UPDATE film_video_cache_entities SET stored_bytes=stored_bytes-? WHERE entity_id=?", [.integer(length), .text(key.entityID)])
            let removed: Bool
            if keepParentEntity {
                removed = false
            } else {
                removed = try db.execute("DELETE FROM film_video_cache_entities WHERE entity_id=? AND stored_bytes=0 AND NOT EXISTS (SELECT 1 FROM film_video_cache_blocks WHERE entity_id=?)", [.text(key.entityID), .text(key.entityID)]) > 0
            }
            return (true, removed)
        }
        guard deleted else { return }
        if let stored = cachedStoredBytes {
            cachedStoredBytes = max(0, stored - length)
        }
        if activeEntity?.id == key.entityID, activeCenterBlock == key.index { activeCenterBlock = nil }
        lastTouches.removeValue(forKey: key)
        if entityRemoved { removeShortVideoEntityReferences(entityID: key.entityID) }
        coverageByEntity.withLock { state in state.blocks[key.entityID]?.remove(key.index); state.observer?(key.entityID) }
        let file = directory.appendingPathComponent(candidate.filename)
        try await Self.fileIO {
            guard Darwin.unlink(file.path) == 0 || errno == ENOENT else { throw Self.fileError() }
        }
    }

    private func repairCorruptBlock(entityID: String, index: Int) async throws {
        let key = BlockKey(entityID: entityID, index: index)
        if let removal = blockRemoval, removal.key == key {
            try await removal.task.value
        }
        let filename = "\(entityID)-\(index).block"
        let file = directory.appendingPathComponent(filename)
        try await Self.fileIO {
            if Darwin.unlink(file.path) != 0 && errno != ENOENT { throw Self.fileError() }
        }
        let deletedLength: Int64 = try await database.transaction { db in
            let recorded = try db.queryOne(
                "SELECT byte_length FROM film_video_cache_blocks WHERE entity_id=? AND block_index=?",
                [.text(entityID), .integer(index)]
            ) { try $0.int64(0) }
            guard let recorded else { return 0 }
            _ = try db.execute(
                "DELETE FROM film_video_cache_blocks WHERE entity_id=? AND block_index=?",
                [.text(entityID), .integer(index)]
            )
            _ = try db.execute(
                "UPDATE film_video_cache_entities SET stored_bytes=MAX(0, stored_bytes-?) WHERE entity_id=?",
                [.integer(recorded), .text(entityID)]
            )
            return recorded
        }
        if deletedLength > 0, let stored = cachedStoredBytes {
            cachedStoredBytes = max(0, stored - deletedLength)
        }
        lastTouches.removeValue(forKey: key)
        if activeEntity?.id == entityID, activeCenterBlock == index { activeCenterBlock = nil }
        coverageByEntity.withLock { state in state.blocks[entityID]?.remove(index); state.observer?(entityID) }
    }

    fileprivate nonisolated static func fileIO<T: Sendable>(_ action: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            fileQueue.async { continuation.resume(with: Result(catching: action)) }
        }
    }

    private nonisolated static func openCachedBlockFile(_ file: URL, expectedFileLength: Int64) async throws -> Int32 {
        try await fileIO {
            let fd = Darwin.open(file.path, O_RDONLY)
            guard fd >= 0 else { throw fileError() }
            var info = stat()
            guard Darwin.fstat(fd, &info) == 0 else {
                let err = fileError()
                _ = Darwin.close(fd)
                throw err
            }
            guard Int64(info.st_size) == expectedFileLength else {
                _ = Darwin.close(fd)
                throw CacheError.incompleteBlock
            }
            return fd
        }
    }

    private nonisolated static func openReadOnlyFile(_ file: URL) async throws -> Int32 {
        try await fileIO {
            let fd = Darwin.open(file.path, O_RDONLY)
            guard fd >= 0 else { throw fileError() }
            return fd
        }
    }

    fileprivate nonisolated static func preadChunk(fd: Int32, offset: Int64, length: Int) async throws -> Data {
        try await fileIO {
            var data = Data(count: length)
            let bytesRead = try data.withUnsafeMutableBytes { buffer -> Int in
                guard let base = buffer.baseAddress else { return 0 }
                var read = 0
                while read < length {
                    let count = Darwin.pread(fd, base.advanced(by: read), length - read, off_t(offset + Int64(read)))
                    if count < 0 {
                        if errno == EINTR { continue }
                        throw fileError()
                    }
                    if count == 0 {
                        break
                    }
                    read += count
                }
                return read
            }
            guard bytesRead == length else { throw CacheError.incompleteBlock }
            return data
        }
    }

    fileprivate nonisolated static func fileError() -> NSError { NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    fileprivate enum CacheError: Error { case rangeUnsupported, closed, invalidLimit, incompleteBlock }
    private struct RangeResult { let data: Data; let total: Int64?; let type: String }
    private static func range(_ url: URL, _ start: Int64, _ end: Int64, _ headers: [String: String], _ session: URLSession) async throws -> RangeResult {
        let hasAcceptEncoding = headers.keys.contains { $0.caseInsensitiveCompare("Accept-Encoding") == .orderedSame }
        var cursor = start
        var resolvedTotal: Int64?
        var targetEnd = end
        var contentType = ""
        var assembled = Data()
        while cursor <= targetEnd {
            try Task.checkCancellation()
            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.setValue("bytes=\(cursor)-\(targetEnd)", forHTTPHeaderField: "Range")
            if !hasAcceptEncoding {
                request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            }
            for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw CacheError.rangeUnsupported }
            if [401, 403, 410].contains(http.statusCode) { throw UpstreamStatusError(statusCode: http.statusCode) }
            guard http.statusCode == 206 else { throw CacheError.rangeUnsupported }
            let contentRange = http.value(forHTTPHeaderField: "Content-Range")
            guard let parts = contentRange?.split(separator: " ").last?.split(separator: "/"), parts.count == 2,
                  let total = Int64(parts[1]), total > 0 else { throw CacheError.rangeUnsupported }
            if let existingTotal = resolvedTotal {
                guard existingTotal == total else { throw CacheError.rangeUnsupported }
            } else {
                resolvedTotal = total
                targetEnd = min(end, total - 1)
                guard cursor <= targetEnd else { throw CacheError.rangeUnsupported }
                contentType = http.value(forHTTPHeaderField: "Content-Type") ?? ""
            }
            let interval = parts[0].split(separator: "-")
            guard interval.count == 2,
                  let actualStart = Int64(interval[0]), let actualEnd = Int64(interval[1]),
                  actualStart == cursor, actualEnd >= cursor, actualEnd <= targetEnd,
                  Int64(data.count) == actualEnd - actualStart + 1 else { throw CacheError.rangeUnsupported }
            if assembled.isEmpty && actualEnd == targetEnd {
                return RangeResult(data: data, total: total, type: contentType)
            }
            if assembled.isEmpty {
                assembled.reserveCapacity(Int(targetEnd - start + 1))
            }
            assembled.append(data)
            cursor = actualEnd + 1
        }
        return RangeResult(data: assembled, total: resolvedTotal, type: contentType)
    }
}
