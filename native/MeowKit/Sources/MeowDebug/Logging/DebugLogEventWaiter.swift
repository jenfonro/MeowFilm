import Foundation
import Darwin

public enum DebugLogEventWaiter {
    public static func waitForEvent(
        logger: DebugLogger,
        logsDirectory: URL,
        categories: Set<String>?,
        sinceSeq: Int64?,
        timeoutMs: Int,
        matches: @escaping @Sendable (DebugJSONValue) -> Bool
    ) async -> DebugJSONValue? {
        let wait = LogEventWait(logger: logger, directory: logsDirectory, categories: categories,
                                sinceSeq: sinceSeq, matches: matches)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { wait.start($0, timeoutMs: timeoutMs) }
        } onCancel: { wait.cancel() }
    }
}

/// All cursor, subscription and completion state belongs to this serial queue.
private final class LogEventWait: @unchecked Sendable {
    private struct Cursor {
        let descriptor: Int32
        let source: DispatchSourceFileSystemObject
        var offset: Int64 = 0
    }
    private let queue = DispatchQueue(label: "dev.meowfilm.debug.log-wait", qos: .utility)
    private let logger: DebugLogger
    private let directory: URL
    private let categories: Set<String>?
    private let sinceSeq: Int64?
    private let waitStartedTS = DebugTimestamp.iso8601UTC(Date())
    private let matches: @Sendable (DebugJSONValue) -> Bool
    private var continuation: CheckedContinuation<DebugJSONValue?, Never>?
    private var subscription: UUID?
    private var directorySource: DispatchSourceFileSystemObject?
    private var files: [URL: Cursor] = [:]
    private var timeout: DispatchSourceTimer?
    private var finished = false

    init(logger: DebugLogger, directory: URL, categories: Set<String>?, sinceSeq: Int64?,
         matches: @escaping @Sendable (DebugJSONValue) -> Bool) {
        self.logger = logger; self.directory = directory; self.categories = categories
        self.sinceSeq = sinceSeq; self.matches = matches
    }

    func start(_ continuation: CheckedContinuation<DebugJSONValue?, Never>, timeoutMs: Int) {
        queue.async { [self] in
            guard !finished else { continuation.resume(returning: nil); return }
            self.continuation = continuation
            subscription = logger.subscribe { [weak self] record in
                guard record.proc == "app", let self else { return }
                self.queue.async { self.accept(record.json, isBaseline: false) }
            }
            do {
                let descriptor = try openFile(directory, flags: O_EVTONLY | O_CLOEXEC)
                let source = DispatchSource.makeFileSystemObjectSource(
                    fileDescriptor: descriptor, eventMask: [.write, .extend, .rename, .delete], queue: queue)
                source.setEventHandler { [weak self] in self?.scan() }
                source.setCancelHandler { _ = Darwin.close(descriptor) }
                directorySource = source
                source.resume()
                let timer = DispatchSource.makeTimerSource(queue: queue)
                timer.schedule(deadline: .now() + .milliseconds(timeoutMs))
                timer.setEventHandler { [weak self] in self?.finish(nil) }
                timeout = timer
                timer.resume()
                // Register first, then scan: app callbacks and vnode events that
                // race the baseline are queued and cannot fall through a gap.
                scan(isBaseline: true)
            } catch { fail(error) }
        }
    }

    func cancel() { queue.async { self.finish(nil) } }

    private func scan(isBaseline: Bool = false) {
        guard !finished else { return }
        do {
            let urls = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "jsonl" }
            var baseline: [URL: [DebugJSONValue]] = [:]
            for url in urls {
                if let categories, !categories.contains(url.deletingPathExtension().lastPathComponent) { continue }
                if files[url] == nil {
                    let descriptor = try openFile(url, flags: O_RDONLY | O_CLOEXEC)
                    let source = DispatchSource.makeFileSystemObjectSource(
                        fileDescriptor: descriptor, eventMask: [.write, .extend], queue: queue)
                    source.setEventHandler { [weak self] in _ = self?.read(url) }
                    source.setCancelHandler { _ = Darwin.close(descriptor) }
                    files[url] = Cursor(descriptor: descriptor, source: source)
                    source.resume()
                }
                let values = read(url, isBaseline: isBaseline)
                if isBaseline { baseline[url] = values }
                if finished { return }
            }
            if isBaseline {
                // sinceSeq belongs to App, including when only a Node category
                // was requested. Unselected files supply only the App cutoff;
                // they are neither watched nor considered matching candidates.
                var appRecords = baseline.values.flatMap { $0 }.filter { $0["proc"]?.stringValue == "app" }
                if let sinceSeq, sinceSeq > 0 {
                    for url in urls where baseline[url] == nil {
                        let descriptor = try openFile(url, flags: O_RDONLY | O_CLOEXEC)
                        defer { _ = Darwin.close(descriptor) }
                        var offset: Int64 = 0
                        appRecords.append(contentsOf: try readLines(descriptor, offset: &offset)
                            .filter { $0["proc"]?.stringValue == "app" })
                    }
                }
                acceptBaseline(baseline, appRecords: appRecords)
            }
        } catch { fail(error) }
    }

    @discardableResult
    private func read(_ url: URL, isBaseline: Bool = false) -> [DebugJSONValue] {
        guard !finished, var cursor = files[url] else { return [] }
        do {
            let values = try readLines(cursor.descriptor, offset: &cursor.offset)
            // Commit consumption before accept can finish and release cursors.
            files[url] = cursor
            if !isBaseline {
                for value in values {
                    accept(value, isBaseline: false)
                    if finished { break }
                }
            }
            return values
        } catch { fail(error) }
        return []
    }

    private func readLines(_ descriptor: Int32, offset: inout Int64) throws -> [DebugJSONValue] {
        var status = stat()
        guard fstat(descriptor, &status) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno)!) }
        if status.st_size < offset { offset = 0 }
        var bytes = Data(), buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = pread(descriptor, &buffer, buffer.count, offset + Int64(bytes.count))
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno)!) }
            if count == 0 { break }
            bytes.append(contentsOf: buffer.prefix(count))
        }
        var values: [DebugJSONValue] = []
        var start = bytes.startIndex
        while let newline = bytes[start...].firstIndex(of: 10) {
            let lineData = bytes.subdata(in: start..<newline)
            start = bytes.index(after: newline)
            if String(data: lineData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true {
                continue
            }
            do { values.append(try DebugJSONValue.decode(data: lineData)) }
            catch { DebugRuntime.logError(.diagnostics, sub: "log.wait", event: "malformed_line", error: error) }
        }
        offset += Int64(start)
        return values
    }

    private func acceptBaseline(_ baseline: [URL: [DebugJSONValue]], appRecords: [DebugJSONValue]) {
        let appCutoffTS = appRecords.compactMap { value -> String? in
            guard let sinceSeq, let seq = value["seq"]?.intValue, Int64(seq) <= sinceSeq else { return nil }
            return value["ts"]?.stringValue
        }.max()
        for values in baseline.values {
            let fileHasApp = values.contains { $0["proc"]?.stringValue == "app" }
            let lastAppBeforeCutoff = values.lastIndex { value in
                guard value["proc"]?.stringValue == "app", let sinceSeq,
                      let seq = value["seq"]?.intValue else { return false }
                return Int64(seq) <= sinceSeq
            }
            for (index, value) in values.enumerated() {
                let nodeAfterCutoff: Bool
                if let sinceSeq {
                    if sinceSeq <= 0 { nodeAfterCutoff = true }
                    else if fileHasApp { nodeAfterCutoff = lastAppBeforeCutoff.map { index > $0 } ?? true }
                    else if let appCutoffTS {
                        nodeAfterCutoff = value["ts"]?.stringValue.map { $0 >= appCutoffTS } ?? false
                    } else if appRecords.isEmpty {
                        nodeAfterCutoff = value["seq"]?.intValue.map { Int64($0) > sinceSeq } ?? false
                    } else { nodeAfterCutoff = true }
                } else {
                    nodeAfterCutoff = value["ts"]?.stringValue.map { $0 >= waitStartedTS } ?? false
                }
                accept(value, isBaseline: true, nodeAfterCutoff: nodeAfterCutoff)
                if finished { return }
            }
        }
    }

    private func accept(_ value: DebugJSONValue, isBaseline: Bool, nodeAfterCutoff: Bool = true) {
        guard !finished,
              value["proc"]?.stringValue == "app" || value["proc"]?.stringValue == "node" else { return }
        if let categories {
            guard let category = value["cat"]?.stringValue, categories.contains(category) else { return }
        }
        if value["proc"]?.stringValue == "app", let sinceSeq {
            guard let seq = value["seq"]?.intValue, Int64(seq) > sinceSeq else { return }
        }
        if value["proc"]?.stringValue == "node", isBaseline, !nodeAfterCutoff { return }
        if matches(value) { finish(value) }
    }

    private func openFile(_ url: URL, flags: Int32) throws -> Int32 {
        let descriptor = Darwin.open(url.path, flags)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno)!) }
        return descriptor
    }

    private func fail(_ error: Error) {
        DebugRuntime.logError(.diagnostics, sub: "log.wait", event: "failed", error: error)
        finish(nil)
    }

    private func finish(_ value: DebugJSONValue?) {
        guard !finished else { return }
        finished = true
        if let subscription { logger.unsubscribe(subscription) }
        subscription = nil
        timeout?.cancel(); timeout = nil
        directorySource?.cancel(); directorySource = nil
        for cursor in files.values { cursor.source.cancel() }
        files.removeAll()
        let pending = continuation; continuation = nil
        pending?.resume(returning: value)
    }
}
