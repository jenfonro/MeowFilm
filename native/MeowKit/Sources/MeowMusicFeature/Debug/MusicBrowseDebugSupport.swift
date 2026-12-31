#if os(iOS)
import MeowMusicPlatform
import MeowMusicNativeService
import MeowContracts
import UIKit
import MeowDebug
import MeowUI
import MeowPlayback

// MARK: - MusicBrowseViewController

extension MusicBrowseViewController: DebugPageInspectable, DebugPageActionable, DebugPageRefreshable {
    public var debugPageStatus: DebugPageStatus {
        let isHome = page?.request == .discovery(.home) || embedded
        return DebugPageStatus(
            target: isHome ? "music.home" : "music.browse", moduleId: "music", route: isHome ? "music/home" : "music/browse",
            title: pageTitle ?? (isHome ? "首页" : "推荐"), isBusy: page?.isLoading == true, statusText: page?.notice,
            isError: page?.error != nil || page?.actionError != nil,
            errorText: page?.error?.localizedDescription ?? page?.actionError?.localizedDescription
        )
    }

    public func debugContent(maxItems: Int, includeRaw: Bool) -> DebugContentSnapshot {
        let hasExplicitSelection = renderedFilters.contains(where: \.selected)
        let filterItems = renderedFilters.enumerated().map { idx, filter in
            DebugFilterItem(
                group: filter.group.isEmpty ? "filter" : filter.group, index: idx, id: filter.id, title: filter.title,
                selected: hasExplicitSelection ? filter.selected : (filter.id == renderedFilter)
            )
        }
        let projectedSections = DebugContentSection.projectBudgeted(sections, maxItems: maxItems, items: { $0.items },
            makeItem: { iIdx, item in
                let kindStr = item.kind?.rawValue ?? Self.debugKind(for: item.content)
                var actions = ["open"]
                switch item.content {
                case .track, .action: actions.append("play")
                case .collection: actions.append("play")
                default: break
                }
                if case .track = item.content { actions.append("favorite") }
                var meta: [String: DebugJSONValue] = [
                    "requiresAccount": .bool(item.requiresAccount)
                ]
                if let playCount = item.playCount { meta["playCount"] = .int(playCount) }
                return DebugContentItem( index: iIdx, id: item.id, kind: kindStr, title: item.title,
                    subtitle: item.subtitle.isEmpty ? nil : item.subtitle,
                    badge: item.coverLabel.isEmpty ? (item.label.isEmpty ? nil : item.label) : item.coverLabel,
                    coverUrl: artworkURL(for: item)?.absoluteString, actions: actions, meta: meta
                )

            }, makeSection: { sIdx, section, items, count in
            return DebugContentSection(
                index: sIdx, id: section.id, title: section.title, kind: section.items.first?.kind?.rawValue ?? "mixed",
                layout: Self.debugLayout(for: section.layout), hasMore: section.channel != nil, itemCount: count,
                items: items
            )
            })
        var sectionTabs: [DebugTabItem] = []
        for (sIdx, section) in sections.enumerated() where !section.tabs.isEmpty {
            for (tIdx, tab) in section.tabs.enumerated() {
                sectionTabs.append(DebugTabItem( group: "section-tab:\(sIdx)", index: tIdx, id: tab.id, title: tab.title,
                    selected: tab.id == section.selectedTab
                ))
            }
        }
        return DebugContentSnapshot(
            target: debugPageStatus.target, kind: sections.isEmpty ? "empty" : "sections", loading: page?.isLoading == true,
            error: page?.error?.localizedDescription, tabs: sectionTabs, filters: filterItems,
            sections: projectedSections, hasMore: page?.nextCursor != nil
        )
    }

    public func debugPerformAction(_ request: DebugActionRequest) async throws -> DebugJSONValue {
        switch request.action {
        case "section.item.invoke":
            let section = try resolveSection(request.params)
            let item = try resolveItem(request.params, in: section)
            let verb = request.params["verb"]?.stringValue ?? "open"
            if verb == "favorite" {
                guard case .track(let song) = item.content else { throw DebugAPIError.invalidState("Item does not carry a track") }
                let add = !library.isFavorite(song)
                try await library.toggleFavorite(song)
                return .object(["invoked": .bool(true), "favorited": .bool(add), "songId": .string(song.songID),
                                "sectionId": .string(section.id), "itemId": .string(item.id), "verb": .string(verb)])
            } else if verb == "play" {
                play(item, section: section)
            } else {
                open(item, section: section)
            }
            return .object(["invoked": .bool(true), "sectionId": .string(section.id), "itemId": .string(item.id), "verb": .string(verb)])
        case "section.more":
            let section = try resolveSection(request.params)
            guard let channel = section.channel else {
                throw DebugAPIError.invalidState("Section '\(section.title)' has no 'more' channel")
            }
            router?.selectChannel(channel)
            return .object(["openedChannel": .string(channel.identity)])
        case "tab.select":
            let group = request.params["group"]?.stringValue ?? "filter"
            let matchingGroup = group == "filter"
                ? renderedFilters
                : renderedFilters.filter { $0.group == group }
            if group == "filter" || !matchingGroup.isEmpty {
                guard let page else { throw DebugAPIError.invalidState("Browse page has no view model") }
                let pool = matchingGroup.isEmpty ? renderedFilters : matchingGroup
                let targetFilter = try DebugLookup.item(request.params, in: pool, label: "Filter") { $0.id == $1 || $0.title == $1 }
                await page.selectFilter(targetFilter.id)
                return .object(["selectedFilter": .string(targetFilter.id)])
            } else if group.hasPrefix("section-tab:") {
                let idxStr = String(group.dropFirst("section-tab:".count))
                guard let sIdx = Int(idxStr), sections.indices.contains(sIdx) else {
                    throw DebugAPIError.invalidArgument("Invalid section-tab group: \(group)")
                }
                let section = sections[sIdx]
                let tabId: String
                if request.params["index"] != nil {
                    tabId = try DebugLookup.item(request.params, in: section.tabs, label: "Section tab") { $0.id == $1 || $0.title == $1 }.id
                } else if let id = request.params["id"]?.stringValue { tabId = id }
                else { throw DebugAPIError.invalidArgument("Provide 'index' or 'id'") }
                selectChoice(tabId, section: section)
                return .object(["selectedSectionTab": .string(tabId)])
            }
            throw DebugAPIError.invalidArgument("Unsupported tab group on MusicBrowseViewController: \(group)")
        case "list.load_more":
            guard let page else { throw DebugAPIError.invalidState("Browse page unavailable") }
            await page.appendNext()
            return .object(["loaded": .bool(true)])
        case "tags.toggle":
            let rowIndex = request.params["rowIndex"]?.intValue ?? 0
            tags.toggleExpansion()
            return .object(["expanded": .bool(tags.isExpanded), "rowIndex": .int(rowIndex)])
        default:
            throw DebugAPIError.invalidArgument("Unsupported action '\(request.action)' on MusicBrowseViewController")
        }
    }

    public func debugRefresh() {
        guard let page else { return }
        runPageTask { await page.refresh() }
    }

    private func resolveSection(_ params: [String: DebugJSONValue]) throws -> MusicPublicBrowseSection {
        try DebugLookup.item(params, in: sections, indexKeys: ["sectionIndex"],
            idKeys: ["sectionId"], defaultIndex: 0, label: "Section") { $0.id == $1 || $0.title == $1 }
    }

    private func resolveItem(_ params: [String: DebugJSONValue], in section: MusicPublicBrowseSection) throws -> MusicPublicBrowseItem {
        try DebugLookup.item(params, in: section.items, indexKeys: ["itemIndex"],
            idKeys: ["itemId"], label: "Item") { $0.id == $1 || $0.title == $1 }
    }

    private static func debugKind(for content: MusicPublicBrowseContent) -> String {
        switch content {
        case .collection(let c): return c.kind.rawValue
        case .track: return "song"
        case .channel: return "channel"
        case .daily: return "daily"
        case .action: return "action"
        case .unavailable: return "action"
        }
    }

    private static func debugLayout(for layout: MusicPublicBrowseSection.Layout) -> String {
        switch layout {
        case .banner: return "banner"
        case .grid, .artistGrid, .channelGrid: return "grid"
        case .list, .rankingStack, .rankedSongs, .rankingSmall, .vipSongs, .vipRankedSongs, .albumRanking, .artistUpdates: return "list"
        case .featureRail, .playlistRail, .songColumns: return "rail"
        }
    }
}

// MARK: - MusicChannelsViewController

extension MusicChannelsViewController: DebugPageInspectable, DebugPageActionable, DebugPageRefreshable {
    public var debugActiveChannelPage: MusicBrowseViewController? {
        if let current = pager.viewControllers?.first as? MusicBrowseViewController {
            return current
        }
        if let id = selection.channel?.identity { return pages[id] }
        return nil
    }

    public func debugSelectChannel(key: String?, index: Int?) throws {
        guard index != nil || key?.isEmpty == false else { return }
        var params: [String: DebugJSONValue] = [:]
        if let index { params["index"] = .int(index) }
        if let key { params["id"] = .string(key) }
        select(try DebugLookup.item(params, in: channels, label: "Channel") {
            $0.identity == $1 || $0.id == $1 || $0.title == $1
        })
    }

    public var debugPageStatus: DebugPageStatus {
        let child = debugActiveChannelPage?.debugPageStatus
        return DebugPageStatus( target: "music.channels", moduleId: "music",
            route: "music/channels" + (selection.channel.map { "/\($0.identity)" } ?? ""),
            title: selection.channel?.title ?? "频道",
            isBusy: (catalogue?.isLoading == true && channels.isEmpty) || (child?.isBusy == true), statusText: child?.statusText,
            isError: catalogue?.error != nil || (child?.isError == true),
            errorText: catalogue?.error?.localizedDescription ?? child?.errorText
        )
    }

    public func debugContent(maxItems: Int, includeRaw: Bool) -> DebugContentSnapshot {
        let channelTabs = channels.enumerated().map { idx, ch in
            DebugTabItem( group: "channel", index: idx, id: ch.identity, title: ch.title,
                selected: ch.identity == selection.channel?.identity
            )
        }
        var snapshot = debugActiveChannelPage?.debugContent(maxItems: maxItems, includeRaw: includeRaw)
            ?? DebugContentSnapshot(target: "music.channels", kind: "sections", loading: catalogue?.isLoading == true)
        snapshot.target = "music.channels"
        snapshot.tabs = channelTabs + snapshot.tabs
        return snapshot
    }

    public func debugPerformAction(_ request: DebugActionRequest) async throws -> DebugJSONValue {
        if request.action == "channel.picker" {
            showPicker()
            return .object(["pickerPresented": .bool(true)])
        }
        if request.action == "tab.select", (request.params["group"]?.stringValue ?? "channel") == "channel" {
            try debugSelectChannel(key: request.params["id"]?.stringValue, index: request.params["index"]?.intValue)
            return .object(["selectedChannel": .optional(selection.channel?.identity)])
        }
        guard let child = debugActiveChannelPage else {
            throw DebugAPIError.invalidState("No active channel browse page loaded yet")
        }
        return try await child.debugPerformAction(request)
    }

    public func debugRefresh() {
        if let child = debugActiveChannelPage {
            child.debugRefresh()
        } else if let catalogue {
            runPageTask { await catalogue.refresh() }
        }
    }
}

// MARK: - MusicChannelsPickerViewController & MusicDailyStyleViewController

extension MusicChannelsPickerViewController: DebugPageInspectable {
    public var debugPageStatus: DebugPageStatus {
        DebugPageStatus(target: "music.channels", moduleId: "music", route: "music/channels/picker", title: "全部频道")
    }
    public func debugContent(maxItems: Int, includeRaw: Bool) -> DebugContentSnapshot {
        let rows = channels.prefix(maxItems).enumerated().map { idx, ch in
            DebugContentRow(index: idx, id: ch.identity, title: ch.title, selected: ch.identity == selectedID)
        }
        return DebugContentSnapshot(target: "music.channels", kind: "list", rows: rows)
    }
}

extension MusicDailyStyleViewController: DebugPageInspectable, DebugPageActionable {
    public var debugPageStatus: DebugPageStatus {
        DebugPageStatus(
            target: "music.daily", moduleId: "music", route: "music/daily/style", title: "风格推荐", isBusy: model.working,
            isError: model.error != nil, errorText: model.error
        )
    }
    public func debugContent(maxItems: Int, includeRaw: Bool) -> DebugContentSnapshot {
        let tabs = model.categories.enumerated().map { idx, cat in
            DebugTabItem(group: "category", index: idx, id: cat.id, title: cat.name, selected: cat.id == model.category)
        }
        let rows = (model.selectedCategory?.tags ?? []).prefix(maxItems).enumerated().map { idx, tag in
            DebugContentRow(index: idx, id: tag.id, title: tag.name, selected: model.selected.contains(tag.id), actions: ["toggle"])
        }
        return DebugContentSnapshot(
            target: "music.daily", kind: "list", loading: model.working, error: model.error, tabs: tabs, rows: rows, extra: [
                "canSave": .bool(model.canSave),
                "selectedCount": .int(model.selected.count)
            ]
        )
    }
    public func debugPerformAction(_ request: DebugActionRequest) async throws -> DebugJSONValue {
        switch request.action {
        case "tab.select":
            let categories = model.categories
            let target = try DebugLookup.item(request.params, in: categories, label: "Category") { $0.id == $1 || $0.name == $1 }
            model.selectCategory(target.id)
            return .object(["categoryId": .string(target.id), "name": .string(target.name)])
        case "list.item.invoke", "section.item.invoke":
            let tags = model.selectedCategory?.tags ?? []
            let tag = try DebugLookup.item(request.params, in: tags, label: "Tag") { $0.id == $1 || $0.name == $1 }
            model.selectTag(tag.id)
            return .object([ "tagId": .string(tag.id), "name": .string(tag.name),
                "selected": .bool(model.selected.contains(tag.id))
            ])
        case "form.submit", "daily.save":
            guard model.canSave else {
                throw DebugAPIError.invalidState("Daily style selection cannot be saved right now")
            }
            model.save()
            await model.finishPending()
            return .object(["saved": .bool(model.saved), "error": .optional(model.error)])
        default:
            throw DebugAPIError.invalidArgument("Unsupported action '\(request.action)' on MusicDailyStyleViewController")
        }
    }
}
extension MusicLibraryViewController: DebugPageInspectable, DebugPageActionable, DebugPageRefreshable {
    public var debugPageStatus: DebugPageStatus {
        DebugPageStatus( target: "music.library", moduleId: "music", route: "music/library", title: "我的",
            isBusy: loading || model.library.isLoading, isError: loadError != nil, errorText: loadError
        )
    }

    public func debugContent(maxItems: Int, includeRaw: Bool) -> DebugContentSnapshot {
        let localCollections = model.library.collections.filter { $0.networkReference == nil }
        let networkCollections = model.library.collections.filter { $0.networkReference != nil }
        let sections = DebugContentSection.projectBudgeted([localCollections, networkCollections], maxItems: maxItems,
            items: { $0 }, makeItem: { index, collection in
                DebugContentItem(index: index, id: collection.id, kind: "playlist", title: collection.title,
                    subtitle: "\(collection.count) 首", badge: collection.kind, coverUrl: collection.artwork?.absoluteString,
                    actions: ["open", "play"], meta: ["count": .int(collection.count), "kind": .string(collection.kind)])
            }, makeSection: { index, _, items, count in
                DebugContentSection(index: index, id: index == 0 ? "local" : "network", title: index == 0 ? "我的歌单" : "网络歌单",
                    kind: "playlist", layout: "list", itemCount: count, items: items)
            })
        return DebugContentSnapshot(
            target: "music.library", kind: "sections", loading: loading || model.library.isLoading, error: loadError,
            sections: sections
        )
    }

    public func debugPerformAction(_ request: DebugActionRequest) async throws -> DebugJSONValue {
        guard request.action == "section.item.invoke" || request.action == "list.item.invoke" else {
            throw DebugAPIError.invalidArgument("Unsupported action '\(request.action)' on MusicLibraryViewController")
        }
        let localCollections = model.library.collections.filter { $0.networkReference == nil }
        let networkCollections = model.library.collections.filter { $0.networkReference != nil }
        let list: [MusicCollection]
        if request.params["itemId"] != nil || request.params["id"] != nil { list = model.library.collections }
        else if let id = request.params["sectionId"]?.stringValue {
            switch id {
            case "local": list = localCollections
            case "network": list = networkCollections
            default: throw DebugAPIError.notFound("Unknown library sectionId: \(id)")
            }
        } else {
            switch request.params["sectionIndex"]?.intValue ?? 0 {
            case 0: list = localCollections
            case 1: list = networkCollections
            default: throw DebugAPIError.invalidArgument("Library sectionIndex out of range")
            }
        }
        let collection = try DebugLookup.item(request.params, in: list,
            indexKeys: ["itemIndex", "index"], idKeys: ["itemId", "id", "title"],
            defaultIndex: 0, label: "Collection") { $0.id == $1 || $0.title == $1 }
        let verb = request.params["verb"]?.stringValue ?? "open"
        if verb == "play" {
            try await model.queue.play(collection, index: 0)
        } else {
            router?.showLocalCollection(collection)
        }
        return .object(["collectionId": .string(collection.id), "verb": .string(verb)])
    }

    public func debugRefresh() {
        loadLibrary(refresh: true)
    }
}

extension MusicCollectionViewController: DebugPageInspectable, DebugPageActionable, DebugPageRefreshable {
    public var debugPageStatus: DebugPageStatus {
        let isDaily = remotePage?.request.dailyPlatform != nil
        return DebugPageStatus( target: isDaily ? "music.daily" : "music.playlist", moduleId: "music",
            route: isDaily ? "music/daily" : "music/playlist", title: pageTitle ?? (isDaily ? "每日推荐" : "歌单"),
            isBusy: remotePage?.isLoading == true || localPage?.isLoading == true,
            isError: remotePage?.error != nil || localPage?.error != nil,
            errorText: remotePage?.error?.localizedDescription ?? localPage?.error?.localizedDescription
        )
    }

    public func debugContent(maxItems: Int, includeRaw: Bool) -> DebugContentSnapshot {
        let projectedRows = orderedRows.prefix(maxItems).enumerated().map { idx, entry -> DebugContentRow in
            let track = entry.row.track
            return DebugContentRow( index: idx, id: track.songID, title: track.title,
                subtitle: [track.artistText, track.album].filter { !$0.isEmpty }.joined(separator: " - "),
                selected: model.queue.current?.songID == track.songID, actions: ["play", "favorite", "open"],
                meta: ["duration": .number(track.durationSeconds)]
            )
        }
        let isDaily = remotePage?.request.dailyPlatform != nil
        let isNeteaseDaily = remotePage?.request.dailyPlatform == .netease
        let dailyBranch: String? = isNeteaseDaily
            ? (remotePage?.request.dailyBranch == .style ? "style" : "default")
            : nil
        let dailyTabs: [DebugTabItem] = isNeteaseDaily ? [
            DebugTabItem(group: "daily-branch", index: 0, id: "default", title: "默认推荐", selected: dailyBranch == "default"),
            DebugTabItem(group: "daily-branch", index: 1, id: "style", title: "风格推荐", selected: dailyBranch == "style")
        ] : []
        let canEditStyle = remotePage.map { canActRemotely($0) && $0.dailyStyle != nil } ?? false
        let dailyStyleTags = remotePage?.dailyStyle?.tags.map(\.name) ?? []
        var detail: [String: DebugJSONValue] = [
            "title": .string(pageTitle ?? ""), "trackCount": .int(orderedRows.count), "isLocal": .bool(localPage != nil),
            "isDaily": .bool(isDaily)
        ]
        if let dailyBranch {
            detail["dailyBranch"] = .string(dailyBranch)
            detail["canEditStyle"] = .bool(canEditStyle)
            detail["dailyStyleTags"] = .array(dailyStyleTags.map(DebugJSONValue.string))
        }
        return DebugContentSnapshot(
            target: debugPageStatus.target, kind: "list", loading: debugPageStatus.isBusy, error: debugPageStatus.errorText,
            tabs: dailyTabs, rows: projectedRows, hasMore: remotePage?.nextCursor != nil, detail: .object(detail)
        )
    }

    public func debugPerformAction(_ request: DebugActionRequest) async throws -> DebugJSONValue {
        switch request.action {
        case "tab.select":
            guard let page = remotePage, page.request.dailyPlatform == .netease else {
                throw DebugAPIError.invalidState("Daily branch selection is only available on Netease daily recommendations")
            }
            guard !page.isActing else {
                throw DebugAPIError.invalidState("Daily recommendation page is busy")
            }
            let branch = try DebugLookup.item(request.params, in: [MusicHomeAction.DailyBranch.default, .style], label: "Daily branch") {
                $0 == .default ? ["default", "默认推荐"].contains($1.lowercased()) : ["style", "风格推荐"].contains($1.lowercased())
            }
            dailyBranches.selectedSegmentIndex = branch == .style ? 1 : 0
            if page.request.dailyBranch != branch {
                prepareDailyBranchSwitch()
                await page.selectDailyBranch(branch)
            }
            return .object([ "dailyBranch": .string(branch == .style ? "style" : "default"),
                "canEditStyle": .bool(canActRemotely(page) && page.dailyStyle != nil)
            ])
        case "daily.style", "style.open":
            guard let page = remotePage, page.request.dailyPlatform == .netease else {
                throw DebugAPIError.invalidState("Daily style editor is only available on Netease daily recommendations")
            }
            guard canPresentPageAlert, canActRemotely(page), page.dailyStyle != nil else {
                throw DebugAPIError.invalidState("Daily style editor is not currently available")
            }
            openDailyStyle()
            return .object(["opened": .bool(true)])
        case "list.item.invoke":
            let targetIndex = try DebugLookup.index(request.params, in: orderedRows, label: "Track") { $0.row.track.songID == $1 || $0.row.track.title == $1 }
            if request.params["verb"]?.stringValue == "favorite" {
                let track = orderedRows[targetIndex].row.track
                let add = !model.library.isFavorite(track)
                try await model.library.toggleFavorite(track)
                return .object(["favorited": .bool(add), "songId": .string(track.songID)])
            }
            tableView(table, didSelectRowAt: IndexPath(row: targetIndex, section: 0))
            return .object(["playedIndex": .int(targetIndex), "songId": .string(orderedRows[targetIndex].row.track.songID)])
        case "list.load_more":
            loadNextRemotePage()
            return .object(["triggered": .bool(true)])
        default:
            throw DebugAPIError.invalidArgument("Unsupported action '\(request.action)' on MusicCollectionViewController")
        }
    }

    public func debugRefresh() {
        refresh()
    }
}

// MARK: - MusicSearchViewController & MusicSearchResultsViewController

extension MusicSearchViewController: DebugPageInspectable, DebugPageActionable {
    public func debugSubmitImmediate(query text: String, targetID: String? = nil) {
        if let targetID, !targetID.isEmpty, searchTargets.contains(where: { $0.id == targetID }) {
            searchTargetID = targetID
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        submit(trimmed, animated: false)
    }

    public var debugPageStatus: DebugPageStatus {
        DebugPageStatus(
            target: isMusicTarget ? "music.discovery" : "search", moduleId: searchTargetID.isEmpty ? "music" : searchTargetID,
            route: "search/discovery", title: "搜索", isBusy: isMusicTarget && discoveryPage?.loadingComponents.isEmpty == false
        )
    }

    public func debugContent(maxItems: Int, includeRaw: Bool) -> DebugContentSnapshot {
        let targetTabs = searchTargets.enumerated().map { idx, opt in
            DebugTabItem(group: "search-target", index: idx, id: opt.id, title: opt.title, selected: opt.id == searchTargetID)
        }
        let historyTerms = history.entries.map(\.text)
        let suggestions = isMusicTarget ? (discoveryPage?.suggestions ?? []) : []
        var termSections: [(id: String, title: String, terms: [String])] = []
        if !historyTerms.isEmpty {
            termSections.append((id: "history", title: "搜索历史", terms: historyTerms))
        }
        if isMusicTarget, !suggestions.isEmpty {
            termSections.append((id: "suggestions", title: "热搜推荐", terms: suggestions))
        }
        let sections = termSections.enumerated().map { sectionIndex, section in
            DebugContentSection(
                index: sectionIndex, id: section.id, title: section.title, kind: "mixed", layout: "list",
                items: section.terms.prefix(maxItems).enumerated().map { idx, term in
                    DebugContentItem(index: idx, id: term, kind: "action", title: term, actions: ["open"])
                }
            )
        }
        return DebugContentSnapshot( target: debugPageStatus.target, kind: "search",
            loading: isMusicTarget && discoveryPage?.loadingComponents.isEmpty == false, tabs: targetTabs, sections: sections,
            extra: ["query": .string(query), "searchTarget": .string(searchTargetID)]
        )
    }

    public func debugPerformAction(_ request: DebugActionRequest) async throws -> DebugJSONValue {
        switch request.action {
        case "search.submit":
            guard let keyword = request.params["query"]?.stringValue, !keyword.isEmpty else {
                throw DebugAPIError.invalidArgument("Missing 'query' for search.submit")
            }
            debugSubmitImmediate(query: keyword, targetID: request.params["target"]?.stringValue)
            return .object(["submitted": .string(keyword), "target": .string(searchTargetID)])
        case "tab.select":
            let target = try DebugLookup.item(request.params, in: searchTargets, label: "Search target") { $0.id == $1 || $0.title == $1 }
            searchTargetID = target.id
            return .object(["target": .string(searchTargetID)])
        case "section.item.invoke":
            let historyTerms = history.entries.map(\.text)
            let suggestions = isMusicTarget ? (discoveryPage?.suggestions ?? []) : []
            let sId = request.params["sectionId"]?.stringValue
            let sIdx = request.params["sectionIndex"]?.intValue ?? 0
            let useSuggestions = isMusicTarget && (sId == "suggestions" || (sId == nil && historyTerms.isEmpty) || sIdx == 1)
            let list = useSuggestions ? suggestions : historyTerms
            let iIdx = try DebugLookup.index(request.params, in: list, indexKeys: ["itemIndex", "index"], defaultIndex: 0, label: "Search term") { $0 == $1 }
            submit(list[iIdx], animated: false)
            return .object(["submitted": .string(list[iIdx])])
        default:
            throw DebugAPIError.invalidArgument("Unsupported action '\(request.action)' on MusicSearchViewController")
        }
    }
}

extension MusicSearchResultsViewController: DebugPageInspectable, DebugPageActionable {
    public func debugSelectTab(_ tab: String) -> Bool {
        let lower = tab.lowercased()
        for kind in kinds {
            switch kind {
            case .all where lower == "all" || lower == "综合": select(kind, animated: false); return true
            case .songs where lower == "songs" || lower == "song" || lower == "单曲": select(kind, animated: false); return true
            case .playlists where lower == "playlists" || lower == "playlist" || lower == "歌单": select(kind, animated: false); return true
            case .additional(let id) where lower == id.lowercased(): select(kind, animated: false); return true
            default: break
            }
        }
        return false
    }

    public var debugPageStatus: DebugPageStatus {
        let pendingActivation = !submittedKeyword.isEmpty && !playback.isClosed && !results.query.utf8.elementsEqual(submittedKeyword.utf8)
        let busy: Bool
        switch selected {
        case .additional(let id):
            busy = (additionalContents[id] as? DebugPageInspectable)?.debugPageStatus.isBusy ?? false
        default:
            busy = pendingActivation || results.songsLoading || results.playlistsLoading
        }
        return DebugPageStatus(
            target: "search", moduleId: searchTargetID.isEmpty ? "music" : searchTargetID, route: "search/results",
            title: submittedKeyword, isBusy: busy
        )
    }

    private var debugSearchHistoryItems: DebugJSONValue {
        .array(history.entries.map { .string($0.text) })
    }

    private func debugSearchHistoryKeyword(_ params: [String: DebugJSONValue]) throws -> String {
        let entries = history.entries
        if let keyword = ["query", "value", "text"].lazy.compactMap({ params[$0]?.stringValue }).first,
           !keyword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard let entry = entries.first(where: { $0.text.utf8.elementsEqual(keyword.utf8) }) else {
                throw DebugAPIError.notFound("Search history query not found: \(keyword)")
            }
            return entry.text
        }
        if let index = params["index"]?.intValue ?? params["itemIndex"]?.intValue {
            guard entries.indices.contains(index) else {
                throw DebugAPIError.notFound("Search history row index \(index) out of range")
            }
            return entries[index].text
        }
        throw DebugAPIError.invalidArgument("Search history action requires query or index")
    }

    public func debugContent(maxItems: Int, includeRaw: Bool) -> DebugContentSnapshot {
        let pendingActivation = !submittedKeyword.isEmpty && !playback.isClosed && !results.query.utf8.elementsEqual(submittedKeyword.utf8)
        let tabs = kinds.enumerated().map { idx, kind -> DebugTabItem in
            let (id, title): (String, String)
            switch kind {
            case .all: (id, title) = ("all", "综合")
            case .songs: (id, title) = ("songs", "单曲")
            case .playlists: (id, title) = ("playlists", "歌单")
            case .additional(let raw):
                let name = additionalCategories.first(where: { $0.target.id == raw })?.target.title ?? raw
                (id, title) = (raw, name)
            }
            return DebugTabItem(group: "search-tab", index: idx, id: id, title: title, selected: kind == selected)
        }
        let historyExtra: [String: DebugJSONValue] = [
            "searchHistoryOpen": .bool(isSearchHistoryOpen),
            "searchHistoryCount": .int(history.entries.count),
            "searchHistoryItems": debugSearchHistoryItems,
        ]
        if case .additional(let id) = selected,
           let inspectable = additionalContents[id] as? DebugPageInspectable {
            var snap = inspectable.debugContent(maxItems: maxItems, includeRaw: includeRaw)
            snap.target = "search"
            snap.kind = "search"
            snap.tabs = tabs
            snap.extra["query"] = .string(submittedKeyword)
            snap.extra["searchTarget"] = .string(id)
            snap.extra.merge(historyExtra) { _, historyValue in historyValue }
            return snap
        }
        let projectedRows: [DebugContentRow]
        if selected == .playlists {
            projectedRows = renderedPlaylists.prefix(maxItems).enumerated().map { idx, pl in
                DebugContentRow(index: idx, id: pl.nativeID, title: pl.title, subtitle: pl.creator, actions: ["open"])
            }
        } else {
            projectedRows = renderedSongs.prefix(maxItems).enumerated().map { idx, song in
                DebugContentRow( index: idx, id: song.track.songID, title: song.track.title,
                    subtitle: [song.track.artistText, song.track.album].filter { !$0.isEmpty }.joined(separator: " - "),
                    actions: ["play", "favorite", "open"],
                    meta: ["platforms": .array(song.matchedPlatforms.map(DebugJSONValue.string))]
                )
            }
        }
        return DebugContentSnapshot(
            target: "search", kind: "search", loading: pendingActivation || results.songsLoading || results.playlistsLoading,
            tabs: tabs, rows: projectedRows,
            extra: historyExtra.merging(["query": .string(submittedKeyword), "searchTarget": .string(searchTargetID)]) { _, resultValue in resultValue }
        )
    }

    public func debugPerformAction(_ request: DebugActionRequest) async throws -> DebugJSONValue {
        switch request.action {
        case "search.history.open":
            guard canOpenSearchHistory else {
                throw DebugAPIError.invalidState("Search history could not be opened")
            }
            _ = searchField.becomeFirstResponder()
            if canOpenSearchHistory { openSearchHistory(animated: false) }
            guard isSearchHistoryOpen else {
                throw DebugAPIError.invalidState("Search history could not be opened")
            }
            return .object(["open": .bool(true), "count": .int(history.entries.count), "items": debugSearchHistoryItems])
        case "search.history.close":
            let wasOpen = isSearchHistoryOpen
            closeSearchHistory(resignFocus: true, animated: false)
            return .object(["closed": .bool(wasOpen)])
        case "search.history.select":
            let keyword = try debugSearchHistoryKeyword(request.params)
            selectSearchHistory(keyword)
            return .object(["selected": .string(keyword)])
        case "search.history.remove":
            let keyword = try debugSearchHistoryKeyword(request.params)
            await history.remove(keyword)
            if let error = history.persistenceError { throw DebugAPIError.internalError(error) }
            refreshSearchHistory(animated: false)
            return .object(["removed": .string(keyword), "count": .int(history.entries.count), "open": .bool(isSearchHistoryOpen)])
        case "search.history.clear":
            await history.clear()
            if let error = history.persistenceError { throw DebugAPIError.internalError(error) }
            refreshSearchHistory(animated: false)
            return .object(["cleared": .bool(true), "count": .int(history.entries.count), "open": .bool(isSearchHistoryOpen)])
        case "search.submit":
            guard let keyword = request.params["query"]?.stringValue, !keyword.isEmpty else {
                throw DebugAPIError.invalidArgument("Missing 'query'")
            }
            debugSubmit(query: keyword, targetID: request.params["target"]?.stringValue)
            if let tab = request.params["tab"]?.stringValue { _ = debugSelectTab(tab) }
            return .object(["submitted": .string(keyword), "target": .string(searchTargetID)])
        case "tab.select":
            if let group = request.params["group"]?.stringValue, group != "search-tab",
               case .additional(let id) = selected,
               let actionable = additionalContents[id] as? DebugPageActionable {
                return try await actionable.debugPerformAction(request)
            }
            if let id = request.params["id"]?.stringValue {
                guard debugSelectTab(id) else { throw DebugAPIError.notFound("Search tab not found: \(id)") }
            } else if let idx = request.params["index"]?.intValue, kinds.indices.contains(idx) {
                select(kinds[idx], animated: false)
            } else {
                throw DebugAPIError.invalidArgument("Invalid search tab selection")
            }
            return .object(["selectedTarget": .string(searchTargetID)])
        case "list.item.invoke", "list.load_more":
            if case .additional(let id) = selected,
               let actionable = additionalContents[id] as? DebugPageActionable {
                return try await actionable.debugPerformAction(request)
            }
            if request.action == "list.load_more" {
                if selected == .playlists { results.more(.playlists) } else { results.more(.songs) }
                return .object(["triggered": .bool(true)])
            }
            if selected == .playlists {
                let idx = try DebugLookup.index(request.params, in: renderedPlaylists, label: "Playlist") { $0.nativeID == $1 || $0.title == $1 }
                router?.showPublicCollection(renderedPlaylists[idx])
                return .object(["openedPlaylist": .string(renderedPlaylists[idx].nativeID)])
            } else {
                let idx = try DebugLookup.index(request.params, in: renderedSongs, label: "Song") { $0.track.songID == $1 || $0.track.title == $1 }
                let verb = request.params["verb"]?.stringValue ?? "play"
                if verb == "favorite" {
                    let song = renderedSongs[idx]
                    let add = !library.isFavorite(song.track)
                    try await library.toggleFavorite(song.track)
                    return .object(["favorited": .bool(add), "songId": .string(song.track.songID)])
                }
                let song = try await results.refreshTrack(renderedSongs[idx])
                try await queue.playSearchBatch([song], query: results.query, index: 0)
                return .object(["playedSongId": .string(renderedSongs[idx].track.songID)])
            }
        default:
            throw DebugAPIError.invalidArgument("Unsupported action '\(request.action)' on MusicSearchResultsViewController")
        }
    }
}

extension MusicPlayerViewController: DebugPageInspectable, DebugPageActionable {
    public var debugPageStatus: DebugPageStatus {
        DebugPageStatus(
            target: "music.player", moduleId: "music", route: "music/player", title: presentation.metadata.track?.title ?? "播放器",
            isBusy: presentation.sourceSession.isResolving, isError: presentation.playback.lastError != nil,
            errorText: presentation.playback.lastError
        )
    }

    public func debugContent(maxItems: Int, includeRaw: Bool) -> DebugContentSnapshot {
        let playerState = presentation.playback.debugPlaybackState
        return DebugContentSnapshot( target: "music.player", kind: "player", loading: presentation.sourceSession.isResolving,
            error: presentation.playback.lastError, player: playerState, settings: .object([
                "lyricExpanded": .bool(isLyricExpanded)
            ])
        )
    }

    public func debugPerformAction(_ request: DebugActionRequest) async throws -> DebugJSONValue {
        switch request.action {
        case "lyric.toggle":
            let next = request.params["expanded"]?.boolValue ?? !isLyricExpanded
            setLyricExpanded(next)
            return .object(["lyricExpanded": .bool(isLyricExpanded)])
        case "tab.select":
            guard let idx = request.params["index"]?.intValue, idx == 0 || idx == 1 else {
                throw DebugAPIError.invalidArgument("MusicPlayerViewController tab.select index must be 0 (record) or 1 (lyrics)")
            }
            setLyricExpanded(idx == 1)
            return .object(["lyricExpanded": .bool(isLyricExpanded)])
        default:
            throw DebugAPIError.invalidArgument("Unsupported action '\(request.action)' on MusicPlayerViewController")
        }
    }
}

extension MusicQueueViewController: DebugPageInspectable, DebugPageActionable {
    public func debugSelectTab(_ tabId: String) {
        loadViewIfNeeded()
        switch tabId {
        case "current", "queue":
            pager.select("current", animated: false)
        case "songs", "history":
            pager.select("songs", animated: false)
        case "playlists", "archives":
            if let first = queue.playedPlaylists.first {
                pager.select("history:" + first.id, animated: false)
            } else {
                pager.select("songs", animated: false)
            }
        default:
            pager.select(tabId, animated: false)
        }
    }

    public var debugPageStatus: DebugPageStatus {
        let target: String
        if selected == "songs" { target = "music.history" }
        else if selected.hasPrefix("history:") { target = "music.archives" }
        else { target = "music.queue" }
        return DebugPageStatus(
            target: target, moduleId: "music", route: "music/queue/\(selected)", title: "播放队列", isBusy: queue.isChangingQueue,
            isError: queue.lastError != nil, errorText: queue.lastError
        )
    }

    public func debugContent(maxItems: Int, includeRaw: Bool) -> DebugContentSnapshot {
        let tabs: [DebugTabItem] = [
            DebugTabItem(group: "queue-tab", index: 0, id: "current", title: "当前播放", selected: selected == "current"),
            DebugTabItem(group: "queue-tab", index: 1, id: "songs", title: "历史单曲", selected: selected == "songs"),
            DebugTabItem(group: "queue-tab", index: 2, id: "playlists", title: "历史歌单", selected: selected.hasPrefix("history:"))
        ]
        let projectedRows: [DebugContentRow]
        if selected == "songs" {
            projectedRows = queue.playedSongs.prefix(maxItems).enumerated().map { idx, row in
                DebugContentRow(
                    index: idx, id: row.id, title: row.track.title, subtitle: "\(row.track.artistText) · \(row.date)",
                    actions: ["play"]
                )
            }
        } else if selected.hasPrefix("history:") {
            projectedRows = queue.playedPlaylists.prefix(maxItems).enumerated().map { idx, pl in
                DebugContentRow(index: idx, id: pl.id, title: pl.title, selected: selected == "history:" + pl.id, actions: ["open", "play"])
            }
        } else {
            projectedRows = entries.prefix(maxItems).enumerated().map { idx, entry in
                let track = queue.song(for: entry)
                return DebugContentRow( index: idx, id: entry.id, title: track.title, subtitle: track.artistText,
                    selected: entry.id == queue.current?.id, actions: ["play", "delete", "move"]
                )
            }
        }
        return DebugContentSnapshot(
            target: debugPageStatus.target, kind: "list", loading: queue.isChangingQueue, error: queue.lastError, tabs: tabs,
            rows: projectedRows
        )
    }

    public func debugPerformAction(_ request: DebugActionRequest) async throws -> DebugJSONValue {
        switch request.action {
        case "tab.select":
            if let id = request.params["id"]?.stringValue { debugSelectTab(id) }
            else {
                let tab = try DebugLookup.item(request.params, in: ["current", "songs", "playlists"], label: "Queue tab") { $0 == $1 }
                debugSelectTab(tab)
            }
            return .object(["selected": .string(selected)])
        case "list.item.invoke":
            let verb = request.params["verb"]?.stringValue ?? "play"
            if selected == "songs" {
                let idx = try DebugLookup.index(request.params, in: queue.playedSongs, label: "Played song") { $0.id == $1 || $0.track.title == $1 }
                try await queue.play(queue.playedSongs[idx].track)
                return .object(["playedHistorySongIndex": .int(idx)])
            } else if selected.hasPrefix("history:") {
                let idx = try DebugLookup.index(request.params, in: queue.playedPlaylists, label: "Played playlist") { $0.id == $1 || $0.title == $1 }
                try await queue.restoreHistory(id: queue.playedPlaylists[idx].id, startPlayback: true)
                return .object(["restoredPlaylistId": .string(queue.playedPlaylists[idx].id)])
            } else {
                let idx = try DebugLookup.index(request.params, in: entries, label: "Queue") { $0.id == $1 || $0.songID == $1 }
                let entry = entries[idx]
                if verb == "delete" {
                    try await queue.removeOccurrences([entry.id], expectedRevision: queue.queueState.revision)
                } else if verb == "move" {
                    guard let toIndex = request.params["toIndex"]?.intValue, entries.indices.contains(toIndex) else {
                        throw DebugAPIError.invalidArgument("Missing or out-of-range 'toIndex' for move")
                    }
                    var ids = entries.map(\.id)
                    let moved = ids.remove(at: idx)
                    ids.insert(moved, at: toIndex)
                    try await queue.reorder(ids, expectedRevision: queue.queueState.revision)
                    return .object([
                        "occurrenceId": .string(entry.id),
                        "verb": .string(verb),
                        "fromIndex": .int(idx),
                        "toIndex": .int(toIndex)
                    ])
                } else {
                    try await queue.selectOccurrence(entry.id)
                }
                return .object(["occurrenceId": .string(entry.id), "verb": .string(verb)])
            }
        default:
            throw DebugAPIError.invalidArgument("Unsupported action '\(request.action)' on MusicQueueViewController")
        }
    }
}

extension MusicFMSettingsViewController: DebugPageInspectable, DebugPageActionable {
    public var debugPageStatus: DebugPageStatus {
        DebugPageStatus(
            target: "music.fm", moduleId: "music", route: "music/fm/settings", title: "私人漫游", isBusy: pendingChoice != nil,
            isError: lastFailure != nil, errorText: lastFailure
        )
    }
    public func debugContent(maxItems: Int, includeRaw: Bool) -> DebugContentSnapshot {
        let rows = (MusicFMModeChoice.main + MusicFMModeChoice.scenes).prefix(maxItems).enumerated().map { idx, choice in
            DebugContentRow(index: idx, id: choice.id, title: choice.title, selected: choice.matches(selection), actions: ["select"])
        }
        return DebugContentSnapshot(target: "music.fm", kind: "list", loading: pendingChoice != nil, error: lastFailure, rows: rows)
    }
    public func debugPerformAction(_ request: DebugActionRequest) async throws -> DebugJSONValue {
        guard request.action == "list.item.invoke" || request.action == "section.item.invoke" else {
            throw DebugAPIError.invalidArgument("Unsupported action '\(request.action)' on MusicFMSettingsViewController")
        }
        let choices = MusicFMModeChoice.main + MusicFMModeChoice.scenes
        let choice = try DebugLookup.item(request.params, in: choices, label: "FM choice") { $0.id == $1 || $0.submode == $1 || $0.title == $1 }
        select(choice)
        return .object(["choiceId": .string(choice.id), "title": .string(choice.title)])
    }
}
#endif
