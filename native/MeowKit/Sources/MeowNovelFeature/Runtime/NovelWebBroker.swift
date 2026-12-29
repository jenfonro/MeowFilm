import Foundation
import MeowRuntime

public struct NovelWebRequest: Equatable, Sendable {
    public var id: String
    public var installationId: String
    public var callId: String?
    public var mode: String
    public var request: RuntimeValue
    static func parse(_ value: RuntimeValue) throws -> NovelWebRequest {
        guard let id = value["id"].string, let installation = value["installationId"].string,
              let mode = value["mode"].string else { throw NovelError.invalidResponse }
        return .init(id: id, installationId: installation, callId: value["callId"].string, mode: mode, request: value["request"])
    }
}

/// The runtime owns validity and Cookie writeback. Observation lives only while
/// a source operation can require a native Web interaction.
@MainActor
public final class NovelWebBroker {
    @TaskLocal public static var currentOwner: UUID?
    public var present: ((NovelWebRequest) async throws -> RuntimeValue)?
    public var onError: ((String) -> Void)?
    public private(set) var isPresenting = false
    private let runtime: NovelRuntime
    private var observation: Task<Void, Never>?
    private var events: RuntimeHTTPEvents?
    private let sessionID = UUID()
    private var interaction: Task<Void, Never>?
    private var current: String?
    private var latestRequests: [(request: NovelWebRequest, owner: UUID?)] = []
    private var cancellingIDs = Set<String>()
    private var answeredIDs = Set<String>()
    private var running: [UUID: Task<Void, Never>] = [:]
    private var closed = false
    private var started = false
    private var owners = Set<UUID>()
    private var unscopedOwners = Set<UUID>()
    private let legacyOwner = UUID()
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
        guard observation == nil, !closed, !owners.isEmpty || !unscopedOwners.isEmpty else { return }
        observation = Task { [weak self] in
            guard let self else { return }
            defer {
                observation = nil
                if Task.isCancelled, (!owners.isEmpty || !unscopedOwners.isEmpty), !closed { Task { [weak self, runtime] in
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
                    var requests: [(NovelWebRequest, UUID?)] = []
                    for request in try values.map(NovelWebRequest.parse) {
                        let owner: UUID?
                        if let callId = request.callId { owner = await runtime.ownerID(forCallId: callId) }
                        else { owner = nil }
                        requests.append((request, owner))
                    }
                    try Task.checkCancellation()
                    latestRequests = requests
                    answeredIDs.formIntersection(requests.map { $0.0.id })
                    scheduleNext()
                }
                latestRequests.removeAll(); interaction?.cancel()
            } catch is CancellationError { }
            catch {
                if !closed, !Task.isCancelled {
                    latestRequests.removeAll(); interaction?.cancel(); onError?(error.localizedDescription)
                    if !owners.isEmpty || !unscopedOwners.isEmpty { Task { [weak self, runtime] in if await runtime.hasActiveCalls() { self?.activate() } } }
                }
            }
            if let events { await events.cancel(); self.events = nil }
        }
    }
    private func accepts(_ entry: (request: NovelWebRequest, owner: UUID?)) -> Bool {
        if let owner = entry.owner { return owners.contains(owner) }
        return entry.request.callId == nil && !unscopedOwners.isEmpty
    }
    private func scheduleNext() {
        guard !closed else { return }
        if let current, !latestRequests.contains(where: { $0.request.id == current && accepts($0) }) {
            interaction?.cancel()
        }
        for entry in latestRequests {
            let request = entry.request
            guard request.id != current, !answeredIDs.contains(request.id), !cancellingIDs.contains(request.id) else { continue }
            if !accepts(entry) || present == nil {
                cancelStaleInBackground(request)
            } else if current == nil, let present {
                begin(request, using: present)
            }
        }
    }
    private func cancelStaleInBackground(_ request: NovelWebRequest) {
        guard cancellingIDs.insert(request.id).inserted else { return }
        let taskID = UUID()
        running[taskID] = Task { [weak self] in
            guard let self else { return }
            defer { running[taskID] = nil; cancellingIDs.remove(request.id) }
            await respond(request, fields: ["id": .string(request.id), "cancelled": .bool(true)])
        }
    }
    private func respond(_ request: NovelWebRequest, fields: RuntimeObject) async {
        let receipt = await Task { try await self.runtime.call("web.respond", .object(fields)) }.result
        guard latestRequests.contains(where: { $0.request.id == request.id }) else { return }
        answeredIDs.insert(request.id)
        if case .failure(let error) = receipt, !(error is CancellationError), !closed,
           ![RuntimeHTTPError.remote("STALE_SOURCE"), .remote("STALE_SESSION")].contains(error as? RuntimeHTTPError ?? .invalidResponse) {
            onError?(error.localizedDescription)
        }
    }
    private func begin(_ request: NovelWebRequest, using present: @escaping (NovelWebRequest) async throws -> RuntimeValue) {
        let taskID = UUID(); current = request.id
        interaction = Task { [weak self] in
            guard let self else { return }
            defer {
                running[taskID] = nil
                if current == request.id { current = nil; interaction = nil }
                scheduleNext()
            }
            let fields: RuntimeObject
            do {
                isPresenting = true
                defer { isPresenting = false }
                let value = try await present(request)
                try Task.checkCancellation()
                guard !closed, latestRequests.contains(where: { $0.request.id == request.id && accepts($0) }) else {
                    throw CancellationError()
                }
                fields = ["id": .string(request.id), "result": value]
            } catch {
                // Cancellation never returns a Cookie-bearing result.
                fields = ["id": .string(request.id), "cancelled": .bool(true)]
                if !(error is CancellationError), !closed { onError?(error.localizedDescription) }
            }
            // A UI task may already be cancelled. The accepted cancellation
            // response still has to reach the runtime owner and finish.
            await respond(request, fields: fields)
        }
        running[taskID] = interaction
    }
    public func setActive(_ active: Bool, owner: UUID, installationIDs: Set<String>? = nil) {
        if active {
            owners.insert(owner)
            if installationIDs == nil { unscopedOwners.insert(owner) } else { unscopedOwners.remove(owner) }
        } else { owners.remove(owner); unscopedOwners.remove(owner) }
        guard !closed else { return }
        scheduleNext()
        if owners.isEmpty { stopObservation() }
        else if observation == nil { activate() }
    }
    public func suspend() { setActive(false, owner: legacyOwner) }
    public func resume() { setActive(true, owner: legacyOwner) }
    private func stopObservation() {
        observation?.cancel(); interaction?.cancel(); latestRequests.removeAll()
    }
    public func close() async {
        guard !closed else { return }; closed = true
        await runtime.setActivityHandler(nil)
        owners.removeAll(); unscopedOwners.removeAll(); stopObservation()
        if let events { await events.cancel() }
        await observation?.value
        for task in Array(running.values) { await task.value }
        observation = nil; events = nil; interaction = nil; running.removeAll(); present = nil
    }
}
