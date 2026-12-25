#if os(iOS)
import Combine
import CoreTelephony
import Foundation
import Network
import UIKit
import MeowDebug

/// Coordinates first-launch wireless-data authorization on physical iOS devices
/// before initial remote catalog requests fire, and notifies visible pages when
/// network access is granted later.
@MainActor
final class MeowfilmNetworkAccessMonitor {
    let accessRestored = PassthroughSubject<Void, Never>()

    #if !targetEnvironment(simulator)
    private let cellularData = CTCellularData()
    private var lastKnownState: CTCellularDataRestrictedState
    private var hasNotifiedRestored = false
    private var probeSession: URLSession?
    private var probeTask: URLSessionDataTask?
    private var pathMonitor: NWPathMonitor?
    private var lifecycleObservers: [NSObjectProtocol] = []
    private var stopped = false
    private var initialCheckDone = false
    private var onStateUpdated: ((CTCellularDataRestrictedState) -> Void)?
    private var activeWaitCancel: (() -> Void)?
    #endif

    init() {
        #if !targetEnvironment(simulator)
        lastKnownState = cellularData.restrictedState
        #endif
    }

    func ensureInitialPermissionSettled() async {
        #if targetEnvironment(simulator)
        return
        #else
        guard !stopped, !initialCheckDone else { return }
        initialCheckDone = true
        installRestrictionObserver()

        try? await Task.sleep(for: .milliseconds(120))
        guard !stopped else { return }

        let currentState = cellularData.restrictedState
        lastKnownState = currentState
        if currentState == .notRestricted {
            return
        }

        guard await hasAvailableNetworkInterface() else {
            DebugRuntime.log(.lifecycle, sub: "network_access", event: "gate.skipped_offline")
            return
        }
        guard !stopped else { return }

        await waitUntilApplicationActive()
        guard !stopped else { return }

        if cellularData.restrictedState == .notRestricted {
            return
        }

        DebugRuntime.log(.lifecycle, sub: "network_access", event: "gate.probe_begin", data: .object([
            "restrictedState": .int(Int(cellularData.restrictedState.rawValue))
        ]))
        await runInitialPermissionProbe()
        DebugRuntime.log(.lifecycle, sub: "network_access", event: "gate.probe_settled", data: .object([
            "restrictedState": .int(Int(cellularData.restrictedState.rawValue))
        ]))
        #endif
    }

    func stop() {
        #if !targetEnvironment(simulator)
        stopped = true
        onStateUpdated = nil
        cellularData.cellularDataRestrictionDidUpdateNotifier = nil
        probeTask = nil
        probeSession?.finishTasksAndInvalidate()
        probeSession = nil
        pathMonitor?.cancel()
        pathMonitor = nil
        for observer in lifecycleObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        lifecycleObservers.removeAll()
        let cancelWait = activeWaitCancel
        activeWaitCancel = nil
        cancelWait?()
        #endif
    }

    #if !targetEnvironment(simulator)
    @MainActor
    private final class SingleShotState {
        var settled = false
        var promptObserved = false
        var timeoutTask: Task<Void, Never>?
        var graceTask: Task<Void, Never>?
        var token: NSObjectProtocol?
        var resignObserver: NSObjectProtocol?
        var activeObserver: NSObjectProtocol?
    }

    private func installRestrictionObserver() {
        cellularData.cellularDataRestrictionDidUpdateNotifier = { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self, !self.stopped else { return }
                let previous = self.lastKnownState
                self.lastKnownState = state
                self.onStateUpdated?(state)
                if state == .notRestricted && previous != .notRestricted && !self.hasNotifiedRestored {
                    self.hasNotifiedRestored = true
                    DebugRuntime.log(.lifecycle, sub: "network_access", event: "access.restored")
                    self.accessRestored.send()
                }
            }
        }
    }

    private func hasAvailableNetworkInterface() async -> Bool {
        guard !stopped else { return false }
        return await withCheckedContinuation { continuation in
            let monitor = NWPathMonitor()
            let state = SingleShotState()
            self.pathMonitor = monitor
            let finish: @MainActor (Bool) -> Void = { [weak self] available in
                guard !state.settled else { return }
                state.settled = true
                state.timeoutTask?.cancel()
                state.timeoutTask = nil
                monitor.pathUpdateHandler = nil
                monitor.cancel()
                if let self {
                    if self.pathMonitor === monitor { self.pathMonitor = nil }
                    self.activeWaitCancel = nil
                }
                continuation.resume(returning: available)
            }
            self.activeWaitCancel = { finish(false) }
            monitor.pathUpdateHandler = { path in
                let available = !path.availableInterfaces.isEmpty
                Task { @MainActor in finish(available) }
            }
            monitor.start(queue: DispatchQueue(label: "meowfilm.network.access.path"))
            state.timeoutTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(400))
                finish(true)
            }
        }
    }

    private func waitUntilApplicationActive() async {
        guard !stopped, UIApplication.shared.applicationState != .active else { return }
        await withCheckedContinuation { continuation in
            let state = SingleShotState()
            let finish: @MainActor () -> Void = { [weak self] in
                guard !state.settled else { return }
                state.settled = true
                state.timeoutTask?.cancel()
                state.timeoutTask = nil
                if let token = state.token {
                    NotificationCenter.default.removeObserver(token)
                    self?.lifecycleObservers.removeAll { $0 === token }
                    state.token = nil
                }
                self?.activeWaitCancel = nil
                continuation.resume()
            }
            self.activeWaitCancel = { finish() }
            let token = NotificationCenter.default.addObserver(
                forName: UIApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { _ in
                MainActor.assumeIsolated { finish() }
            }
            state.token = token
            lifecycleObservers.append(token)
            state.timeoutTask = Task { @MainActor in
                try? await Task.sleep(for: .seconds(1))
                finish()
            }
        }
    }

    private func runInitialPermissionProbe() async {
        guard !stopped else { return }
        await withCheckedContinuation { continuation in
            let state = SingleShotState()
            let finish: @MainActor () -> Void = { [weak self] in
                guard !state.settled else { return }
                state.settled = true
                state.timeoutTask?.cancel()
                state.timeoutTask = nil
                state.graceTask?.cancel()
                state.graceTask = nil
                if let observer = state.resignObserver {
                    NotificationCenter.default.removeObserver(observer)
                    self?.lifecycleObservers.removeAll { $0 === observer }
                    state.resignObserver = nil
                }
                if let observer = state.activeObserver {
                    NotificationCenter.default.removeObserver(observer)
                    self?.lifecycleObservers.removeAll { $0 === observer }
                    state.activeObserver = nil
                }
                if let self {
                    self.onStateUpdated = nil
                    self.activeWaitCancel = nil
                    self.probeTask = nil
                    self.probeSession?.finishTasksAndInvalidate()
                    self.probeSession = nil
                }
                continuation.resume()
            }
            self.activeWaitCancel = { finish() }

            onStateUpdated = { restricted in
                if restricted == .notRestricted { finish() }
            }

            let resignObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.willResignActiveNotification,
                object: nil,
                queue: .main
            ) { _ in
                MainActor.assumeIsolated {
                    state.promptObserved = true
                    state.timeoutTask?.cancel()
                }
            }
            let activeObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { _ in
                MainActor.assumeIsolated {
                    guard state.promptObserved, !state.settled else { return }
                    state.graceTask?.cancel()
                    state.graceTask = Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(250))
                        finish()
                    }
                }
            }
            state.resignObserver = resignObserver
            state.activeObserver = activeObserver
            lifecycleObservers.append(resignObserver)
            lifecycleObservers.append(activeObserver)

            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 3
            configuration.timeoutIntervalForResource = 3
            configuration.waitsForConnectivity = false
            let session = URLSession(configuration: configuration)
            self.probeSession = session
            var request = URLRequest(url: URL(string: "https://music.163.com/")!)
            request.httpMethod = "HEAD"
            request.cachePolicy = .reloadIgnoringLocalCacheData
            let task = session.dataTask(with: request) { _, response, _ in
                if response is HTTPURLResponse {
                    Task { @MainActor in finish() }
                }
            }
            self.probeTask = task
            task.resume()

            state.timeoutTask = Task { @MainActor in
                try? await Task.sleep(for: .seconds(3))
                guard !state.promptObserved else { return }
                finish()
            }
        }
    }
    #endif
}
#endif
