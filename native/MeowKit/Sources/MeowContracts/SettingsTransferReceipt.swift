import Foundation

public struct SettingsTransferGroupResult: Codable, Sendable, Equatable {
    public let domain: String
    public let group: String
    public let applied: Int
    public let removed: Int
    public let unchanged: Int
    public let unadopted: Int
    public let unadoptedReasons: [String]
    public let warnings: [String]
    public let explicitlyCleared: Bool
    public let touched: Bool

    public init(
        domain: String,
        group: String,
        applied: Int = 0,
        removed: Int = 0,
        unchanged: Int = 0,
        unadopted: Int = 0,
        unadoptedReasons: [String] = [],
        warnings: [String] = [],
        explicitlyCleared: Bool = false,
        touched: Bool = false
    ) {
        self.domain = domain
        self.group = group
        self.applied = applied
        self.removed = removed
        self.unchanged = unchanged
        self.unadopted = unadopted
        self.unadoptedReasons = unadoptedReasons
        self.warnings = warnings
        self.explicitlyCleared = explicitlyCleared
        self.touched = touched
    }
}

public struct SettingsTransferReceipt: Codable, Sendable, Equatable {
    public let groups: [SettingsTransferGroupResult]

    public init(groups: [SettingsTransferGroupResult] = []) {
        self.groups = groups
    }

    public var totalApplied: Int { groups.reduce(0) { $0 + $1.applied } }
    public var totalRemoved: Int { groups.reduce(0) { $0 + $1.removed } }
    public var totalUnchanged: Int { groups.reduce(0) { $0 + $1.unchanged } }
    public var totalUnadopted: Int { groups.reduce(0) { $0 + $1.unadopted } }
    public var warnings: [String] { groups.flatMap(\.warnings) }

    public func summaryText() -> String {
        if !warnings.isEmpty { return "设置已导入，部分运行器设置暂未生效" }
        if totalApplied + totalRemoved > 0 {
            return totalUnadopted > 0 ? "设置已部分导入，\(totalUnadopted) 项未采用" : "设置已导入"
        }
        if totalUnadopted > 0 { return "设置未发生变更，\(totalUnadopted) 项未采用" }
        return "设置未发生变更"
    }
}

public enum RuntimeSettingsDelivery: Sendable {
    case delivered
    case runtimeNotStarted
    case failed(String)
}

public enum SettingsTransferListPlanMode: String, Codable, Sendable {
    case clearTransferable
    case rejectAllInvalid
    case replaceTransferable
    case upsertPreserveExisting
}

public struct SettingsTransferListPlan<TKey: Hashable & Sendable, TItem: Sendable>: Sendable {
    public let mode: SettingsTransferListPlanMode
    public let added: [TItem]
    public let updated: [TItem]
    public let unchanged: [TItem]
    public let removed: [TKey]
    public let unadopted: Int
    public let explicitlyCleared: Bool

    public init(
        mode: SettingsTransferListPlanMode,
        added: [TItem],
        updated: [TItem],
        unchanged: [TItem],
        removed: [TKey],
        unadopted: Int,
        explicitlyCleared: Bool
    ) {
        self.mode = mode
        self.added = added
        self.updated = updated
        self.unchanged = unchanged
        self.removed = removed
        self.unadopted = unadopted
        self.explicitlyCleared = explicitlyCleared
    }
}

public enum SettingsTransferListPlanner {
    public static func plan<TKey: Hashable & Sendable, TItem: Sendable>(
        inputWasEmpty: Bool,
        validItems: [TItem],
        unadoptedCount: Int,
        transferableExisting: [TKey: TItem],
        keyOf: (TItem) -> TKey,
        contentEquals: (TItem, TItem) -> Bool
    ) -> SettingsTransferListPlan<TKey, TItem> {
        if inputWasEmpty {
            return SettingsTransferListPlan(
                mode: .clearTransferable, added: [], updated: [], unchanged: [],
                removed: Array(transferableExisting.keys), unadopted: unadoptedCount,
                explicitlyCleared: true
            )
        }
        if validItems.isEmpty {
            return SettingsTransferListPlan(
                mode: .rejectAllInvalid, added: [], updated: [], unchanged: [], removed: [],
                unadopted: unadoptedCount, explicitlyCleared: false
            )
        }

        var added: [TItem] = []
        var updated: [TItem] = []
        var unchanged: [TItem] = []
        var retainedKeys = Set<TKey>()
        for item in validItems {
            let key = keyOf(item)
            retainedKeys.insert(key)
            guard let existing = transferableExisting[key] else {
                added.append(item)
                continue
            }
            if contentEquals(existing, item) { unchanged.append(item) }
            else { updated.append(item) }
        }
        let complete = unadoptedCount == 0
        return SettingsTransferListPlan(
            mode: complete ? .replaceTransferable : .upsertPreserveExisting,
            added: added,
            updated: updated,
            unchanged: unchanged,
            removed: complete ? transferableExisting.keys.filter { !retainedKeys.contains($0) } : [],
            unadopted: unadoptedCount,
            explicitlyCleared: false
        )
    }
}
