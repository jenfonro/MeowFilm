import Foundation
import MeowRuntime

public struct NovelWebRequest: Equatable, Sendable {
    public var id: String
    public var installationId: String
    public var mode: String
    public var request: RuntimeValue
    static func parse(_ value: RuntimeValue) throws -> NovelWebRequest {
        guard let id = value["id"].string, let installation = value["installationId"].string,
              let mode = value["mode"].string else { throw NovelError.invalidResponse }
        return .init(id: id, installationId: installation, mode: mode, request: value["request"])
    }
}

/// The runtime owns validity and Cookie writeback. Observation lives only while
/// a source operation can require a native Web interaction.
@MainActor
public final class NovelWebBroker {
    public var present: ((NovelWebRequest) async throws -> RuntimeValue)?
    public var onError: ((String) -> Void)?
    public private(set) var isPresenting = false
    private let runtime: NovelRuntime
    private var observation: Task<Void, Never>?
    private var events: RuntimeHTTPEvents?
    private let sessionID = UUID()
    private var interaction: Task<Void, Never>?
    private var current: String?
    private var valid: Set<String> = []
    private var running: [UUID: Task<Void, Never>] = [:]
    private var closed = false
    private var started = false
    private var suspended = false
    public init(runtime: NovelRuntime) { self.runtime = runtime }
    public func start() async {
        guard !started, !closed else { return }; started = true
        await runtime.setActivityHandler { [weak self] active in
            Task { @MainActor [weak self] in
                if active { self?.activate() } else { self?.stopObservation() }
            }
        }
        if await runtime.hasActiveCalls() { activate() }
    }
    private func activate() {
        guard observation == nil, !closed, !suspended else { return }
        observation = Task { [weak self] in
            guard let self else { return }
            defer {
                observation = nil
                if Task.isCancelled, !suspended, !closed { Task { [weak self, runtime] in
                    if await runtime.hasActiveCalls() { self?.activate() }
                } }
            }
            do {
                let stream = try await runtime.events(sessionID: sessionID)
                if Task.isCancelled { await stream.cancel(); return }
                events = stream
                for try await result in stream {
                    try Task.checkCancellation()
                    guard let values = result["requests"].array else { throw NovelError.invalidResponse }
                    let requests = try values.map(NovelWebRequest.parse)
                    valid = Set(requests.map(\.id))
                    if let current, !valid.contains(current) { interaction?.cancel() }
                    if current == nil, let next = requests.first {
                        if let present { begin(next, using: present) }
                        else { cancelPending(next) }
                    }
                }
                valid.removeAll(); interaction?.cancel()
            } catch is CancellationError { }
            catch {
                if !closed, !Task.isCancelled {
                    suspended = true
                    valid.removeAll(); interaction?.cancel(); onError?(error.localizedDescription)
                }
            }
            if let events { await events.cancel(); self.events = nil }
        }
    }
    private func cancelPending(_ request: NovelWebRequest) {
        let taskID = UUID(); current = request.id
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                running[taskID] = nil
                if current == request.id { current = nil }
            }
            let fields: RuntimeObject = ["id": .string(request.id), "cancelled": .bool(true)]
            let receipt = await Task { try await runtime.call("web.respond", .object(fields)) }.result
            if case .failure(let error) = receipt, !(error is CancellationError),
               !closed, valid.contains(request.id),
               (error as? RuntimeHTTPError) != .remote("STALE_SOURCE") { onError?(error.localizedDescription) }
        }
        running[taskID] = task
    }
    private func begin(_ request: NovelWebRequest, using present: @escaping (NovelWebRequest) async throws -> RuntimeValue) {
        let taskID = UUID(); current = request.id
        interaction = Task { [weak self] in
            guard let self else { return }
            defer {
                running[taskID] = nil
                if current == request.id { current = nil; interaction = nil }
            }
            let fields: RuntimeObject
            do {
                isPresenting = true
                defer { isPresenting = false }
                let value = try await present(request)
                try Task.checkCancellation()
                guard !closed, valid.contains(request.id), await runtime.hasActiveCalls() else { return }
                try Task.checkCancellation()
                guard !closed, valid.contains(request.id) else { return }
                fields = ["id": .string(request.id), "result": value]
            } catch {
                // Cancellation never returns a Cookie-bearing result.
                fields = ["id": .string(request.id), "cancelled": .bool(true)]
                if !(error is CancellationError), !closed { onError?(error.localizedDescription) }
            }
            // A UI task may already be cancelled. The accepted cancellation
            // response still has to reach the runtime owner and finish.
            let receipt = await Task { try await runtime.call("web.respond", .object(fields)) }.result
            if case .failure(let error) = receipt, !(error is CancellationError),
               !closed, valid.contains(request.id),
               (error as? RuntimeHTTPError) != .remote("STALE_SOURCE") { onError?(error.localizedDescription) }
        }
        running[taskID] = interaction
    }
    public func suspend() {
        suspended = true
        stopObservation()
    }
    private func stopObservation() {
        observation?.cancel(); interaction?.cancel(); valid.removeAll()
    }
    public func resume() {
        guard !closed else { return }
        suspended = false
        Task { [weak self, runtime] in
            if await runtime.hasActiveCalls() { self?.activate() }
        }
    }
    public func close() async {
        guard !closed else { return }; closed = true
        await runtime.setActivityHandler(nil)
        suspend()
        if let events { await events.cancel() }
        await observation?.value
        for task in Array(running.values) { await task.value }
        observation = nil; events = nil; interaction = nil; running.removeAll(); present = nil
    }
}
