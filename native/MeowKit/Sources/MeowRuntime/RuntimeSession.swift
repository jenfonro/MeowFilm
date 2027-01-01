import Foundation
import MeowContracts
import MeowDebug

/// App-owned, single-launch runtime shared by independent business modules.
public actor RuntimeSession {
    public enum ForegroundHealthResult: Sendable, Equatable { case healthy, rebound, restarted, unavailable }
    private let launcher: RuntimeEmbeddedLauncher
    private var launch: Task<Void, Never>?
    private var outcome: Result<RuntimeHTTPClient, Error>?
    private var launchFailure: Error?
    private var waiters: [UUID: CheckedContinuation<RuntimeHTTPClient, Error>] = [:]
    private var stopping: Task<Void, Error>?
    private var healthCheck: Task<ForegroundHealthResult, Never>?
    private var currentConnectKind: RuntimeConnectKind = .restarted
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
        let id = UUID()
        let client = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<RuntimeHTTPClient, Error>) in
                guard !Task.isCancelled else {
                    continuation.resume(throwing: RuntimeHTTPError.cancelled); return
                }
                guard !closed else { continuation.resume(throwing: RuntimeHTTPError.closed); return }
                // A retry may arrive before the lifetime observer processes retirement.
                let forceRebind: Bool
                if case .success(let client)? = outcome {
                    guard let error = client.admissionError else { continuation.resume(returning: client); return }
                    guard error.disconnected else { continuation.resume(throwing: error); return }
                    detachConnection()
                    forceRebind = true
                } else {
                    forceRebind = false
                }
                waiters[id] = continuation
                startLaunchIfNeeded(forceRebind: forceRebind)
            }
        } onCancel: {
            Task { await self.cancel(id) }
        }
        guard !Task.isCancelled else { throw RuntimeHTTPError.cancelled }
        guard !closed else { throw RuntimeHTTPError.closed }
        if let error = client.admissionError { throw error }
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
            guard (error as? RuntimeHTTPError)?.disconnected == true else { return (false, nil) }
            client.retire()
            if case .success(let current)? = outcome, current !== client {
                return (false, nil)
            }
            DebugRuntime.current?.session.updateRuntimeEndpoint(nil)
            return (false, nil)
        }
    }

    /// Probes the current loopback connection and coalesces concurrent health checks.
    public func ensureHealthyOnForeground() async -> ForegroundHealthResult {
        guard !closed, hasStartedOnce || launch != nil else { return .unavailable }
        if let existing = healthCheck { return await existing.value }
        let task = Task { () -> ForegroundHealthResult in
            if let activeLaunch = launch { await activeLaunch.value }
            guard !closed else { return .unavailable }
            if case .success(let client)? = outcome {
                return await performConnectionHealthCheck(for: client, causedByConnectionLoss: false)
            }
            await reconnect(forceRebind: true)
            return resultForCurrentConnection()
        }
        healthCheck = task
        defer { if healthCheck == task { healthCheck = nil } }
        return await task.value
    }

    public func verifyConnectionHealth(for client: RuntimeHTTPClient,
                                       causedByConnectionLoss: Bool = false) async -> ForegroundHealthResult {
        guard !closed else { return .unavailable }
        if case .success(let current)? = outcome, current !== client { return resultForCurrentConnection() }
        if let existing = healthCheck { return await existing.value }
        let task = Task {
            await performConnectionHealthCheck(for: client, causedByConnectionLoss: causedByConnectionLoss)
        }
        healthCheck = task
        defer { if healthCheck == task { healthCheck = nil } }
        return await task.value
    }

    private func performConnectionHealthCheck(for client: RuntimeHTTPClient,
                                              causedByConnectionLoss: Bool) async -> ForegroundHealthResult {
        guard !closed else { return .unavailable }
        if case .success(let current)? = outcome, current !== client { return resultForCurrentConnection() }
        do {
            _ = try await client.describe(timeout: 2, isHealthProbe: true)
            guard !closed else { return .unavailable }
            if case .success(let current)? = outcome, current !== client { return resultForCurrentConnection() }
            guard !client.isClosed else { return .unavailable }
            if causedByConnectionLoss {
                DebugRuntime.log(.runtimeBridge, sub: "session", event: "probe.survived_connection_lost")
            }
            return .healthy
        } catch {
            DebugRuntime.logError(.runtimeBridge, sub: "session", event: "foreground.probe_failed", error: error)
            guard (error as? RuntimeHTTPError)?.disconnected == true else {
                return client.isClosed ? .unavailable : .healthy
            }
            guard !closed else { return .unavailable }
            if case .success(let current)? = outcome, current !== client { return resultForCurrentConnection() }
            client.retire()
            detachConnection()
            await reconnect(forceRebind: true)
            return resultForCurrentConnection()
        }
    }

    private func resultForCurrentConnection() -> ForegroundHealthResult {
        guard !closed, case .success(let client)? = outcome, !client.isClosed else { return .unavailable }
        return currentConnectKind == .rebound ? .rebound : .restarted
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
            do {
                let connected = try await launcher.connect(forceRebind: forceRebind)
                await finish(.success(connected.client), kind: connected.kind)
                return
            }
            catch { result = .failure(error) }
            if case .failure = result { await finish(result) }
        }
    }

    private func reconnect(forceRebind: Bool) async {
        guard !closed else { return }
        startLaunchIfNeeded(forceRebind: forceRebind)
        await launch?.value
    }

    private func detachConnection() {
        connectionLifetime?.cancel()
        connectionLifetime = nil
        outcome = nil
        launch = nil
        DebugRuntime.current?.session.updateRuntimeEndpoint(nil)
    }

    private func connectionEnded(_ client: RuntimeHTTPClient) async {
        guard !closed, case .success(let current)? = outcome, current === client else { return }
        connectionLifetime = nil
        guard client.admissionError?.disconnected == true else {
            DebugRuntime.current?.session.updateRuntimeEndpoint(nil)
            return
        }
        detachConnection()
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
        guard case .success(let client)? = outcome else {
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

    private func finish(_ result: Result<RuntimeHTTPClient, Error>, kind: RuntimeConnectKind = .restarted) async {
        outcome = result
        if closed {
            DebugRuntime.current?.session.updateRuntimeEndpoint(nil)
            if case .success(let client) = result { await client.close() }
            return
        }
        if case .success(let client) = result {
            currentConnectKind = kind
            client.setConnectionHealthHandlers(onSuspectedLost: { [weak self, weak client] in
                guard let self, let client else { return }
                Task { _ = await self.verifyConnectionHealth(for: client, causedByConnectionLoss: true) }
            }, verifier: { [weak self, weak client] in
                guard let self, let client else { return .unavailable }
                return await self.verifyConnectionHealth(for: client, causedByConnectionLoss: true)
            })
            if !client.isClosed {
                DebugRuntime.current?.session.updateRuntimeEndpoint(client.endpointURL)
                DebugRuntime.log(.runtimeBridge, sub: "session", event: "connected", data: .object([
                    "baseUrl": .string(client.endpointURL.absoluteString)
                ]))
                for continuation in availability.values { continuation.yield(client) }
            }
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
            if case .success(let client) = result, let error = client.admissionError {
                waiter.resume(throwing: error)
            } else { waiter.resume(with: result) }
        }
    }
}
