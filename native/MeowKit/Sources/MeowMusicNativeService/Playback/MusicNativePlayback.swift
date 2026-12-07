import Foundation
import MeowMusicPlatform

extension MusicSourceResolutionService {
    public func cachedLyrics(songID: String) async throws -> MusicLyricDisplaySnapshot? {
        try check()
        guard let presentationCache else { return nil }
        let scope = try await accounts?.nativeCacheScope() ?? MusicNativeCacheScope(scope: "script-history")
        return await presentationCache.lyrics(songID: songID, authorization: scope.authorization)
    }
    public func lyrics(occurrenceId: String, sourceKey: String) async throws -> MusicLyricsSnapshot {
        let d = try await queue.domainSnapshot()
        try musicRequire(d.queue.currentID == occurrenceId, .targetChanged)
        let original = try song(.init(kind: .queue, id: occurrenceId), d)
        let song = try await sharedSongMetadata(original), (source, infoRow) = try target(song, sourceKey)
        let scope = try await accounts?.nativeCacheScope() ?? MusicNativeCacheScope(scope: "script-history")
        try check()
        let queueState = try await queue.domainSnapshot()
        try musicRequire(queueState.queue.currentID == occurrenceId, .targetChanged)
        if !d.playback.lyricsEnabled { return .init(occurrenceId: occurrenceId, state: .disabled, lines: []) }
        try requirePlatform(source.platform)

        var lines: [MusicLyricLine]
        if ["wy", "tx", "kg", "kw", "mg"].contains(source.platform) {
            let port = publicPlatforms
            let payload = try await requests.perform(label: "lyrics") { try await port.lyrics(platform: source.platform, info: infoRow) }
            lines = try MusicNativeLyricsParser.parse(payload, duration: song.effectiveDuration)
            if lines.isEmpty, ["wy", "kw", "mg"].contains(source.platform) {
                lines = try await scriptLyrics(platform: source.platform, sourceKey: sourceKey, info: infoRow,
                                               duration: song.effectiveDuration)
            }
        } else {
            guard let chosen = await queue.activeAttempt(), chosen.occurrence == occurrenceId, chosen.sourceKey == sourceKey,
                  !chosen.selection.installationId.hasPrefix("official:"), let scripts else { throw MusicServiceError.sourceRequired }
            let selection = chosen.selection
            let live = try await requests.perform(label: "lyrics") { try await scripts.source(installationID: selection.installationId) }
            _ = try validate(live, site: source.platform, action: "lyric")
            guard let executed = chosen.scriptSource else { throw MusicServiceError.sourceUnavailable }
            try sameSource(live, executed)
            let infoBytes = try MusicWireCodec.buildMusicInfoData(infoRow, cleanedLocator: true)
            let request = MusicScriptRequest(source: live, siteID: source.platform,
                sourceKey: sourceKey, quality: selection.quality, musicInfo: infoBytes)
            let execution = try await requests.perform(label: "lyrics") { try await scripts.lyrics(request: request) }
            try executedScript(execution.source, from: live)
            _ = try validate(execution.source, site: source.platform, action: "lyric")
            lines = try MusicNativeLyricsParser.parse(execution.value, duration: song.effectiveDuration)
        }
        if let presentationCache {
            await presentationCache.storeLyrics(lines, sourceKey: sourceKey, songID: song.songID, authorization: scope.authorization)
        }
        let current = try await queue.domainSnapshot()
        try musicRequire(current.queue.currentID == occurrenceId &&
            current.playback.lyricsEnabled, .staleResult)
        return .init(occurrenceId: occurrenceId, state: lines.isEmpty ? .none : .ready, lines: lines)
    }

    private func scriptLyrics(platform: String, sourceKey: String, info: MusicSongSourceRecord, duration: Double) async throws -> [MusicLyricLine] {
        guard let scripts else { return [] }
        let snapshots: [MusicScriptSource]
        do { snapshots = try await requests.perform(label: "lyrics") { try await scripts.sources() } }
        catch MusicServiceError.sourceUnavailable { return [] }
        let infoBytes = try MusicWireCodec.buildMusicInfoData(info, cleanedLocator: true)
        for snapshot in snapshots where snapshot.isCandidate &&
            snapshot.capabilities.contains(where: { $0.siteID == platform && $0.actions.contains("lyric") }) {
            _ = try validate(snapshot, site: platform, action: "lyric")
            let request = MusicScriptRequest(source: snapshot,
                siteID: platform, sourceKey: sourceKey, quality: "", musicInfo: infoBytes)
            let execution: MusicScriptResult<MusicNativeLyrics>
            do { execution = try await requests.perform(label: "lyrics") { try await scripts.lyrics(request: request) } }
            catch MusicServiceError.sourceUnavailable { continue }
            try executedScript(execution.source, from: snapshot)
            let lines = try MusicNativeLyricsParser.parse(execution.value, duration: duration)
            if !lines.isEmpty { return lines }
        }
        return []
    }
}

extension MusicSourceResolutionService {
    public func chorus(attemptID: String, actualDuration: Double) async throws -> MusicChorusPoint? {
        try check()
        guard let current = await queue.activeAttempt(), current.id == attemptID, current.ready, !current.ended,
              let accounts else { return nil }
        let d = try await queue.domainSnapshot(), selection = current.selection
        guard d.queue.currentID == current.occurrence else { return nil }
        let song = try self.song(.init(kind: .queue, id: current.occurrence), d)
        let (source, row) = try target(song, selection.sourceKey)
        guard platformEnabled(source.platform), selection.siteId == source.platform,
              ["wy", "kg"].contains(source.platform) else { return nil }
        let recorded = row.resolvedDuration
        guard recorded.isFinite, recorded > 0, actualDuration.isFinite, actualDuration > 0 else { return nil }
        let cachedOnly = await queue.isCachedPlayback(attemptID: attemptID)
        let point = try await requests.perform(label: "chorus") {
            try await accounts.nativeChorus(nativeID: source.nativeId, selection: selection,
                                            recordingDuration: recorded, actualDuration: actualDuration, cachedOnly: cachedOnly)
        }
        try check()
        let active = await queue.activeAttempt(), state = try await queue.domainSnapshot()
        guard active?.id == attemptID, active?.ready == true, active?.ended == false,
              active?.selection == selection, state.queue.currentID == current.occurrence else { throw MusicServiceError.staleResult }
        return point?.fits(recordingDuration: recorded, actualDuration: actualDuration) == true ? point : nil
    }
}
