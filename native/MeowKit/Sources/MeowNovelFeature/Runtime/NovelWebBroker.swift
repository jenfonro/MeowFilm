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
    private var owners: [UUID: Set<String>] = [:]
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
                    let requests = try values.map(NovelWebRequest.parse)
                    let activeInstallations = Set(owners.values.flatMap { $0 })
                    let acceptsAllInstallations = !unscopedOwners.isEmpty
                    let accepted = requests.filter { acceptsAllInstallations || activeInstallations.contains($0.installationId) }
                    valid = Set(accepted.map(\.id))
                    if let current, !valid.contains(current) { interaction?.cancel() }
                    if current == nil, let next = accepted.first {
                        if let present { begin(next, using: present) }
                        else { cancelPending(next) }
                    }
                }
                valid.removeAll(); interaction?.cancel()
            } catch is CancellationError { }
            catch {
                if !closed, !Task.isCancelled {
                    valid.removeAll(); interaction?.cancel(); onError?(error.localizedDescription)
                    if !owners.isEmpty || !unscopedOwners.isEmpty { Task { [weak self, runtime] in if await runtime.hasActiveCalls() { self?.activate() } } }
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
            let receipt = await Task { try await self.runtime.call("web.respond", .object(fields)) }.result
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
            let receipt = await Task { try await self.runtime.call("web.respond", .object(fields)) }.result
            if case .failure(let error) = receipt, !(error is CancellationError),
               !closed, valid.contains(request.id),
               (error as? RuntimeHTTPError) != .remote("STALE_SOURCE") { onError?(error.localizedDescription) }
        }
        running[taskID] = interaction
    }
    public func setActive(_ active: Bool, owner: UUID, installationIDs: Set<String>? = nil) {
        if active {
            if let installationIDs { owners[owner] = installationIDs; unscopedOwners.remove(owner) }
            else { owners.removeValue(forKey: owner); unscopedOwners.insert(owner) }
        } else { owners.removeValue(forKey: owner); unscopedOwners.remove(owner) }
        guard !closed else { return }
        if owners.isEmpty && unscopedOwners.isEmpty { stopObservation() }
        else if observation == nil { activate() }
    }
    public func suspend() { setActive(false, owner: legacyOwner) }
    public func resume() { setActive(true, owner: legacyOwner) }
    private func stopObservation() {
        observation?.cancel(); interaction?.cancel(); valid.removeAll()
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
