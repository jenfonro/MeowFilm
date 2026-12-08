#if os(iOS)
import MeowMusicPlatform
import MeowMusicNativeService
import MeowContracts
import UIKit
import MeowDebug
import MeowPlayback
import MeowUI

@MainActor
public extension MusicFeature {
    func debugSettingsJSON(appearance: MusicAppearancePreferencesStore) -> DebugJSONValue {
        .object([
            "requestQuality": .string(queue.preferences.requestQuality),
            "qualityEnabled": .array(queue.preferences.qualityEnabled.map(DebugJSONValue.string)),
            "qualityOrder": .array(queue.preferences.qualityOrder.map(DebugJSONValue.string)),
            "spatialEnabled": .array(queue.preferences.spatialEnabled.map(DebugJSONValue.string)),
            "spatialOrder": .array(queue.preferences.spatialOrder.map(DebugJSONValue.string)),
            "lyricsEnabled": .bool(queue.preferences.lyricsEnabled),
            "showTranslation": .bool(queue.preferences.showTranslation),
            "officialSources": .array(queue.preferences.officialSources.map { .string($0.rawValue) }),
            "lockLyric": .bool(appearance.preferences.lockLyric),
            "colorMode": .string(appearance.preferences.colorMode.rawValue),
            "playlistView": .string(appearance.preferences.playlistView.rawValue),
            "mode": .string(queue.preferences.mode.title),
            "platformsCount": .int(MusicPlatformID.allCases.count),
            "collectionsCount": .int(library.collections.count),
            "scriptSourceError": .optional(sourceSession.lastError)
        ])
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
        return DebugContentSnapshot(
            target: "music.player", kind: "player", loading: presentation.sourceSession.isResolving,
            error: presentation.playback.lastError, player: playerState,
            settings: .object([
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
            do {
                projectedRows = try entries.prefix(maxItems).enumerated().map { idx, entry in
                let track = try queue.song(for: entry)
                return DebugContentRow(
                    index: idx, id: entry.id, title: track.title, subtitle: track.artistText,
                    selected: entry.id == queue.current?.id, actions: ["play", "delete"]
                )
                }
            } catch {
                return DebugContentSnapshot(target: debugPageStatus.target, kind: "list",
                    error: MusicServiceError.sanitized(error).localizedDescription, tabs: tabs)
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
                let tab = try MusicDebugLookup.item(request.params, in: ["current", "songs", "playlists"], label: "Queue tab") { $0 == $1 }
                debugSelectTab(tab)
            }
            return .object(["selected": .string(selected)])
        case "list.item.invoke":
            let verb = request.params["verb"]?.stringValue ?? "play"
            if selected == "songs" {
                let idx = try MusicDebugLookup.index(request.params, in: queue.playedSongs, label: "Played song") { $0.id == $1 || $0.track.title == $1 }
                try await queue.play(queue.playedSongs[idx].track)
                return .object(["playedHistorySongIndex": .int(idx)])
            } else if selected.hasPrefix("history:") {
                let idx = try MusicDebugLookup.index(request.params, in: queue.playedPlaylists, label: "Played playlist") { $0.id == $1 || $0.title == $1 }
                try await queue.restoreHistory(id: queue.playedPlaylists[idx].id, startPlayback: true)
                return .object(["restoredPlaylistId": .string(queue.playedPlaylists[idx].id)])
            } else {
                let idx = try MusicDebugLookup.index(request.params, in: entries, label: "Queue") { $0.id == $1 || $0.songID == $1 }
                let entry = entries[idx]
                if verb == "delete" {
                    try await queue.removeOccurrences([entry.id], expectedRevision: queue.queueState.revision)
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
        let choice = try MusicDebugLookup.item(request.params, in: choices, label: "FM choice") { $0.id == $1 || $0.submode == $1 || $0.title == $1 }
        select(choice)
        return .object(["choiceId": .string(choice.id), "title": .string(choice.title)])
    }
}
#endif
