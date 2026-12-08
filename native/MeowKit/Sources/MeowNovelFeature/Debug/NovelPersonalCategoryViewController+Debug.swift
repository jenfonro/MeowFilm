#if os(iOS)
import UIKit
import MeowDebug
import MeowUI

extension NovelPersonalCategoryViewController: DebugPageInspectable, DebugPageActionable, DebugPageRefreshable {
    public var debugPageStatus: DebugPageStatus {
        DebugPageStatus(
            target: "library.novel",
            moduleId: "novel",
            route: "library/novel/\(sectionKind.rawValue)",
            title: sectionKind.title,
            isBusy: false
        )
    }

    public func debugContent(maxItems: Int, includeRaw: Bool) -> DebugContentSnapshot {
        let allEntries = feature.local.entries
        let list = sectionKind == .history
            ? NovelPersonalLibraryViewController.orderedHistoryEntries(allEntries)
            : NovelPersonalLibraryViewController.orderedShelfEntries(allEntries)
        let items = list.prefix(maxItems).enumerated().map { idx, entry in
            DebugContentItem(
                index: idx,
                id: entry.id,
                kind: "novel",
                title: entry.book.name,
                subtitle: entry.book.author.isEmpty ? nil : entry.book.author,
                badge: sectionKind == .history ? entry.anchor?.chapterTitle : (entry.pinnedAt != nil ? "置顶" : entry.anchor?.chapterTitle),
                coverUrl: entry.book.coverUrl.isEmpty ? nil : entry.book.coverUrl,
                actions: ["open"]
            )
        }
        return DebugContentSnapshot(
            target: "library.novel",
            kind: "sections",
            sections: [
                DebugContentSection(
                    index: 0,
                    id: sectionKind.rawValue,
                    title: sectionKind.title,
                    kind: "novel",
                    layout: "grid",
                    hasMore: false,
                    itemCount: list.count,
                    items: items
                )
            ]
        )
    }

    public func debugPerformAction(_ request: DebugActionRequest) async throws -> DebugJSONValue {
        let allEntries = feature.local.entries
        let list = sectionKind == .history
            ? NovelPersonalLibraryViewController.orderedHistoryEntries(allEntries)
            : NovelPersonalLibraryViewController.orderedShelfEntries(allEntries)
        switch request.action {
        case "section.item.invoke", "list.item.invoke":
            let entry = try NovelPersonalLibraryViewController.resolveNovelEntry(list: list, params: request.params)
            onSelectBook?(entry.book)
            return .object(["openedBookId": .string(entry.book.id), "name": .string(entry.book.name)])
        case "setting.action":
            if sectionKind == .history, request.params["command"]?.stringValue == "clear_history" {
                try await feature.clearHistory()
                return .object(["executed": .bool(true), "command": .string("clear_history")])
            }
            throw DebugAPIError.invalidArgument("Unsupported setting.action")
        default:
            throw DebugAPIError.invalidArgument("Unsupported action '\(request.action)' on NovelPersonalCategoryViewController")
        }
    }

    public func debugRefresh() {
        let feature = self.feature
        Task { @MainActor in
            do { try await feature.reloadLocal() }
            catch { feature.error = error.localizedDescription }
        }
    }
}
#endif
