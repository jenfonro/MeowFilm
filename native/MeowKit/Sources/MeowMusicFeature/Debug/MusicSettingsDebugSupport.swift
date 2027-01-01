#if os(iOS)
import MeowMusicPlatform
import MeowMusicNativeService
import MeowContracts
import UIKit
import MeowDebug
import MeowUI

extension MusicSettingsViewController: DebugSettingsListConfigurable {
    public func debugOpenSection(_ section: String) throws {
        switch section {
        case "accounts": open(.aggregation, animated: false)
        case "sources": open(.sources, animated: false)
        case "exclusions": open(.exclusions, animated: false)
        case "search": open(.search, animated: false)
        case "playback": open(.playback, animated: false)
        case "quality":
            open(.playback, animated: false)
            let qualityVC = MusicQualitySettingsViewController(queue: model.queue, preferences: model.services.preferences, spatial: false, appearance: appearance, themeProvider: themeProvider)
            navigationController?.pushViewController(qualityVC, animated: false)
        case "metadata": open(.metadata, animated: false)
        case "home-source": break
        default:
            throw DebugAPIError.notFound("Unknown music settings section: \(section)")
        }
    }

    public var debugSettingsSpec: DebugSettingsPageSpec { .init(target: "settings.music", moduleId: "music", route: "settings/music", fallbackTitle: "音乐设置", domain: "music", section: nil) }
    public func debugSettingsPayload(maxItems: Int) -> [String: DebugJSONValue] {
        var values = model.debugSettingsJSON(appearance: appearance).objectValue ?? [:]
        if let sel = selection {
            values["homeSourceSelected"] = .string(sel.selected.rawValue)
            values["homeSourceAvailable"] = .array(sel.available.map { .string($0.rawValue) })
        }
        return [
                "domain": .string("music"), "section": .string("root"),
                "sections": .array(["accounts", "sources", "exclusions", "search", "playback", "quality", "metadata", "home-source"].map(DebugJSONValue.string)),
                "values": .object(values)
            ]
    }
    public func debugHandleExtraAction(_ request: DebugActionRequest) async throws -> DebugJSONValue? {
        if request.action == "list.item.invoke" { return nil }
        switch request.action {
        case "setting.set":
            guard let key = request.params["key"]?.stringValue, let val = request.params["value"] else {
                throw DebugAPIError.invalidArgument("Missing 'key' or 'value'")
            }
            switch key {
            case "lockLyric":
                guard let b = val.boolValue else { throw DebugAPIError.invalidArgument("Expected bool for lockLyric") }
                let ok = await appearance.set(\.lockLyric, b)
                return .object(["key": .string(key), "saved": .bool(ok)])
            case "homeSource", "catalogSource":
                guard let raw = val.stringValue, let plat = MusicPlatformID(rawValue: raw) else {
                    throw DebugAPIError.invalidArgument("Invalid music catalog platform")
                }
                try await applyHomeSource(plat)
                return .object(["key": .string(key), "selected": .string(plat.rawValue)])
            case "lyricsEnabled", "showMainLyric", "showRomanization", "showTranslation", "requestQuality":
                var change = MusicSettingsChange(ifRevision: model.queue.preferences.revision)
                if key == "requestQuality" {
                    guard let quality = val.stringValue else { throw DebugAPIError.invalidArgument("Expected string") }
                    change.requestQuality = quality
                } else {
                    guard let enabled = val.boolValue else { throw DebugAPIError.invalidArgument("Expected bool") }
                    if key == "lyricsEnabled" { change.lyricsEnabled = enabled }
                    else if key == "showMainLyric" { change.showMainLyric = enabled }
                    else if key == "showRomanization" { change.showRomanization = enabled }
                    else { change.showTranslation = enabled }
                }
                _ = try await model.services.preferences.updatePlaybackPreferences(change)
                try await model.queue.refresh()
                model.metadata.reloadPreferences()
                return .object(["key": .string(key), "saved": .bool(true)])
            default:
                throw DebugAPIError.invalidArgument("Unsupported music setting key: \(key)")
            }
        case "setting.action":
            let cmd = request.params["command"]?.stringValue ?? ""
            if cmd == "refresh" {
                try await model.load()
                return .object(["refreshed": .bool(true)])
            }
            throw DebugAPIError.invalidArgument("Unsupported music setting command: \(cmd)")
        default:
            throw DebugAPIError.invalidArgument("Unsupported action '\(request.action)' on MusicSettingsViewController")
        }
    }
}

extension MusicAppearanceSettingsViewController: DebugSettingsListConfigurable {
    public var debugSettingsSpec: DebugSettingsPageSpec { .init(target: "settings.general", moduleId: "general", route: "settings/general/appearance", fallbackTitle: "偏好设置", domain: "general", section: "appearance") }
    public func debugSettingsPayload(maxItems: Int) -> [String: DebugJSONValue] {
                return [
                "domain": .string("general"), "section": .string("appearance"), "values": .object([
                    "colorMode": .string(appearance.preferences.colorMode.rawValue),
                    "playlistView": .string(appearance.preferences.playlistView.rawValue),
                    "lockLyric": .bool(appearance.preferences.lockLyric)
                ])
            ]
    }
}

extension MusicAccountsViewController: DebugSettingsListConfigurable {
    public var debugSettingsSpec: DebugSettingsPageSpec { .init(target: "settings.music", moduleId: "music", route: "settings/music/accounts", fallbackTitle: "平台账号", domain: "music", section: "accounts") }
    public var debugIsBusy: Bool { accounts.isBusy || sync.busy || transferBusy }
    public var debugErrorText: String? { accounts.error ?? sync.error }
    public func debugSettingsPayload(maxItems: Int) -> [String: DebugJSONValue] {
        let accountItems = accounts.rows.map { row -> DebugJSONValue in
            .object([ "platform": .string(row.platform.rawValue), "loggedIn": .bool(row.phase == .signedIn),
                "phase": .string(row.phase.rawValue), "nickname": .string(row.nickname),
                "statusText": .string(row.phase.title), "canLogin": .bool(row.canLogin),
                "favorites": .bool(sync.selection(row.platform).favorites),
                "playlists": .bool(sync.selection(row.platform).playlists),
                "shareEnabled": .bool(row.shareEnabled),
                "pending": .bool(accounts.refreshingPlatform == row.platform)
            ])
        }
        return [
                "domain": .string("music"), "section": .string("accounts"), "available": .bool(sync.isActive),
                "syncPhase": .string(sync.state.phase.rawValue),
                "pending": .int(sync.state.pending), "unresolvedFences": .int(sync.state.unresolvedFences),
                "confirmationToken": .optional(sync.state.confirmation?.token),
                "confirmationPreview": confirmationDialog?.summary(maxItems: maxItems) ?? .null,
                "canSync": .bool(sync.canSync), "accounts": .array(accountItems)
            ]
    }
    public func debugHandleExtraAction(_ request: DebugActionRequest) async throws -> DebugJSONValue? {
        if request.action == "list.item.invoke" { return nil }
        if request.action == "setting.action" {
            let command = request.params["command"]?.stringValue ?? ""
            switch command {
            case "import_accounts", "account.import_file":
                guard let path = request.params["path"]?.stringValue else { throw DebugAPIError.invalidArgument("Missing 'path'") }
                guard beginSelection() else { throw DebugAPIError.invalidState("Account transfer unavailable or busy") }
                importFile(URL(fileURLWithPath: path))
                return .object(["command": .string(command), "started": .bool(true)])
            case "export_accounts", "account.export_file":
                guard let path = request.params["path"]?.stringValue else { throw DebugAPIError.invalidArgument("Missing 'path'") }
                let service = model.services.accountTransfers
                let payload = try await service.exportAccountDocument()
                try payload.write(to: URL(fileURLWithPath: path), options: [.atomic])
                return .object(["command": .string(command), "exported": .bool(true), "bytes": .int(payload.count)])
            default:
                throw DebugAPIError.invalidArgument("Unsupported account transfer command: \(command)")
            }
        }
        throw DebugAPIError.invalidArgument("Unsupported action '\(request.action)' on MusicAccountsViewController")
    }
}

extension MusicSourceManagementViewController: DebugManagementPageConfigurable {
    public func debugHandleExtraAction(_ request: DebugActionRequest) async throws -> DebugJSONValue? {
        if request.action == "list.item.invoke" { return nil }
        guard request.action == "setting.action" else {
            throw DebugAPIError.invalidArgument("Unsupported action '\(request.action)' on MusicSourceManagementViewController")
        }
        let command = request.params["command"]?.stringValue ?? ""
        switch command {
        case "import_file", "source.import_file":
            guard let path = request.params["path"]?.stringValue else { throw DebugAPIError.invalidArgument("Missing 'path'") }
            if let id = request.params["id"]?.stringValue { state.update(id, file: URL(fileURLWithPath: path)) }
            else { state.importFiles([URL(fileURLWithPath: path)]) }
        case "import_url", "source.import_url":
            guard let url = request.params["url"]?.stringValue else { throw DebugAPIError.invalidArgument("Missing 'url'") }
            state.download(url)
        default:
            throw DebugAPIError.invalidArgument("Unsupported source import command: \(command)")
        }
        return .object(["command": .string(command), "started": .bool(true)])
    }

    public var debugSettingsSpec: DebugSettingsPageSpec { .init(target: "settings.music", moduleId: "music", route: "settings/music/sources", fallbackTitle: "音源管理", domain: "music", section: "sources") }
    public var debugIsBusy: Bool { state.savingOfficial || state.importing }
    public var debugErrorText: String? { state.error }
    public func debugSettingsPayload(maxItems: Int) -> [String: DebugJSONValue] {
        let scripts = state.scripts.prefix(maxItems).map { s -> DebugJSONValue in
            .object([ "id": .string(s.id), "name": .string(s.name), "enabled": .bool(s.enabled),
                "version": .string(s.version), "state": .string(s.state.rawValue)
            ])
        }
        return [
                "domain": .string("music"), "section": .string("sources"),
                "official": .array(state.official.map { .string($0.rawValue) }), "scripts": .array(scripts)
            ]
    }
}

extension MusicSourceExclusionsViewController: DebugPageInspectable, DebugPageActionable, DebugPageRefreshable {
    public var debugPageStatus: DebugPageStatus {
        DebugPageStatus(target: "settings.music.exclusions", moduleId: "music", route: "settings/music/exclusions", title: "错源管理")
    }
    public func debugContent(maxItems: Int, includeRaw: Bool) -> DebugContentSnapshot {
        let items = debugGroups.prefix(maxItems).enumerated().map { index, row in
            DebugContentItem(index: index, id: row.id, kind: "song", title: row.title,
                subtitle: row.artist, badge: "已禁用 \(row.count) 个源", actions: ["open"])
        }
        let section = DebugContentSection(index: 0, id: "groups", title: "错源", kind: "list", layout: "list",
            hasMore: debugGroups.count > items.count, itemCount: debugGroups.count, items: items)
        return DebugContentSnapshot(target: "settings.music.exclusions", kind: "sections", sections: [section], extra: [
            "filter": .string(debugFilter), "groups": .array(items.map { .object(["id": .string($0.id), "title": .string($0.title), "artist": .string($0.subtitle ?? ""), "count": .string($0.badge ?? "")]) })
        ])
    }
    public func debugPerformAction(_ request: DebugActionRequest) async throws -> DebugJSONValue {
        switch request.action {
        case "refresh", "setting.action": debugRefresh(); return .object(["refreshed": .bool(true)])
        case "search":
            guard let query = request.params["query"]?.stringValue else { throw DebugAPIError.invalidArgument("Missing query") }
            debugSetFilter(query); return .object(["filter": .string(query)])
        case "group.open":
            guard let id = request.params["songId"]?.stringValue else { throw DebugAPIError.invalidArgument("Missing songId") }
            debugOpenGroup(id); return .object(["opened": .string(id)])
        case "add": debugOpenAdd(); return .object(["opened": .bool(true)])
        default: throw DebugAPIError.invalidArgument("Unsupported music exclusion action")
        }
    }
    public func debugRefresh() { debugReload() }
}

extension MusicSongExclusionDetailViewController: DebugSettingsListConfigurable {
    public var debugSettingsSpec: DebugSettingsPageSpec { .init(target: "settings.music.exclusions.detail", moduleId: "music", route: "settings/music/exclusions/detail", fallbackTitle: "歌曲错源", domain: "music", section: "exclusions") }
    public func debugSettingsPayload(maxItems: Int) -> [String: DebugJSONValue] {
        ["domain": .string("music"), "section": .string("exclusions-detail"), "songId": .string(debugSongID), "songTitle": .string(debugSongTitle),
         "items": .array(debugRows.prefix(maxItems).map { .object(["id": .string($0.id), "sourceLabel": .string($0.label), "scope": .string($0.scope)]) })]
    }
    public func debugHandleExtraAction(_ request: DebugActionRequest) async throws -> DebugJSONValue? {
        switch request.action {
        case "restore":
            guard let id = request.params["exclusionId"]?.stringValue else { throw DebugAPIError.invalidArgument("Missing exclusionId") }
            try await debugRestore(id); return .object(["restored": .string(id)])
        case "restore.all": try await debugRestoreAll(); return .object(["restoredAll": .bool(true)])
        case "add": debugAdd(); return .object(["opened": .bool(true)])
        default: return nil
        }
    }
}

extension MusicExclusionAddViewController: DebugPageInspectable, DebugPageActionable, DebugPageRefreshable {
    public var debugPageStatus: DebugPageStatus {
        DebugPageStatus(target: "settings.music.exclusions.add", moduleId: "music", route: "settings/music/exclusions/add", title: "添加错源")
    }
    public func debugContent(maxItems: Int, includeRaw: Bool) -> DebugContentSnapshot {
        DebugContentSnapshot(target: "settings.music.exclusions.add", kind: "list", extra: debugSnapshot(maxItems: maxItems))
    }
    public func debugPerformAction(_ request: DebugActionRequest) async throws -> DebugJSONValue {
        switch request.action {
        case "search":
            guard let query = request.params["query"]?.stringValue else { throw DebugAPIError.invalidArgument("Missing query") }
            await withCheckedContinuation { continuation in debugSearch(query) { continuation.resume() } }; return .object(["query": .string(query)])
        case "song.select":
            guard let id = request.params["songId"]?.stringValue else { throw DebugAPIError.invalidArgument("Missing songId") }
            try await debugSelectSong(id); return .object(["songId": .string(id)])
        case "source.toggle":
            guard let id = request.params["sourceId"]?.stringValue else { throw DebugAPIError.invalidArgument("Missing sourceId") }
            debugToggleSource(id); return .object(["sourceId": .string(id)])
        case "submit": try await debugSubmit(); return .object(["saved": .bool(true)])
        case "refresh", "setting.action": debugRefresh(); return .object(["refreshed": .bool(true)])
        default: throw DebugAPIError.invalidArgument("Unsupported music exclusion add action")
        }
    }
    public func debugRefresh() { debugLoad() }
}

extension MusicSearchSettingsViewController: DebugSettingsListConfigurable {
    public var debugSettingsSpec: DebugSettingsPageSpec { .init(target: "settings.music", moduleId: "music", route: "settings/music/search", fallbackTitle: "搜索设置", domain: "music", section: "search") }
    public func debugSettingsPayload(maxItems: Int) -> [String: DebugJSONValue] {
                return [
                "domain": .string("music"), "section": .string("search"),
                "searchPlaylists": .bool(store.preferences.searchPlaylists),
                "songPlatforms": .array(store.preferences.songs.platforms.map { .string($0.rawValue) }),
                "playlistPlatforms": .array(store.preferences.playlists.platforms.map { .string($0.rawValue) }),
                "platformOrder": platformPage.map { .array($0.order.map { .string($0.rawValue) }) } ?? .null
            ]
    }
    public func debugHandleExtraAction(_ request: DebugActionRequest) async throws -> DebugJSONValue? {
        if request.action == "list.item.invoke" { return nil }
        switch request.action {
        case "platform.toggle":
            guard let window = platformPage else {
                throw DebugAPIError.invalidState("MusicSearchPlatformsViewController is not open")
            }
            guard let raw = request.params["platform"]?.stringValue,
                  let platform = MusicPlatformID(rawValue: raw),
                  let enabled = request.params["enabled"]?.boolValue else {
                throw DebugAPIError.invalidArgument("Provide 'platform' and boolean 'enabled'")
            }
            await window.setEnabled(platform, enabled: enabled)?.value
            return .object([ "kind": .string(window.kind.rawValue),
                "platforms": .array(window.settings.platforms.map { .string($0.rawValue) })
            ])
        case "platform.move":
            guard let window = platformPage else {
                throw DebugAPIError.invalidState("MusicSearchPlatformsViewController is not open")
            }
            guard let from = request.params["from"]?.intValue,
                  let to = request.params["to"]?.intValue else {
                throw DebugAPIError.invalidArgument("Provide integer 'from' and 'to'")
            }
            await window.movePlatform(from: from, to: to)?.value
            return .object([ "kind": .string(window.kind.rawValue),
                "order": .array(window.order.map { .string($0.rawValue) }),
                "platforms": .array(window.settings.platforms.map { .string($0.rawValue) })
            ])
        default:
            throw DebugAPIError.invalidArgument("Unsupported action '\(request.action)' on MusicSearchSettingsViewController")
        }
    }
}

extension MusicPlaybackSettingsViewController: DebugSettingsListConfigurable {
    public var debugSettingsSpec: DebugSettingsPageSpec { .init(target: "settings.music", moduleId: "music", route: "settings/music/playback", fallbackTitle: "播放设置", domain: "music", section: "playback") }
}

extension MusicQualitySettingsViewController: DebugSettingsListConfigurable {
    public var debugSettingsSpec: DebugSettingsPageSpec { .init(target: "settings.music", moduleId: "music", route: "settings/music/quality", fallbackTitle: "音质设置", domain: "music", section: "quality") }
}

extension MusicMetadataSettingsViewController: DebugSettingsListConfigurable {
    public var debugSettingsSpec: DebugSettingsPageSpec { .init(target: "settings.music", moduleId: "music", route: "settings/music/metadata", fallbackTitle: "歌词／封面设置", domain: "music", section: "metadata") }
}

@MainActor
public extension MusicFeature {
    func debugSettingsJSON(appearance: MusicAppearancePreferencesStore) -> DebugJSONValue {
        .object([ "requestQuality": .string(queue.preferences.requestQuality),
            "qualityEnabled": .array(queue.preferences.qualityEnabled.map(DebugJSONValue.string)),
            "qualityOrder": .array(queue.preferences.qualityOrder.map(DebugJSONValue.string)),
            "spatialEnabled": .array(queue.preferences.spatialEnabled.map(DebugJSONValue.string)),
            "spatialOrder": .array(queue.preferences.spatialOrder.map(DebugJSONValue.string)),
            "lyricsEnabled": .bool(queue.preferences.lyricsEnabled),
            "showMainLyric": .bool(queue.preferences.showMainLyric),
            "showRomanization": .bool(queue.preferences.showRomanization),
            "lyricPriorityOrder": .array((services.preferences.cachedMetadataPreferences?.lyricPriorityOrder ?? MusicLyricPriority.allCases).map { .string($0.rawValue) }),
            "metadataPlatforms": .array((services.preferences.cachedMetadataPreferences?.platforms ?? MusicPlatformID.allCases).map { .string($0.rawValue) }),
            "showTranslation": .bool(queue.preferences.showTranslation),
            "officialSources": .array(queue.preferences.officialSources.map { .string($0.rawValue) }),
            "lockLyric": .bool(appearance.preferences.lockLyric),
            "colorMode": .string(appearance.preferences.colorMode.rawValue),
            "playlistView": .string(appearance.preferences.playlistView.rawValue),
            "mode": .string(queue.preferences.mode.title), "platformsCount": .int(MusicPlatformID.allCases.count),
            "collectionsCount": .int(library.collections.count), "scriptSourceError": .optional(sourceSession.lastError)
        ])
    }
}

#endif
