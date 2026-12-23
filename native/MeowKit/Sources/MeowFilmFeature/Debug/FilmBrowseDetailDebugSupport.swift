#if os(iOS)
import UIKit
import MeowContracts
import MeowDebug
import MeowUI

// MARK: - FilmPlaybackModel Debug State & Control

@MainActor
public extension FilmPlaybackModel {
    func debugPlaybackState(activePanel: String = "none", controlsVisible: Bool = false, panOptions: [String] = [], qualityOptions: [String] = [], seekPreview: DebugJSONValue = .null) -> DebugJSONValue {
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
                "hardwareDecoding": .bool(d.hardwareDecoding),
                "hwDecodeFallback": .bool(d.hwDecodeFallback),
                "isHdr": .bool(d.isHDR),
                "dolbyVision": .bool(d.dolbyVision),
                "dolbyVisionProfile": .optional(d.dolbyVisionProfile),
                "videoFormat": .optional(d.videoFormat),
                "bufferedSec": .number(d.bufferedSeconds),
                "audioUnderruns": .uint64(d.audioUnderruns),
                "submittedPictures": .uint64(d.submittedPictures),
                "lastErrorCode": .optional(d.lastErrorCode)
            ])
        } ?? .null
        let lastErrorCode = actionError?.code ?? observationError?.code
            ?? mediaStopError?.code ?? sessionReleaseError?.code ?? snapshot?.error
        return .object([
            "state": .string(stateStr),
            "shortVideo": .bool(requestedShortVideoMode || snapshot?.player.shortVideo == true),
            "holdSpeedActive": .bool(heldRate != nil),
            "seekPreview": seekPreview,
            "statsRows": .array(statsRows.map { .object(["name": .string($0.name), "value": .string($0.value)]) }),
            "stage": .optional(snapshot?.stage),
            "noSources": .bool(snapshot?.noSources == true),
            "engine": .string(mediaState.engine.rawValue),
            "title": .string(titleStr),
            "source": .optional(snapshot?.player.activeSourceLabel.isEmpty == false ? snapshot?.player.activeSourceLabel : nil),
            "episode": .optional(snapshot?.player.activeEpisodeLabel.isEmpty == false ? snapshot?.player.activeEpisodeLabel : nil),
            "positionSec": .number(mediaState.position),
            "durationSec": .number(mediaState.duration),
            "bufferedSec": .number(mediaState.bufferedPosition),
            "canSeek": .bool(mediaState.canSeek),
            "paused": .bool(mediaState.paused),
            "buffering": .bool(mediaState.buffering),
            "rate": .number(mediaState.rate),
            "volume": .number(mediaState.volume),
            "pictureInPicture": .bool(mediaState.pictureInPicture),
            "pictureInPictureState": .string(mediaState.pictureInPictureState),
            "pictureInPictureAvailable": .bool(mediaState.pictureInPictureAvailable),
            "videoSize": videoSizeJSON,
            "videoTracks": .array(videoTracks.map(serializeTrack)),
            "audioTracks": .array(audioTracks.map(serializeTrack)),
            "subtitleTracks": .array(subtitleTracks.map(serializeTrack)),
            "selectedVideoTrack": .optional(videoTracks.first(where: \.isEnabled)?.id),
            "selectedAudioTrack": .optional(audioTracks.first(where: \.isEnabled)?.id),
            "selectedSubtitleTrack": .optional(subtitleTracks.first(where: \.isEnabled)?.id),
            "chapters": .array(chaptersJSON),
            "diagnostics": diagJSON,
            "sourcesCount": .int(snapshot?.sourceMenu.options.count ?? 0),
            "episodesCount": .int(snapshot?.directory.items.count ?? 0),
            "lastError": .optional(lastErrorCode),
            "activePanel": .string(activePanel),
            "controlsVisible": .bool(controlsVisible),
            "panelOptions": .object(["pan": .array(panOptions.map(DebugJSONValue.string)), "quality": .array(qualityOptions.map(DebugJSONValue.string))])
        ])
    }

    func debugPerformPlaybackCommand(
        _ command: String,
        params: [String: DebugJSONValue]
    ) async throws -> DebugJSONValue {
        DebugRuntime.log(.filmPlayback, sub: "debug.command", event: command, data: .object(params))
        switch command {
        case "play":
            if canControlPlayback {
                if mediaState.paused { pauseOrResume() }
            } else if canStartPlayback {
                await send("play")?.value
            } else {
                throw DebugAPIError.invalidState("Film playback cannot be started in current state")
            }
        case "pause":
            guard canControlPlayback else {
                throw DebugAPIError.invalidState("No active film playback to pause")
            }
            if !mediaState.paused { pauseOrResume() }
        case "toggle":
            guard canControlPlayback || canStartPlayback else {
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
                throw DebugAPIError.invalidArgument("Provide 'aspect' as fit, fill, or stretch")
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
            await self.command("search.more")?.value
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
            extra: ["selectedSourceId": .optional(model.selectedSourceID), "sourcesCount": .int(model.sources.count)]
        )
    }

    public func debugPerformAction(_ request: DebugActionRequest) async throws -> DebugJSONValue {
        switch request.action {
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
        let snap = model?.presentation ?? model?.snapshot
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
        let detailJSON: DebugJSONValue = .object([
            "id": .string(originalDetail.item.id),
            "targetId": .optional(snap?.targetID),
            "title": .string(snap?.work.title ?? originalDetail.item.title),
            "stage": .optional(snap?.stage),
            "noSources": .bool(snap?.noSources == true),
            "sourceSelectedId": .optional(snap?.sourceMenu.selectedID),
            "sourceCanLoadMore": .bool(snap?.sourceMenu.canLoadMore ?? false),
            "canSearchMore": .bool(snap?.sourceMenu.canLoadMore ?? false),
            "directoryMode": .optional(snap?.directory.mode),
            "selectedSeason": .optional(snap?.directory.selectedSeason),
            "hasSeasons": .bool(!(snap?.directory.seasons.isEmpty ?? true)),
            "seasonsCount": .int(snap?.directory.seasons.count ?? 0),
            "seasons": .array(seasons),
            "directoryCanLoadMore": .bool(snap?.directory.canLoadMore ?? false),
            "canLoadMoreEpisodes": .bool(snap?.directory.canLoadMore ?? false),
            "sources": .array(sources),
            "episodesCount": .int(snap?.directory.items.count ?? 0),
            "virtualizedEpisodeItems": .int(episodeCollection.currentItems.count),
            "visibleEpisodeCells": .int(episodeCollection.collectionView.visibleCells.count),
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
        case "list.item.invoke":
            guard let model else { throw DebugAPIError.invalidState("Film playback model unavailable") }
            let items = (model.presentation ?? model.snapshot)?.directory.items ?? []
            let idx = request.params["index"]?.intValue ?? 0
            guard items.indices.contains(idx) else {
                throw DebugAPIError.invalidArgument("Episode index \(idx) out of range")
            }
            model.previewSelectItem(items[idx].id)
            return .object(["selectedItemId": .string(items[idx].id)])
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
            model.previewSelectItem(rows[idx].id)
            navigationController?.popViewController(animated: true)
            return .object(["selectedItemId": .string(rows[idx].id)])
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
        DebugContentSnapshot(
            target: "film.playback",
            kind: "player",
            loading: model.playbackStatus.busy,
            error: debugPageStatus.errorText,
            player: model.debugPlaybackState(activePanel: debugActivePanel, controlsVisible: debugControlsVisible, panOptions: debugPanOptionTitles, qualityOptions: debugQualityOptionTitles)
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
                "metadataStatus": .string(metadataStatus)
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
