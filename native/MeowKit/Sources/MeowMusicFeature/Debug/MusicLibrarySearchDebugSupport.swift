#if os(iOS)
import MeowMusicPlatform
import MeowMusicNativeService
import MeowContracts
import UIKit
import MeowDebug
import MeowUI

enum MusicDebugLookup {
    static func index<T>(_ params: [String: DebugJSONValue], in items: [T],
                         indexKeys: [String] = ["index", "itemIndex"],
                         idKeys: [String] = ["id", "itemId", "title"],
                         defaultIndex: Int? = nil, label: String,
                         matches: (T, String) -> Bool) throws -> Int {
        if let index = indexKeys.lazy.compactMap({ params[$0]?.intValue }).first {
            guard items.indices.contains(index) else {
                throw DebugAPIError.invalidArgument("\(label) index \(index) out of range (0..<\(items.count))")
            }
            return index
        }
        if let id = idKeys.lazy.compactMap({ params[$0]?.stringValue }).first {
            guard let index = items.firstIndex(where: { matches($0, id) }) else {
                throw DebugAPIError.notFound("\(label) not found: \(id)")
            }
            return index
        }
        if let defaultIndex {
            guard items.indices.contains(defaultIndex) else { throw DebugAPIError.invalidArgument("\(label) index out of range") }
            return defaultIndex
        }
        throw DebugAPIError.invalidArgument("Provide '\(indexKeys[0])' or '\(idKeys[0])' for \(label)")
    }

    static func item<T>(_ params: [String: DebugJSONValue], in items: [T],
                        indexKeys: [String] = ["index", "itemIndex"],
                        idKeys: [String] = ["id", "itemId", "title"],
                        defaultIndex: Int? = nil, label: String,
                        matches: (T, String) -> Bool) throws -> T {
        items[try index(params, in: items, indexKeys: indexKeys, idKeys: idKeys,
                        defaultIndex: defaultIndex, label: label, matches: matches)]
    }
}

extension MusicLibraryViewController: DebugPageInspectable, DebugPageActionable, DebugPageRefreshable {
    public var debugPageStatus: DebugPageStatus {
        DebugPageStatus(
            target: "music.library", moduleId: "music", route: "music/library", title: "我的",
            isBusy: loading || model.library.isLoading, isError: loadError != nil, errorText: loadError
        )
    }

    public func debugContent(maxItems: Int, includeRaw: Bool) -> DebugContentSnapshot {
        let localCollections = model.library.collections.filter { $0.networkReference == nil }
        let networkCollections = model.library.collections.filter { $0.networkReference != nil }
        func mapItems(_ list: [MusicCollection], limit: Int) -> [DebugContentItem] {
            list.prefix(limit).enumerated().map { idx, c in
                DebugContentItem(
                    index: idx, id: c.id, kind: "playlist", title: c.title, subtitle: "\(c.count) 首", badge: c.kind,
                    coverUrl: c.artwork?.absoluteString, actions: ["open", "play"],
                    meta: ["count": .int(c.count), "kind": .string(c.kind)]
                )
            }
        }
        let localItems = mapItems(localCollections, limit: maxItems)
        let networkItems = mapItems(networkCollections, limit: max(0, maxItems - localItems.count))
        let sections: [DebugContentSection] = [
            DebugContentSection(index: 0, id: "local", title: "我的歌单", kind: "playlist", layout: "list", itemCount: localCollections.count, items: localItems),
            DebugContentSection(index: 1, id: "network", title: "网络歌单", kind: "playlist", layout: "list", itemCount: networkCollections.count, items: networkItems)
        ]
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
        let collection = try MusicDebugLookup.item(request.params, in: list,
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
        return DebugPageStatus(
            target: isDaily ? "music.daily" : "music.playlist", moduleId: "music",
            route: isDaily ? "music/daily" : "music/playlist", title: pageTitle ?? (isDaily ? "每日推荐" : "歌单"),
            isBusy: remotePage?.isLoading == true || localPage?.isLoading == true,
            isError: remotePage?.error != nil || localPage?.error != nil,
            errorText: remotePage?.error?.localizedDescription ?? localPage?.error?.localizedDescription
        )
    }

    public func debugContent(maxItems: Int, includeRaw: Bool) -> DebugContentSnapshot {
        let projectedRows = orderedRows.prefix(maxItems).enumerated().map { idx, entry -> DebugContentRow in
            let track = entry.row.track
            return DebugContentRow(
                index: idx, id: track.songID, title: track.title,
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
            "title": .string(pageTitle ?? ""),
            "trackCount": .int(orderedRows.count),
            "isLocal": .bool(localPage != nil),
            "isDaily": .bool(isDaily)
        ]
        if let dailyBranch {
            detail["dailyBranch"] = .string(dailyBranch)
            detail["canEditStyle"] = .bool(canEditStyle)
            detail["dailyStyleTags"] = .array(dailyStyleTags.map(DebugJSONValue.string))
        }
        return DebugContentSnapshot(
            target: debugPageStatus.target, kind: "list", loading: debugPageStatus.isBusy, error: debugPageStatus.errorText,
            tabs: dailyTabs, rows: projectedRows, hasMore: remotePage?.nextCursor != nil,
            detail: .object(detail)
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
            let branch = try MusicDebugLookup.item(request.params, in: [MusicHomeAction.DailyBranch.default, .style], label: "Daily branch") {
                $0 == .default ? ["default", "默认推荐"].contains($1.lowercased()) : ["style", "风格推荐"].contains($1.lowercased())
            }
            dailyBranches.selectedSegmentIndex = branch == .style ? 1 : 0
            if page.request.dailyBranch != branch {
                prepareDailyBranchSwitch()
                await page.selectDailyBranch(branch)
            }
            return .object([
                "dailyBranch": .string(branch == .style ? "style" : "default"),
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
            let targetIndex = try MusicDebugLookup.index(request.params, in: orderedRows, label: "Track") { $0.row.track.songID == $1 || $0.row.track.title == $1 }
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
        var sections: [DebugContentSection] = []
        if !historyTerms.isEmpty {
            sections.append(DebugContentSection(
                index: sections.count, id: "history", title: "搜索历史", kind: "mixed", layout: "list",
                items: historyTerms.prefix(maxItems).enumerated().map { idx, term in
                    DebugContentItem(index: idx, id: term, kind: "action", title: term, actions: ["open"])
                }
            ))
        }
        if isMusicTarget, !suggestions.isEmpty {
            sections.append(DebugContentSection(
                index: sections.count, id: "suggestions", title: "热搜推荐", kind: "mixed", layout: "list",
                items: suggestions.prefix(maxItems).enumerated().map { idx, term in
                    DebugContentItem(index: idx, id: term, kind: "action", title: term, actions: ["open"])
                }
            ))
        }
        return DebugContentSnapshot(
            target: debugPageStatus.target, kind: "search",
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
            let target = try MusicDebugLookup.item(request.params, in: searchTargets, label: "Search target") { $0.id == $1 || $0.title == $1 }
            searchTargetID = target.id
            return .object(["target": .string(searchTargetID)])
        case "section.item.invoke":
            let historyTerms = history.entries.map(\.text)
            let suggestions = isMusicTarget ? (discoveryPage?.suggestions ?? []) : []
            let sId = request.params["sectionId"]?.stringValue
            let sIdx = request.params["sectionIndex"]?.intValue ?? 0
            let useSuggestions = isMusicTarget && (sId == "suggestions" || (sId == nil && historyTerms.isEmpty) || sIdx == 1)
            let list = useSuggestions ? suggestions : historyTerms
            let iIdx = try MusicDebugLookup.index(request.params, in: list, indexKeys: ["itemIndex", "index"], defaultIndex: 0, label: "Search term") { $0 == $1 }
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
        if case .additional(let id) = selected,
           let inspectable = additionalContents[id] as? DebugPageInspectable {
            var snap = inspectable.debugContent(maxItems: maxItems, includeRaw: includeRaw)
            snap.target = "search"
            snap.kind = "search"
            snap.tabs = tabs
            snap.extra["query"] = .string(submittedKeyword)
            snap.extra["searchTarget"] = .string(id)
            return snap
        }
        let projectedRows: [DebugContentRow]
        if selected == .playlists {
            projectedRows = renderedPlaylists.prefix(maxItems).enumerated().map { idx, pl in
                DebugContentRow(index: idx, id: pl.nativeID, title: pl.title, subtitle: pl.creator, actions: ["open"])
            }
        } else {
            projectedRows = renderedSongs.prefix(maxItems).enumerated().map { idx, song in
                DebugContentRow(
                    index: idx, id: song.track.songID, title: song.track.title,
                    subtitle: [song.track.artistText, song.track.album].filter { !$0.isEmpty }.joined(separator: " - "),
                    actions: ["play", "favorite", "open"],
                    meta: ["platforms": .array(song.matchedPlatforms.map(DebugJSONValue.string))]
                )
            }
        }
        return DebugContentSnapshot(
            target: "search", kind: "search", loading: pendingActivation || results.songsLoading || results.playlistsLoading,
            tabs: tabs, rows: projectedRows,
            extra: ["query": .string(submittedKeyword), "searchTarget": .string(searchTargetID)]
        )
    }

    public func debugPerformAction(_ request: DebugActionRequest) async throws -> DebugJSONValue {
        switch request.action {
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
                let idx = try MusicDebugLookup.index(request.params, in: renderedPlaylists, label: "Playlist") { $0.nativeID == $1 || $0.title == $1 }
                router?.showPublicCollection(renderedPlaylists[idx])
                return .object(["openedPlaylist": .string(renderedPlaylists[idx].nativeID)])
            } else {
                let idx = try MusicDebugLookup.index(request.params, in: renderedSongs, label: "Song") { $0.track.songID == $1 || $0.track.title == $1 }
                let verb = request.params["verb"]?.stringValue ?? "play"
                if verb == "favorite" {
                    let song = renderedSongs[idx]
                    let add = !library.isFavorite(song.track)
                    try await library.toggleFavorite(song.track)
                    return .object(["favorited": .bool(add), "songId": .string(song.track.songID)])
                }
                let song = try await results.refreshTrack(renderedSongs[idx])
                try await queue.play(song)
                return .object(["playedSongId": .string(renderedSongs[idx].track.songID)])
            }
        default:
            throw DebugAPIError.invalidArgument("Unsupported action '\(request.action)' on MusicSearchResultsViewController")
        }
    }
}

#endif
