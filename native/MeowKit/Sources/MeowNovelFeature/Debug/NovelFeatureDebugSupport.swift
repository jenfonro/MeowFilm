#if os(iOS)
import UIKit
import MeowDebug
import MeowUI

// MARK: - NovelHomeViewController

extension NovelHomeViewController: DebugPageInspectable, DebugPageActionable, DebugPageRefreshable {
    public func debugCategoryModel(category: String?, sectionIndex: Int?) -> NovelCategoryModel? {
        if let sectionIndex {
            guard discovery.sections.indices.contains(sectionIndex) else { return nil }
            return discovery.categoryModel(sectionID: discovery.sections[sectionIndex].id)
        }
        if let category, !category.isEmpty {
            if let direct = discovery.categoryModel(sectionID: category) { return direct }
            if let matched = discovery.sections.first(where: { $0.id == category || $0.title == category }) {
                return discovery.categoryModel(sectionID: matched.id)
            }
            return nil
        }
        for sec in discovery.sections {
            if let model = discovery.categoryModel(sectionID: sec.id) { return model }
        }
        return nil
    }

    public var debugPageStatus: DebugPageStatus {
        DebugPageStatus( target: "novel.home", moduleId: "novel", route: "novel/home", title: "小说",
            isBusy: discovery.loading, isError: discovery.error != nil, errorText: discovery.error
        )
    }

    public func debugContent(maxItems: Int, includeRaw: Bool) -> DebugContentSnapshot {
        let projectedSections = DebugContentSection.projectBudgeted(discovery.sections, maxItems: maxItems, items: { $0.books },
            makeItem: { iIdx, book in
                DebugContentItem( index: iIdx, id: book.id, kind: "novel", title: book.name,
                    subtitle: book.author.isEmpty ? nil : book.author,
                    badge: book.latestChapterTitle.isEmpty ? nil : book.latestChapterTitle,
                    coverUrl: book.coverUrl.isEmpty ? nil : book.coverUrl, actions: ["open"],
                    meta: ["installationId": .string(book.installationId), "bookUrl": .string(book.bookUrl)]
                )

            }, makeSection: { sIdx, sec, items, count in
            return DebugContentSection( index: sIdx, id: sec.id, title: sec.title, kind: "novel", layout: "rail",
                hasMore: !sec.options.isEmpty, itemCount: count, items: items
            )
            })
        return DebugContentSnapshot( target: "novel.home", kind: projectedSections.isEmpty ? "empty" : "sections",
            loading: discovery.loading, error: discovery.error, sections: projectedSections, extra: [
                "selectedSource": discovery.selectedSource.map { .object(["id": .string($0.id), "name": .string($0.name)]) } ?? .null
            ]
        )
    }

    public func debugPerformAction(_ request: DebugActionRequest) async throws -> DebugJSONValue {
        switch request.action {
        case "tab.select", "setting.action":
            let sources = discovery.availableSources
            let selected = (request.params["sourceId"] ?? request.params["installationId"] ?? request.params["id"])?.stringValue
            let index = request.params["index"]?.intValue
            let id = selected ?? index.flatMap { sources.indices.contains($0) ? sources[$0].id : nil }
            guard let id, sources.contains(where: { $0.id == id }) else {
                throw DebugAPIError.invalidArgument("Expected an available sourceId")
            }
            discovery.selectSource(id: id)
            return .object(["selectedSource": .string(id)])
        case "section.item.invoke":
            let sec = try resolveSection(request.params)
            guard !sec.books.isEmpty else { throw DebugAPIError.invalidState("Target novel section has no items") }
            let book = try DebugLookup.item(request.params, in: sec.books, indexKeys: ["itemIndex"], idKeys: ["itemId"],
                defaultIndex: 0, label: "Novel book") { $0.id == $1 || $0.bookUrl == $1 || $0.name == $1 }
            onSelect?(book)
            return .object(["openedBookId": .string(book.id), "name": .string(book.name)])

        case "section.more":
            let sec = try resolveSection(request.params)
            guard let catModel = discovery.categoryModel(sectionID: sec.id) else {
                throw DebugAPIError.invalidState("Novel section does not have a category view")
            }
            onSelectCategory?(catModel)
            return .object(["openedSection": .string(catModel.sectionID), "title": .string(catModel.title)])

        default:
            throw DebugAPIError.invalidArgument("Unsupported action '\(request.action)' on NovelHomeViewController")
        }
    }

    private func resolveSection(_ params: [String: DebugJSONValue]) throws -> NovelHomeSection {
        try DebugLookup.section(params, in: discovery.sections) { $0.id == $1 || $0.title == $1 }
    }

    public func debugRefresh() {
        discovery.refresh()
    }
}

// MARK: - NovelCategoryViewController

extension NovelCategoryViewController: DebugPageInspectable, DebugPageActionable, DebugPageRefreshable {
    public var debugBooks: [NovelBook] { renderedBooks }

    public var debugPageStatus: DebugPageStatus {
        DebugPageStatus( target: "novel.data", moduleId: "novel", route: "novel/data/\(model.sectionID)", title: model.title,
            isBusy: model.isLoading, isError: model.error != nil, errorText: model.error
        )
    }

    public func debugContent(maxItems: Int, includeRaw: Bool) -> DebugContentSnapshot {
        let filters: [DebugFilterItem] = model.options.count > 1
            ? model.options.enumerated().map { idx, opt in
                DebugFilterItem( group: "category", index: idx, id: opt.id, title: opt.title,
                    selected: opt.id == model.selectedOptionID
                )
            }
            : []
        let items = renderedBooks.prefix(maxItems).enumerated().map { idx, book in
            DebugContentItem( index: idx, id: book.id, kind: "novel", title: book.name,
                subtitle: book.author.isEmpty ? nil : book.author,
                badge: book.latestChapterTitle.isEmpty ? nil : book.latestChapterTitle,
                coverUrl: book.coverUrl.isEmpty ? nil : book.coverUrl, actions: ["open"],
                meta: ["installationId": .string(book.installationId), "bookUrl": .string(book.bookUrl)]
            )
        }
        let sec = DebugContentSection( index: 0, id: model.sectionID, title: model.title, kind: "novel", layout: "grid",
            hasMore: model.hasMore, itemCount: renderedBooks.count, items: items
        )
        return DebugContentSnapshot( target: "novel.data", kind: "sections", loading: model.isLoading, error: model.error,
            filters: filters, sections: [sec], hasMore: model.hasMore, extra: [
                "selectedSource": .object(["id": .string(model.source.id), "name": .string(model.source.name)])
            ]
        )
    }

    public func debugPerformAction(_ request: DebugActionRequest) async throws -> DebugJSONValue {
        switch request.action {
        case "section.item.invoke", "list.item.invoke":
            guard !renderedBooks.isEmpty else { throw DebugAPIError.invalidState("Novel category list is empty") }
            let book = try DebugLookup.item(request.params, in: renderedBooks, indexKeys: ["itemIndex", "index"],
                idKeys: ["itemId", "id"], defaultIndex: 0, label: "Novel book") { $0.id == $1 || $0.bookUrl == $1 || $0.name == $1 }
            onSelectItem?(book)
            return .object(["openedBookId": .string(book.id), "name": .string(book.name)])

        case "tab.select":
            guard model.options.count > 1 else {
                throw DebugAPIError.invalidState("Current novel section has no selectable sub-category filters")
            }
            let value = try DebugLookup.item(request.params, in: model.options, label: "Novel filter option") {
                $0.id == $1 || $0.title == $1 || $0.url == $1
            }.id
            _ = model.selectOption(value)
            return .object(["group": .string("category"), "selected": .string(value)])

        case "list.load_more":
            _ = model.loadMore()
            return .object(["triggered": .bool(true)])

        default:
            throw DebugAPIError.invalidArgument("Unsupported action '\(request.action)' on NovelCategoryViewController")
        }
    }

    public func debugRefresh() {
        _ = model.refresh()
    }
}

// MARK: - NovelReaderViewController

extension NovelReaderViewController: DebugPageInspectable, DebugPageActionable {
    public func debugPerformAction(_ request: DebugActionRequest) async throws -> DebugJSONValue {
        guard request.action == "setting.action", let command = request.params["command"]?.stringValue else {
            throw DebugAPIError.invalidArgument("Expected a reader command")
        }
        return try await debugPerformReaderCommand(command, params: request.params)
    }
    public var debugPageStatus: DebugPageStatus {
        DebugPageStatus( target: "novel.reader", moduleId: "novel", route: "novel/reader/\(session.book.id)",
            title: session.book.name, isBusy: session.loading, isError: session.error != nil, errorText: session.error
        )
    }

    public func debugContent(maxItems: Int, includeRaw: Bool) -> DebugContentSnapshot {
        let currentChapterTitle = session.chapters.indices.contains(session.chapterIndex)
            ? session.chapters[session.chapterIndex].name
            : (session.content?.title ?? "")
        var pageText = ""
        if pages.indices.contains(currentPage), let blocks = session.content?.blocks {
            let page = pages[currentPage]
            let elements = pageMode == .scroll ? page.slice(offsetY, offsetY + view.bounds.height) : page.elements[...]
            pageText = elements.compactMap { element -> String? in
                guard blocks.indices.contains(element.blockIndex),
                      let blockText = blocks[element.blockIndex].text,
                      let range = element.range else { return nil }
                let nsBlock = blockText as NSString
                let safe = NSIntersectionRange(range, NSRange(location: 0, length: nsBlock.length))
                guard safe.length > 0 else { return nil }
                return nsBlock.substring(with: safe)
            }.joined(separator: "\n")
        }
        let settings = session.feature.local.settings
        let anchor = currentAnchor()
        var reader: [String: DebugJSONValue] = [
            "bookId": .string(session.book.id), "bookName": .string(session.book.name),
            "sourceId": .string(session.book.installationId), "chapterIndex": .int(session.chapterIndex),
            "chapterTitle": .string(currentChapterTitle), "chapterCount": .int(session.chapters.count),
            "inIntro": .bool(session.chapterIndex == -1), "shelfRetained": .bool(session.shelfRetained),
            "pageIndex": .int(currentPage), "pageCount": .int(pages.count),
            "headText": .string(String(pageText.prefix(200))), "tailText": .string(String(pageText.suffix(120))),
            "rulesCount": .int(session.feature.local.rules.count), "activePanel": .string(activePanel.rawValue),
            "autoReading": .bool(session.automatic), "pageMode": .string(pageMode.rawValue),
            "scrollY": .number(Double(offsetY)), "sublineRatio": .number(anchor?.sublineRatio ?? 0),
            "inTitleZone": .bool(anchor?.inTitleZone ?? false),
            "awaitingSourceConfirmation": .bool(session.sourceConfirmation != nil),
            "awaitingSourceSelection": .bool(session.sourceSelection != nil),
            "introNoAvailableSource": .bool(session.introNoAvailableSource),
            "bottomNotice": .optional(session.nextChapterNoSourceIndex == nil ? nil : "暂无可用书源"),
            "isAutoSwitchingNextChapter": .bool(session.isAutoSwitchingNextChapter)
        ]
        reader["anchor"] = anchor.map { value in
            .object(["chapterUrl": .string(value.chapterUrl), "chapterTitle": .string(value.chapterTitle),
                     "chapterIndex": .int(value.chapterIndex), "blockIndex": .int(value.blockIndex),
                     "utf16Offset": .int(value.utf16Offset), "ratio": .number(value.ratio),
                     "sublineRatio": .number(value.sublineRatio), "inTitleZone": .bool(value.inTitleZone)])
        } ?? .null
        reader["settings"] = .object([
            "mode": .string(settings.mode.title), "fontSize": .number(settings.fontSize),
            "fontWeight": .int(settings.fontWeight), "lineSpacing": .number(settings.lineSpacing),
            "conversion": .string(settings.conversion), "theme": .int(settings.theme),
            "brightness": .int(settings.brightness), "animateDurationMs": .int(settings.animateDurationMs),
            "clickAreaMode": .string(settings.clickAreaMode.rawValue), "autoReadMode": .string(settings.autoReadMode.rawValue)
        ])
        return DebugContentSnapshot(target: "novel.reader", kind: "reader", loading: session.loading,
                                    error: session.error, reader: .object(reader))
    }

    public func debugNextPage() -> Bool { turn(1, animated: false) }
    public func debugPrevPage() -> Bool { turn(-1, animated: false) }
}

// MARK: - NovelSearchResultsContent

extension NovelSearchResultsContent: DebugPageInspectable, DebugPageActionable {
    public var debugPageStatus: DebugPageStatus {
        DebugPageStatus( target: "search", moduleId: "novel", route: "search/novel", title: "小说搜索", isBusy: session?.loading ?? false,
            isError: session?.error != nil, errorText: session?.error
        )
    }

    public func debugContent(maxItems: Int, includeRaw: Bool) -> DebugContentSnapshot {
        let projected = rows.prefix(maxItems).enumerated().map { idx, row in
            DebugContentRow( index: idx, id: row.primaryBook.id, title: row.title,
                subtitle: row.subtitle.isEmpty ? nil : row.subtitle, actions: ["open"]
            )
        }
        return DebugContentSnapshot( target: "search", kind: "search", loading: session?.loading ?? false, error: session?.error,
            rows: projected, hasMore: session?.canLoadMore ?? false
        )
    }

    public func debugPerformAction(_ request: DebugActionRequest) async throws -> DebugJSONValue {
        switch request.action {
        case "list.item.invoke":
            let idx = request.params["index"]?.intValue ?? 0
            guard rows.indices.contains(idx) else {
                throw DebugAPIError.invalidArgument("Novel search index \(idx) out of range")
            }
            let card = rows[idx]
            let request = readerOpenRequest(for: card)
            onSelect?(request)
            return .object(["openedBookId": .string(request.book.id)])
        case "list.load_more":
            session?.loadMore()
            return .object(["triggered": .bool(true)])
        default:
            throw DebugAPIError.invalidArgument("Unsupported action '\(request.action)' on NovelSearchResultsContent")
        }
    }
}

// MARK: - Novel Settings Controllers

extension NovelSettingsViewController: DebugSettingsListConfigurable {
    public func debugOpenSection(_ section: String) throws {
        let page: UIViewController
        switch section {
        case "sources":
            page = NovelSourcesViewController(feature: feature, tempRoot: tempRoot, themeProvider: themeProvider)
        case "rules":
            page = NovelRulesViewController(feature: feature, tempRoot: tempRoot, themeProvider: themeProvider)
        case "clean":
            page = NovelSearchPurifyViewController(feature: feature, tempRoot: tempRoot, themeProvider: themeProvider)
        default:
            throw DebugAPIError.notFound("Unknown novel settings section: \(section)")
        }
        navigationController?.pushViewController(page, animated: false)
    }

    public var debugSettingsSpec: DebugSettingsPageSpec { .init(target: "settings.novel", moduleId: "novel", route: "settings/novel", fallbackTitle: "小说设置", domain: "novel", section: nil) }
    public func debugSettingsPayload(maxItems: Int) -> [String: DebugJSONValue] {
        let sources = feature.sources.prefix(maxItems).map { s -> DebugJSONValue in
            .object([ "id": .string(s.installationId), "name": .string(s.name), "enabled": .bool(s.enabled),
                "enabledExplore": .bool(s.enabledExplore), "enabledSearch": .bool(s.enabledSearch),
                "detectionResult": .optional(s.detection?.result), "errorCode": .optional(s.errorCode)
            ])
        }
        return [
                "domain": .string("novel"), "section": .string("root"),
                "sections": .array(["sources", "rules", "clean"].map(DebugJSONValue.string)),
                "sources": .array(sources), "rulesCount": .int(feature.local.rules.count),
                "booksCount": .int(feature.local.entries.count),
            "autoSwitchSource": .bool(feature.preferences.autoSwitchSource),
            "searchConcurrency": .int(feature.preferences.searchConcurrency),
            "autoSwitchConcurrency": .int(feature.preferences.autoSwitchConcurrency)
            ]
    }
}

extension NovelSourcesViewController: DebugManagementPageConfigurable {
    public var debugSettingsSpec: DebugSettingsPageSpec { .init(target: "settings.novel", moduleId: "novel", route: "settings/novel/sources", fallbackTitle: "书源管理", domain: "novel", section: "sources") }
    public func debugHandleExtraAction(_ request: DebugActionRequest) async throws -> DebugJSONValue? {
        if request.action == "list.item.invoke" { return nil }
        if request.action == "setting.action" {
            let action = request.params["command"]?.stringValue
            switch action {
            case "import":
                let urls = request.params["urls"]?.arrayValue?.compactMap(\.stringValue)
                let url = request.params["url"]?.stringValue
                let receipt: NovelImportReceipt
                var previewFailureCount = 0
                if let urls, !urls.isEmpty {
                    let preview = try await feature.sourcesConfig.previewImport(urls: urls)
                    previewFailureCount = preview.failures.count
                    receipt = try await feature.sourcesConfig.importPreviewItems(preview.items)
                } else if let url, url.contains(where: \.isNewline) {
                    let preview = try await feature.sourcesConfig.previewImport(urls: url.components(separatedBy: .newlines))
                    previewFailureCount = preview.failures.count
                    receipt = try await feature.sourcesConfig.importPreviewItems(preview.items)
                } else {
                    receipt = try await feature.sourcesConfig.importSources(text: request.params["text"]?.stringValue,
                        url: url, fileName: request.params["fileName"]?.stringValue)
                }
                try await feature.refreshSources()
                return .object(["imported": .int(receipt.sources.count), "failed": .int(previewFailureCount + receipt.failures.count)])
            case "source.set_search_enabled":
                guard let enabled = request.params["enabled"]?.boolValue,
                      let id = request.params["sourceId"]?.stringValue,
                      let source = feature.sources.first(where: { $0.id == id }) else { throw DebugAPIError.invalidArgument("Missing sourceId or enabled.") }
                try await feature.sourcesConfig.update(source, patch: ["enabledSearch": .bool(enabled)])
                try await feature.refreshSources()
                return .object(["enabledSearch": .bool(enabled)])
            case "source.detect":
                guard let id = request.params["sourceId"]?.stringValue,
                      let source = feature.sources.first(where: { $0.id == id }) else { throw DebugAPIError.notFound("Source not found") }
                let owner = UUID()
                feature.web.setActive(true, owner: owner, installationIDs: [id], allowInteractive: false)
                defer { feature.web.setActive(false, owner: owner) }
                let detection = try await NovelWebBroker.$currentOwner.withValue(owner) { try await feature.probeSource(source) }
                return .object(["detectionResult": .string(detection.result)])
            case "toggle":
                guard let id = request.params["sourceId"]?.stringValue,
                      let source = feature.sources.first(where: { $0.id == id }) else { throw DebugAPIError.notFound("Source not found") }
                try await feature.sourcesConfig.update(source, patch: ["enabled": .bool(!source.enabled)])
                try await feature.refreshSources()
                return .object(["enabled": .bool(!source.enabled)])
            case "source.set_enabled":
                guard let enabled = request.params["enabled"]?.boolValue else {
                    throw DebugAPIError.invalidArgument("Missing boolean 'enabled'.")
                }
                guard let sourceIds = request.params["sourceIds"]?.arrayValue?.compactMap(\.stringValue), !sourceIds.isEmpty else {
                    throw DebugAPIError.invalidArgument("Missing non-empty 'sourceIds' array.")
                }
                let matched = try sourceIds.map { id in
                    guard let source = feature.sources.first(where: { $0.id == id }) else {
                        throw DebugAPIError.notFound("Source not found: \(id)")
                    }
                    return source
                }
                try await feature.sourcesConfig.updateBatch(matched.map { ($0, ["enabled": .bool(enabled)]) })
                try await feature.refreshSources()
                return .object(["executed": .bool(true), "count": .int(matched.count), "enabled": .bool(enabled)])
            default: throw DebugAPIError.invalidArgument("Unknown source action")
            }
        }
        throw DebugAPIError.invalidArgument("Unsupported action '\(request.action)' on NovelSourcesViewController")
    }
}

extension NovelRulesViewController: DebugManagementPageConfigurable {
    public var debugSettingsSpec: DebugSettingsPageSpec { .init(target: "settings.novel", moduleId: "novel", route: "settings/novel/rules", fallbackTitle: "替换净化", domain: "novel", section: "rules") }
}

extension NovelSearchPurifyViewController: DebugManagementPageConfigurable {
    public var debugSettingsSpec: DebugSettingsPageSpec { .init(target: "settings.novel", moduleId: "novel", route: "settings/novel/clean", fallbackTitle: "搜索净化", domain: "novel", section: "clean") }
}

extension NovelPersonalLibraryViewController: DebugPageInspectable, DebugPageActionable, DebugPageRefreshable {
    public var debugPageStatus: DebugPageStatus {
        .init(target: "library.novel", moduleId: "novel", route: "library/novel", title: "我的 · 小说")
    }
    public func debugContent(maxItems: Int, includeRaw: Bool) -> DebugContentSnapshot {
        DebugPersonalLibrary.makeRailsSnapshot(target: "library.novel", kind: "novel",
            favorites: Self.orderedShelfEntries(feature.local.entries), history: Self.orderedHistoryEntries(feature.local.entries),
            maxItems: maxItems) { isHistory, index, entry in
            novelLibraryItem(index, entry, history: isHistory, metadata: true)
        }
    }
    public func debugPerformAction(_ request: DebugActionRequest) async throws -> DebugJSONValue {
        try await DebugPersonalLibrary.performRailAction(request, favorites: Self.orderedShelfEntries(feature.local.entries),
            history: Self.orderedHistoryEntries(feature.local.entries), pageName: "NovelPersonalLibraryViewController",
            itemLabel: "Novel entry", emptyLabel: "novel", matches: novelEntryMatches,
            openSection: { self.onSelectSection?($0 ? .history : .favorites) },
            openItem: { self.onSelectBook?($0.book); return novelOpenedBook($0.book) },
            clearHistory: { try await self.feature.clearHistory() }, requestClearHistory: { self.requestClearHistory() })
    }
    public func debugRefresh() { reloadNovelLibrary(feature) }
}

extension NovelPersonalCategoryViewController: DebugPageInspectable, DebugPageActionable, DebugPageRefreshable {
    private var debugEntries: [NovelLibraryEntry] {
        sectionKind == .history ? NovelPersonalLibraryViewController.orderedHistoryEntries(feature.local.entries)
            : NovelPersonalLibraryViewController.orderedShelfEntries(feature.local.entries)
    }
    public var debugPageStatus: DebugPageStatus {
        .init(target: "library.novel", moduleId: "novel", route: "library/novel/\(sectionKind.rawValue)", title: sectionKind.title)
    }
    public func debugContent(maxItems: Int, includeRaw: Bool) -> DebugContentSnapshot {
        DebugPersonalLibrary.makeCategorySnapshot(target: "library.novel", kind: "novel", sectionId: sectionKind.rawValue,
            title: sectionKind.title, items: debugEntries, maxItems: maxItems) { index, entry in
            novelLibraryItem(index, entry, history: self.sectionKind == .history, metadata: false)
        }
    }
    public func debugPerformAction(_ request: DebugActionRequest) async throws -> DebugJSONValue {
        try await DebugPersonalLibrary.performCategoryAction(request, items: debugEntries, isHistory: sectionKind == .history,
            pageName: "NovelPersonalCategoryViewController", itemLabel: "Novel entry", emptyLabel: "novel", matches: novelEntryMatches,
            openItem: { self.onSelectBook?($0.book); return novelOpenedBook($0.book) }, clearHistory: { try await self.feature.clearHistory() })
    }
    public func debugRefresh() { reloadNovelLibrary(feature) }
}

private func novelLibraryItem(_ index: Int, _ entry: NovelLibraryEntry, history: Bool, metadata: Bool) -> DebugContentItem {
    DebugContentItem(index: index, id: entry.id, kind: "novel", title: entry.book.name,
        subtitle: entry.book.author.isEmpty ? nil : entry.book.author,
        badge: !history && entry.pinnedAt != nil ? "置顶" : entry.anchor?.chapterTitle,
        coverUrl: entry.book.coverUrl.isEmpty ? nil : entry.book.coverUrl, actions: ["open"],
        meta: metadata ? ["installationId": .string(entry.book.installationId), "bookUrl": .string(entry.book.bookUrl)] : [:])
}
private func novelEntryMatches(_ entry: NovelLibraryEntry, _ id: String) -> Bool {
    entry.id == id || entry.book.bookUrl == id || entry.book.name == id
}
private func novelOpenedBook(_ book: NovelBook) -> DebugJSONValue {
    .object(["openedBookId": .string(book.id), "name": .string(book.name)])
}
@MainActor private func reloadNovelLibrary(_ feature: NovelFeature) {
    Task {
        do { try await feature.reloadLocal() }
        catch { feature.error = error.localizedDescription }
    }
}
#endif
