#if os(iOS)
import UIKit
import MeowDebug
import MeowUI

extension NovelPersonalLibraryViewController: DebugPageInspectable, DebugPageActionable, DebugPageRefreshable {
    public var debugPageStatus: DebugPageStatus {
        DebugPageStatus(
            target: "library.novel",
            moduleId: "novel",
            route: "library/novel",
            title: "我的 · 小说",
            isBusy: false
        )
    }

    public func debugContent(maxItems: Int, includeRaw: Bool) -> DebugContentSnapshot {
        let allEntries = feature.local.entries
        let favs = Self.orderedShelfEntries(allEntries)
        let hists = Self.orderedHistoryEntries(allEntries)
        let favItems = favs.prefix(maxItems).enumerated().map { idx, entry in
            DebugContentItem(
                index: idx,
                id: entry.id,
                kind: "novel",
                title: entry.book.name,
                subtitle: entry.book.author.isEmpty ? nil : entry.book.author,
                badge: entry.pinnedAt != nil ? "置顶" : entry.anchor?.chapterTitle,
                coverUrl: entry.book.coverUrl.isEmpty ? nil : entry.book.coverUrl,
                actions: ["open"],
                meta: ["installationId": .string(entry.book.installationId), "bookUrl": .string(entry.book.bookUrl)]
            )
        }
        let histTake = max(0, maxItems - favItems.count)
        let histItems = hists.prefix(histTake).enumerated().map { idx, entry in
            DebugContentItem(
                index: idx,
                id: entry.id,
                kind: "novel",
                title: entry.book.name,
                subtitle: entry.book.author.isEmpty ? nil : entry.book.author,
                badge: entry.anchor?.chapterTitle,
                coverUrl: entry.book.coverUrl.isEmpty ? nil : entry.book.coverUrl,
                actions: ["open"],
                meta: ["installationId": .string(entry.book.installationId), "bookUrl": .string(entry.book.bookUrl)]
            )
        }
        return DebugContentSnapshot(
            target: "library.novel",
            kind: "sections",
            sections: [
                DebugContentSection(
                    index: 0,
                    id: NovelPersonalSectionKind.favorites.rawValue,
                    title: NovelPersonalSectionKind.favorites.title,
                    kind: "novel",
                    layout: "rail",
                    hasMore: true,
                    itemCount: favs.count,
                    items: favItems
                ),
                DebugContentSection(
                    index: 1,
                    id: NovelPersonalSectionKind.history.rawValue,
                    title: NovelPersonalSectionKind.history.title,
                    kind: "novel",
                    layout: "rail",
                    hasMore: true,
                    itemCount: hists.count,
                    items: histItems
                )
            ]
        )
    }

    public func debugPerformAction(_ request: DebugActionRequest) async throws -> DebugJSONValue {
        let allEntries = feature.local.entries
        switch request.action {
        case "section.more":
            let kind = try resolveSectionKind(request.params)
            onSelectSection?(kind)
            return .object(["openedSection": .string(kind.rawValue)])

        case "section.item.invoke":
            let kind = try resolveSectionKind(request.params)
            let list = kind == .favorites ? Self.orderedShelfEntries(allEntries) : Self.orderedHistoryEntries(allEntries)
            let entry = try Self.resolveNovelEntry(list: list, params: request.params)
            onSelectBook?(entry.book)
            return .object(["openedBookId": .string(entry.book.id), "name": .string(entry.book.name)])

        case "setting.action":
            if request.params["command"]?.stringValue == "clear_history" {
                try await feature.clearHistory()
                return .object(["executed": .bool(true), "command": .string("clear_history")])
            }
            if request.params["command"]?.stringValue == "request_clear_history" {
                requestClearHistory()
                return .object(["requested": .bool(true), "command": .string("request_clear_history")])
            }
            throw DebugAPIError.invalidArgument("Unsupported setting.action on NovelPersonalLibraryViewController")

        default:
            throw DebugAPIError.invalidArgument("Unsupported action '\(request.action)' on NovelPersonalLibraryViewController")
        }
    }

    public func debugRefresh() {
        let feature = self.feature
        Task { @MainActor in
            do { try await feature.reloadLocal() }
            catch { feature.error = error.localizedDescription }
        }
    }

    func resolveSectionKind(_ params: [String: DebugJSONValue]) throws -> NovelPersonalSectionKind {
        if let sid = params["sectionId"]?.stringValue {
            if sid == "favorites" || sid == "我的收藏" { return .favorites }
            if sid == "history" || sid == "历史记录" { return .history }
            throw DebugAPIError.notFound("Section not found: \(sid)")
        }
        let idx = params["sectionIndex"]?.intValue ?? 0
        switch idx {
        case 0: return .favorites
        case 1: return .history
        default: throw DebugAPIError.invalidArgument("sectionIndex \(idx) out of range (0...1)")
        }
    }

    static func resolveNovelEntry(list: [NovelLibraryEntry], params: [String: DebugJSONValue]) throws -> NovelLibraryEntry {
        guard !list.isEmpty else { throw DebugAPIError.invalidState("Target novel section is empty") }
        if let idx = (params["itemIndex"] ?? params["index"])?.intValue {
            guard list.indices.contains(idx) else { throw DebugAPIError.invalidArgument("itemIndex \(idx) out of range") }
            return list[idx]
        }
        if let id = (params["itemId"] ?? params["id"])?.stringValue {
            guard let found = list.first(where: { $0.id == id || $0.book.bookUrl == id || $0.book.name == id }) else {
                throw DebugAPIError.notFound("Novel entry not found: \(id)")
            }
            return found
        }
        return list[0]
    }
}

#endif
