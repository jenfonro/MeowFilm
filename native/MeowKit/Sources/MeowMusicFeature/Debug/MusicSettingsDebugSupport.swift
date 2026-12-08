#if os(iOS)
import MeowMusicPlatform
import MeowMusicNativeService
import MeowContracts
import UIKit
import MeowDebug
import MeowUI

extension MusicSettingsViewController: DebugPageInspectable, DebugPageActionable {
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

    public var debugPageStatus: DebugPageStatus {
        DebugPageStatus(
            target: "settings.music", moduleId: "music", route: "settings/music", title: "音乐设置", isBusy: false,
            settingsDomain: "music", settingsSection: nil
        )
    }

    public func debugContent(maxItems: Int, includeRaw: Bool) -> DebugContentSnapshot {
        var values = model.debugSettingsJSON(appearance: appearance).objectValue ?? [:]
        if let sel = selection {
            values["homeSourceSelected"] = .string(sel.selected.rawValue)
            values["homeSourceAvailable"] = .array(sel.available.map { .string($0.rawValue) })
        }
        return DebugContentSnapshot(
            target: "settings.music", kind: "settings", loading: false, rows: debugContentRows(maxItems: maxItems),
            settings: .object([
                "domain": .string("music"),
                "section": .string("root"),
                "sections": .array(["accounts", "sources", "exclusions", "search", "playback", "quality", "metadata", "home-source"].map(DebugJSONValue.string)),
                "values": .object(values)
            ])
        )
    }

    public func debugPerformAction(_ request: DebugActionRequest) async throws -> DebugJSONValue {
        switch request.action {
        case "list.item.invoke":
            return try debugInvokeRow(params: request.params)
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
            case "lyricsEnabled", "showTranslation", "requestQuality":
                var change = MusicSettingsChange(ifRevision: model.queue.preferences.revision)
                if key == "requestQuality" {
                    guard let quality = val.stringValue else { throw DebugAPIError.invalidArgument("Expected string") }
                    change.requestQuality = quality
                } else {
                    guard let enabled = val.boolValue else { throw DebugAPIError.invalidArgument("Expected bool") }
                    if key == "lyricsEnabled" { change.lyricsEnabled = enabled }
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

extension MusicAppearanceSettingsViewController: DebugPageInspectable, DebugPageActionable {
    public var debugPageStatus: DebugPageStatus {
        DebugPageStatus(
            target: "settings.general", moduleId: "general", route: "settings/general/appearance", title: "偏好设置",
            settingsDomain: "general", settingsSection: "appearance"
        )
    }

    public func debugContent(maxItems: Int, includeRaw: Bool) -> DebugContentSnapshot {
        DebugContentSnapshot(
            target: "settings.general", kind: "settings", rows: debugContentRows(maxItems: maxItems),
            settings: .object([
                "domain": .string("general"),
                "section": .string("appearance"),
                "values": .object([
                    "colorMode": .string(appearance.preferences.colorMode.rawValue),
                    "playlistView": .string(appearance.preferences.playlistView.rawValue),
                    "lockLyric": .bool(appearance.preferences.lockLyric)
                ])
            ])
        )
    }

    public func debugPerformAction(_ request: DebugActionRequest) async throws -> DebugJSONValue {
        if request.action == "list.item.invoke" { return try debugInvokeRow(params: request.params) }
        throw DebugAPIError.invalidArgument("Use general setting.set via host for appearance updates")
    }
}

extension MusicAccountsViewController: DebugPageInspectable, DebugPageActionable {
    public var debugPageStatus: DebugPageStatus {
        DebugPageStatus(target: "settings.music", moduleId: "music", route: "settings/music/accounts", title: "平台账号", isBusy: accounts.isBusy || sync.busy || transferBusy, isError: accounts.error != nil, errorText: accounts.error, settingsDomain: "music", settingsSection: "accounts")
    }
    public func debugContent(maxItems: Int, includeRaw: Bool) -> DebugContentSnapshot {
        let accountItems = accounts.rows.map { row -> DebugJSONValue in
            .object([
                "platform": .string(row.platform.rawValue),
                "loggedIn": .bool(row.phase == .signedIn),
                "phase": .string(row.phase.rawValue),
                "nickname": .string(row.nickname),
                "statusText": .string(row.phase.title),
                "canLogin": .bool(row.canLogin),
                "pending": .bool(accounts.refreshingPlatform == row.platform)
            ])
        }
        return DebugContentSnapshot(
            target: "settings.music", kind: "settings", loading: accounts.isBusy || sync.busy || transferBusy,
            error: accounts.error, rows: debugContentRows(maxItems: maxItems),
            settings: .object([
                "domain": .string("music"),
                "section": .string("accounts"),
                "available": .bool(sync.isActive),
                "canSync": .bool(sync.canSync),
                "accounts": .array(accountItems)
            ])
        )
    }
    public func debugPerformAction(_ request: DebugActionRequest) async throws -> DebugJSONValue {
        if request.action == "list.item.invoke" { return try debugInvokeRow(params: request.params) }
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

extension MusicSourceManagementViewController: DebugPageInspectable, DebugPageActionable {
    public func debugPerformAction(_ request: DebugActionRequest) async throws -> DebugJSONValue {
        if request.action == "list.item.invoke" { return try debugInvokeManagementRow(params: request.params) }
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

    public var debugPageStatus: DebugPageStatus {
        DebugPageStatus(target: "settings.music", moduleId: "music", route: "settings/music/sources", title: "音源管理", isBusy: state.savingOfficial || state.importing, isError: state.error != nil, errorText: state.error, settingsDomain: "music", settingsSection: "sources")
    }
    public func debugContent(maxItems: Int, includeRaw: Bool) -> DebugContentSnapshot {
        let scripts = state.scripts.prefix(maxItems).map { s -> DebugJSONValue in
            .object([
                "id": .string(s.id),
                "name": .string(s.name),
                "enabled": .bool(s.enabled),
                "version": .string(s.version),
                "state": .string(s.state.rawValue)
            ])
        }
        return DebugContentSnapshot(
            target: "settings.music", kind: "settings", loading: state.savingOfficial || state.importing, error: state.error,
            rows: debugManagementRows(maxItems: maxItems),
            settings: .object([
                "domain": .string("music"),
                "section": .string("sources"),
                "official": .array(state.official.map { .string($0.rawValue) }),
                "scripts": .array(scripts)
            ])
        )
    }
}

extension MusicSourceExclusionsViewController: DebugPageInspectable, DebugPageActionable {
    public var debugPageStatus: DebugPageStatus {
        DebugPageStatus(target: "settings.music", moduleId: "music", route: "settings/music/exclusions", title: "错源管理", settingsDomain: "music", settingsSection: "exclusions")
    }
    public func debugContent(maxItems: Int, includeRaw: Bool) -> DebugContentSnapshot {
        DebugContentSnapshot(target: "settings.music", kind: "settings", rows: debugContentRows(maxItems: maxItems), settings: .object(["domain": .string("music"), "section": .string("exclusions")]))
    }
    public func debugPerformAction(_ request: DebugActionRequest) async throws -> DebugJSONValue {
        if request.action == "list.item.invoke" { return try debugInvokeRow(params: request.params) }
        throw DebugAPIError.invalidArgument("Unsupported action '\(request.action)' on MusicSourceExclusionsViewController")
    }
}

extension MusicSearchSettingsViewController: DebugPageInspectable, DebugPageActionable {
    public var debugPageStatus: DebugPageStatus {
        DebugPageStatus(target: "settings.music", moduleId: "music", route: "settings/music/search", title: "搜索设置", settingsDomain: "music", settingsSection: "search")
    }
    public func debugContent(maxItems: Int, includeRaw: Bool) -> DebugContentSnapshot {
        DebugContentSnapshot(
            target: "settings.music", kind: "settings", rows: debugContentRows(maxItems: maxItems),
            settings: .object([
                "domain": .string("music"),
                "section": .string("search"),
                "searchPlaylists": .bool(store.preferences.searchPlaylists),
                "songPlatforms": .array(store.preferences.songs.platforms.map { .string($0.rawValue) }),
                "playlistPlatforms": .array(store.preferences.playlists.platforms.map { .string($0.rawValue) }),
                "platformDialogOrder": platformWindow.map { .array($0.order.map { .string($0.rawValue) }) } ?? .null
            ])
        )
    }
    public func debugPerformAction(_ request: DebugActionRequest) async throws -> DebugJSONValue {
        switch request.action {
        case "list.item.invoke":
            return try debugInvokeRow(params: request.params)
        case "platform.toggle":
            guard let window = platformWindow else {
                throw DebugAPIError.invalidState("MusicSearchPlatformsViewController is not open")
            }
            guard let raw = request.params["platform"]?.stringValue,
                  let platform = MusicPlatformID(rawValue: raw),
                  let enabled = request.params["enabled"]?.boolValue else {
                throw DebugAPIError.invalidArgument("Provide 'platform' and boolean 'enabled'")
            }
            await window.setEnabled(platform, enabled: enabled)?.value
            return .object([
                "kind": .string(window.kind.rawValue),
                "platforms": .array(window.settings.platforms.map { .string($0.rawValue) })
            ])
        case "platform.move":
            guard let window = platformWindow else {
                throw DebugAPIError.invalidState("MusicSearchPlatformsViewController is not open")
            }
            guard let from = request.params["from"]?.intValue,
                  let to = request.params["to"]?.intValue else {
                throw DebugAPIError.invalidArgument("Provide integer 'from' and 'to'")
            }
            await window.movePlatform(from: from, to: to)?.value
            return .object([
                "kind": .string(window.kind.rawValue),
                "order": .array(window.order.map { .string($0.rawValue) }),
                "platforms": .array(window.settings.platforms.map { .string($0.rawValue) })
            ])
        default:
            throw DebugAPIError.invalidArgument("Unsupported action '\(request.action)' on MusicSearchSettingsViewController")
        }
    }
}

extension MusicPlaybackSettingsViewController: DebugPageInspectable, DebugPageActionable {
    public var debugPageStatus: DebugPageStatus {
        DebugPageStatus(target: "settings.music", moduleId: "music", route: "settings/music/playback", title: "播放设置", settingsDomain: "music", settingsSection: "playback")
    }
    public func debugContent(maxItems: Int, includeRaw: Bool) -> DebugContentSnapshot {
        DebugContentSnapshot(target: "settings.music", kind: "settings", rows: debugContentRows(maxItems: maxItems), settings: .object(["domain": .string("music"), "section": .string("playback")]))
    }
    public func debugPerformAction(_ request: DebugActionRequest) async throws -> DebugJSONValue {
        if request.action == "list.item.invoke" { return try debugInvokeRow(params: request.params) }
        throw DebugAPIError.invalidArgument("Unsupported action '\(request.action)' on MusicPlaybackSettingsViewController")
    }
}

extension MusicQualitySettingsViewController: DebugPageInspectable, DebugPageActionable {
    public var debugPageStatus: DebugPageStatus {
        DebugPageStatus(target: "settings.music", moduleId: "music", route: "settings/music/quality", title: "音质设置", settingsDomain: "music", settingsSection: "quality")
    }
    public func debugContent(maxItems: Int, includeRaw: Bool) -> DebugContentSnapshot {
        DebugContentSnapshot(target: "settings.music", kind: "settings", rows: debugContentRows(maxItems: maxItems), settings: .object(["domain": .string("music"), "section": .string("quality")]))
    }
    public func debugPerformAction(_ request: DebugActionRequest) async throws -> DebugJSONValue {
        if request.action == "list.item.invoke" { return try debugInvokeRow(params: request.params) }
        throw DebugAPIError.invalidArgument("Unsupported action '\(request.action)' on MusicQualitySettingsViewController")
    }
}

extension MusicMetadataSettingsViewController: DebugPageInspectable, DebugPageActionable {
    public var debugPageStatus: DebugPageStatus {
        DebugPageStatus(target: "settings.music", moduleId: "music", route: "settings/music/metadata", title: "歌词／封面设置", settingsDomain: "music", settingsSection: "metadata")
    }
    public func debugContent(maxItems: Int, includeRaw: Bool) -> DebugContentSnapshot {
        DebugContentSnapshot(target: "settings.music", kind: "settings", rows: debugContentRows(maxItems: maxItems), settings: .object(["domain": .string("music"), "section": .string("metadata")]))
    }
    public func debugPerformAction(_ request: DebugActionRequest) async throws -> DebugJSONValue {
        if request.action == "list.item.invoke" { return try debugInvokeRow(params: request.params) }
        throw DebugAPIError.invalidArgument("Unsupported action '\(request.action)' on MusicMetadataSettingsViewController")
    }
}

#endif
