#if os(iOS)
import UIKit
import MeowContracts
import MeowDebug
import MeowUI

@MainActor
private extension FilmDanmakuPreferencesStore {
    var debugValues: DebugJSONValue {
        let p = preferences
        return .object([
            "enabled": .bool(p.enabled), "displayArea": .int(p.displayArea),
            "opacity": .int(p.opacity), "fontScale": .int(p.fontScale),
            "blockFixed": .bool(p.blockFixed), "blockScroll": .bool(p.blockScroll),
            "blockColor": .bool(p.blockColor), "blockAdvanced": .bool(p.blockAdvanced),
            "blockRepeatCount": .bool(p.blockRepeatCount)
        ])
    }
}

extension FilmDanmakuSettingsController: DebugSettingsListConfigurable {
    var debugSettingsSpec: DebugSettingsPageSpec {
        .init(target: "settings.film", moduleId: "film", route: "settings/film/danmaku",
              fallbackTitle: "弹幕设置", domain: "film", section: "danmaku")
    }
}

// MARK: - Film Settings Controllers

extension FilmSettingsViewController: DebugSettingsListConfigurable {
    public func debugOpenSection(_ section: String) throws {
        let page: UIViewController
        switch section {
        case "danmaku":
            page = FilmDanmakuSettingsController(owner: model.player.danmaku, themeProvider: themeProvider)
        case "search-rules":
            page = FilmRulePageViewController(owner: model.rules, group: .search, themeProvider: themeProvider)
        case "season-rules":
            page = FilmRulePageViewController(owner: model.rules, group: .season, themeProvider: themeProvider)
        case "rules":
            page = FilmSmartMatchingViewController(model: model, themeProvider: themeProvider)
        case "cats":
            page = FilmCatSourcesViewController(service: model.sources, initialSnapshot: model.snapshot, themeProvider: themeProvider)
        case "videos":
            page = FilmVideoSourcesViewController(service: model.sources, initialSnapshot: model.snapshot, themeProvider: themeProvider)
        case "metadata":
            if isServerStandardUser {
                throw DebugAPIError.invalidState("Scraper settings hidden for server standard user")
            }
            page = FilmDataSourceSettingsViewController(model: model, themeProvider: themeProvider)
        case "pan":
            page = PanAccountsViewController(model: model.pan, themeProvider: themeProvider)
        case "pan-routing":
            page = FilmPanInterceptionViewController(model: model, themeProvider: themeProvider)
        case "manual", "blocks":
            guard let playback = model.playback else { throw DebugAPIError.invalidState("Film playback library unavailable") }
            page = FilmPlaybackLibraryController(owner: playback, area: section == "manual" ? .manual : .blocks, images: images, themeProvider: themeProvider)
        case "preferences":
            guard let playback = model.playback else {
                throw DebugAPIError.invalidState("Film smart playback settings unavailable")
            }
            page = FilmSmartPlaybackSettingsController(owner: playback, themeProvider: themeProvider)
        case "preferences-detail":
            guard let playback = model.playback else {
                throw DebugAPIError.invalidState("Film playback preferences unavailable")
            }
            page = FilmPlaybackPreferencesController(owner: playback, area: .preferences, themeProvider: themeProvider)
        case "site-clean":
            guard let playback = model.playback else {
                throw DebugAPIError.invalidState("Film site clean settings unavailable")
            }
            page = FilmSiteCleanSettingsViewController(owner: playback, themeProvider: themeProvider)
        case "auto-prepare":
            guard let playback = model.playback else {
                throw DebugAPIError.invalidState("Film auto prepare settings unavailable")
            }
            page = FilmPlaybackPreferencesController(owner: playback, area: .autoPrepare, themeProvider: themeProvider)
        case "player":
            page = FilmPlayerSettingsController(owner: model.player, playback: model.playback, themeProvider: themeProvider)
        default:
            throw DebugAPIError.notFound("Unknown film settings section: \(section)")
        }
        navigationController?.pushViewController(page, animated: false)
    }

    public var debugSettingsSpec: DebugSettingsPageSpec { .init(target: "settings.film", moduleId: "film", route: "settings/film", fallbackTitle: "影视设置", domain: "film") }
    public var debugIsBusy: Bool { false }
    public var debugErrorText: String? { model.loadError }

    public func debugContent(maxItems: Int, includeRaw: Bool) -> DebugContentSnapshot {
        var visibleSections = ["rules", "search-rules", "season-rules", "cats", "videos", "metadata", "pan", "pan-routing", "preferences", "preferences-detail", "site-clean", "auto-prepare", "manual", "blocks", "player", "danmaku"]
        if isServerStandardUser {
            visibleSections.removeAll { $0 == "metadata" }
        }
        return DebugContentSnapshot(
            target: "settings.film",
            kind: "settings",
            error: model.loadError,
            settings: .object([
                "domain": .string("film"),
                "section": .string("root"),
                "sections": .array(visibleSections.map(DebugJSONValue.string)),
                "values": .object([
                    "defaultRate": .number(model.player.preferences.defaultRate),
                    "danmakuPersonMask": .bool(model.player.preferences.danmakuPersonMask),
                    "danmaku": model.player.danmaku.debugValues,
                    "playerEngine": .string(String(describing: model.player.preferences.engine)),
                    "autoPictureInPicture": .bool(model.player.preferences.autoPictureInPicture),
                    "backgroundPlayback": .bool(model.player.preferences.backgroundPlayback),
                    "playbackAvailable": .bool(model.playback != nil),
                    "historyFastStart": .bool(model.playback?.preferences?.historyFastStart ?? false),
                    "homeVideosCount": .int(model.snapshot?.homeVideos.count ?? 0),
                    "isServerStandardUser": .bool(isServerStandardUser)
                ])
            ])
        )
    }

    public func debugHandleExtraAction(_ request: DebugActionRequest) async throws -> DebugJSONValue? {
        if request.action == "setting.action", request.params["command"]?.stringValue == "refresh" {
            model.start()
            return .object(["refreshed": .bool(true)])
        }
        throw DebugAPIError.invalidArgument("Unsupported action '\(request.action)' on FilmSettingsViewController")
    }
}

extension FilmRulePageViewController: DebugPageInspectable, DebugPageActionable {
    public var debugPageStatus: DebugPageStatus {
        let sec = group == .search ? "search-rules" : group == .season ? "season-rules" : "rules"
        return DebugPageStatus(
            target: "settings.film",
            moduleId: "film",
            route: "settings/film/\(sec)",
            title: pageTitle ?? "规则设置",
            isBusy: owner.busy || writing || testing,
            settingsDomain: "film",
            settingsSection: sec
        )
    }

    public func debugContent(maxItems: Int, includeRaw: Bool) -> DebugContentSnapshot {
        let sec = group == .search ? "search-rules" : group == .season ? "season-rules" : "rules"
        let rules = owner.rules(group)
        let rows = rules.prefix(maxItems).enumerated().map { idx, rule in
            DebugContentRow(
                index: idx,
                id: "rule:\(idx)",
                title: rule.pattern.isEmpty ? "规则 \(idx + 1)" : rule.pattern,
                subtitle: rule.replace.isEmpty ? rule.flags : "\(rule.replace) (\(rule.flags))",
                actions: []
            )
        }
        return DebugContentSnapshot(
            target: "settings.film",
            kind: "settings",
            loading: owner.busy || writing || testing,
            rows: rows,
            settings: .object([
                "domain": .string("film"),
                "section": .string(sec),
                "count": .int(rules.count)
            ])
        )
    }

    public func debugPerformAction(_ request: DebugActionRequest) async throws -> DebugJSONValue {
        if request.action == "setting.action" {
            let command = request.params["command"]?.stringValue ?? ""
            if command == "test" {
                runTest()
                return .object(["opened": .string("test")])
            }
            if command == "save" {
                try await debugSave()
                return .object(["saved": .bool(true), "count": .int(owner.rules(group).count)])
            }
            if command == "add_rule" || command == "rules.add" {
                guard let pattern = request.params["pattern"]?.stringValue, !pattern.isEmpty else {
                    throw DebugAPIError.invalidArgument("Missing non-empty 'pattern' for rule addition")
                }
                let replace = request.params["replace"]?.stringValue ?? ""
                let flags = request.params["flags"]?.stringValue ?? ""
                try await debugAddRule(pattern: pattern, replace: replace, flags: flags)
                return .object(["added": .bool(true), "count": .int(owner.rules(group).count)])
            }
            if command == "restore_defaults" || command == "rules.restore_defaults" {
                try await debugRestoreDefaults()
                return .object(["restored": .bool(true), "count": .int(owner.rules(group).count)])
            }
        }
        throw DebugAPIError.invalidArgument("Unsupported action '\(request.action)' on FilmRulePageViewController")
    }
}

extension FilmSmartMatchingViewController: DebugSettingsListConfigurable {
    public var debugSettingsSpec: DebugSettingsPageSpec { .init(target: "settings.film", moduleId: "film", route: "settings/film/rules", fallbackTitle: "智能匹配", domain: "film", section: "rules") }

}

extension FilmCatSourcesViewController: DebugManagementPageConfigurable {
    public var debugSettingsSpec: DebugSettingsPageSpec { .init(target: "settings.film", moduleId: "film", route: "settings/film/cats", fallbackTitle: "猫源管理", domain: "film", section: "cats") }
    public var debugIsBusy: Bool { busy }
    public var debugErrorText: String? { snapshot?.runtimeError }

    public func debugContent(maxItems: Int, includeRaw: Bool) -> DebugContentSnapshot {
        let cats = snapshot?.cats ?? []
        let rows = cats.prefix(maxItems).enumerated().map { idx, cat in
            DebugContentRow(
                index: idx,
                id: cat.installationId,
                title: cat.name,
                subtitle: "\(filmSourceState(cat.state)) · \(filmSourceState(cat.updateState))",
                state: cat.enabled ? "on" : "off",
                actions: cat.canConfigure ? ["open", "configure"] : ["open"],
                meta: [
                    "managementUrl": .optional(cat.managementUrl),
                    "canConfigure": .bool(cat.canConfigure),
                    "enabled": .bool(cat.enabled),
                    "sourceType": .string(cat.sourceType),
                    "state": .string(cat.state),
                    "updateState": .string(cat.updateState),
                ]
            )
        }
        return DebugContentSnapshot(
            target: "settings.film",
            kind: "settings",
            loading: busy,
            error: snapshot?.runtimeError,
            rows: rows,
            settings: .object([
                "domain": .string("film"),
                "section": .string("cats"),
                "count": .int(cats.count),
            ])
        )
    }
    public func debugHandleExtraAction(_ request: DebugActionRequest) async throws -> DebugJSONValue? {
        switch request.action {
        case "setting.action":
            let command = request.params["command"]?.stringValue ?? ""
            if command == "cat.configure" {
                let cats = snapshot?.cats ?? []
                let cat: FilmCatSource
                if let id = request.params["installationId"]?.stringValue ?? request.params["id"]?.stringValue {
                    guard let found = cats.first(where: { $0.installationId == id }) else {
                        throw DebugAPIError.notFound("Cat source not found: \(id)")
                    }
                    cat = found
                } else {
                    let index = request.params["index"]?.intValue ?? 0
                    guard cats.indices.contains(index) else {
                        throw DebugAPIError.invalidArgument("Cat source index \(index) out of range")
                    }
                    cat = cats[index]
                }
                return .object(["opened": .bool(openConfigWeb(for: cat))])
            }
            if command == "import_network" {
                importSource(local: false)
                return .object(["opened": .string("network_import")])
            }
            if command == "import_local" {
                importSource(local: true)
                return .object(["opened": .string("local_import")])
            }
            throw DebugAPIError.invalidArgument("Unsupported setting.action '\(command)' on FilmCatSourcesViewController")
        case "list.item.invoke":
            let cats = snapshot?.cats ?? []
            let cat: FilmCatSource
            if let id = request.params["id"]?.stringValue {
                guard let found = cats.first(where: { $0.installationId == id }) else {
                    throw DebugAPIError.notFound("Cat source not found: \(id)")
                }
                cat = found
            } else {
                let index = request.params["index"]?.intValue ?? 0
                guard cats.indices.contains(index) else {
                    throw DebugAPIError.invalidArgument("Cat source index \(index) out of range (0..<\(cats.count))")
                }
                cat = cats[index]
            }
            if request.params["action"]?.stringValue == "configure" || request.params["verb"]?.stringValue == "configure" {
                return .object(["opened": .bool(openConfigWeb(for: cat))])
            }
            navigationController?.pushViewController(
                FilmCatDetailController(service: service, initialSnapshot: snapshot, installationId: cat.installationId, themeProvider: themeProvider),
                animated: false
            )
            return .object(["openedCatId": .string(cat.installationId), "name": .string(cat.name)])
        default:
            throw DebugAPIError.invalidArgument("Unsupported action '\(request.action)' on FilmCatSourcesViewController")
        }
    }
}

extension FilmVideoSourcesViewController: DebugManagementPageConfigurable {
    public var debugSettingsSpec: DebugSettingsPageSpec { .init(target: "settings.film", moduleId: "film", route: "settings/film/videos", fallbackTitle: "视频源管理", domain: "film", section: "videos") }
    public var debugIsBusy: Bool { busy || detecting }
    public var debugErrorText: String? { nil }

    public func debugContent(maxItems: Int, includeRaw: Bool) -> DebugContentSnapshot {
        let builtin = FilmVideoSource.builtinDoubanKey
        let rows = debugManagementRows(maxItems: maxItems).map { row in
            let isBuiltin = row.id == "film.video.\(builtin.installationId).\(builtin.siteKey)"
            return DebugContentRow(index: row.index, id: row.id, title: row.title, subtitle: isBuiltin ? "内置" : row.subtitle,
                selected: row.selected, state: row.state,
                actions: !isBuiltin && !busy && !detecting ? row.actions + ["delete"] : row.actions,
                meta: ["isBuiltin": .bool(isBuiltin)])
        }
        return DebugContentSnapshot(target: "settings.film", kind: "settings", loading: busy || detecting, rows: rows, settings: .object(["domain": .string("film"), "section": .string("videos")]))
    }
    public func debugHandleExtraAction(_ request: DebugActionRequest) async throws -> DebugJSONValue? {
        if (request.action == "list.item.invoke" && (request.params["action"]?.stringValue == "delete" || request.params["verb"]?.stringValue == "delete")) ||
            (request.action == "setting.action" && request.params["command"]?.stringValue == "video.delete") {
            guard !busy && !detecting else {
                throw DebugAPIError.invalidState("Video sources page is busy")
            }
            let videos = snapshot?.videos ?? []
            let video: FilmVideoSource
            if let installationId = request.params["installationId"]?.stringValue,
               let siteKey = request.params["siteKey"]?.stringValue {
                guard let found = videos.first(where: { $0.key.installationId == installationId && $0.key.siteKey == siteKey }) else {
                    throw DebugAPIError.notFound("Video source not found: \(installationId):\(siteKey)")
                }
                video = found
            } else if let id = request.params["id"]?.stringValue {
                guard let found = videos.first(where: {
                    id == "film.video.\($0.key.installationId).\($0.key.siteKey)" ||
                        id == "\($0.key.installationId):\($0.key.siteKey)" || id == $0.key.siteKey
                }) else {
                    throw DebugAPIError.notFound("Video source not found: \(id)")
                }
                video = found
            } else if let index = request.params["index"]?.intValue {
                guard videos.indices.contains(index) else {
                    throw DebugAPIError.invalidArgument("Video source index \(index) out of range (0..<\(videos.count))")
                }
                video = videos[index]
            } else {
                throw DebugAPIError.invalidArgument("Specify 'installationId' and 'siteKey', 'id', or 'index' for video deletion")
            }
            guard !video.isBuiltin else { throw DebugAPIError.invalidArgument("Cannot delete a built-in source") }
            try await service.deleteVideo(video.key)
            return .object([
                "id": .string("film.video.\(video.key.installationId).\(video.key.siteKey)"),
                "installationId": .string(video.key.installationId), "siteKey": .string(video.key.siteKey),
                "deleted": .bool(true)
            ])
        }
        if request.action == "list.item.invoke" { return try debugInvokeManagementRow(params: request.params) }
        throw DebugAPIError.invalidArgument("Unsupported action '\(request.action)' on FilmVideoSourcesViewController")
    }
}

extension FilmDataSourceSettingsViewController: DebugPageInspectable {
    public var debugPageStatus: DebugPageStatus {
        DebugPageStatus(target: "settings.film", moduleId: "film", route: "settings/film/metadata", title: pageTitle ?? "数据源设置", settingsDomain: "film", settingsSection: "metadata")
    }
    public func debugContent(maxItems: Int, includeRaw: Bool) -> DebugContentSnapshot {
        DebugContentSnapshot(target: "settings.film", kind: "settings", settings: .object(["domain": .string("film"), "section": .string("metadata")]))
    }
}

extension PanAccountsViewController: DebugPageInspectable, DebugPageActionable {
    public var debugPageStatus: DebugPageStatus {
        DebugPageStatus(target: "settings.film", moduleId: "film", route: "settings/film/pan", title: pageTitle ?? "网盘账号", settingsDomain: "film", settingsSection: "pan")
    }
    public func debugContent(maxItems: Int, includeRaw: Bool) -> DebugContentSnapshot {
        let rows = model.rows.prefix(maxItems).enumerated().map { idx, row in
            let available = !row.busy && row.account?.status != nil
            return DebugContentRow(
                index: idx,
                id: row.id.rawValue,
                title: row.id.title,
                subtitle: row.statusTitle,
                actions: available ? [row.isConfigured ? "manage" : "login"] : [],
                meta: ["loggedIn": .bool(row.account?.status == .signedIn), "configured": .bool(row.isConfigured), "busy": .bool(row.busy)]
            )
        }
        return DebugContentSnapshot(
            target: "settings.film",
            kind: "settings",
            rows: rows,
            settings: .object(["domain": .string("film"), "section": .string("pan")])
        )
    }
    public func debugPerformAction(_ request: DebugActionRequest) async throws -> DebugJSONValue {
        guard request.action == "list.item.invoke" else {
            throw DebugAPIError.invalidArgument("Unsupported action '\(request.action)' on PanAccountsViewController")
        }
        let row: PanAccountRow
        if let id = request.params["id"]?.stringValue,
           let matched = model.rows.first(where: { $0.id.rawValue == id }) {
            row = matched
        } else {
            let idx = request.params["index"]?.intValue ?? 0
            guard model.rows.indices.contains(idx) else {
                throw DebugAPIError.invalidArgument("Pan account index \(idx) out of range")
            }
            row = model.rows[idx]
        }
        let op = row.isConfigured ? "manage" : "login"
        if let action = request.params["action"]?.stringValue, action != op {
            throw DebugAPIError.invalidArgument("Unsupported pan account action: \(action)")
        }
        guard openAccount(row) else { throw DebugAPIError.invalidState("Pan account unavailable") }
        return .object(["provider": .string(row.id.rawValue), "operation": .string(op)])
    }
}

extension FilmPanInterceptionViewController: DebugSettingsListConfigurable {
    public var debugSettingsSpec: DebugSettingsPageSpec { .init(target: "settings.film", moduleId: "film", route: "settings/film/pan-routing", fallbackTitle: "网盘拦截", domain: "film", section: "pan-routing") }

}

extension FilmSmartPlaybackSettingsController: DebugSettingsListConfigurable {
    public var debugSettingsSpec: DebugSettingsPageSpec { .init(target: "settings.film", moduleId: "film", route: "settings/film/preferences", fallbackTitle: "智能播放", domain: "film", section: "preferences") }

}

extension FilmPlayerSettingsController: DebugSettingsListConfigurable {
    public var debugSettingsSpec: DebugSettingsPageSpec { .init(target: "settings.film", moduleId: "film", route: "settings/film/player", fallbackTitle: "播放器设置", domain: "film", section: "player") }

    public func debugContent(maxItems: Int, includeRaw: Bool) -> DebugContentSnapshot {
        let rows = debugContentRows(maxItems: maxItems)
        var payload = debugSettingsPayload(maxItems: maxItems)
        payload["historyFastStart"] = .bool(playback?.preferences?.historyFastStart ?? false)
        payload["infoButton"] = .string("film.player.historyFastStart.info")
        payload["infoButtonVisible"] = .bool(area == .controls)
        return DebugContentSnapshot(
            target: debugSettingsSpec.target,
            kind: "settings",
            loading: debugIsBusy,
            error: debugErrorText,
            rows: rows,
            settings: .object(payload)
        )
    }

    public func debugHandleExtraAction(_ request: DebugActionRequest) async throws -> DebugJSONValue? {
        switch request.action {
        case "setting.set":
            let key = (request.params["key"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let value = (request.params["value"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            switch key {
            case "historyFastStart", "film.player.historyFastStart":
                guard let playback, let enabled = request.params["value"]?.boolValue else {
                    throw DebugAPIError.invalidArgument("\(key) requires a bool value and playback settings")
                }
                try await playback.setHistoryFastStart(enabled)
                update()
                return .object(["key": .string("historyFastStart"), "value": .bool(enabled), "saved": .bool(true)])
            case "engine", "playerEngine", "film.player.engine":
                guard let engine = PlaybackVideoEngine(rawValue: value.lowercased()) else {
                    throw DebugAPIError.invalidArgument("Unsupported playback engine '\(value)' (expected 'native' or 'aether')")
                }
                await owner.set(\.engine, engine)
                update()
                return .object(["key": .string("engine"), "value": .string(engine.rawValue)])
            case "backgroundPlayback", "film.player.backgroundPlayback",
                 "autoPictureInPicture", "film.player.autoPictureInPicture",
                 "showsControlCenter", "film.player.showsControlCenter":
                guard let enabled = request.params["value"]?.boolValue else {
                    throw DebugAPIError.invalidArgument("\(key) must be bool")
                }
                let name = String(key.split(separator: ".").last!)
                let path: WritableKeyPath<FilmPlayerPreferences, Bool>
                switch name {
                case "backgroundPlayback": path = \.backgroundPlayback
                case "autoPictureInPicture": path = \.autoPictureInPicture
                default: path = \.showsControlCenter
                }
                let saved = await owner.set(path, enabled)
                update()
                return .object(["key": .string(name), "value": .bool(enabled), "saved": .bool(saved)])
            default:
                throw DebugAPIError.invalidArgument("Unsupported setting key '\(key)' on FilmPlayerSettingsController")
            }
        default:
            return nil
        }
    }
}

extension FilmPlaybackPreferencesController: DebugSettingsListConfigurable {
    public var debugSettingsSpec: DebugSettingsPageSpec { .init(target: "settings.film", moduleId: "film", route: "settings/film/\(debugAreaKey)", fallbackTitle: "偏好设置", domain: "film", section: "\(debugAreaKey)") }

    private var debugAreaKey: String {
        switch area {
        case .preferences: return "preferences-detail"
        case .siteClean: return "site-clean"
        case .autoPrepare: return "auto-prepare"
        }
    }

}

extension FilmPlaybackLibraryController: DebugPageInspectable, DebugPageActionable, DebugPageRefreshable {
    public var debugPageStatus: DebugPageStatus {
        DebugPageStatus(target: area == .manual ? "settings.film.manual" : "settings.film.blocks", moduleId: "film", route: "settings/film/\(area == .manual ? "manual" : "blocks")", title: pageTitle ?? "影视匹配")
    }
    public func debugContent(maxItems: Int, includeRaw: Bool) -> DebugContentSnapshot {
        let values = debugGroups.prefix(maxItems).enumerated().map { index, item in
            DebugContentItem(index: index, id: item.id, kind: area == .manual ? "manual-group" : "block-group", title: item.title, badge: String(item.count), actions: ["open"])
        }
        let section = DebugContentSection(index: 0, id: "groups", title: "影片", kind: "list", layout: "list", hasMore: debugGroups.count > values.count, itemCount: debugGroups.count, items: values)
        return DebugContentSnapshot(target: area == .manual ? "settings.film.manual" : "settings.film.blocks", kind: "sections", sections: [section], extra: ["filter": .string(debugFilter)])
    }
    public func debugPerformAction(_ request: DebugActionRequest) async throws -> DebugJSONValue {
        switch request.action {
        case "refresh", "setting.action": debugRefresh(); return .object(["refreshed": .bool(true)])
        case "add": debugOpenAdd(); return .object(["opened": .bool(true)])
        case "search":
            guard let query = request.params["query"]?.stringValue else { throw DebugAPIError.invalidArgument("Missing query") }
            debugFilter(query); return .object(["filter": .string(query)])
        case "group.open":
            guard let id = request.params["targetId"]?.stringValue else { throw DebugAPIError.invalidArgument("Missing targetId") }
            debugOpenGroup(id); return .object(["targetId": .string(id)])
        default: throw DebugAPIError.invalidArgument("Unsupported film library action")
        }
    }
}

extension FilmManualMatchDetailController: DebugSettingsListConfigurable {
    public var debugSettingsSpec: DebugSettingsPageSpec { .init(target: "settings.film.manual.detail", moduleId: "film", route: "settings/film/manual/detail", fallbackTitle: "人工匹配明细", domain: "film", section: "manual") }
    public func debugSettingsPayload(maxItems: Int) -> [String: DebugJSONValue] {
        ["domain": .string("film"), "section": .string("manual"), "targetTitle": .string(debugTarget),
         "items": .array(debugItems.prefix(maxItems).map { .object(["id": .string($0.id), "site": .string($0.title), "detail": .string($0.detail), "enabled": .bool($0.enabled), "failures": .int($0.failures)]) })]
    }
}
extension FilmMatchBlocksDetailController: DebugSettingsListConfigurable {
    public var debugSettingsSpec: DebugSettingsPageSpec { .init(target: "settings.film.blocks.detail", moduleId: "film", route: "settings/film/blocks/detail", fallbackTitle: "匹配禁用明细", domain: "film", section: "blocks") }
    public func debugSettingsPayload(maxItems: Int) -> [String: DebugJSONValue] {
        ["domain": .string("film"), "section": .string("blocks"), "targetTitle": .string(debugTarget),
         "items": .array(debugItems.prefix(maxItems).map { .object(["id": .string($0.id), "site": .string($0.title), "detail": .string($0.detail)]) })]
    }
}

extension FilmManualMatchEditor: DebugPageInspectable, DebugPageActionable {
    public var debugPageStatus: DebugPageStatus { DebugPageStatus(target: "settings.film.manual.editor", moduleId: "film", route: "settings/film/manual/editor", title: pageTitle ?? "人工匹配编辑") }
    public func debugContent(maxItems: Int, includeRaw: Bool) -> DebugContentSnapshot {
        DebugContentSnapshot(target: "settings.film.manual.editor", kind: "form", extra: ["kind": .string(debugKind), "targetTitle": .string(debugTargetTitle), "selectedSource": .string(debugSourceName), "hasTarget": .bool(debugHasTarget)])
    }
    public func debugPerformAction(_ request: DebugActionRequest) async throws -> DebugJSONValue {
        switch request.action {
        case "save": debugSave(); return .object(["saving": .bool(true)])
        case "target.select":
            guard let id = request.params["targetId"]?.stringValue else { throw DebugAPIError.invalidArgument("Missing targetId") }
            debugChooseTarget(id, title: request.params["title"]?.stringValue); return .object(["targetId": .string(id)])
        case "target.search":
            guard let query = request.params["query"]?.stringValue else { throw DebugAPIError.invalidArgument("Missing query") }
            return .array(try await debugSearchTMDB(query))
        case "site.search":
            guard let sourceKey = request.params["sourceKey"]?.stringValue, let query = request.params["query"]?.stringValue else { throw DebugAPIError.invalidArgument("Missing sourceKey or query") }
            return .array(try await debugSearchSite(sourceKey: sourceKey, query: query))
        case "setting.set":
            guard let field = request.params["field"]?.stringValue, let value = request.params["value"]?.stringValue else { throw DebugAPIError.invalidArgument("Missing field or value") }
            debugSet(field, value); return .object(["field": .string(field)])
        default: throw DebugAPIError.invalidArgument("Unsupported manual editor action")
        }
    }
}
#endif
