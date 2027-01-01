#if os(iOS)
import UIKit
import MeowContracts
import MeowDebug
import MeowUI

// MARK: - FilmPlaybackModel Debug State & Control

@MainActor
public extension FilmPlaybackModel {
    private var evictionContextJSON: DebugJSONValue {
        guard let context = videoCache.shortVideoEvictionSnapshot() else { return .null }
        var pausedJSON: [String: DebugJSONValue] = [:]
        for (order, entry) in context.episodePausedPositions {
            pausedJSON[String(order)] = .object([
                "entityId": .optional(entry.entityID),
                "positionSec": .number(entry.positionSec),
                "durationSec": .number(entry.durationSec),
            ])
        }
        return .object([
            "sessionId": .string(context.sessionID), "targetId": .string(context.targetID),
            "currentEpisodeOrder": .int(context.currentEpisodeOrder), "swipeDirection": .int(context.swipeDirection),
            "entityEpisodeOrders": .object(context.entityEpisodeOrders.mapValues(DebugJSONValue.int)),
            "episodePausedPositions": .object(pausedJSON),
        ])
    }

    func debugPlaybackState(activePanel: String = "none", controlsVisible: Bool = false, panOptions: [String] = [], qualityOptions: [String] = [], seekPreview: DebugJSONValue = .null, infoPanel: DebugJSONValue = .null, header: DebugJSONValue = .null, settingsDrawerFrame: DebugJSONValue = .null, shortVideoPager: DebugJSONValue = .null) -> DebugJSONValue {
        let stateStr: String
        switch playbackStatus {
        case .idle: stateStr = "stopped"
        case .loading, .searching, .preparing, .buffering: stateStr = "buffering"
        case .playing: stateStr = "playing"
        case .paused: stateStr = "paused"
        case .ended: stateStr = "ended"
        case .unavailable, .failed: stateStr = "error"
        }
        let titleStr = snapshot?.work.title ?? ""
        let videoSizeJSON: DebugJSONValue = (mediaState.videoWidth > 0 && mediaState.videoHeight > 0)
            ? .object(["width": .int(mediaState.videoWidth), "height": .int(mediaState.videoHeight)])
            : .null
        let serializeTrack: (PlaybackVideoTrack) -> DebugJSONValue = { track in
            .object([
                "id": .int(track.id),
                "kind": .string(track.kind.rawValue),
                "name": .string(track.name),
                "codec": .string(track.codec),
                "language": .optional(track.language),
                "selected": .bool(track.isEnabled)
            ])
        }
        let videoTracks = mediaState.tracks.filter { $0.kind == .video }
        let audioTracks = mediaState.tracks.filter { $0.kind == .audio }
        let subtitleTracks = mediaState.tracks.filter { $0.kind == .subtitle }
        let chaptersJSON = mediaState.chapters.map { ch -> DebugJSONValue in
            .object(["title": .string(ch.title), "startSec": .number(ch.start), "endSec": .number(ch.end)])
        }
        let diag = currentDiagnostics
        let diagJSON: DebugJSONValue = diag.map { d in
            .object([
                "droppedFrames": .uint64(d.droppedFrames),
                "avSyncDiffSec": .number(d.avSyncDiffSeconds),
                "videoQueuePackets": .int(d.videoQueuePackets),
                "audioQueuePackets": .int(d.audioQueuePackets),
                "subtitleQueuePackets": .int(d.subtitleQueuePackets),
                "videoFrameQueue": .int(d.videoFrameQueue),
                "hardwareDecoding": .optional(d.hardwareDecoding),
                "hwDecodeFallback": .bool(d.hwDecodeFallback),
                "isHdr": .bool(d.isHDR),
                "dolbyVision": .bool(d.dolbyVision),
                "dolbyVisionProfile": .optional(d.dolbyVisionProfile),
                "videoFormat": .optional(d.videoFormat),
                "bufferedSec": .number(d.bufferedSeconds),
                "audioUnderruns": .uint64(d.audioUnderruns),
                "submittedPictures": .uint64(d.submittedPictures),
                "lastErrorCode": .optional(d.lastErrorCode),
                "displayFps": .number(d.displayFPS),
                "videoPixelFormat": .optional(d.videoPixelFormat),
                "pipeline": .optional(d.pipeline)
            ])
        } ?? .null
        let lastErrorCode = actionError?.code ?? observationError?.code
            ?? mediaStopError?.code ?? sessionReleaseError?.code ?? snapshot?.error
        let display = displayProgress
        let progressConfirmed = liveResolution.map { progressReporter.isConfirmed(for: $0.occurrenceID) } ?? false
        let videoScale = playerPreferences.videoScale.rawValue
        let effectiveScale = media.effectiveVideoScale.rawValue
        let totalBytes: Int? = liveResolution.flatMap { currentEpisodeTotalBytes(state: mediaState, resolution: $0) }.map(Int.init)
        let warmCount = shortVideoPreloadCoordinator?.residentWarmSlotCount ?? 0
        let warmOffsets: [DebugJSONValue] = (shortVideoPreloadCoordinator?.warmSlotOffsets ?? []).map(DebugJSONValue.int)
        let activeDecoderCount = (liveResolution != nil || hasVideoOutput ? 1 : 0) + warmCount
        let shortVideoPreloadJSON: DebugJSONValue = .object([
            "currentEpisodeTotalBytes": .optional(totalBytes),
            "residentWarmSlotCount": .int(warmCount),
            "warmSlotOffsets": .array(warmOffsets),
            "activeDecoderCount": .int(activeDecoderCount),
            "isPromotingHotShortVideoTarget": .bool(isPromotingHotShortVideoTarget),
            "evictionContext": evictionContextJSON
        ])
        let statsRowsJSON: [DebugJSONValue] = statsRows.map { .object(["name": .string($0.name), "value": .string($0.value)]) }
        let panelOptionsJSON: DebugJSONValue = .object([
            "pan": .array(panOptions.map(DebugJSONValue.string)),
            "quality": .array(qualityOptions.map(DebugJSONValue.string))
        ])
        var result: [String: DebugJSONValue] = [
            "state": .string(stateStr),
            "backgroundPlaybackEnabled": .bool(playerPreferences.backgroundPlayback),
            "backgroundAudioOnly": .bool(isBackgroundAudioOnlyActive),
            "shortVideo": .bool(requestedShortVideoMode || snapshot?.player.shortVideo == true),
            "holdSpeedActive": .bool(heldRate != nil),
            "seekPreview": seekPreview,
            "statsRows": .array(statsRowsJSON),
            "stage": .optional(snapshot?.stage),
            "noSources": .bool(snapshot?.noSources == true),
            "engine": .string(mediaState.engine.rawValue),
            "preferredEngine": .string(playerPreferences.engine.rawValue),
            "switchingEngine": .optional(switchingEngine?.rawValue),
            "title": .string(titleStr),
            "source": .optional(snapshot?.player.activeSourceLabel.isEmpty == false ? snapshot?.player.activeSourceLabel : nil),
            "episode": .optional(snapshot?.player.activeEpisodeLabel.isEmpty == false ? snapshot?.player.activeEpisodeLabel : nil),
            "positionSec": .number(mediaState.position),
            "durationSec": .number(mediaState.duration),
            "displayPositionSec": .number(display.position),
            "displayDurationSec": .number(display.duration),
            "progressConfirmed": .bool(progressConfirmed),
            "videoScale": .string(videoScale),
            "effectiveVideoScale": .string(effectiveScale),
            "infoPanel": infoPanel,
            "header": header,
            "settingsDrawerFrame": settingsDrawerFrame,
            "shortVideoPager": shortVideoPager,
            "shortVideoPreload": shortVideoPreloadJSON
        ]
        result["bufferedSec"] = .number(mediaState.bufferedPosition)
        result["canSeek"] = .bool(mediaState.canSeek)
        result["paused"] = .bool(mediaState.paused)
        result["buffering"] = .bool(mediaState.buffering)
        result["rate"] = .number(mediaState.rate)
        result["volume"] = .number(mediaState.volume)
        result["pictureInPicture"] = .bool(mediaState.pictureInPicture)
        result["pictureInPictureState"] = .string(mediaState.pictureInPictureState)
        result["pictureInPictureAvailable"] = .bool(mediaState.pictureInPictureAvailable)
        result["videoSize"] = videoSizeJSON
        result["videoTracks"] = .array(videoTracks.map(serializeTrack))
        result["audioTracks"] = .array(audioTracks.map(serializeTrack))
        result["subtitleTracks"] = .array(subtitleTracks.map(serializeTrack))
        result["selectedVideoTrack"] = .optional(videoTracks.first(where: \.isEnabled)?.id)
        result["selectedAudioTrack"] = .optional(audioTracks.first(where: \.isEnabled)?.id)
        result["selectedSubtitleTrack"] = .optional(subtitleTracks.first(where: \.isEnabled)?.id)
        result["chapters"] = .array(chaptersJSON)
        result["diagnostics"] = diagJSON
        result["sourcesCount"] = .int(snapshot?.sourceMenu.options.count ?? 0)
        result["episodesCount"] = .int(snapshot?.directory.items.count ?? 0)
        result["lastError"] = .optional(lastErrorCode)
        result["activePanel"] = .string(activePanel)
        result["controlsVisible"] = .bool(controlsVisible)
        result["panelOptions"] = panelOptionsJSON
        return .object(result)
    }

    func debugPerformPlaybackCommand(
        _ command: String,
        params: [String: DebugJSONValue]
    ) async throws -> DebugJSONValue {
        DebugRuntime.log(.filmPlayback, sub: "debug.command", event: command, data: .object(params))
        switch command {
        case "switch_engine":
            guard let raw = params["engine"]?.stringValue,
                  let engine = PlaybackVideoEngine(rawValue: raw), engine == .ksplayer || engine == .aether else {
                throw DebugAPIError.invalidArgument("switch_engine requires 'ksplayer' or 'aether'")
            }
            await switchEngine(to: engine)
        case "play":
            guard hasInFlightOrActivePlayback || canStartPlayback else {
                throw DebugAPIError.invalidState("Film playback cannot be started in current state")
            }
            activatePlayback()
        case "pause":
            guard hasInFlightOrActivePlayback else {
                throw DebugAPIError.invalidState("No active film playback to pause")
            }
            pausePlayback()
        case "toggle":
            guard hasInFlightOrActivePlayback || canStartPlayback else {
                throw DebugAPIError.invalidState("Film playback is not controllable right now")
            }
            pauseOrResume()
        case "stop":
            await send("stop")?.value
        case "next":
            guard navigateFromSystem(forward: true) else {
                throw DebugAPIError.invalidState("Cannot advance to next episode right now")
            }
        case "previous", "prev":
            guard navigateFromSystem(forward: false) else {
                throw DebugAPIError.invalidState("Cannot go to previous episode right now")
            }
        case "seek":
            guard let seconds = (params["seconds"] ?? params["position"])?.doubleValue, seconds.isFinite, seconds >= 0 else {
                throw DebugAPIError.invalidArgument("Missing non-negative numeric 'seconds' for seek")
            }
            guard canControlPlayback, mediaState.canSeek else {
                throw DebugAPIError.invalidState("Film playback is not seekable right now")
            }
            seek(to: seconds)
        case "rate":
            guard let rate = (params["rate"] ?? params["value"])?.doubleValue, rate.isFinite else {
                throw DebugAPIError.invalidArgument("Missing numeric 'rate'")
            }
            let maxRate = actualEngine.maximumRate
            guard (0.5...maxRate).contains(rate) else {
                throw DebugAPIError.invalidArgument("Rate \(rate) out of range (0.5...\(maxRate)) for engine \(actualEngine.rawValue)")
            }
            guard canControlPlayback else {
                throw DebugAPIError.invalidState("No active film playback to set rate")
            }
            setRate(rate)
        case "volume":
            guard let vol = (params["volume"] ?? params["value"])?.doubleValue, vol.isFinite, (0...1).contains(vol) else {
                throw DebugAPIError.invalidArgument("Provide numeric 'volume' in 0...1")
            }
            guard canControlPlayback else {
                throw DebugAPIError.invalidState("No active film playback to set volume")
            }
            setVolume(vol)
        case "mute":
            guard canControlPlayback else {
                throw DebugAPIError.invalidState("No active film playback to mute")
            }
            let muted = (params["muted"] ?? params["value"])?.boolValue ?? (mediaState.volume > 0)
            setVolume(muted ? 0 : 1)
        case "aspect":
            let raw = (params["aspect"] ?? params["scale"] ?? params["value"])?.stringValue?.lowercased() ?? ""
            guard let scale = FilmVideoScale(rawValue: raw) else {
                throw DebugAPIError.invalidArgument("Provide 'aspect' as fit, fill, stretch, 16:9, or 4:3")
            }
            guard sessionID != nil else {
                throw DebugAPIError.invalidState("No active film playback session for aspect")
            }
            setVideoScale(scale)
        case "shortvideo":
            guard let enabled = params["enabled"]?.boolValue else {
                throw DebugAPIError.invalidArgument("Provide 'enabled' for shortvideo")
            }
            requestedShortVideoMode = enabled
            try await requirePlaybackTask(self.command("shortvideo", parameters: ["enabled": .bool(enabled)]),
                                          message: "Cannot switch short video mode")
        case "pip_start":
            guard canControlPlayback, mediaState.pictureInPictureAvailable else {
                throw DebugAPIError.invalidState("Picture-in-Picture is not available right now")
            }
            startPictureInPicture()
        case "pip_stop":
            stopPictureInPicture()
        case "retry":
            try await requirePlaybackTask(self.command("media.retry"), message: "No retryable film media attempt")
        case "switch":
            try await requirePlaybackTask(send("switch"), message: "Cannot switch film source right now")
        case "block":
            try await requirePlaybackTask(send("block"), message: "Cannot block current film candidate right now")
        case "pan":
            guard let raw = (params["provider"] ?? params["value"])?.stringValue, let provider = FilmPanProvider(rawValue: raw) else {
                throw DebugAPIError.invalidArgument("Invalid pan provider")
            }
            await send("pan", parameters: ["provider": .string(provider.rawValue)])?.value
        case "quality":
            guard let raw = (params["quality"] ?? params["value"])?.stringValue, let quality = FilmResourceQuality(rawValue: raw) else {
                throw DebugAPIError.invalidArgument("Invalid resource quality")
            }
            await send("quality", parameters: ["quality": .string(quality.rawValue)])?.value
        case "select_episode", "select_candidate":
            let snap = presentation ?? snapshot
            let items = snap?.directory.items ?? []
            let chosen = try DebugLookup.item(params, in: items, indexKeys: ["index"], idKeys: ["id"], label: "Directory item") { $0.id == $1 || $0.title == $1 || $0.fileName == $1 }
            await selectItem(chosen.id)?.value
        case "select_source":
            let snap = presentation ?? snapshot
            let sources = snap?.sourceMenu.options ?? []
            let chosen = try DebugLookup.item(params, in: sources, indexKeys: ["index"], idKeys: ["id"], label: "Film source") { $0.id == $1 || $0.label == $1 || $0.displayTitle == $1 }
            self.command("browse.source", parameters: ["sourceId": .string(chosen.id)])
        case "select_line":
            let snap = presentation ?? snapshot
            let lines = snap?.lineMenu.options ?? []
            let chosen = try DebugLookup.item(params, in: lines, indexKeys: ["index"], idKeys: ["id"], label: "Film line") { $0.id == $1 || $0.label == $1 || $0.displayTitle == $1 }
            self.command("browse.line", parameters: ["lineId": .string(chosen.id)])
        case "select_season":
            let snap = presentation ?? snapshot
            let seasons = snap?.directory.seasons ?? []
            let chosenSeason: Int
            if let season = params["season"]?.intValue, season > 0 {
                chosenSeason = season
            } else if let idx = params["index"]?.intValue {
                guard seasons.indices.contains(idx), let s = seasons[idx].season else {
                    throw DebugAPIError.invalidArgument("Season index \(idx) out of range (0..<\(seasons.count))")
                }
                chosenSeason = s
            } else if let id = params["id"]?.stringValue {
                guard let found = seasons.first(where: { $0.id == id || $0.label == id }), let s = found.season else {
                    throw DebugAPIError.notFound("Season not found: \(id)")
                }
                chosenSeason = s
            } else {
                throw DebugAPIError.invalidArgument("Provide 'season', 'index', or 'id' for select_season")
            }
            self.command("browse.season", parameters: ["season": .number(Double(chosenSeason))])
        case "episodes_more":
            guard snapshot?.directory.canLoadMore == true else {
                throw DebugAPIError.invalidState("Current directory cannot load more episodes")
            }
            await self.command("episodes.more")?.value
        case "search_more":
            guard snapshot?.sourceMenu.canLoadMore == true else {
                throw DebugAPIError.invalidState("Current session cannot search more sources")
            }
            await self.command("search.more", parameters: ["manual": .bool(params["manual"]?.boolValue ?? true)])?.value
        case "select_video_track", "select_audio_track", "select_subtitle_track":
            guard canControlPlayback else {
                throw DebugAPIError.invalidState("No active film playback for track selection")
            }
            let kind: PlaybackVideoTrack.Kind
            if command == "select_video_track" { kind = .video }
            else if command == "select_audio_track" { kind = .audio }
            else { kind = .subtitle }
            if kind == .subtitle && (params["disable"]?.boolValue == true || params["id"] == .null ||
                params["id"]?.intValue == -1 || params["id"]?.stringValue == "-1") {
                try disableSubtitle()
            } else {
                let tracks = mediaState.tracks.filter { $0.kind == kind }
                let trackID: Int
                if let explicitID = params["id"]?.intValue {
                    trackID = explicitID
                } else if let idStr = params["id"]?.stringValue, let parsed = Int(idStr) {
                    trackID = parsed
                } else if let idx = params["index"]?.intValue {
                    guard tracks.indices.contains(idx) else {
                        throw DebugAPIError.invalidArgument("\(kind.rawValue) track index \(idx) out of range (0..<\(tracks.count))")
                    }
                    trackID = tracks[idx].id
                } else {
                    throw DebugAPIError.invalidArgument("Provide 'id' or 'index' for \(command)")
                }
                if kind == .subtitle && trackID < 0 {
                    try disableSubtitle()
                } else {
                    try await selectTrack(id: trackID, kind: kind)
                }
            }
        default:
            throw DebugAPIError.invalidArgument("Unsupported film playback command: \(command)")
        }
        return debugPlaybackState()
    }

    private func requirePlaybackTask(_ task: Task<Void, Never>?, message: String) async throws {
        guard let task else { throw DebugAPIError.invalidState(message) }
        await task.value
    }
}

// MARK: - FilmHomeViewController

extension FilmHomeViewController: DebugPageInspectable, DebugPageActionable, DebugPageRefreshable {
    public func debugFindItem(id: String) -> (item: FilmItem, category: FilmCategory?)? {
        for sec in sections {
            if let found = sec.items.first(where: { $0.id == id || $0.targetID == id }) {
                let cat = model.categoryModel(sectionID: sec.id)?.category
                return (found, cat)
            }
        }
        return nil
    }

    public var debugPageStatus: DebugPageStatus {
        DebugPageStatus(
            target: "film.home",
            moduleId: "film",
            route: "film/home",
            title: "影视",
            isBusy: model.isLoading,
            isError: model.error != nil,
            errorText: model.error?.localizedDescription
        )
    }

    public func debugContent(maxItems: Int, includeRaw: Bool) -> DebugContentSnapshot {
        let projectedSections = DebugContentSection.projectBudgeted(sections, maxItems: maxItems, items: { $0.items },
            makeItem: { index, item in
                DebugContentItem(index: index, id: item.targetID ?? item.id, kind: "film", title: item.title,
                    subtitle: item.subtitle.isEmpty ? nil : item.subtitle, badge: item.score.isEmpty ? nil : item.score,
                    coverUrl: item.posterURL?.absoluteString, actions: ["open"],
                    meta: ["sourceId": .string(item.sourceID), "itemId": .string(item.id)])
            }, makeSection: { index, section, items, count in
                DebugContentSection(index: index, id: section.id, title: section.title, kind: "film", layout: "rail",
                    hasMore: self.model.supportsCategory(sectionID: section.id), itemCount: count, items: items)
            })
        return DebugContentSnapshot(
            target: "film.home",
            kind: sections.isEmpty ? "empty" : "sections",
            loading: model.isLoading,
            error: model.error?.localizedDescription,
            sections: projectedSections,
            extra: ["selectedSourceId": .optional(model.selectedSourceID), "sourcesCount": .int(model.sources.count), "homeVideos": .array(model.homeVideos.map { video in .object(["id": .string(FilmHomeModel.sourceID(for: video.key)), "installationId": .string(video.key.installationId), "siteKey": .string(video.key.siteKey), "name": .string(video.name), "isConfigSite": .bool(video.isConfigSite), "canConfigure": .bool(model.catSource(for: video.key.installationId)?.canConfigure == true), "selected": .bool(model.selectedSourceID == FilmHomeModel.sourceID(for: video.key))]) })]
        )
    }

    public func debugPerformAction(_ request: DebugActionRequest) async throws -> DebugJSONValue {
        switch request.action {
        case "source.select":
            let video: FilmVideoSource
            if let id = request.params["id"]?.stringValue {
                guard let found = model.videoSource(forSourceID: id) else {
                    throw DebugAPIError.notFound("Video source not found: \(id)")
                }
                video = found
            } else if let siteKey = request.params["siteKey"]?.stringValue {
                guard let found = model.homeVideos.first(where: { $0.key.siteKey == siteKey }) else {
                    throw DebugAPIError.notFound("Video source not found: \(siteKey)")
                }
                video = found
            } else {
                let index = request.params["index"]?.intValue ?? 0
                guard model.homeVideos.indices.contains(index) else {
                    throw DebugAPIError.invalidArgument("Video source index \(index) out of range (0..<\(model.homeVideos.count))")
                }
                video = model.homeVideos[index]
            }
            let sourceID = FilmHomeModel.sourceID(for: video.key)
            let opened = openSourceSelection(id: sourceID)
            let cat = model.catSource(for: video.key.installationId)
            return .object([
                "selectedSourceId": .optional(model.selectedSourceID),
                "isConfigSite": .bool(video.isConfigSite),
                "openedConfigWeb": .bool(video.isConfigSite && opened),
                "installationId": .string(video.key.installationId),
                "managementUrl": .optional(cat?.managementUrl),
            ])
        case "section.item.invoke":
            let sec = try resolveSection(request.params)
            let item = try DebugLookup.sectionItem(request.params, in: sec.items, label: "Film item") { $0.id == $1 || $0.targetID == $1 }
            let category = model.categoryModel(sectionID: sec.id)?.category
            onSelectPlaybackItem?(item, category)
            return .object(["openedFilmId": .string(item.id), "title": .string(item.title)])
        case "section.more":
            let sec = try resolveSection(request.params)
            guard let catModel = model.categoryModel(sectionID: sec.id) else {
                throw DebugAPIError.invalidState("Section does not have a category view")
            }
            onSelectCategory?(catModel)
            return .object(["openedCategory": .string(catModel.id)])
        default:
            throw DebugAPIError.invalidArgument("Unsupported action '\(request.action)' on FilmHomeViewController")
        }
    }

    private func resolveSection(_ params: [String: DebugJSONValue]) throws -> FilmHomeSection {
        try DebugLookup.section(params, in: sections, label: "Film section") { $0.id == $1 }
    }

    public func debugRefresh() {
        _ = model.refresh()
    }

    public func debugCategoryModel(category: String?) -> FilmCategoryModel? {
        if let category, !category.isEmpty {
            if let direct = model.categoryModel(sectionID: category) { return direct }
            for sec in sections where sec.id == category || sec.title == category {
                if let found = model.categoryModel(sectionID: sec.id) { return found }
            }
            return nil
        }
        for candidate in ["movie", "tv", "show", "anime"] {
            if let direct = model.categoryModel(sectionID: candidate) { return direct }
        }
        for sec in sections {
            if let found = model.categoryModel(sectionID: sec.id) { return found }
        }
        return nil
    }
}

// MARK: - FilmCategoryViewController

extension FilmCategoryViewController: DebugPageInspectable, DebugPageActionable, DebugPageRefreshable {
    public var debugPageStatus: DebugPageStatus {
        DebugPageStatus(
            target: "film.data",
            moduleId: "film",
            route: "film/data/\(model.id)",
            title: model.title,
            isBusy: model.isLoading,
            isError: model.error != nil,
            errorText: model.error?.localizedDescription
        )
    }

    public func debugContent(maxItems: Int, includeRaw: Bool) -> DebugContentSnapshot {
        var filterItems: [DebugFilterItem] = []
        for row in model.filterRows {
            let selectedVal = model.filters[row.id] ?? ""
            for (idx, opt) in row.options.enumerated() {
                filterItems.append(DebugFilterItem(
                    group: row.id,
                    index: idx,
                    id: opt.id,
                    title: opt.title,
                    selected: opt.id == selectedVal
                ))
            }
        }
        let items = renderedItems.prefix(maxItems).enumerated().map { idx, item in
            DebugContentItem(
                index: idx,
                id: item.targetID ?? item.id,
                kind: "film",
                title: item.title,
                subtitle: item.subtitle.isEmpty ? nil : item.subtitle,
                badge: item.score.isEmpty ? nil : item.score,
                coverUrl: item.posterURL?.absoluteString,
                actions: ["open"]
            )
        }
        let sec = DebugContentSection(
            index: 0,
            id: model.id,
            title: model.title,
            kind: "film",
            layout: "grid",
            hasMore: model.hasMore,
            itemCount: renderedItems.count,
            items: items
        )
        return DebugContentSnapshot(
            target: "film.data",
            kind: "sections",
            loading: model.isLoading,
            error: model.error?.localizedDescription,
            filters: filterItems,
            sections: [sec],
            hasMore: model.hasMore
        )
    }

    public func debugPerformAction(_ request: DebugActionRequest) async throws -> DebugJSONValue {
        switch request.action {
        case "section.item.invoke", "list.item.invoke":
            let idx = (request.params["itemIndex"] ?? request.params["index"])?.intValue ?? 0
            guard renderedItems.indices.contains(idx) else {
                throw DebugAPIError.invalidArgument("Film item index \(idx) out of range")
            }
            let item = renderedItems[idx]
            onSelectItem?(item)
            return .object(["openedFilmId": .string(item.id), "title": .string(item.title)])
        case "tab.select":
            let group = request.params["group"]?.stringValue ?? model.filterRows.first?.id ?? "category"
            guard let row = model.filterRows.first(where: { $0.id == group }) else {
                throw DebugAPIError.notFound("Filter group not found: \(group)")
            }
            let value: String
            if let id = request.params["id"]?.stringValue {
                guard row.options.contains(where: { $0.id == id }) else {
                    throw DebugAPIError.notFound("Filter option not found in group '\(group)': \(id)")
                }
                value = id
            } else if let idx = request.params["index"]?.intValue, row.options.indices.contains(idx) {
                value = row.options[idx].id
            } else {
                throw DebugAPIError.invalidArgument("Provide 'id' or 'index'")
            }
            _ = model.selectFilter(group, value: value)
            return .object(["group": .string(group), "selected": .string(value)])
        case "list.load_more":
            _ = model.loadMore()
            return .object(["triggered": .bool(true)])
        default:
            throw DebugAPIError.invalidArgument("Unsupported action '\(request.action)' on FilmCategoryViewController")
        }
    }

    public func debugRefresh() {
        _ = model.refresh()
    }
}

// MARK: - FilmDetailViewController, FilmDirectoryViewController, FilmPlayerViewController

extension FilmDetailViewController: DebugPageInspectable, DebugPageActionable, DebugPageRefreshable {
    public var debugPageStatus: DebugPageStatus {
        DebugPageStatus(
            target: "film.detail",
            moduleId: "film",
            route: "film/detail/\(originalDetail.item.id)",
            title: model?.snapshot?.work.title ?? originalDetail.item.title,
            isBusy: isDirectoryLoading,
            statusText: model?.playbackStatus.title,
            isError: model?.actionError != nil || model?.observationError != nil,
            errorText: model?.actionError?.code ?? model?.observationError?.code
        )
    }

    public func debugContent(maxItems: Int, includeRaw: Bool) -> DebugContentSnapshot {
        let snap = effectivePresentation
        let sources = (snap?.sourceMenu.options ?? []).prefix(maxItems).enumerated().map { idx, s -> DebugJSONValue in
            .object([
                "index": .int(idx),
                "id": .string(s.id),
                "title": .string(s.displayTitle),
                "label": .string(s.displayTitle),
                "kind": .string(s.kind),
                "state": .optional(s.state),
                "error": .optional(s.error)
            ])
        }
        let episodes = (snap?.directory.items ?? []).prefix(maxItems).enumerated().map { idx, item -> DebugContentRow in
            DebugContentRow(
                index: idx,
                id: item.id,
                title: item.fileName.isEmpty ? item.title : item.fileName,
                selected: item.active,
                actions: ["select"]
            )
        }
        let seasons = (snap?.directory.seasons ?? []).map { s -> DebugJSONValue in
            .object([
                "id": .string(s.id),
                "season": .optional(s.season),
                "label": .string(s.label),
                "selected": .bool(s.season != nil && s.season == snap?.directory.selectedSeason)
            ])
        }
        let metrics = DebugUIMetrics.shared.snapshot()
        let sourcePickerState = activeSourcePickerDialog()?.debugSourcePickerSnapshot()
            ?? Self.closedSourcePickerSnapshot(snap)
        let detailJSON: DebugJSONValue = .object([
            "id": .string(originalDetail.item.id),
            "targetId": .optional(snap?.targetID),
            "title": .string(snap?.work.title ?? originalDetail.item.title),
            "stage": .optional(snap?.stage),
            "noSources": .bool(snap?.noSources == true),
            "sourcesPending": .bool(snap?.sourcesPending == true),
            "sourceSelectedId": .optional(snap?.sourceMenu.selectedID),
            "selectedSourceId": .optional(snap?.sourceMenu.selectedID),
            "selectedLineId": .optional(snap?.lineMenu.selectedID),
            "sourceCanLoadMore": .bool(snap?.sourceMenu.canLoadMore ?? false),
            "canSearchMore": .bool(snap?.sourceMenu.canLoadMore ?? false),
            "sourcePicker": sourcePickerState,
            "directoryMode": .optional(snap?.directory.mode),
            "selectedSeason": .optional(snap?.directory.selectedSeason),
            "hasSeasons": .bool(!(snap?.directory.seasons.isEmpty ?? true)),
            "seasonButtonTitle": .optional(seasonButton.configuration?.title ?? seasonButton.title(for: .normal)),
            "seasonSelectable": .bool(seasonButton.isUserInteractionEnabled),
            "seasonButtonHidden": .bool(seasonButton.isHidden),
            "seasonsCount": .int(snap?.directory.seasons.count ?? 0),
            "seasons": .array(seasons),
            "directoryCanLoadMore": .bool(snap?.directory.canLoadMore ?? false),
            "canLoadMoreEpisodes": .bool(snap?.directory.canLoadMore ?? false),
            "sources": .array(sources),
            "episodesCount": .int(snap?.directory.items.count ?? 0),
            "virtualizedEpisodeItems": .int(episodeCollection.currentItems.count),
            "visibleEpisodeCells": .int(episodeCollection.collectionView.visibleCells.count),
            "titleMode": .string(logo.isHidden ? "text" : "logo"),
            "titleOverlayBottomY": .number(Double(titleOverlayHost.frame.maxY)),
            "logoFrame": .object(["x": .number(Double(logo.convert(logo.bounds, to: heroSpace).minX)),
                                   "y": .number(Double(logo.convert(logo.bounds, to: heroSpace).minY)),
                                   "width": .number(Double(logo.bounds.width)), "height": .number(Double(logo.bounds.height))]),
            "headerFactsText": .string(metadata.text ?? ""),
            "headerFactsFrame": .object(["x": .number(Double(headerFactsContainer.frame.minX)), "y": .number(Double(headerFactsContainer.frame.minY)),
                                           "width": .number(Double(headerFactsContainer.frame.width)), "height": .number(Double(headerFactsContainer.frame.height))]),
            "headerFactsHasDate": .bool(dateLabel.text != nil),
            "playButtonMinY": .number(Double(play.convert(play.bounds, to: content).minY)),
            "favoriteInHeader": .bool(favoriteInHeader),
            "favoriteHasBackdrop": .bool(favorite.hasBackdrop),
            "backHasBackdrop": .bool(false),
            "summaryExpanded": .bool(summaryExpanded),
            "summaryLinkColorHex": .string(theme.dark ? "#60A5FA" : "#2563EB"),
            "seededFromCache": .bool(seededFromCache),
            "episodeSectionMinY": .number(Double(episodeContentSlot.frame.minY)),
            "episodeContentSlotHeight": .number(Double(episodeContentSlot.frame.height)),
            "episodeContentSlotMaxY": .number(Double(episodeContentSlot.frame.maxY)),
            "castHeadingMinY": .number(Double(castHeadingContainer?.frame.minY ?? 0)),
            "castHeadingHidden": .bool(castHeadingContainer?.isHidden ?? true),
            "resolvedHeroURL": .optional(resolvedHeroURL?.absoluteString),
            "visibleEpisodeArtworks": .array(episodeCollection.visibleArtworkCrops.map { item in
                .object(["itemId": .string(item.id), "url": .optional(item.url?.absoluteString), "state": .string(item.state),
                         "normalizedCropRect": .object([
                    "x": .number(Double(item.crop.minX)), "y": .number(Double(item.crop.minY)),
                    "width": .number(Double(item.crop.width)), "height": .number(Double(item.crop.height))])])
            }),
            "renderPlaybackCount": metrics["film.detail.renderPlayback"] ?? .int(0),
            "applyThemeCount": metrics["film.detail.applyTheme"] ?? .int(0)
        ])
        return DebugContentSnapshot(
            target: "film.detail",
            kind: "detail",
            loading: debugPageStatus.isBusy,
            error: debugPageStatus.errorText,
            rows: episodes,
            hasMore: snap?.directory.canLoadMore == true,
            detail: detailJSON
        )
    }

    public func debugPerformAction(_ request: DebugActionRequest) async throws -> DebugJSONValue {
        switch request.action {
        case "summary.toggle":
            summaryTapped()
            view.layoutIfNeeded()
            return .object([
                "summaryExpanded": .bool(summaryExpanded),
                "summaryText": .string(summary.attributedText?.string ?? summary.text ?? ""),
                "episodeSectionMinY": .number(Double(episodeContentSlot.frame.minY)),
                "castHeadingMinY": .number(Double(castHeadingContainer?.frame.minY ?? 0)),
            ])
        case "scroll.offset":
            let requestedY = CGFloat(request.params["y"]?.doubleValue ?? 0)
            let minimumY = -scroll.adjustedContentInset.top
            let maximumY = max(minimumY, scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)
            let clampedY = min(max(requestedY, minimumY), maximumY)
            scroll.setContentOffset(CGPoint(x: 0, y: clampedY), animated: false)
            view.layoutIfNeeded()
            updateHero()
            return .object([
                "offsetY": .number(Double(scroll.contentOffset.y)),
                "headerAlpha": .number(Double(pageHeader.background.alpha)),
                "favoriteHasBackdrop": .bool(favorite.hasBackdrop),
                "backHasBackdrop": .bool(false),
            ])
        case "list.item.invoke":
            guard let model else { throw DebugAPIError.invalidState("Film playback model unavailable") }
            let items = (model.presentation ?? model.snapshot)?.directory.items ?? []
            let idx = request.params["index"]?.intValue ?? 0
            guard items.indices.contains(idx) else {
                throw DebugAPIError.invalidArgument("Episode index \(idx) out of range")
            }
            let chosen = items[idx]
            if chosen.active {
                playSelection()
                return .object(["selectedItemId": .string(chosen.id), "startedPlayback": .bool(true)])
            }
            model.previewSelectItem(chosen.id)
            return .object(["selectedItemId": .string(chosen.id), "startedPlayback": .bool(false)])
        case "list.load_more":
            guard let model else { throw DebugAPIError.invalidState("Film playback model unavailable") }
            model.command("episodes.more")
            return .object(["triggered": .bool(true)])
        case "tab.select":
            guard let model else { throw DebugAPIError.invalidState("Film playback model unavailable") }
            let sources = (model.presentation ?? model.snapshot)?.sourceMenu.options ?? []
            if let idx = request.params["index"]?.intValue, sources.indices.contains(idx) {
                model.command("browse.source", parameters: ["sourceId": .string(sources[idx].id)])
                return .object(["selectedSourceId": .string(sources[idx].id)])
            }
            if let id = request.params["id"]?.stringValue {
                guard sources.contains(where: { $0.id == id }) else {
                    throw DebugAPIError.notFound("Film source not found: \(id)")
                }
                model.command("browse.source", parameters: ["sourceId": .string(id)])
                return .object(["selectedSourceId": .string(id)])
            }
            throw DebugAPIError.invalidArgument("Provide 'index' or 'id' for source selection")
        case "episodes.open":
            guard model != nil else { throw DebugAPIError.invalidState("Film playback model unavailable") }
            showEpisodeList(animated: false)
            return .object(["opened": .bool(true)])
        case "sources.open":
            guard model != nil else { throw DebugAPIError.invalidState("Film playback model unavailable") }
            showSourcePicker()
            return .object(["opened": .bool(true)])
        case "source_picker":
            guard let model else { throw DebugAPIError.invalidState("Film playback model unavailable") }
            let existing = activeSourcePickerDialog()
            let wantOpen = (request.params["open"] ?? request.params["value"])?.boolValue ?? (existing == nil)
            if wantOpen {
                if existing == nil {
                    showSourcePicker()
                }
                if let picker = activeSourcePickerDialog(), !picker.isViewLoaded {
                    picker.loadViewIfNeeded()
                }
            } else if let picker = existing {
                picker.requestDismiss()
                await picker.debugWaitForDismissIfNeeded()
            }
            let snap = model.presentation ?? model.snapshot
            let pickerState = activeSourcePickerDialog()?.debugSourcePickerSnapshot()
                ?? Self.closedSourcePickerSnapshot(snap)
            return .object([
                "sourcePicker": pickerState,
                "selectedSourceId": .optional(snap?.sourceMenu.selectedID),
                "selectedLineId": .optional(snap?.lineMenu.selectedID)
            ])
        case "source_picker.click_row", "source_picker_click_row":
            guard let model else { throw DebugAPIError.invalidState("Film playback model unavailable") }
            guard let picker = activeSourcePickerDialog() else {
                throw DebugAPIError.invalidState("Source picker dialog is not open")
            }
            let sourceID = (request.params["sourceId"] ?? request.params["id"])?.stringValue
            let index = request.params["index"]?.intValue
            let pickerState = try await picker.debugClickRow(sourceID: sourceID, index: index)
            let snap = model.presentation ?? model.snapshot
            return .object([
                "sourcePicker": pickerState,
                "selectedSourceId": .optional(snap?.sourceMenu.selectedID),
                "selectedLineId": .optional(snap?.lineMenu.selectedID),
                "episodesCount": .int(snap?.directory.items.count ?? 0)
            ])
        case "source_picker.click_line", "source_picker_click_line":
            guard let model else { throw DebugAPIError.invalidState("Film playback model unavailable") }
            guard let picker = activeSourcePickerDialog() else {
                throw DebugAPIError.invalidState("Source picker dialog is not open")
            }
            let sourceID = request.params["sourceId"]?.stringValue
            let lineID = (request.params["lineId"] ?? request.params["id"])?.stringValue
            let index = request.params["index"]?.intValue
            let pickerState = try await picker.debugClickLine(sourceID: sourceID, lineID: lineID, index: index)
            let snap = model.presentation ?? model.snapshot
            return .object([
                "sourcePicker": pickerState,
                "selectedSourceId": .optional(snap?.sourceMenu.selectedID),
                "selectedLineId": .optional(snap?.lineMenu.selectedID),
                "episodesCount": .int(snap?.directory.items.count ?? 0)
            ])
        case "setting.action":
            if request.params["command"]?.stringValue == "toggle_favorite" {
                let fav = try await debugToggleFavorite()
                return .object(["favorite": .bool(fav), "id": .string(detail.item.id)])
            }
            throw DebugAPIError.invalidArgument("Unsupported setting.action on FilmDetailViewController")
        default:
            throw DebugAPIError.invalidArgument("Unsupported action '\(request.action)' on FilmDetailViewController")
        }
    }

    public func debugRefresh() {
        _ = model?.command("browse.refresh")
    }

    public func debugOpenDirectory() throws {
        guard let model, let snapshot = model.presentation, snapshot.directory.error == nil,
              snapshot.sourceMenu.selectedID != nil, !snapshot.directory.rawItems.isEmpty else {
            throw DebugAPIError.invalidState("Film directory is unavailable for the current detail")
        }
        showDirectory(animated: false)
    }

    private func activeSourcePickerDialog() -> FilmSourcePickerDialogController? {
        func walk(_ start: UIViewController?) -> FilmSourcePickerDialogController? {
            var found: FilmSourcePickerDialogController?
            var current = start
            while let vc = current {
                if let picker = vc as? FilmSourcePickerDialogController, !vc.isBeingDismissed, !picker.isClosing {
                    found = picker
                }
                current = vc.presentedViewController
            }
            return found
        }
        return walk(presentedViewController) ?? walk(view.window?.rootViewController)
    }

    private static func closedSourcePickerSnapshot(_ snap: FilmPlaybackSnapshot?) -> DebugJSONValue {
        .object([
            "open": .bool(false),
            "isOpen": .bool(false),
            "selectedId": .optional(snap?.sourceMenu.selectedID),
            "selectedLineId": .optional(snap?.lineMenu.selectedID),
            "optionCount": .int(snap?.sourceMenu.options.count ?? 0),
            "sourcesPending": .bool(snap?.sourcesPending == true),
            "canLoadMore": .bool(snap?.sourceMenu.canLoadMore == true),
            "loadingMore": .bool(snap?.sourceMenu.loadingMore == true),
            "probingSourceId": .null,
            "expandedSourceId": .null,
            "committingSourceId": .null,
            "committingLineSourceId": .null,
            "committingLineId": .null,
            "cachedSourceIds": .array([]),
            "rows": .array([])
        ])
    }
}

@MainActor
extension FilmSourcePickerDialogController {
    func debugWaitForDismissIfNeeded() async {
        var checks = 0
        while isBeingDismissed, checks < 40 {
            checks += 1
            try? await Task.sleep(for: .milliseconds(25))
        }
    }

    func debugSourcePickerSnapshot() -> DebugJSONValue {
        let snap = currentSnapshot
        let open = !isClosing && !isBeingDismissed && presentingViewController != nil
        let committingRowSourceID = committingLineID == nil ? committingSourceID : nil
        let committingCapsuleSourceID = committingLineID != nil ? committingSourceID : nil
        let cachedIDs = inspectCacheBySourceID.keys.sorted().map(DebugJSONValue.string)
        let rowValues: [DebugJSONValue] = rows.enumerated().map { index, row in
            let inlineLines: [DebugJSONValue] = (row.expanded ? row.lines : []).enumerated().map { lineIndex, line in
                let isActive = row.selected && line.id == row.activeLineID
                return .object([
                    "index": .int(lineIndex),
                    "id": .string(line.id),
                    "label": .string(line.label),
                    "provider": .optional(line.provider),
                    "isPan": .bool(line.isPan),
                    "requiresPanExpand": .bool(line.requiresPanExpand),
                    "episodeCount": .optional(line.episodeCount),
                    "isActive": .bool(isActive),
                    "isSelected": .bool(isActive),
                    "isCommitting": .bool(line.id == row.committingLineID)
                ])
            }
            return .object([
                "index": .int(index),
                "id": .string(row.option.id),
                "label": .string(row.option.label),
                "kind": .string(row.option.kind),
                "state": .optional(row.option.state),
                "error": .optional(row.option.error),
                "subtitle": .string(row.detail),
                "isSelected": .bool(row.selected),
                "isProbing": .bool(probingSourceID == row.option.id),
                "isBusy": .bool(row.probing),
                "isExpanded": .bool(row.expanded),
                "inlineLines": .array(inlineLines)
            ])
        }
        return .object([
            "open": .bool(open),
            "isOpen": .bool(open),
            "selectedId": .optional(snap?.sourceMenu.selectedID),
            "selectedLineId": .optional(snap?.lineMenu.selectedID),
            "optionCount": .int(rows.count),
            "sourcesPending": .bool(snap?.sourcesPending == true),
            "canLoadMore": .bool(snap?.sourceMenu.canLoadMore == true),
            "loadingMore": .bool(snap?.sourceMenu.loadingMore == true),
            "probingSourceId": .optional(probingSourceID),
            "expandedSourceId": .optional(expandedSourceID),
            "committingSourceId": .optional(committingRowSourceID),
            "committingLineSourceId": .optional(committingCapsuleSourceID),
            "committingLineId": .optional(committingLineID),
            "cachedSourceIds": .array(cachedIDs),
            "rows": .array(rowValues)
        ])
    }

    func debugClickRow(sourceID: String?, index: Int?) async throws -> DebugJSONValue {
        guard isViewLoaded, !isClosing, !isBeingDismissed else {
            throw DebugAPIError.invalidState("Source picker dialog is not open")
        }
        render()
        let targetIndex: Int
        if let rawID = sourceID?.trimmingCharacters(in: .whitespacesAndNewlines), !rawID.isEmpty {
            if let exact = rows.firstIndex(where: { $0.option.id == rawID }) {
                targetIndex = exact
            } else if let matched = rows.firstIndex(where: {
                $0.option.id.caseInsensitiveCompare(rawID) == .orderedSame
                    || $0.option.label.caseInsensitiveCompare(rawID) == .orderedSame
            }) {
                targetIndex = matched
            } else {
                throw DebugAPIError.notFound("Source picker row not found: \(rawID)")
            }
        } else if let index {
            guard rows.indices.contains(index) else {
                throw DebugAPIError.invalidArgument("Source picker row index \(index) out of range (0..<\(rows.count))")
            }
            targetIndex = index
        } else {
            throw DebugAPIError.invalidArgument("Provide 'sourceId', 'id', or 'index' to click a source picker row")
        }

        scrollRowIntoViewIfNeeded(at: targetIndex)
        if let task = handleRowSelection(at: targetIndex) {
            await task.value
        }
        await debugWaitForDismissIfNeeded()
        if !isClosing && !isBeingDismissed {
            scrollRowIntoViewIfNeeded(at: targetIndex)
        }
        return debugSourcePickerSnapshot()
    }

    func debugClickLine(sourceID: String?, lineID: String?, index: Int?) async throws -> DebugJSONValue {
        guard isViewLoaded, !isClosing, !isBeingDismissed else {
            throw DebugAPIError.invalidState("Source picker dialog is not open")
        }
        render()
        let targetRow: FilmSourcePickerRow
        if let rawSourceID = sourceID?.trimmingCharacters(in: .whitespacesAndNewlines), !rawSourceID.isEmpty {
            if let exact = rows.first(where: { $0.option.id == rawSourceID }) {
                targetRow = exact
            } else if let matched = rows.first(where: {
                $0.option.id.caseInsensitiveCompare(rawSourceID) == .orderedSame
                    || $0.option.label.caseInsensitiveCompare(rawSourceID) == .orderedSame
            }) {
                targetRow = matched
            } else {
                throw DebugAPIError.notFound("Source picker row not found: \(rawSourceID)")
            }
        } else if let expandedID = expandedSourceID,
                  let found = rows.first(where: { $0.option.id == expandedID }) {
            targetRow = found
        } else {
            throw DebugAPIError.invalidState("No expanded source row with inline lines")
        }

        guard targetRow.expanded, !targetRow.lines.isEmpty else {
            throw DebugAPIError.invalidState("Source row '\(targetRow.option.id)' is not expanded with inline lines")
        }

        let targetLine: FilmSourceInspectLine
        if let rawLineID = lineID?.trimmingCharacters(in: .whitespacesAndNewlines), !rawLineID.isEmpty {
            if let exact = targetRow.lines.first(where: { $0.id == rawLineID }) {
                targetLine = exact
            } else if let matched = targetRow.lines.first(where: {
                $0.id.caseInsensitiveCompare(rawLineID) == .orderedSame
                    || $0.label.caseInsensitiveCompare(rawLineID) == .orderedSame
            }) {
                targetLine = matched
            } else {
                throw DebugAPIError.notFound("Inline line not found: \(rawLineID)")
            }
        } else if let index {
            guard targetRow.lines.indices.contains(index) else {
                throw DebugAPIError.invalidArgument("Inline line index \(index) out of range (0..<\(targetRow.lines.count))")
            }
            targetLine = targetRow.lines[index]
        } else {
            throw DebugAPIError.invalidArgument("Provide 'lineId', 'id', or 'index' to click an inline line")
        }

        if let task = commitLine(sourceID: targetRow.option.id, line: targetLine) {
            await task.value
        }
        await debugWaitForDismissIfNeeded()
        return debugSourcePickerSnapshot()
    }
}

// MARK: - FilmEpisodeListViewController

extension FilmEpisodeListViewController: DebugPageInspectable, DebugPageActionable {
    private var debugDirectorySnapshot: FilmPlaybackSnapshot? {
        filmPlaybackModel?.presentation ?? filmPlaybackModel?.snapshot
    }

    private var debugEpisodeRows: [FilmDirectoryItem] {
        debugDirectorySnapshot?.directory.items ?? []
    }

    public var debugPageStatus: DebugPageStatus {
        let snapshot = debugDirectorySnapshot
        let seasonLabel = snapshot?.directory.seasons
            .first(where: { $0.season != nil && $0.season == snapshot?.directory.selectedSeason })?.label
        let model = filmPlaybackModel
        return DebugPageStatus(
            target: "film.episodes",
            moduleId: "film",
            route: "film/episodes",
            title: seasonLabel ?? snapshot?.work.title ?? "选集",
            isBusy: model?.playbackStatus.busy == true || snapshot?.directory.loading == true,
            statusText: model?.playbackStatus.title,
            isError: model?.actionError != nil || model?.observationError != nil,
            errorText: model?.actionError?.code ?? model?.observationError?.code
        )
    }

    public func debugContent(maxItems: Int, includeRaw: Bool) -> DebugContentSnapshot {
        let snapshot = debugDirectorySnapshot
        let rows = debugEpisodeRows.prefix(maxItems).enumerated().map { idx, item -> DebugContentRow in
            DebugContentRow(
                index: idx,
                id: item.id,
                title: item.fileName.isEmpty ? item.title : item.fileName,
                selected: item.active,
                actions: ["select"]
            )
        }
        let detailJSON: DebugJSONValue = .object([
            "selectedSeason": .optional(snapshot?.directory.selectedSeason),
            "hasSeasons": .bool(!(snapshot?.directory.seasons.isEmpty ?? true)),
            "seasonsCount": .int(snapshot?.directory.seasons.count ?? 0),
            "seasonHeaderTitle": .optional(debugSeasonHeaderTitle),
            "seasonSelectable": .bool(debugSeasonHeaderSelectable),
            "directoryMode": .optional(snapshot?.directory.mode),
            "directoryCanLoadMore": .bool(snapshot?.directory.canLoadMore ?? false),
            "directoryLoadingMore": .bool(snapshot?.directory.loadingMore ?? false),
            "episodesCount": .int(snapshot?.directory.items.count ?? 0)
        ])
        return DebugContentSnapshot(
            target: "film.episodes",
            kind: "list",
            loading: debugPageStatus.isBusy,
            error: debugPageStatus.errorText,
            rows: rows,
            hasMore: snapshot?.directory.canLoadMore == true,
            detail: detailJSON
        )
    }

    public func debugPerformAction(_ request: DebugActionRequest) async throws -> DebugJSONValue {
        switch request.action {
        case "list.item.invoke":
            guard let model = filmPlaybackModel else {
                throw DebugAPIError.invalidState("Film playback model unavailable")
            }
            let rows = debugEpisodeRows
            let idx = request.params["index"]?.intValue ?? 0
            guard rows.indices.contains(idx) else {
                throw DebugAPIError.invalidArgument("Episode index \(idx) out of range")
            }
            let chosen = rows[idx]
            if chosen.active {
                guard model.canStartPlayback else {
                    throw DebugAPIError.invalidState("Film playback cannot be started in current state")
                }
                model.playSelection()
                onPresentPlayback?()
                return .object(["selectedItemId": .string(chosen.id), "startedPlayback": .bool(true)])
            }
            model.previewSelectItem(chosen.id)
            return .object(["selectedItemId": .string(chosen.id), "startedPlayback": .bool(false)])
        case "list.load_more":
            guard let model = filmPlaybackModel else {
                throw DebugAPIError.invalidState("Film playback model unavailable")
            }
            model.command("episodes.more")
            return .object(["triggered": .bool(true)])
        default:
            throw DebugAPIError.invalidArgument("Unsupported action '\(request.action)' on FilmEpisodeListViewController")
        }
    }
}

extension FilmDirectoryViewController: DebugPageInspectable, DebugPageRefreshable {
    public var debugPageStatus: DebugPageStatus {
        DebugPageStatus(
            target: "film.data",
            moduleId: "film",
            route: "film/directory",
            title: pageTitle ?? "原始目录",
            isBusy: model.presentation?.directory.loading == true,
            isError: model.actionError != nil || model.observationError != nil,
            errorText: model.actionError?.code ?? model.observationError?.code
        )
    }

    public func debugContent(maxItems: Int, includeRaw: Bool) -> DebugContentSnapshot {
        let entries = displayedEntries ?? []
        let rows = entries.prefix(maxItems).enumerated().map { idx, entry -> DebugContentRow in
            switch entry {
            case .folder(let name):
                return DebugContentRow(index: idx, id: "folder:\(name)", title: name, subtitle: "目录", actions: ["open"])
            case .file(let file):
                let name = file.fileName.isEmpty ? file.title : file.fileName
                return DebugContentRow(index: idx, id: file.id, title: name, subtitle: file.quality.isEmpty ? nil : file.quality, actions: ["open", "play"])
            }
        }
        return DebugContentSnapshot(
            target: "film.data",
            kind: "list",
            loading: debugPageStatus.isBusy,
            error: debugPageStatus.errorText,
            rows: rows
        )
    }

    public func debugRefresh() {
        _ = model.command("browse.refresh")
    }
}

extension FilmPlayerViewController: DebugPageInspectable {
    public var debugPageStatus: DebugPageStatus {
        DebugPageStatus(
            target: "film.playback",
            moduleId: "film",
            route: "film/playback",
            title: model.snapshot?.work.title ?? "视频播放",
            isBusy: model.playbackStatus.busy,
            statusText: model.playbackStatus.title,
            isError: model.actionError != nil || model.observationError != nil,
            errorText: model.actionError?.code ?? model.observationError?.code
        )
    }

    public func debugContent(maxItems: Int, includeRaw: Bool) -> DebugContentSnapshot {
        let drawerFrame = debugSettingsDrawerFrame
        let drawerJSON: DebugJSONValue = drawerFrame.isEmpty ? .null : .object([
            "x": .number(drawerFrame.origin.x), "y": .number(drawerFrame.origin.y),
            "width": .number(drawerFrame.width), "height": .number(drawerFrame.height)
        ])
        return DebugContentSnapshot(
            target: "film.playback",
            kind: "player",
            loading: model.playbackStatus.busy,
            error: debugPageStatus.errorText,
            player: model.debugPlaybackState(
                activePanel: debugActivePanel,
                controlsVisible: debugControlsVisible,
                panOptions: debugPanOptionTitles,
                qualityOptions: debugQualityOptionTitles,
                seekPreview: debugSeekPreview,
                infoPanel: debugInfoPanelState,
                header: debugHeaderState,
                settingsDrawerFrame: drawerJSON,
                shortVideoPager: debugShortVideoPagerState
            )
        )
    }
}

// MARK: - FilmSearchResultsContent

extension FilmSearchResultsContent: DebugPageInspectable, DebugPageActionable {
    public var debugPageStatus: DebugPageStatus {
        DebugPageStatus(
            target: "search",
            moduleId: "film",
            route: "search/film",
            title: "影视搜索",
            isBusy: session?.snapshot.loading == true,
            isError: session?.error != nil,
            errorText: session?.error?.code
        )
    }

    public func debugContent(maxItems: Int, includeRaw: Bool) -> DebugContentSnapshot {
        let rows = lastInputCards.prefix(maxItems).enumerated().compactMap { idx, selection -> DebugContentRow? in
            guard let card = projection[Data(selection.id.utf8)] else { return nil }
            var meta: [String: DebugJSONValue] = [
                "targetId": .string(card.selection.entry.targetId),
                "sourceKind": .string(card.selection.sourceKind)
            ]
            if !card.selection.textBadge.isEmpty { meta["badge"] = .string(card.selection.textBadge) }
            if !card.selection.label.isEmpty { meta["siteLabel"] = .string(card.selection.label) }
            return DebugContentRow(
                index: idx,
                id: card.selection.id,
                title: card.item.title,
                subtitle: card.label.isEmpty ? nil : card.label,
                actions: ["open"],
                meta: meta
            )
        }
        let filters = [
            DebugFilterItem(group: "filter", index: 0, id: "aggregate", title: "聚合列表", selected: !debugRawListMode),
            DebugFilterItem(group: "filter", index: 1, id: "raw", title: "原始列表", selected: debugRawListMode)
        ]
        let metadataStatus: String
        switch session?.snapshot.metadataState {
        case .loading: metadataStatus = "TMDB 搜索中"
        case .failed: metadataStatus = "TMDB 请求失败"
        default: metadataStatus = ""
        }
        return DebugContentSnapshot(
            target: "search",
            kind: "search",
            loading: session?.snapshot.loading == true,
            error: session?.error?.code,
            filters: filters,
            rows: rows,
            hasMore: session?.snapshot.hasMore == true,
            extra: [
                "rawListMode": .bool(debugRawListMode),
                "metadataStatus": .string(metadataStatus),
                "sourcesPending": .bool(session?.snapshot.sourcesPending == true)
            ]
        )
    }

    public func debugPerformAction(_ request: DebugActionRequest) async throws -> DebugJSONValue {
        switch request.action {
        case "list.item.invoke":
            guard let session else { throw DebugAPIError.invalidState("No active film search session") }
            if let id = request.params["id"]?.stringValue {
                guard let selection = lastInputCards.first(where: {
                    $0.id == id || $0.entry.targetId == id
                }) else {
                    throw DebugAPIError.notFound("Film search card not found: \(id)")
                }
                onSelect?(session.context(for: selection))
                return .object(["openedFilmId": .string(selection.id), "targetId": .string(selection.entry.targetId)])
            }
            let idx = request.params["index"]?.intValue ?? 0
            guard lastInputCards.indices.contains(idx) else {
                throw DebugAPIError.invalidArgument("Film search index \(idx) out of range")
            }
            let selection = lastInputCards[idx]
            onSelect?(session.context(for: selection))
            return .object(["openedFilmId": .string(selection.id), "targetId": .string(selection.entry.targetId)])
        case "tab.select":
            let group = request.params["group"]?.stringValue ?? "filter"
            guard group == "filter" else {
                throw DebugAPIError.invalidArgument("Unsupported tab group '\(group)' on FilmSearchResultsContent")
            }
            let id = request.params["id"]?.stringValue?.lowercased()
            let idx = request.params["index"]?.intValue
            let rawMode: Bool
            if id == "raw" || idx == 1 { rawMode = true }
            else if id == "aggregate" || idx == 0 { rawMode = false }
            else { throw DebugAPIError.invalidArgument("Expected filter id 'aggregate'|'raw' or index 0|1") }
            debugSetRawListMode(rawMode)
            return .object(["group": .string("filter"), "rawListMode": .bool(rawMode)])
        case "list.load_more":
            session?.loadMore()
            return .object(["triggered": .bool(true)])
        default:
            throw DebugAPIError.invalidArgument("Unsupported action '\(request.action)' on FilmSearchResultsContent")
        }
    }
}
extension FilmPersonalLibraryViewController: DebugPageInspectable, DebugPageActionable, DebugPageRefreshable {
    public var debugPageStatus: DebugPageStatus {
        DebugPageStatus(target: "library.film", moduleId: "film", route: "library/film", title: "我的 · 影视",
            isBusy: history.isLoading, isError: history.error != nil || library.loadError != nil,
            errorText: history.error?.localizedDescription ?? library.loadError?.localizedDescription)
    }
    public func debugContent(maxItems: Int, includeRaw: Bool) -> DebugContentSnapshot {
        DebugPersonalLibrary.makeRailsSnapshot(target: "library.film", kind: "film",
            favorites: library.favoriteItems, history: history.items, maxItems: maxItems,
            loading: history.isLoading, error: debugPageStatus.errorText) { isHistory, index, item in
            DebugContentItem(index: index, id: item.targetID ?? item.id, kind: "film", title: item.title,
                subtitle: isHistory ? (item.entry?.siteLabel.isEmpty == false ? item.entry?.siteLabel : nil) : (item.subtitle.isEmpty ? nil : item.subtitle),
                badge: isHistory ? (item.entry?.textBadge.isEmpty == false ? item.entry?.textBadge : nil) : (item.score.isEmpty ? item.entry?.textBadge : item.score),
                coverUrl: item.posterURL?.absoluteString, actions: ["open"])
        }
    }
    public func debugPerformAction(_ request: DebugActionRequest) async throws -> DebugJSONValue {
        try await DebugPersonalLibrary.performRailAction(request, favorites: library.favoriteItems, history: history.items,
            pageName: "FilmPersonalLibraryViewController", itemLabel: "Film item", emptyLabel: "film",
            matches: { $0.id == $1 || $0.targetID == $1 || $0.title == $1 },
            openSection: { self.onSelectSection?($0 ? .history : .favorites) },
            openItem: { item in self.onSelectItem?(item); return filmOpenedItem(item) },
            clearHistory: { try await self.history.clearAll() }, requestClearHistory: { self.requestClearHistory() })
    }
    public func debugRefresh() { history.reload() }
}

extension FilmPersonalCategoryViewController: DebugPageInspectable, DebugPageActionable, DebugPageRefreshable {
    public var debugPageStatus: DebugPageStatus {
        let isHistory = sectionKind == .history
        return DebugPageStatus(target: "library.film", moduleId: "film", route: "library/film/\(sectionKind.rawValue)", title: sectionKind.title,
            isBusy: isHistory && history.isLoading, isError: isHistory ? history.error != nil : library.loadError != nil,
            errorText: isHistory ? history.error?.localizedDescription : library.loadError?.localizedDescription)
    }
    public func debugContent(maxItems: Int, includeRaw: Bool) -> DebugContentSnapshot {
        DebugPersonalLibrary.makeCategorySnapshot(target: "library.film", kind: "film", sectionId: sectionKind.rawValue,
            title: sectionKind.title, items: sectionKind == .favorites ? library.favoriteItems : history.items, maxItems: maxItems,
            loading: sectionKind == .history && history.isLoading, error: debugPageStatus.errorText,
            hasMore: sectionKind == .history && history.hasMore) { index, item in
            DebugContentItem(index: index, id: item.targetID ?? item.id, kind: "film", title: item.title,
                subtitle: item.subtitle.isEmpty ? nil : item.subtitle, badge: self.sectionKind == .history ? item.entry?.textBadge : item.score,
                coverUrl: item.posterURL?.absoluteString, actions: ["open"])
        }
    }
    public func debugPerformAction(_ request: DebugActionRequest) async throws -> DebugJSONValue {
        try await DebugPersonalLibrary.performCategoryAction(request, items: sectionKind == .favorites ? library.favoriteItems : history.items,
            isHistory: sectionKind == .history, pageName: "FilmPersonalCategoryViewController", itemLabel: "Film item", emptyLabel: "film",
            matches: { $0.id == $1 || $0.targetID == $1 || $0.title == $1 },
            openItem: { item in self.onSelectItem?(item); return filmOpenedItem(item) },
            loadMore: { self.history.loadMore() }, clearHistory: { try await self.history.clearAll() })
    }
    public func debugRefresh() { if sectionKind == .history { history.reload() } }
}

private func filmOpenedItem(_ item: FilmItem) -> DebugJSONValue {
    .object(["openedFilmId": .string(item.targetID ?? item.id), "title": .string(item.title)])
}
#endif
