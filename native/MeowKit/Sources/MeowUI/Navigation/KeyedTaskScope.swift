#if os(iOS)
import Foundation

/// Shared keyed and unkeyed async task scope for UI controllers (`PageViewController`, `FloatingCardDialogController`).
@MainActor
public final class KeyedTaskScope {
    private var tasks: [UUID: Task<Void, Never>] = [:]
    private var keyedTaskIDs: [String: UUID] = [:]

    public var isEmpty: Bool { tasks.isEmpty }

    public init() {}

    @discardableResult
    public func run(
        key: String? = nil,
        _ operation: @escaping @MainActor () async -> Void
    ) -> Task<Void, Never> {
        if let key {
            cancel(key: key)
        }
        let id = UUID()
        if let key {
            keyedTaskIDs[key] = id
        }
        let task = Task { @MainActor [weak self] in
            await operation()
            guard let self else { return }
            self.tasks.removeValue(forKey: id)
            if let key, self.keyedTaskIDs[key] == id {
                self.keyedTaskIDs.removeValue(forKey: key)
            }
        }
        tasks[id] = task
        return task
    }

    public func cancel(key: String) {
        guard let existingID = keyedTaskIDs.removeValue(forKey: key) else { return }
        tasks.removeValue(forKey: existingID)?.cancel()
    }

    public func hasActiveTask(key: String) -> Bool {
        keyedTaskIDs[key] != nil
    }

    public func cancelAll() {
        keyedTaskIDs.removeAll()
        for (_, task) in tasks {
            task.cancel()
        }
        tasks.removeAll()
    }
}
#endif
