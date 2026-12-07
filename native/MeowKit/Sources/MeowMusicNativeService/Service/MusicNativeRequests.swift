import Foundation
import MeowMusicPlatform

actor MusicNativeRequests {
    private var pending: [UUID: Task<Void, Never>] = [:]
    private var closed = false

    func perform<Value: Sendable>(label: String? = nil, draining: Bool = false,
                                  _ body: @escaping @Sendable () async throws -> Value) async throws -> Value {
        try musicRequire(!closed, .closed)
        let id = UUID(), task = Task { try await body() }
        pending[id] = Task { _ = await task.result }
        defer { pending.removeValue(forKey: id) }
        return try await task.value
    }
    func drain() async {
        let tasks = Array(pending.values)
        for task in tasks { await task.value }
    }
    func close() async {
        closed = true
        await drain()
    }
}
