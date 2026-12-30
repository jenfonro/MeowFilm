import Foundation
import MeowContracts
import MeowDebug

/// App-owned, single-launch runtime shared by independent business modules.
public actor RuntimeSession {
    private let launcher: RuntimeEmbeddedLauncher
    private var launch: Task<Void, Never>?
    private var outcome: Result<RuntimeHTTPClient, Error>?
    private var launchFailure: Error?
    private var waiters: [UUID: CheckedContinuation<RuntimeHTTPClient, Error>] = [:]
    private var stopping: Task<Void, Error>?
    private var healthCheck: Task<Bool, Never>?
    private var hasStartedOnce = false
    private var closed = false
    private var connectionLifetime: Task<Void, Never>?
    private var availability: [UUID: AsyncStream<RuntimeHTTPClient>.Continuation] = [:]
    private var notifications: [UUID: Task<Void, Never>] = [:]

    public init(launcher: RuntimeEmbeddedLauncher) { self.launcher = launcher }

    /// Cancelling a borrower cancels its wait, never the shared startup.
    public func connection() async throws -> RuntimeHTTPClient {
        guard !Task.isCancelled else { throw RuntimeHTTPError.cancelled }
        guard !closed else { throw RuntimeHTTPError.closed }
        if let healthCheck {
            _ = await healthCheck.value
            guard !Task.isCancelled else { throw RuntimeHTTPError.cancelled }
            guard !closed else { throw RuntimeHTTPError.closed }
        }
        if case .success(let client)? = outcome, !client.isClosed { return client }
        if outcome != nil { self.outcome = nil; launch = nil }
        hasStartedOnce = true
        let id = UUID()
        let client = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<RuntimeHTTPClient, Error>) in
                guard !Task.isCancelled else {
                    continuation.resume(throwing: RuntimeHTTPError.cancelled); return
                }
                waiters[id] = continuation
                startLaunchIfNeeded(forceRebind: false)
            }
        } onCancel: {
            Task { await self.cancel(id) }
        }
        guard !Task.isCancelled else { throw RuntimeHTTPError.cancelled }
        guard !closed, !client.isClosed else { throw RuntimeHTTPError.closed }
        return client
    }

    /// Returns the currently bound loopback endpoint port without initiating startup.
    public func currentEndpointPort() -> Int? {
        guard case .success(let client)? = outcome, !client.isClosed else { return nil }
        return URLComponents(url: client.endpointURL, resolvingAgainstBaseURL: false)?.port
    }

    public func probeDebugHealth() async -> (connected: Bool, baseUrl: String?) {
        guard !closed, case .success(let client)? = outcome, !client.isClosed else {
            return (false, nil)
        }
        do {
            _ = try await client.describe(timeout: 1.5)
            guard !closed, !client.isClosed else { return (false, nil) }
            return (true, client.endpointURL.absoluteString)
        } catch {
            client.invalidate()
            if case .success(let current)? = outcome, current !== client {
                return (false, nil)
            }
            DebugRuntime.current?.session.updateRuntimeEndpoint(nil)
            return (false, nil)
        }
    }

    /// Probes the loopback HTTP listener after returning from background suspension
    /// and rebinds (or restarts the session) in place before foreground UI reads run.
    @discardableResult
    public func ensureHealthyOnForeground(forceRebind: Bool = false) async -> Bool {
        guard !closed, hasStartedOnce || launch != nil else { return false }
        while let existing = healthCheck {
            let reconnected = await existing.value
            if healthCheck == existing { healthCheck = nil }
            guard forceRebind, !reconnected, !closed else { return reconnected }
        }
        let task = Task { () -> Bool in
            if let activeLaunch = launch {
                await activeLaunch.value
            }
            guard !closed else { return false }
            if case .success(let client)? = outcome {
                if !forceRebind, !client.isClosed {
                    do {
                        _ = try await client.describe(timeout: 2)
                        if !client.isClosed { return false }
                    } catch {
                        DebugRuntime.logError(.runtimeBridge, sub: "session", event: "foreground.probe_failed", error: error)
                    }
                }
                guard !closed else { return false }
                if case .success(let current)? = outcome, current === client {
                    connectionLifetime?.cancel()
                    connectionLifetime = nil
                    client.invalidate()
                    outcome = nil
                    launch = nil
                    DebugRuntime.current?.session.updateRuntimeEndpoint(nil)
                } else if case .success(_)? = outcome {
                    // connectionEnded already published the replacement during describe().
                    return true
                }
            }
            await reconnect(forceRebind: true)
            return !closed
        }
        healthCheck = task
        let result = await task.value
        if healthCheck == task { healthCheck = nil }
        return result
    }

    /// Emits only a published, live connection. Subscribers do not own startup
    /// or executor lifetime, and receive the currently available connection once.
    public func connections() -> AsyncStream<RuntimeHTTPClient> {
        let id = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            guard !closed else { continuation.finish(); return }
            availability[id] = continuation
            if case .success(let client)? = outcome, !client.isClosed { continuation.yield(client) }
            continuation.onTermination = { @Sendable [weak self] _ in
                Task { await self?.removeAvailability(id) }
            }
        }
    }

    private func removeAvailability(_ id: UUID) { availability[id] = nil }

    private func startLaunchIfNeeded(forceRebind: Bool) {
        guard launch == nil else { return }
        hasStartedOnce = true
        launchFailure = nil
        launch = Task {
            let result: Result<RuntimeHTTPClient, Error>
            do { result = .success(try await launcher.connect(forceRebind: forceRebind)) }
            catch { result = .failure(error) }
            await finish(result)
        }
    }

    private func reconnect(forceRebind: Bool) async {
        guard !closed else { return }
        startLaunchIfNeeded(forceRebind: forceRebind)
        await launch?.value
    }

    private func connectionEnded(_ client: RuntimeHTTPClient) async {
        guard !closed, case .success(let current)? = outcome, current === client else { return }
        outcome = nil; launch = nil; connectionLifetime = nil
        DebugRuntime.current?.session.updateRuntimeEndpoint(nil)
        // A launcher may rebind its loopback listener or start a fresh session on
        // the persistent supervisor channel; physical executor exit remains terminal.
        await reconnect(forceRebind: true)
    }

    /// Settings saves do not own startup or wait for online availability.
    public nonisolated func settingsChanged(_ change: RuntimeSettingsChange) {
        Task { await self.enqueueNotification(change) }
    }

    private func enqueueNotification(_ change: RuntimeSettingsChange) {
        guard !closed, launch != nil else { return }
        let id = UUID()
        notifications[id] = Task {
            await notifySettingsChanged(change)
            notifications[id] = nil
        }
    }

    public func notifySettingsChanged(_ change: RuntimeSettingsChange) async {
        if case .failed(let errorCode) = await notifySettingsChangedWithStatus(change) {
            DebugRuntime.log(.runtimeBridge, sub: "runtime.session", event: "settingsChanged.failed", data: .object(["code": .string(errorCode)]))
        }
    }

    public func notifySettingsChangedWithStatus(_ change: RuntimeSettingsChange) async -> RuntimeSettingsDelivery {
        guard !closed else { return .failed(Self.settingsDeliveryErrorCode(RuntimeHTTPError.closed)) }
        guard let startup = launch else { return .runtimeNotStarted }
        await startup.value
        guard !closed else { return .failed(Self.settingsDeliveryErrorCode(RuntimeHTTPError.closed)) }
        guard case .success(let client)? = outcome, !client.isClosed else {
            return .failed(Self.settingsDeliveryErrorCode(launchFailure ?? RuntimeHTTPError.closed))
        }
        do {
            try await client.settingsChanged(change)
            return .delivered
        } catch {
            return .failed(Self.settingsDeliveryErrorCode(error))
        }
    }

    private static func settingsDeliveryErrorCode(_ error: Error) -> String {
        guard let error = error as? RuntimeHTTPError else { return "RUNTIME_NOTIFICATION_FAILED" }
        switch error {
        case .cancelled: return "CANCELLED"
        case .timeout: return "TIMEOUT"
        case .closed: return "RUNTIME_CLOSED"
        case .connectionFailed: return "CONNECTION_FAILED"
        case .invalidRequest: return "INVALID_REQUEST"
        case .invalidResponse: return "INVALID_RESPONSE"
        case .remote(let code): return code
        }
    }

    /// Observation may borrow an existing startup, but can never initiate one.
    public func connectionIfStarted() async -> RuntimeHTTPClient? {
        guard !closed, launch != nil else { return nil }
        return try? await connection()
    }

    public func debugStatus() -> DebugJSONValue {
        let connected: Bool
        let baseUrl: String?
        if case .success(let client)? = outcome, !client.isClosed {
            connected = true
            baseUrl = client.endpointURL.absoluteString
        } else {
            connected = false
            baseUrl = nil
        }
        return .object([
            "connected": .bool(connected),
            "closed": .bool(closed),
            "started": .bool(launch != nil),
            "baseUrl": .optional(baseUrl),
            "waiterCount": .int(waiters.count),
            "observerCount": .int(availability.count),
            "pendingNotifications": .int(notifications.count)
        ])
    }

    /// All callers wait for the same physical executor exit, even if a caller
    /// is cancelled or startup returns after shutdown has begun.
    public func close() async throws {
        if let stopping { try await stopping.value; return }
        closed = true
        DebugRuntime.current?.session.updateRuntimeEndpoint(nil)
        let pendingHealthCheck = healthCheck
        healthCheck = nil
        pendingHealthCheck?.cancel()
        connectionLifetime?.cancel(); connectionLifetime = nil
        for continuation in availability.values { continuation.finish() }
        availability.removeAll()
        let notifications = Array(notifications.values)
        self.notifications.removeAll()
        for notification in notifications { notification.cancel() }
        let pending = waiters
        waiters.removeAll()
        for waiter in pending.values { waiter.resume(throwing: RuntimeHTTPError.closed) }
        let launcher = launcher, launch = launch, outcome = outcome
        let stopping = Task {
            // EOF must reach the embedded executor before waiting for HTTP
            // settlement; cancelling a waiter alone cannot stop its producer.
            async let executor: Void = launcher.close()
            if case .success(let client)? = outcome { await client.close() }
            _ = await pendingHealthCheck?.value
            await launch?.value
            await launcher.waitForExit()
            for notification in notifications { await notification.value }
            try await executor
        }
        self.stopping = stopping
        try await stopping.value
    }

    private func cancel(_ id: UUID) {
        waiters.removeValue(forKey: id)?.resume(throwing: RuntimeHTTPError.cancelled)
    }

    private func finish(_ result: Result<RuntimeHTTPClient, Error>) async {
        outcome = result
        if closed {
            DebugRuntime.current?.session.updateRuntimeEndpoint(nil)
            if case .success(let client) = result { await client.close() }
            return
        }
        if case .success(let client) = result, !client.isClosed {
            DebugRuntime.current?.session.updateRuntimeEndpoint(client.endpointURL)
            DebugRuntime.log(.runtimeBridge, sub: "session", event: "connected", data: .object([
                "baseUrl": .string(client.endpointURL.absoluteString)
            ]))
            for continuation in availability.values { continuation.yield(client) }
            connectionLifetime?.cancel()
            connectionLifetime = Task { [weak self] in
                do { try await client.waitUntilClosed(); try Task.checkCancellation() }
                catch { return }
                await self?.connectionEnded(client)
            }
        } else {
            outcome = nil
            launch = nil
            DebugRuntime.current?.session.updateRuntimeEndpoint(nil)
            if case .failure(let error) = result {
                launchFailure = error
                DebugRuntime.logError(.runtimeBridge, sub: "session", event: "connect.failed", error: error)
            }
        }
        let pending = waiters
        waiters.removeAll()
        for waiter in pending.values {
            if case .success(let client) = result, client.isClosed {
                waiter.resume(throwing: RuntimeHTTPError.closed)
            } else { waiter.resume(with: result) }
        }
    }
}
