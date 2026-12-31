import Foundation
import MeowDebug
import MeowRuntime
#if os(iOS)
import UIKit
#endif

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
    private var runningRequests = Set<String>()
    private var closed = false
    private var started = false
    private var owners = Set<UUID>()
    private var interactiveOwners = Set<UUID>()
    private var unscopedOwners = Set<UUID>()
    #if os(iOS)
    private var silentRunner: NovelSilentWebRunner?
    #endif
    private let legacyOwner = UUID()
    public init(runtime: NovelRuntime) { self.runtime = runtime }
    #if os(iOS)
    public func installSilentRunner(window: UIWindow?, rules: NovelRuleProcessor) {
        silentRunner = window.map { NovelSilentWebRunner(window: $0, rules: rules) }
    }
    #endif
    public func start() async {
        guard !started, !closed else { return }; started = true
        await runtime.setActivityHandler { [weak self] active in
            Task { @MainActor [weak self] in
                if active { self?.activate() } else { self?.stopObservation() }
            }
        }
        if await runtime.hasActiveCalls() { activate() }
    }
    private static let reconnectBackoffMs: [Int] = [300, 1000, 2000]
    private static func isTransientStreamError(_ error: Error) -> Bool {
        guard let httpError = error as? RuntimeHTTPError else { return false }
        switch httpError {
        case .connectionFailed, .timeout:
            return true
        default:
            return false
        }
    }
    private func activate() {
        guard observation == nil, !closed, !owners.isEmpty || !unscopedOwners.isEmpty else { return }
        observation = Task { [weak self] in
            guard let self else { return }
            var attempt = 0
            defer {
                observation = nil
                if Task.isCancelled, (!owners.isEmpty || !unscopedOwners.isEmpty), !closed {
                    Task { [weak self, runtime] in
                        if await runtime.hasActiveCalls() { self?.activate() }
                    }
                }
            }
            while !closed && !Task.isCancelled && (!owners.isEmpty || !unscopedOwners.isEmpty) {
                var activeStream: RuntimeHTTPEvents?
                do {
                    let stream = try await runtime.events(sessionID: sessionID)
                    if Task.isCancelled || closed {
                        await stream.cancel()
                        return
                    }
                    activeStream = stream
                    events = stream
                    attempt = 0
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
                    latestRequests.removeAll()
                    interaction?.cancel()
                    events = nil
                    activeStream = nil
                    await stream.cancel()
                    return
                } catch is CancellationError {
                    if let stream = activeStream {
                        events = nil
                        await stream.cancel()
                    }
                    return
                } catch {
                    if let stream = activeStream {
                        events = nil
                        await stream.cancel()
                    }
                    guard !closed, !Task.isCancelled else { return }
                    latestRequests.removeAll()
                    interaction?.cancel()
                    if !NovelError.isCancelled(error) {
                        DebugRuntime.logError(.novel, sub: "web.events", event: "stream.failed", error: error, level: .warn)
                    }
                    guard Self.isTransientStreamError(error),
                          !owners.isEmpty || !unscopedOwners.isEmpty else { return }
                    let delayMs = Self.reconnectBackoffMs[min(attempt, Self.reconnectBackoffMs.count - 1)]
                    attempt += 1
                    do {
                        try await Task.sleep(for: .milliseconds(delayMs))
                    } catch {
                        return
                    }
                    guard !closed, !Task.isCancelled,
                          !owners.isEmpty || !unscopedOwners.isEmpty,
                          await runtime.hasActiveCalls() else { return }
                }
            }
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
            guard request.id != current, !runningRequests.contains(request.id), !answeredIDs.contains(request.id), !cancellingIDs.contains(request.id) else { continue }
            let permitsInteraction = entry.owner.map { interactiveOwners.contains($0) } ?? !unscopedOwners.isEmpty
            if !accepts(entry) || (!Self.isAutomatic(request.mode) && !permitsInteraction) || (request.mode.lowercased() == "login" && present == nil) {
                cancelStaleInBackground(request)
                continue
            }
            #if os(iOS)
            if Self.isAutomatic(request.mode), let silentRunner {
                begin(request, serial: false) { try await silentRunner.run($0) }
                continue
            }
            #endif
            if current == nil, let present { begin(request, serial: true, using: present) }
            else if current == nil { cancelStaleInBackground(request) }
        }
    }
    private static func isAutomatic(_ mode: String) -> Bool {
        #if os(iOS)
        return ["request", "rule", "webview", "webviewajax", "webviewgetsource", "webviewgetoverrideurl"].contains(mode.lowercased())
        #else
        return false
        #endif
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
        if case .failure(let error) = receipt, !NovelError.isCancelled(error), !closed {
            let ignored: Bool
            if let novelError = error as? NovelError, novelError == .closed {
                ignored = true
            } else if let httpError = error as? RuntimeHTTPError {
                switch httpError {
                case .closed, .cancelled, .remote("STALE_SOURCE"), .remote("STALE_SESSION"):
                    ignored = true
                default:
                    ignored = false
                }
            } else {
                ignored = false
            }
            if !ignored {
                onError?(error.localizedDescription)
            }
        }
    }
    private func begin(_ request: NovelWebRequest, serial: Bool, using present: @escaping (NovelWebRequest) async throws -> RuntimeValue) {
        let taskID = UUID(); runningRequests.insert(request.id)
        if serial { current = request.id }
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                running[taskID] = nil
                runningRequests.remove(request.id)
                if serial, current == request.id { current = nil; interaction = nil }
                scheduleNext()
            }
            let fields: RuntimeObject
            do {
                if serial { isPresenting = true }
                defer { if serial { isPresenting = false } }
                let value = try await present(request)
                try Task.checkCancellation()
                guard !closed, latestRequests.contains(where: { $0.request.id == request.id && self.accepts($0) }) else {
                    throw CancellationError()
                }
                fields = ["id": .string(request.id), "result": value]
            } catch {
                // Cancellation never returns a Cookie-bearing result.
                fields = ["id": .string(request.id), "cancelled": .bool(true)]
                if !(NovelError.isCancelled(error)), !closed { onError?(error.localizedDescription) }
            }
            // A UI task may already be cancelled. The accepted cancellation
            // response still has to reach the runtime owner and finish.
            await respond(request, fields: fields)
        }
        running[taskID] = task
        if serial { interaction = task }
    }
    public func setActive(_ active: Bool, owner: UUID, installationIDs: Set<String>? = nil, allowInteractive: Bool = true) {
        if active {
            owners.insert(owner)
            if allowInteractive { interactiveOwners.insert(owner) } else { interactiveOwners.remove(owner) }
            if installationIDs == nil { unscopedOwners.insert(owner) } else { unscopedOwners.remove(owner) }
        } else { owners.remove(owner); unscopedOwners.remove(owner); interactiveOwners.remove(owner) }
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
        owners.removeAll(); unscopedOwners.removeAll(); interactiveOwners.removeAll(); stopObservation()
        if let events { await events.cancel() }
        await observation?.value
        for task in Array(running.values) { await task.value }
        #if os(iOS)
        await silentRunner?.close(); silentRunner = nil
        #endif
        observation = nil; events = nil; interaction = nil; running.removeAll(); runningRequests.removeAll(); present = nil
    }
}
