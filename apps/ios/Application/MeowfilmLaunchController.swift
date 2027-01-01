import Foundation
import Combine
import MeowDebug
import MeowStorage

@MainActor
final class MeowfilmLaunchController: ObservableObject {
    enum Phase: Equatable {
        case loading
        case isolated(StorageStartupDiagnosis)
        case ready(MeowfilmAssembly)
        case failed(MeowfilmUserDataReset.Failure)
        static func == (lhs: Phase, rhs: Phase) -> Bool {
            switch (lhs, rhs) {
            case (.loading, .loading): return true
            case let (.isolated(a), .isolated(b)): return a == b
            case let (.failed(a), .failed(b)): return a == b
            case let (.ready(a), .ready(b)): return a === b
            default: return false
            }
        }
        var isLoading: Bool { if case .loading = self { return true }; return false }
        var isReady: Bool { if case .ready = self { return true }; return false }
        var isIsolated: Bool { if case .isolated = self { return true }; return false }
        var readyAssembly: MeowfilmAssembly? { if case let .ready(a) = self { return a }; return nil }
    }

    private enum BootstrapResult: Sendable {
        case resources(MeowfilmResources)
        case isolated(StorageStartupDiagnosis)
        case failed
    }

    @Published private(set) var phase: Phase = .loading
    let dataRootOverride: URL?
    private let factory: @Sendable () throws -> MeowfilmUserDataReset
    private var reset: MeowfilmUserDataReset?
    private var startup: Task<Void, Never>?
    private var request: Task<Void, Error>?
    private(set) var activeAssembly: MeowfilmAssembly?
    private var retainedFailedAssembly: MeowfilmAssembly?
    private var drainBeforeReset: (@MainActor () async throws -> Void)?

    init(dataRootOverride: URL? = nil,
         factory: @escaping @Sendable () throws -> MeowfilmUserDataReset = { try MeowfilmUserDataReset.live() }) {
        self.dataRootOverride = dataRootOverride
        self.factory = factory
    }

    func start() {
        guard startup == nil, request == nil, !phase.isReady else { return }
        phase = .loading
        startup = Task {
            defer { self.startup = nil }
            do {
                let reset = try await Task.detached { [factory] in try factory() }.value
                self.reset = reset
                try await completeResetAndBootstrap(reset)
            } catch {
                phase = .failed(error as? MeowfilmUserDataReset.Failure ?? .files)
            }
        }
    }

    private func retainForDrain(_ assembly: MeowfilmAssembly) {
        retainedFailedAssembly = assembly
        drainBeforeReset = {
            if await assembly.shutdown() != nil { throw MeowfilmUserDataReset.Failure.shutdown }
        }
    }

    private func completeResetAndBootstrap(_ reset: MeowfilmUserDataReset) async throws {
        try await drainBeforeReset?()
        retainedFailedAssembly = nil
        drainBeforeReset = nil
        try await reset.completePendingReset()
        await bootstrapValidatedAssembly()
    }

    private func bootstrapValidatedAssembly() async {
        let root = dataRootOverride
        let handshake = DebugRuntime.current?.session.nodeHandshake()
        let result = await Task.detached(priority: .userInitiated) { () -> BootstrapResult in
            switch await MeowfilmResources.openValidatedDatabases(dataRootOverride: root) {
            case .failure(let diagnosis):
                return .isolated(diagnosis)
            case .success(let bundle):
                do {
                    return .resources(try MeowfilmResources(validatedBundle: bundle, debugHandshake: handshake))
                } catch {
                    await bundle.close()
                    DebugRuntime.logError(.lifecycle, sub: "storage", event: "resources.failed", error: error)
                    // The only synchronous SQLite read during resource creation is the data-store cache preference.
                    if let error = error as? SQLiteStorageError {
                        return .isolated(StorageStartupDiagnosis(dataRoot: bundle.dataRoot,
                            dataErrorCode: error.code, dataErrorDetail: String(describing: error)))
                    }
                    return .failed
                }
            }
        }.value

        switch result {
        case .isolated(let diagnosis):
            DebugRuntime.log(.lifecycle, sub: "storage", event: "storage.isolated", data: .object([
                "dataError": .optional(diagnosis.dataErrorCode), "cacheError": .optional(diagnosis.cacheErrorCode)
            ]))
            phase = .isolated(diagnosis)
        case .failed:
            phase = .failed(.files)
        case .resources(let resources):
            let assembly = MeowfilmAssembly(resources: resources)
            assembly.start()
            guard await assembly.waitUntilInstalled() else {
                if await assembly.shutdown() != nil {
                    retainForDrain(assembly)
                    phase = .failed(.shutdown)
                } else if let diagnosis = assembly.startupStorageDiagnosis {
                    DebugRuntime.log(.lifecycle, sub: "storage", event: "storage.isolated", data: .object([
                        "dataError": .optional(diagnosis.dataErrorCode), "cacheError": .optional(diagnosis.cacheErrorCode)
                    ]))
                    phase = .isolated(diagnosis)
                } else {
                    phase = .failed(.files)
                }
                return
            }
            DebugRuntime.log(.lifecycle, sub: "storage", event: "database.ready")
            activeAssembly = assembly
            phase = .ready(assembly)
        }
    }

    func requestReset() async throws {
        if let request { return try await request.value }
        guard phase.isReady || phase.isIsolated, let reset else { throw MeowfilmUserDataReset.Failure.request }
        let previous = activeAssembly ?? retainedFailedAssembly
        let task = Task {
            defer { self.request = nil }
            try await reset.request()
            if let previous { retainForDrain(previous) }
            activeAssembly = nil
            phase = .loading
            do {
                try await completeResetAndBootstrap(reset)
            } catch {
                phase = .failed(error as? MeowfilmUserDataReset.Failure ?? .files)
                throw error
            }
            if case .failed(let failure) = phase { throw failure }
            guard phase.isReady else { throw MeowfilmUserDataReset.Failure.files }
        }
        request = task
        try await task.value
    }

    func drainForDebugQuit() async -> String? {
        await startup?.value
        _ = await request?.result
        let result = await (activeAssembly ?? retainedFailedAssembly)?.shutdown()
        if result == nil {
            activeAssembly = nil
            retainedFailedAssembly = nil
            drainBeforeReset = nil
        }
        return result
    }
}
