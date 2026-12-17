#if os(iOS)
import Foundation

@MainActor
public final class KeyedTaskScope {
    private var activeIDs: Set<UUID> = []
    private var keyedTaskIDs: [String: UUID] = [:]
    private var cancellableTasks: [UUID: Task<Void, Never>] = [:]
    private var cancellableKeyedIDs: [String: UUID] = [:]

    public var isEmpty: Bool { activeIDs.isEmpty && cancellableTasks.isEmpty }
    public init() {}

    @discardableResult
    public func run(
        key: String? = nil,
        _ operation: @escaping @MainActor (_ isCurrent: @escaping @MainActor () -> Bool) async -> Void
    ) -> Task<Void, Never> {
        let id = UUID()
        activeIDs.insert(id)
        if let key { keyedTaskIDs[key] = id }
        let isCurrent: @MainActor () -> Bool = { [weak self] in
            guard let self else { return false }
            guard self.activeIDs.contains(id) else { return false }
            if let key { return self.keyedTaskIDs[key] == id }
            return true
        }
        let task = Task { @MainActor [weak self] in
            await operation(isCurrent)
            guard let self else { return }
            self.activeIDs.remove(id)
            if let key, self.keyedTaskIDs[key] == id {
                self.keyedTaskIDs.removeValue(forKey: key)
            }
        }
        return task
    }

    @discardableResult
    public func run(
        key: String? = nil,
        _ operation: @escaping @MainActor () async -> Void
    ) -> Task<Void, Never> {
        run(key: key) { _ in await operation() }
    }

    public func hasActiveTask(key: String) -> Bool { keyedTaskIDs[key] != nil }

    public func retireAll() {
        keyedTaskIDs.removeAll()
        activeIDs.removeAll()
    }

    @discardableResult
    public func runCancellable(
        key: String? = nil,
        _ operation: @escaping @MainActor () async -> Void
    ) -> Task<Void, Never> {
        if let key, let id = cancellableKeyedIDs.removeValue(forKey: key) {
            cancellableTasks.removeValue(forKey: id)?.cancel()
        }
        let id = UUID()
        if let key { cancellableKeyedIDs[key] = id }
        let task = Task { @MainActor [weak self] in
            await operation()
            guard let self else { return }
            self.cancellableTasks.removeValue(forKey: id)
            if let key, self.cancellableKeyedIDs[key] == id {
                self.cancellableKeyedIDs.removeValue(forKey: key)
            }
        }
        cancellableTasks[id] = task
        return task
    }

    public func cancelCancellable(key: String) {
        guard let id = cancellableKeyedIDs.removeValue(forKey: key) else { return }
        cancellableTasks.removeValue(forKey: id)?.cancel()
    }

    public func hasActiveCancellableTask(key: String) -> Bool { cancellableKeyedIDs[key] != nil }

    public func cancelAllCancellable() {
        cancellableKeyedIDs.removeAll()
        for task in cancellableTasks.values { task.cancel() }
        cancellableTasks.removeAll()
    }
}
#endif
