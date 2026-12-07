import Foundation
import Combine

/// Owns the durable reset fence and rebuild boundary outside the business assembly.
@MainActor
final class MeowfilmLaunchController: ObservableObject {
    enum Phase: Equatable {
        case loading, ready
        case failed(MeowfilmUserDataReset.Failure)
    }
    @Published private(set) var phase: Phase = .loading
    private let factory: @Sendable () throws -> MeowfilmUserDataReset
    private var reset: MeowfilmUserDataReset?
    private var startup: Task<Void, Never>?
    private var request: Task<Void, Error>?
    private var drainBeforeReset: (@MainActor () async throws -> Void)?

    init(factory: @escaping @Sendable () throws -> MeowfilmUserDataReset = { try MeowfilmUserDataReset.live() }) {
        self.factory = factory
    }

    func start() {
        guard startup == nil, phase != .ready else { return }
        phase = .loading
        let factory = factory
        startup = Task {
            do {
                try await drainBeforeReset?()
                drainBeforeReset = nil
                let reset = try await Task.detached(priority: .userInitiated) {
                    let reset = try factory()
                    try await reset.completePendingReset()
                    return reset
                }.value
                self.reset = reset
                phase = .ready
            } catch {
                phase = .failed(error as? MeowfilmUserDataReset.Failure ?? .files)
            }
            startup = nil
        }
    }

    func requestReset(stop: @escaping @MainActor () async throws -> Void) async throws {
        if let request { return try await request.value }
        guard phase == .ready, let reset else { throw MeowfilmUserDataReset.Failure.request }
        let task = Task {
            try await reset.request()
            drainBeforeReset = stop
            phase = .loading
            try await stop()
            drainBeforeReset = nil
            try await reset.completePendingReset()
            phase = .ready
        }
        request = task
        defer { request = nil }
        do { try await task.value }
        catch {
            if phase == .loading {
                phase = .failed(error as? MeowfilmUserDataReset.Failure ?? .files)
            }
            throw error
        }
    }
}
