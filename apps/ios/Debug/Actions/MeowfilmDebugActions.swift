#if os(iOS)
import UIKit
import MeowContracts
import MeowDebug
import MeowRuntime
import MeowUI
import MeowPlayback
import MeowMusicFeature
import MeowMusicNativeService
import MeowMusicPlatform
import MeowFilmFeature
import MeowNovelFeature

@MainActor
extension MeowfilmDebugHost {
    private func requireNovelReader() throws -> NovelReaderViewController {
        guard let reader = activeBusinessController() as? NovelReaderViewController else {
            throw DebugAPIError.invalidState("NovelReaderViewController is not active")
        }
        return reader
    }

    private func videoSourcesJSON(_ videos: [FilmVideoSource]) -> DebugJSONValue {
        .object(["videosCount": .int(videos.count), "videos": .array(videos.map { video in
            .object(["installationId": .string(video.key.installationId), "siteKey": .string(video.key.siteKey),
                "name": .string(video.name), "enabled": .bool(video.options.enabled), "searchEnabled": .bool(video.options.searchEnabled),
                "homeVisible": .bool(video.options.homeVisible), "aggregateImages": .bool(video.options.aggregateImages),
                "detectionResult": .optional(video.detection?.result)])
        })])
    }
    private func importedCatJSON(_ cat: FilmCatSource, command: String) -> DebugJSONValue {
        .object(["executed": .bool(true), "command": .string(command),
            "installationId": .string(cat.installationId), "state": .string(cat.state)])
    }

    // MARK: - UI Actions

    func debugUIAction(_ body: [String: DebugJSONValue]) async throws -> DebugJSONValue {
        guard let action = body["action"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !action.isEmpty else {
            throw DebugAPIError.invalidArgument("Missing required string field 'action'")
        }
        if action == "app.quit" { return try await performDebugQuit() }
        if isIsolatedMode {
            guard MeowfilmMaintenanceViewController.debugActions.contains(action) else {
                throw DebugAPIError.invalidState("Action unavailable in isolated maintenance mode")
            }
        }
        let params = body["params"]?.objectValue ?? [:]
        let waitIdle = body["waitIdle"]?.boolValue ?? false
        let timeoutMs = body["timeoutMs"]?.intValue ?? 15000

        DebugRuntime.log(.uiAction, sub: "debug.action", event: action, data: .object(params))

        let result: DebugJSONValue
        switch action {
        case "menu.open":
            if let id = (params["id"] ?? params["accessibilityId"])?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty {
                guard let window else { throw DebugAPIError.invalidState("UIWindow is not ready") }
                func find(_ view: UIView) -> UIControl? {
                    guard !view.isHidden, view.alpha >= 0.01 else { return nil }
                    for child in view.subviews.reversed() { if let found = find(child) { return found } }
                    return (view as? UIControl)?.accessibilityIdentifier == id ? view as? UIControl : nil
                }
                guard let control = find(window) else { throw DebugAPIError.notFound("Visible control not found: \(id)") }
                control.sendActions(for: .touchUpInside)
            } else {
                let coordinator = try requireCoordinator()
                guard let main = coordinator.main, coordinator.navigation.topViewController === main,
                      coordinator.root.presentedViewController == nil else { throw DebugAPIError.invalidState("Primary shell is not available") }
                guard main.triggerLeadingAction(for: main.selectedPage) else { throw DebugAPIError.invalidState("Current primary page has no leading menu action") }
            }
            result = .object(["opened": .bool(DebugPopupMenuRegistry.shared.active != nil), "activeMenu": DebugPopupMenuRegistry.shared.active?.debugMenuSnapshot() ?? .null])

        case "menu.action":
            guard let menu = DebugPopupMenuRegistry.shared.active else { throw DebugAPIError.invalidState("No active popup menu") }
            result = try menu.debugInvokeMenuItem(id: params["id"]?.stringValue, title: (params["title"] ?? params["label"])?.stringValue, index: params["index"]?.intValue)

        case "menu.reorder":
            guard let menu = DebugPopupMenuRegistry.shared.active else { throw DebugAPIError.invalidState("No active popup menu") }
            guard let raw = params["orderedIds"]?.arrayValue else { throw DebugAPIError.invalidArgument("'orderedIds' must be a non-empty array of strings") }
            let ids = raw.compactMap(\.stringValue)
            guard ids.count == raw.count, !ids.isEmpty else { throw DebugAPIError.invalidArgument("'orderedIds' must be a non-empty array of strings") }
            result = try menu.debugReorderMenu(orderedIDs: ids)

        case "menu.close":
            DebugPopupMenuRegistry.shared.active?.debugDismissMenu()
            result = .object(["closed": .bool(true)])

        case "dialog.action":
            result = try await performDialogAction(params)

        case "search.submit":
            guard let query = params["query"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !query.isEmpty else {
                throw DebugAPIError.invalidArgument("Missing non-empty 'query' for search.submit")
            }
            var navParams: [String: DebugJSONValue] = ["query": .string(query)]
            if let t = params["target"] { navParams["target"] = t }
            if let tab = params["tab"] { navParams["tab"] = tab }
            result = try await debugNavOpen(["target": .string("search"), "params": .object(navParams)])

        case "setting.set", "setting.action":
            if let active = activeBusinessController() as? any DebugPageActionable {
                do {
                    result = try await active.debugPerformAction(DebugActionRequest(action: action, params: params))
                } catch let err as DebugAPIError where err.code == .invalidArgument {
                    if let fallback = try await performGlobalSettingAction(action: action, params: params) {
                        result = fallback
                    } else {
                        throw err
                    }
                }
            } else if let fallback = try await performGlobalSettingAction(action: action, params: params) {
                result = fallback
            } else {
                throw DebugAPIError.invalidState("Current page does not support '\(action)'")
            }

        case let syncAction where syncAction.hasPrefix("sync."):
            result = try await performSyncDebugAction(syncAction, params: params)

        default:
            guard let active = activeBusinessController() as? any DebugPageActionable else {
                throw DebugAPIError.invalidState("Current page does not support ui/action '\(action)'")
            }
            result = try await active.debugPerformAction(DebugActionRequest(action: action, params: params))
        }

        await waitForNavigationTransitionIfNeeded()
        if let modalVC = presentedModalChain().last, modalVC.isBeingPresented {
            try await waitForTransitionIfNeeded(of: modalVC)
        }
        if let dialogVC = activeDialogController(), dialogVC.isBeingPresented {
            try await waitForTransitionIfNeeded(of: dialogVC)
        }

        if waitIdle {
            _ = try await debugUIWait(["condition": .string("idle"), "timeoutMs": .int(timeoutMs)])
        }

        return .object([ "action": .string(action), "result": result, "state": debugUIState()
        ])
    }

    private func performDialogAction(_ params: [String: DebugJSONValue]) async throws -> DebugJSONValue {
        let dialogAction = params["action"]?.stringValue ?? "confirm"
        if let alert = activeDialogController() as? UIAlertController {
            let registered = DebugAlertActionRegistry.shared.actions(for: alert) ?? []
            let chosen: DebugAlertActionRegistry.RegisteredAction?
            switch dialogAction {
            case "cancel":
                chosen = registered.first(where: { $0.kind == "cancel" }) ?? registered.first
            case "confirm":
                chosen = registered.first(where: { $0.kind != "cancel" }) ?? registered.first
            case "dismiss":
                if alert.isBeingPresented { try await waitForTransitionIfNeeded(of: alert) }
                try await dismissAndWait(alert)
                return .object(["dismissed": .bool(true), "type": .string("UIAlertController")])
            case "button":
                if let idx = params["index"]?.intValue {
                    chosen = registered.first(where: { $0.index == idx })
                } else if let label = params["label"]?.stringValue {
                    chosen = registered.first(where: { $0.label == label })
                } else {
                    throw DebugAPIError.invalidArgument("Provide 'index' or 'label' for dialog button action")
                }
            default:
                throw DebugAPIError.invalidArgument("Unknown dialog action: \(dialogAction)")
            }
            if let chosen {
                if alert.isBeingPresented { try await waitForTransitionIfNeeded(of: alert) }
                chosen.handler()
                if alert.isBeingDismissed {
                    try await waitForTransitionIfNeeded(of: alert, expectDismissed: true)
                } else if alert.presentingViewController != nil {
                    try await dismissAndWait(alert)
                }
                return .object([ "invoked": .string(chosen.label), "index": .int(chosen.index),
                    "type": .string("UIAlertController")
                ])
            }
            throw DebugAPIError.invalidState("Alert action could not be resolved in DebugAlertActionRegistry")
        }

        if let dialogVC = activeDialogController(), let dialog = dialogVC as? any DebugDialogControllable {
            if dialogVC.isBeingPresented { try await waitForTransitionIfNeeded(of: dialogVC) }
            let snapshot = dialog.debugDialogSnapshot()
            switch dialogAction {
            case "confirm":
                let label = try dialog.debugInvokeDialogAction(kind: "confirm", index: nil, label: nil)
                try await settleDialog(dialogVC)
                return .object(["invoked": .string(label), "type": .string(snapshot.typeName)])
            case "cancel":
                let label = try dialog.debugInvokeDialogAction(kind: "cancel", index: nil, label: nil)
                try await settleDialog(dialogVC, dismiss: true)
                return .object(["invoked": .string(label), "dismissed": .bool(true), "type": .string(snapshot.typeName)])
            case "dismiss":
                if snapshot.actions.contains(where: { $0.kind == "cancel" && $0.enabled }) {
                    let label = try dialog.debugInvokeDialogAction(kind: "cancel", index: nil, label: nil)
                    try await settleDialog(dialogVC, dismiss: true)
                    return .object(["invoked": .string(label), "dismissed": .bool(true), "type": .string(snapshot.typeName)])
                }
                try await dismissAndWait(dialogVC)
                return .object(["dismissed": .bool(true), "type": .string(snapshot.typeName)])
            case "button":
                let idx = params["index"]?.intValue
                let labelArg = params["label"]?.stringValue
                guard idx != nil || labelArg != nil else {
                    throw DebugAPIError.invalidArgument("Provide 'index' or 'label' for dialog button action")
                }
                let invoked = try dialog.debugInvokeDialogAction(kind: nil, index: idx, label: labelArg)
                try await settleDialog(dialogVC)
                var payload: [String: DebugJSONValue] = [
                    "invoked": .string(invoked), "type": .string(snapshot.typeName)
                ]
                if let idx { payload["index"] = .int(idx) }
                return .object(payload)
            default:
                throw DebugAPIError.invalidArgument("Unknown dialog action: \(dialogAction)")
            }
        }

        if dialogAction == "dismiss", let sheet = presentedModalChain().last {
            if sheet.isBeingPresented { try await waitForTransitionIfNeeded(of: sheet) }
            try await dismissAndWait(sheet)
            return .object(["dismissed": .bool(true), "type": .string(String(describing: type(of: sheet)))])
        }
        throw DebugAPIError.invalidState("No active dialog is currently presented")
    }

    private func settleDialog(_ controller: UIViewController, dismiss: Bool = false) async throws {
        if controller.isBeingDismissed { try await waitForTransitionIfNeeded(of: controller, expectDismissed: true) }
        else if dismiss, controller.presentingViewController != nil { try await dismissAndWait(controller) }
    }

    private func dismissAndWait(_ controller: UIViewController) async throws {
        await dismissImmediate(controller)
        try await waitForTransitionIfNeeded(of: controller, expectDismissed: true)
    }

    func waitForNavigationTransitionIfNeeded() async {
        while let transition = coordinator?.navigation.transitionCoordinator {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                MainActor.assumeIsolated {
                    let box = TransitionWaitBox(continuation: continuation)
                    box.lifecycleToken = PageViewController.addLifecycleObserver { _ in
                        if self.coordinator?.navigation.transitionCoordinator == nil { box.finish() }
                    }
                    let queued = transition.animate(alongsideTransition: nil) { _ in box.finish() }
                    if !queued || self.coordinator?.navigation.transitionCoordinator == nil { box.finish() }
                }
            }
        }
    }

    func waitForTransitionIfNeeded(of controller: UIViewController, expectDismissed: Bool = false) async throws {
        @MainActor func isSettled() -> Bool {
            let transitioning = controller.isBeingPresented || controller.isBeingDismissed
            let stillPresented = expectDismissed && controller.presentingViewController != nil
            return !transitioning && !stillPresented
        }
        if isSettled() { return }
        guard let coordinator = controller.transitionCoordinator else {
            await Task.yield()
            if expectDismissed && controller.presentingViewController != nil {
                throw DebugAPIError.invalidState("Dialog dismissal did not complete")
            }
            return
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            MainActor.assumeIsolated {
                let box = TransitionWaitBox(continuation: continuation)
                box.lifecycleToken = PageViewController.addLifecycleObserver { _ in
                    if isSettled() { box.finish() }
                }
                coordinator.animate(alongsideTransition: nil) { _ in box.finish() }
                if isSettled() { box.finish() }
            }
        }
        if expectDismissed && controller.presentingViewController != nil {
            throw DebugAPIError.invalidState("Dialog dismissal did not complete")
        }
    }

    private func performGlobalSettingAction(
        action: String, params: [String: DebugJSONValue]
    ) async throws -> DebugJSONValue? {
        guard let assembly else { return nil }
        let domain = params["domain"]?.stringValue ?? "general"
        if action == "setting.set" {
            guard let key = params["key"]?.stringValue, let val = params["value"] else {
                throw DebugAPIError.invalidArgument("setting.set requires 'key' and 'value'")
            }
            switch domain {
            case "general":
                switch key {
                case "colorMode":
                    guard let raw = val.stringValue, let mode = MusicColorMode(rawValue: raw) else {
                        throw DebugAPIError.invalidArgument("Invalid colorMode: \(val)")
                    }
                    let saved = await assembly.appearance.set(\.colorMode, mode)
                    return .object(["key": .string(key), "value": .string(mode.rawValue), "saved": .bool(saved)])
                case "lockLyric":
                    guard let b = val.boolValue else { throw DebugAPIError.invalidArgument("lockLyric must be bool") }
                    let saved = await assembly.appearance.set(\.lockLyric, b)
                    return .object(["key": .string(key), "value": .bool(b), "saved": .bool(saved)])
                case "playlistView":
                    guard let raw = val.stringValue, let v = MusicPlaylistAppearance(rawValue: raw) else {
                        throw DebugAPIError.invalidArgument("Invalid playlistView: \(val)")
                    }
                    let saved = await assembly.appearance.set(\.playlistView, v)
                    return .object(["key": .string(key), "value": .string(v.rawValue), "saved": .bool(saved)])
                case "imageCacheLimitMb":
                    guard let mb = val.intValue, (0...AppCachePreferencesStore.maximumLimitMegabytes).contains(mb) else {
                        throw DebugAPIError.invalidArgument("imageCacheLimitMb must be an integer in 0...\(AppCachePreferencesStore.maximumLimitMegabytes)")
                    }
                    try await assembly.cachePreferences.saveImageCacheLimitMb(mb)
                    return .object(["key": .string(key), "value": .int(mb), "saved": .bool(true)])
                case "filmVideoMemoryBufferMb":
                    guard let mb = val.intValue, (AppCachePreferencesStore.minimumFilmVideoMemoryBufferMb...AppCachePreferencesStore.maximumFilmVideoMemoryBufferMb).contains(mb) else {
                        throw DebugAPIError.invalidArgument("filmVideoMemoryBufferMb must be an integer in 32...4096")
                    }
                    try await assembly.cachePreferences.saveFilmVideoMemoryBufferMb(mb)
                    return .object(["key": .string(key), "value": .int(mb), "saved": .bool(true)])
                case "filmVideoCacheLimitMb":
                    guard let mb = val.intValue, (0...AppCachePreferencesStore.maximumLimitMegabytes).contains(mb) else {
                        throw DebugAPIError.invalidArgument("filmVideoCacheLimitMb must be an integer in 0...\(AppCachePreferencesStore.maximumLimitMegabytes)")
                    }
                    try await assembly.cachePreferences.saveFilmVideoCacheLimitMb(mb)
                    return .object(["key": .string(key), "value": .int(mb), "saved": .bool(true)])
                default:
                    return nil
                }
            case "film":
                let saved: Bool
                if key == "engine", let raw = val.stringValue,
                   let engine = PlaybackVideoEngine(rawValue: raw), engine == .ksplayer || engine == .aether {
                    saved = await assembly.playerPreferences.set(\.engine, engine)
                } else if key == "danmakuPersonMask", let enabled = val.boolValue {
                    saved = await assembly.playerPreferences.set(\.danmakuPersonMask, enabled)
                } else if key == "defaultRate", let rate = val.doubleValue {
                    saved = await assembly.playerPreferences.set(\.defaultRate, rate)
                } else if ["backgroundPlayback", "autoPictureInPicture", "showsControlCenter"].contains(key) {
                    guard let enabled = val.boolValue else {
                        throw DebugAPIError.invalidArgument("\(key) must be bool")
                    }
                    let path: WritableKeyPath<FilmPlayerPreferences, Bool>
                    switch key {
                    case "backgroundPlayback": path = \.backgroundPlayback
                    case "autoPictureInPicture": path = \.autoPictureInPicture
                    default: path = \.showsControlCenter
                    }
                    saved = await assembly.playerPreferences.set(path, enabled)
                } else if key.hasPrefix("danmaku.") {
                    saved = try await assembly.playerPreferences.danmaku.set(String(key.dropFirst("danmaku.".count)),
                        flag: val.boolValue, number: val.intValue)
                } else { return nil }
                return .object(["key": .string(key), "value": val, "saved": .bool(saved)])
            case "novel":
                guard let novel = assembly.novel else { throw DebugAPIError.invalidState("Novel feature unavailable") }
                var preferences = novel.preferences
                switch key {
                case "autoSwitchSource":
                    guard let enabled = val.boolValue else { throw DebugAPIError.invalidArgument("autoSwitchSource must be bool") }
                    preferences.autoSwitchSource = enabled
                case "searchConcurrency":
                    guard let count = val.intValue, count >= 1 else { throw DebugAPIError.invalidArgument("searchConcurrency must be a positive integer") }
                    preferences.searchConcurrency = count
                case "autoSwitchConcurrency":
                    guard let count = val.intValue, count >= 1 else { throw DebugAPIError.invalidArgument("autoSwitchConcurrency must be a positive integer") }
                    preferences.autoSwitchConcurrency = count
                default: return nil
                }
                try await novel.savePreferences(preferences)
                return .object(["key": .string(key), "value": val, "saved": .bool(true)])
            case "music":
                guard let music = assembly.music else { throw DebugAPIError.invalidState("Music service unavailable") }
                switch key {
                case "requestQuality":
                    guard let q = val.stringValue else { throw DebugAPIError.invalidArgument("requestQuality must be string") }
                    _ = try await music.services.preferences.updatePlaybackPreferences(.init(ifRevision: music.queue.preferences.revision, requestQuality: q))
                    try await music.queue.refresh()
                    music.metadata.reloadPreferences()
                    return .object(["key": .string(key), "value": .string(q)])
                case "lyricsEnabled":
                    guard let b = val.boolValue else { throw DebugAPIError.invalidArgument("lyricsEnabled must be bool") }
                    _ = try await music.services.preferences.updatePlaybackPreferences(.init(ifRevision: music.queue.preferences.revision, lyricsEnabled: b))
                    try await music.queue.refresh()
                    music.metadata.reloadPreferences()
                    return .object(["key": .string(key), "value": .bool(b)])
                case "showTranslation", "showMainLyric", "showRomanization":
                    guard let b = val.boolValue else { throw DebugAPIError.invalidArgument("Expected bool") }
                    var change = MusicSettingsChange(ifRevision: music.queue.preferences.revision)
                    if key == "showTranslation" { change.showTranslation = b }
                    else if key == "showMainLyric" { change.showMainLyric = b }
                    else { change.showRomanization = b }
                    try await music.queue.setLyricTracks(change)
                    return .object(["key": .string(key), "value": .bool(b)])
                case "lyricPriorityOrder", "metadataPlatforms":
                    guard let array = val.arrayValue else { throw DebugAPIError.invalidArgument("Expected array") }
                    let prefs = try await music.services.preferences.metadataPreferences()
                    let values = array.compactMap(\.stringValue)
                    let change = MusicMetadataPreferencesChange(ifRevision: prefs.revision,
                        platforms: key == "metadataPlatforms" ? values.compactMap(MusicPlatformID.init(rawValue:)) : nil,
                        lyricPriorityOrder: key == "lyricPriorityOrder" ? values.compactMap(MusicLyricPriority.init(rawValue:)) : nil)
                    _ = try await music.services.preferences.updateMetadataPreferences(change)
                    music.metadata.reloadPreferences()
                    return .object(["key": .string(key), "value": val])
                default:
                    return nil
                }
            default:
                return nil
            }
        }
        if action == "setting.action" {
            let cmd = params["command"]?.stringValue ?? ""
            if domain == "general" && cmd == "clear_film_video_cache" {
                try await assembly.cachePreferences.clearFilmVideoCache()
                return .object(["executed": .bool(true), "command": .string(cmd)])
            }
            if domain == "general" && cmd == "reset_user_data" {
                guard params["confirm"]?.stringValue == "RESET_ALL_USER_DATA" else {
                    throw DebugAPIError.invalidState("reset_user_data requires confirm == 'RESET_ALL_USER_DATA'")
                }
                guard let appDelegate else { throw DebugAPIError.invalidState("AppDelegate unavailable") }
                try await appDelegate.requestUserDataReset()
                return .object(["requested": .bool(true)])
            }
            if domain == "general" && cmd == "export_settings" {
                guard let resources = assembly.resources else { throw DebugAPIError.invalidState("Settings transfer unavailable") }
                let defaultPath = resources.tempRoot.appendingPathComponent("meowfilm-settings.json").path
                let path = params["path"]?.stringValue ?? defaultPath
                let includeMusicAccounts = params["includeMusicAccounts"]?.boolValue ?? false
                let includePersonalData = params["includePersonalData"]?.boolValue ?? true
                let saved = try await assembly.settingsTransfer.exportToFile(path: path, options: SettingsExportOptions(includePersonalData: includePersonalData, includeMusicAccounts: includeMusicAccounts))
                return .object([
                    "executed": .bool(true),
                    "command": .string(cmd),
                    "path": .string(saved.path),
                    "includePersonalData": .bool(includePersonalData),
                    "includeMusicAccounts": .bool(includeMusicAccounts),
                ])
            }
            if domain == "general" && cmd == "import_settings" {
                guard assembly.resources != nil else { throw DebugAPIError.invalidState("Settings transfer unavailable") }
                let receipt: SettingsTransferReceipt
                if let address = params["url"]?.stringValue {
                    receipt = try await assembly.settingsTransfer.importFromURL(address)
                } else if let path = params["path"]?.stringValue, !path.isEmpty {
                    receipt = try await assembly.settingsTransfer.importFromFile(path: path)
                } else {
                    throw DebugAPIError.invalidArgument("import_settings requires 'path' or 'url'")
                }
                return .object(["executed": .bool(true), "command": .string(cmd), "receipt": receipt.toDebugJSONValue()])
            }
            if domain == "novel" && cmd == "refresh_sources" {
                guard let novel = assembly.novel else { throw DebugAPIError.invalidState("Novel feature unavailable") }
                try await novel.refreshSources()
                return .object(["sourcesCount": .int(novel.sources.count)])
            }
            if domain == "film" {
                guard let resources = assembly.resources else { throw DebugAPIError.invalidState("Film resources unavailable") }
                do {
                    switch cmd {
                case "video.list":
                    try await resources.filmSourceSettings.initialize()
                    let snap = await resources.filmSourceSettings.snapshot
                    let installationId = params["installationId"]?.stringValue
                    let videos = snap.videos.filter { installationId == nil || $0.key.installationId == installationId }
                    return videoSourcesJSON(videos)
                case "video.set_enabled":
                    func keys(_ key: String) throws -> Set<String>? { guard let value = params[key] else { return nil }; guard let list = value.arrayValue else { throw DebugAPIError.invalidArgument("\(key) must be an array") }; return Set(try list.map { guard let s = $0.stringValue else { throw DebugAPIError.invalidArgument("\(key) values must be strings") }; return s }) }
                    let videos = try await resources.filmSourceSettings.setVideosEnabled(installationId: params["installationId"]?.stringValue, onlySiteKeys: try keys("onlySiteKeys"), enableSiteKeys: try keys("enableSiteKeys"), disableSiteKeys: try keys("disableSiteKeys"))
                    return videoSourcesJSON(videos)
                case "video.aggregate_images":
                    guard let installationId = params["installationId"]?.stringValue,
                          let siteKey = params["siteKey"]?.stringValue else {
                        throw DebugAPIError.invalidArgument("video.aggregate_images requires 'installationId' and 'siteKey'")
                    }
                    let key = FilmSourceKey(installationId: installationId, siteKey: siteKey)
                    try await resources.filmSourceSettings.initialize()
                    let snapshot = await resources.filmSourceSettings.snapshot
                    guard let video = snapshot.videos.first(where: { $0.key == key }) else {
                        throw DebugAPIError.notFound("Film video source not found")
                    }
                    var options = video.options
                    options.aggregateImages = true
                    try await resources.filmSourceSettings.saveVideoOptions(key, options: options)
                    return .object([ "executed": .bool(true), "domain": .string("film"), "command": .string(cmd),
                        "installationId": .string(installationId), "siteKey": .string(siteKey),
                        "aggregateImages": .bool(true)
                    ])
                case "refresh_sources":
                    try await resources.filmSourceSettings.refresh()
                    let snap = await resources.filmSourceSettings.snapshot
                    return .object([ "executed": .bool(true), "command": .string(cmd), "catsCount": .int(snap.cats.count),
                        "videosCount": .int(snap.videos.count)
                    ])
                case "cat.import":
                    let name = params["name"]?.stringValue ?? "猫源"
                    if let sourceUrl = params["sourceUrl"]?.stringValue {
                        let cat = try await resources.filmSourceSettings.importNetwork(
                            name: name, sourceURL: sourceUrl)
                        return importedCatJSON(cat, command: cmd)
                    } else if let source = params["source"]?.stringValue {
                        let cat = try await resources.filmSourceSettings.importLocal(
                            name: name, source: source)
                        return importedCatJSON(cat, command: cmd)
                    }
                    throw DebugAPIError.invalidArgument("cat.import requires 'sourceUrl' or 'source'")
                case "cat.delete":
                    guard let id = params["installationId"]?.stringValue else {
                        throw DebugAPIError.invalidArgument("cat.delete requires 'installationId'")
                    }
                    try await resources.filmSourceSettings.deleteCat(id)
                    return .object(["executed": .bool(true), "command": .string(cmd), "installationId": .string(id)])
                case "account.save":
                    let rawProvider = (params["platform"]?.stringValue ?? "").lowercased()
                    guard let provider = PanProviderID(rawValue: rawProvider) else {
                        throw DebugAPIError.invalidArgument("Invalid pan provider: \(rawProvider)")
                    }
                    let panService = resources.panAccountService
                    var credObj: RuntimeObject = [:]
                    if let creds = params["credentials"]?.objectValue {
                        for (k, v) in creds {
                            if let s = v.stringValue { credObj[k] = .string(s) }
                            else if let n = v.intValue { credObj[k] = .number(Double(n)) }
                        }
                    }
                    for field in ["cookie", "username", "password", "authorization"] {
                        if credObj[field] == nil, let s = params[field]?.stringValue {
                            credObj[field] = .string(s)
                        }
                    }
                    let receipt = try await panService.replace(provider, credentials: .object(credObj))
                    let saved = receipt.account
                    let delivery: String
                    switch receipt.runtimeDelivery {
                    case .delivered: delivery = "delivered"
                    case .runtimeNotStarted: delivery = "runtimeNotStarted"
                    case .failed: delivery = "failed"
                    }
                    assembly.filmSettings?.pan.reload()
                    return .object([ "executed": .bool(true), "command": .string(cmd),
                        "provider": .string(provider.rawValue), "configured": .bool(saved.configured == true),
                        "revision": .optional(saved.revision.map(Int.init)),
                        "runtimeSynced": .bool(delivery == "delivered" || delivery == "runtimeNotStarted"),
                        "runtimeDelivery": .string(delivery)
                    ])
                case "metadata.save":
                    let provider = (params["provider"]?.stringValue ?? "").lowercased()
                    guard let filmSettings = assembly.filmSettings else {
                        throw DebugAPIError.invalidState("Film settings model unavailable")
                    }
                    switch provider {
                    case "tmdb":
                        let previous = try await filmSettings.tmdb.settings()
                        var patch: RuntimeObject = [
                            "apiKey": .string(params["apiToken"]?.stringValue ?? previous.apiToken),
                            "accessToken": .string("")
                        ]
                        for key in ["apiBase", "imageBase", "language", "region"] {
                            if let value = params[key]?.stringValue { patch[key] = .string(value) }
                        }
                        if let value = params["includeAdult"]?.boolValue { patch["includeAdult"] = .bool(value) }
                        let saved = try await filmSettings.tmdb.updateSettings(patch)
                        filmSettings.updateCachedTMDB(saved)
                        if saved != previous { filmSettings.onTMDBChanged() }
                        return .object([ "executed": .bool(true), "command": .string(cmd), "provider": .string("tmdb"),
                            "configured": .bool(!saved.apiToken.isEmpty)
                        ])
                    case "douban":
                        let previous = try await filmSettings.douban.settings()
                        let dataRoute = params["dataRoute"]?.stringValue.flatMap(FilmDoubanDataRoute.init(rawValue:)) ?? FilmDoubanDataRoute.allCases.first {
                            guard let addresses = $0.addresses else { return false }
                            return addresses.api == previous.apiBase && addresses.search == previous.searchBase && addresses.proxy == previous.apiProxy
                        } ?? .custom
                        let imageRoute = params["imageRoute"]?.stringValue.flatMap(FilmDoubanImageRoute.init(rawValue:)) ?? FilmDoubanImageRoute.allCases.first {
                            $0.base == previous.imageBase && previous.imageProxy.isEmpty
                        } ?? .custom
                        let data = dataRoute.addresses
                        let saved = try await filmSettings.douban.updateSettings([
                            "apiBase": .string(data?.api ?? previous.apiBase),
                            "searchBase": .string(data?.search ?? previous.searchBase),
                            "apiProxy": .string(data?.proxy ?? params["apiProxy"]?.stringValue ?? previous.apiProxy),
                            "imageBase": .string(imageRoute.base ?? previous.imageBase),
                            "imageProxy": .string(imageRoute == .custom ? params["imageProxy"]?.stringValue ?? previous.imageProxy : ""),
                            "cookie": .string(params["cookie"]?.stringValue ?? previous.cookie)
                        ])
                        filmSettings.updateCachedDouban(saved)
                        return .object([ "executed": .bool(true), "command": .string(cmd), "provider": .string("douban"),
                            "hasCookie": .bool(!saved.cookie.isEmpty)
                        ])
                    default:
                        throw DebugAPIError.invalidArgument("metadata.save requires provider 'tmdb' or 'douban'")
                    }
                default:
                    break
                }
                } catch let err as FilmSourceError {
                    switch err.code {
                    case "INVALID_ARGUMENT": throw DebugAPIError.invalidArgument(err.message)
                    case "NOT_FOUND": throw DebugAPIError.notFound(err.message)
                    case "STORAGE_CONFLICT", "DISABLED", "BUSY", "NOT_READY": throw DebugAPIError.invalidState(err.message)
                    default: throw DebugAPIError.internalError(err.message)
                    }
                }
            }
            if domain == "music" && cmd == "clear_cache" {
                try await assembly.clearAllMusicCaches()
                return .object(["executed": .bool(true), "command": .string(cmd)])
            }
            if domain == "general" && cmd == "clear_artwork_cache" {
                try await assembly.clearAllImageCaches()
                return .object(["executed": .bool(true), "command": .string(cmd)])
            }
        }
        return nil
    }

    // MARK: - Sync Debug Actions

    private func syncProfileJSON(_ profile: SyncProfileDTO, lastError: String? = nil) -> DebugJSONValue {
        .object([
            "enabled": .bool(profile.enabled),
            "providerKind": .string(profile.providerKind.rawValue),
            "mode": .string(profile.mode.rawValue),
            "endpoint": .string(profile.endpoint),
            "basePath": .string(profile.basePath),
            "username": .string(profile.username),
            "serverUsername": .string(profile.serverUsername),
            "effectiveUsername": .string(profile.effectiveUsername),
            "serverRole": .string(profile.serverRole.rawValue),
            "musicSyncMode": .string(profile.musicSyncMode.rawValue),
            "novelFollowServer": .bool(profile.novelFollowServer),
            "credentialsHidden": .bool(profile.credentialsHidden),
            "pendingInitialConnection": .bool(profile.pendingInitialConnection),
            "migrationPaused": .bool(profile.migrationPaused),
            "migrationStatusText": .string(profile.migrationStatusText),
            "lastSyncedAtMs": .int(Int(profile.lastSyncedAtMs)),
            "lastError": .optional(lastError),
        ])
    }

    private func syncQueueSlotJSON(_ slot: SyncQueueSlotDTO?) -> DebugJSONValue {
        guard let slot else { return .null }
        return .object([
            "platform": .string(slot.platform),
            "isPlaying": .bool(slot.isPlaying),
            "currentEntryId": .string(slot.currentEntryId),
            "currentTrackTitle": .string(slot.currentTrackTitle),
            "currentTrackArtist": .string(slot.currentTrackArtist),
            "trackCount": .int(slot.trackCount),
            "updatedAtMs": .int(Int(slot.updatedAtMs)),
        ])
    }

    private func performSyncDebugAction(
        _ action: String, params: [String: DebugJSONValue]
    ) async throws -> DebugJSONValue {
        guard let sync = assembly?.sync else {
            throw DebugAPIError.invalidState("SyncCoordinator is unavailable")
        }
        switch action {
        case "sync.profile.get":
            let profile = try await sync.refreshProfile()
            return syncProfileJSON(profile, lastError: sync.lastError)

        case "sync.profile.save":
            let current = try await sync.refreshProfile()
            let provider = params["providerKind"]?.stringValue.flatMap(SyncProviderKind.init(rawValue:)) ?? current.providerKind
            let mode = params["mode"]?.stringValue.flatMap(SyncMode.init(rawValue:)) ?? current.mode
            let musicMode = params["musicSyncMode"]?.stringValue.flatMap(SyncMusicMode.init(rawValue:)) ?? current.musicSyncMode
            let input = SyncProfileSaveInput(
                providerKind: provider,
                mode: mode,
                endpoint: params["endpoint"]?.stringValue ?? params["endpointUrl"]?.stringValue,
                basePath: params["basePath"]?.stringValue,
                username: params["username"]?.stringValue,
                password: params["password"]?.stringValue,
                serverUsername: params["serverUsername"]?.stringValue,
                serverPassword: params["serverPassword"]?.stringValue,
                credentialsHidden: params["credentialsHidden"]?.boolValue ?? ((provider == .webdav && mode == .server) ? current.credentialsHidden : false),
                musicSyncMode: musicMode,
                novelFollowServer: params["novelFollowServer"]?.boolValue ?? current.novelFollowServer
            )
            let saved = try await sync.saveProfile(input)
            return .object([
                "enabled": .bool(saved.enabled),
                "needsInitialResolution": .bool(saved.needsInitialResolution),
                "needsServerSetup": .bool(saved.needsServerSetup),
                "serverRole": .string(saved.profile.serverRole.rawValue),
                "profile": syncProfileJSON(saved.profile, lastError: sync.lastError),
            ])

        case "sync.server.setup":
            let mode = params["mode"]?.stringValue.flatMap(SyncMode.init(rawValue:)) ?? .server
            let updated = try await sync.setupServer(
                mode: mode,
                username: params["username"]?.stringValue,
                password: params["password"]?.stringValue
            )
            return syncProfileJSON(updated)

        case "sync.connect.resolveInitial":
            guard let strategy = params["strategy"]?.stringValue, !strategy.isEmpty else {
                throw DebugAPIError.invalidArgument("sync.connect.resolveInitial requires 'strategy'")
            }
            let res = try await sync.resolveInitial(strategy: strategy)
            return .object([
                "strategy": .string(res.strategy),
                "profile": syncProfileJSON(res.profile),
                "sharedCookiesCount": .int(res.sharedMusicCookies.cookies.count),
            ])

        case "sync.connect.cancelPending":
            let updated = try await sync.cancelPendingConnection()
            return syncProfileJSON(updated)

        case "sync.password.change":
            guard let oldPassword = params["oldPassword"]?.stringValue,
                  let newPassword = params["newPassword"]?.stringValue else {
                throw DebugAPIError.invalidArgument("sync.password.change requires 'oldPassword' and 'newPassword'")
            }
            try await sync.changePassword(oldPassword: oldPassword, newPassword: newPassword)
            return .object(["changed": .bool(true)])

        case "sync.users.list":
            let users = try await sync.listUsers()
            return .object([
                "users": .array(users.map { u in
                    .object([
                        "userId": .optional(u.userId),
                        "username": .string(u.username),
                        "role": .string(u.role),
                        "createdAtMs": .int(Int(u.createdAtMs)),
                        "updatedAtMs": .int(Int(u.updatedAtMs)),
                    ])
                }),
            ])

        case "sync.users.create":
            guard let username = params["username"]?.stringValue,
                  let password = params["password"]?.stringValue else {
                throw DebugAPIError.invalidArgument("sync.users.create requires 'username' and 'password'")
            }
            let role = params["role"]?.stringValue ?? "user"
            let user = try await sync.createUser(username: username, password: password, role: role)
            return .object(["username": .string(user.username), "role": .string(user.role)])

        case "sync.users.update":
            guard let username = params["username"]?.stringValue else {
                throw DebugAPIError.invalidArgument("sync.users.update requires 'username'")
            }
            let user = try await sync.updateUser(
                username: username,
                password: params["password"]?.stringValue,
                role: params["role"]?.stringValue
            )
            return .object(["username": .string(user.username), "role": .string(user.role)])

        case "sync.users.delete":
            guard let username = params["username"]?.stringValue else {
                throw DebugAPIError.invalidArgument("sync.users.delete requires 'username'")
            }
            try await sync.deleteUser(username: username)
            return .object(["deleted": .bool(true), "username": .string(username)])

        case "sync.package.export":
            guard let username = params["username"]?.stringValue else {
                throw DebugAPIError.invalidArgument("sync.package.export requires 'username'")
            }
            let password = params["password"]?.stringValue ?? ""
            let musicMode = params["musicSyncMode"]?.stringValue.flatMap(SyncMusicMode.init(rawValue:)) ?? .server
            let novelFollow = params["novelFollowServer"]?.boolValue ?? true
            let exported = try await sync.exportConnectPackage(
                username: username,
                password: password,
                musicSyncMode: musicMode,
                novelFollowServer: novelFollow
            )
            return .object([
                "encrypted": .bool(exported.encrypted),
                "extensionName": .string(exported.extensionName),
                "text": .string(exported.text),
            ])

        case "sync.package.import":
            guard let text = params["text"]?.stringValue, !text.isEmpty else {
                throw DebugAPIError.invalidArgument("sync.package.import requires 'text'")
            }
            let applyDraft = params["applyDraft"]?.boolValue ?? true
            let info = try await sync.importConnectPackage(text: text, applyDraft: applyDraft)
            return .object([
                "providerKind": .string(info.providerKind.rawValue),
                "mode": .string(info.mode.rawValue),
                "username": .string(info.username),
                "needsPasswordInput": .bool(info.needsPasswordInput),
                "musicSyncMode": .string(info.musicSyncMode.rawValue),
                "novelFollowServer": .bool(info.novelFollowServer),
                "credentialsHidden": .bool(info.credentialsHidden),
            ])

        case "sync.subdir.migrate":
            guard let newBasePath = params["newBasePath"]?.stringValue, !newBasePath.isEmpty else {
                throw DebugAPIError.invalidArgument("sync.subdir.migrate requires 'newBasePath'")
            }
            let res = try await sync.migrateServerSubdir(newBasePath: newBasePath)
            return .object([
                "toRoot": .string(res.toRoot),
                "profile": syncProfileJSON(res.profile, lastError: sync.lastError),
            ])

        case "sync.trigger":
            let res = try await sync.triggerSync()
            return .object([
                "triggered": .bool(true),
                "sharedCookiesCount": .int(res.sharedMusicCookies.cookies.count),
                "pendingSharedCount": .int(res.pendingSharedApply.count),
                "pendingOutboxCount": .int(res.pendingOutboxCandidates.count),
            ])

        case "sync.queues.get":
            let summaryOnly = params["summaryOnly"]?.boolValue ?? true
            let queues = try await sync.client.getQueues(summaryOnly: summaryOnly)
            return .object([
                "clockSkewMs": .int(Int(queues.clockSkewMs)),
                "ios": syncQueueSlotJSON(queues.ios),
                "windows": syncQueueSlotJSON(queues.windows),
            ])

        case "sync.queues.put":
            guard let assembly, let projected = SyncNativeStoreBridge.projectCurrentQueue(assembly: assembly) else {
                throw DebugAPIError.invalidState("Music queue unavailable")
            }
            let isPlaying = params["isPlaying"]?.boolValue ?? projected.isPlaying
            _ = try await sync.client.putQueue(
                platform: params["platform"]?.stringValue ?? "ios",
                isPlaying: isPlaying,
                currentEntryId: projected.currentEntryId,
                currentTrackTitle: projected.currentTrackTitle,
                currentTrackArtist: projected.currentTrackArtist,
                trackCount: projected.trackCount,
                updatedAtMs: SyncOutboxWriter.nowMillis(),
                payload: projected.payload
            )
            return .object(["uploaded": .bool(true), "trackCount": .int(projected.trackCount), "isPlaying": .bool(isPlaying)])

        case "sync.handoff.probe":
            await sync.checkMusicHandoffIfEligible()
            return .object(["probed": .bool(true), "eligible": .bool(sync.isHandoffPageEligible?() ?? false)])

        case "sync.handoff.takeover":
            try await sync.takeoverWindowsQueue()
            return .object(["takenOver": .bool(true)])

        case "sync.disconnect":
            let updated = try await sync.disconnect()
            return syncProfileJSON(updated)

        case "sync.cookies.publish":
            await sync.publishOwnShareableMusicCookies()
            return .object(["published": .bool(true)])

        case "sync.shared.publish":
            let keys: [String]
            if let key = params["key"]?.stringValue, !key.isEmpty {
                keys = [key]
            } else {
                keys = ["film_scraper", "film_cat_sources", "film_pan_accounts", "music_sources", "novel_sources"]
            }
            for key in keys {
                await sync.publishAdminSharedConfig(key: key)
            }
            return .object(["published": .array(keys.map(DebugJSONValue.string))])

        default:
            throw DebugAPIError.invalidArgument("Unsupported sync action: \(action)")
        }
    }

    // MARK: - Playback & Novel Direct Control

    func debugPlaybackState() throws -> DebugJSONValue {
        guard !isIsolatedMode else { throw DebugAPIError.invalidState("Playback unavailable in isolated maintenance mode") }
        return playbackSnapshot()
    }

    func playbackSnapshot() -> DebugJSONValue {
        if isIsolatedMode { return .null }
        let playback = assembly?.musicPlayback
        let musicJSON = assembly?.music?.playback.debugPlaybackState ?? .null
        let filmModel = assembly?.filmMediaPlayback
        let activePlayer = coordinator?.filmPlayer.flatMap { $0.viewIfLoaded?.window != nil ? $0 : nil }
        let filmJSON = filmModel?.debugPlaybackState(
            activePanel: activePlayer?.debugActivePanel ?? "none", controlsVisible: activePlayer?.debugControlsVisible ?? false,
            panOptions: activePlayer?.debugPanOptionTitles ?? [], qualityOptions: activePlayer?.debugQualityOptionTitles ?? [],
            seekPreview: activePlayer?.debugSeekPreview ?? .null,
            infoPanel: activePlayer?.debugInfoPanelState ?? .object(["visible": .bool(false)]),
            header: activePlayer?.debugHeaderState ?? .null,
            settingsDrawerFrame: activePlayer.map { player in
                let frame = player.debugSettingsDrawerFrame
                return frame.isEmpty ? .null : .object(["x": .number(frame.origin.x), "y": .number(frame.origin.y), "width": .number(frame.width), "height": .number(frame.height)])
            } ?? .null,
            shortVideoPager: activePlayer?.debugShortVideoPagerState ?? .null
        ) ?? .null
        let activeOwner: String? = (assembly?.videoPlayback.snapshot.owner == "film" && assembly?.videoPlayback.snapshot.phase != .idle)
            ? "film"
            : playback?.snapshot.owner
        return .object([ "activeOwner": .optional(activeOwner), "music": musicJSON, "film": filmJSON
        ])
    }

    func debugPlaybackCommand(_ body: [String: DebugJSONValue]) async throws -> DebugJSONValue {
        if isIsolatedMode { throw DebugAPIError.invalidState("Playback unavailable in isolated maintenance mode") }
        guard let domain = body["domain"]?.stringValue,
              let command = body["command"]?.stringValue else {
            throw DebugAPIError.invalidArgument("playback/command requires 'domain' and 'command'")
        }
        let params = body["params"]?.objectValue ?? [:]
        switch domain {
        case "music":
            guard let music = assembly?.music else {
                throw DebugAPIError.invalidState("Music playback is not ready")
            }
            let updated = try await music.playback.debugPerformPlaybackCommand(command, params: params)
            return .object(["domain": .string("music"), "command": .string(command), "state": updated])
        case "film":
            if command == "tap_point" {
                guard let x = params["x"]?.doubleValue, let y = params["y"]?.doubleValue,
                      let player = coordinator?.filmPlayer, player.viewIfLoaded?.window != nil else {
                    throw DebugAPIError.invalidArgument("tap_point requires x and y on a presented film player")
                }
                player.debugTapPoint(x: x, y: y)
                return .object(["domain": .string("film"), "command": .string(command), "state": playbackSnapshot()["film"] ?? .null])
            }
            if command == "short_video_swipe" {
                guard let player = coordinator?.filmPlayer, player.viewIfLoaded?.window != nil else {
                    throw DebugAPIError.invalidState("FilmPlayerViewController is not presented")
                }
                let phase = (params["phase"]?.stringValue ?? "full").lowercased()
                guard ["full", "begin", "move", "end", "cancel"].contains(phase) else {
                    throw DebugAPIError.invalidArgument("short_video_swipe phase must be full, begin, move, end, or cancel")
                }
                let direction = params["direction"]?.intValue
                let delta = params["deltaRatio"]?.doubleValue
                let velocity = params["velocityY"]?.doubleValue ?? 0
                if phase == "full" {
                    guard let direction, direction == -1 || direction == 1, delta != nil else {
                        throw DebugAPIError.invalidArgument("short_video_swipe requires direction (-1 or 1) and deltaRatio for full phase")
                    }
                } else if let direction, direction != -1 && direction != 1 {
                    throw DebugAPIError.invalidArgument("short_video_swipe direction must be -1 or 1")
                }
                let swipe = player.debugShortVideoSwipe(direction: direction, deltaRatio: delta, velocityY: velocity, phase: phase)
                return .object([
                    "domain": .string("film"),
                    "command": .string(command),
                    "swipe": swipe,
                    "state": playbackSnapshot()["film"] ?? .null
                ])
            }
            if command == "panel" {
                guard let panel = params["panel"]?.stringValue, ["settings", "danmaku", "info", "pan", "quality", "rate", "none"].contains(panel) else { throw DebugAPIError.invalidArgument("Invalid film player panel") }
                guard let player = coordinator?.filmPlayer, player.viewIfLoaded?.window != nil else { throw DebugAPIError.invalidState("FilmPlayerViewController is not presented") }
                if !player.debugSetPanel(panel, open: params["open"]?.boolValue) { throw DebugAPIError.invalidState("Film player panel is unavailable") }
                return .object(["domain": .string("film"), "command": .string("panel"), "state": playbackSnapshot()["film"] ?? .null])
            }
            if command == "info_url_toggle" || command == "info_url_copy" {
                guard let player = coordinator?.filmPlayer, player.viewIfLoaded?.window != nil else { throw DebugAPIError.invalidState("FilmPlayerViewController is not presented") }
                if command == "info_url_toggle" {
                    try player.debugToggleInfoURL(params["expanded"]?.boolValue)
                    return .object(["domain": .string("film"), "command": .string(command), "state": playbackSnapshot()["film"] ?? .null])
                }
                let copy = player.debugCopyInfoURL()
                return .object([
                    "domain": .string("film"), "command": .string(command), "state": playbackSnapshot()["film"] ?? .null,
                    "copied": copy["copied"] ?? .bool(false),
                    "clipboardMatchesDisplayedUrl": copy["clipboardMatchesDisplayedUrl"] ?? .bool(false),
                    "clipboardIsLoopback": copy["clipboardIsLoopback"] ?? .bool(false),
                ])
            }
            guard let film = assembly?.filmMediaPlayback else {
                throw DebugAPIError.invalidState("No active film playback model")
            }
            let updated = try await film.debugPerformPlaybackCommand(command, params: params)
            if command == "volume", params["showHud"]?.boolValue == true, let value = (params["volume"] ?? params["value"])?.doubleValue {
                coordinator?.filmPlayer?.debugShowVolumeHUD(value)
            }
            return .object(["domain": .string("film"), "command": .string(command), "state": updated])
        default:
            throw DebugAPIError.invalidArgument("Unsupported playback domain: \(domain)")
        }
    }

    func debugNovelCommand(_ body: [String: DebugJSONValue]) async throws -> DebugJSONValue {
        if isIsolatedMode { throw DebugAPIError.invalidState("Novel unavailable in isolated maintenance mode") }
        guard let command = body["command"]?.stringValue else {
            throw DebugAPIError.invalidArgument("novel/command requires 'command'")
        }
        let params = body["params"]?.objectValue ?? [:]
        guard assembly?.novel != nil else {
            throw DebugAPIError.invalidState("Novel feature is not ready")
        }
        DebugRuntime.log(.novel, sub: "debug.command", event: command, data: .object(params))

        switch command {
        case "open_book":
            guard let bookId = params["bookId"]?.stringValue, !bookId.isEmpty else {
                throw DebugAPIError.invalidArgument("open_book requires 'bookId'")
            }
            return try await debugNavOpen(["target": .string("novel.book"), "params": .object(["bookId": .string(bookId)])])

        case "start_reading":
            if !(activeBusinessController() is NovelReaderViewController) {
                _ = try await debugNavOpen(["target": .string("novel.reader"), "params": .object(params)])
            }
            let reader = try requireNovelReader()
            try await reader.debugStartReading()
            return reader.debugContent(maxItems: 50, includeRaw: false).toJSON()

        default:
            return try await requireNovelReader().debugPerformReaderCommand(command, params: params)
        }
    }

    // MARK: - Helper Utilities

    func resolveAccountPlatform(_ raw: String?, music: MusicFeature) -> MusicAccountPlatform {
        if let raw = raw?.lowercased() {
            switch raw {
            case "wy", "netease": return .netease
            case "tx", "qq": return .qq
            case "kg", "kugou": return .kugou
            default: break
            }
        }
        return .netease
    }

    func parseBrowsePlatform(_ raw: String) -> MusicPlatformID? {
        switch raw.lowercased() {
        case "wy", "netease": return .netease
        case "tx", "qq": return .qq
        case "kg", "kugou": return .kugou
        case "kw", "kuwo": return .kuwo
        case "mg", "migu": return .migu
        default: return MusicPlatformID(rawValue: raw)
        }
    }

    func findNovelBook(bookId: String) -> NovelBook? {
        if let novel = assembly?.novel,
           let entry = novel.local.entries.first(where: { $0.book.id == bookId || $0.book.bookUrl == bookId }) {
            return entry.book
        }
        if let categoryVC = activeBusinessController() as? NovelCategoryViewController,
           let found = categoryVC.debugBooks.first(where: { $0.id == bookId || $0.bookUrl == bookId }) {
            return found
        }
        if let found = assembly?.novel?.discovery.allLoadedBooks.first(where: { $0.id == bookId || $0.bookUrl == bookId }) {
            return found
        }
        return nil
    }
}

@MainActor
private final class TransitionWaitBox {
    let continuation: CheckedContinuation<Void, Never>
    var resumed = false
    var lifecycleToken: UUID?

    init(continuation: CheckedContinuation<Void, Never>) {
        self.continuation = continuation
    }

    func finish() {
        guard !resumed else { return }
        resumed = true
        if let token = lifecycleToken {
            PageViewController.removeLifecycleObserver(token)
            lifecycleToken = nil
        }
        continuation.resume()
    }
}
#endif
