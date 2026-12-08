import Foundation
import MeowMusicPlatform
import MeowJSON

extension MusicSourceResolutionService {
    public func exportSourceExclusionsTransferFields() async throws -> [[String: Any]] {
        let playback = try read().playback
        return playback.sourceExclusions.map { row in
            ["songId": row.songID, "provider": row.provider, "platform": row.platform,
             "providerName": row.providerName, "title": row.title, "artist": row.artist,
             "sourceKey": NSNull(), "excludedAtMs": row.excludedAtMs]
        } + playback.recordingExclusions.map { row in
            ["songId": row.songID, "provider": row.provider, "platform": row.platform,
             "providerName": row.providerName, "title": row.title, "artist": row.artist,
             "sourceKey": row.sourceKey, "excludedAtMs": row.excludedAtMs]
        }
    }

    public func importSourceExclusionsTransferFields(_ rawItems: [Any]) async throws {
        var providers: [MusicSourceExclusionRecord] = [], recordings: [MusicRecordingExclusionRecord] = []
        var providerKeys = Set<String>(), recordingKeys = Set<String>()
        for raw in rawItems {
            guard let item = raw as? JSONObject.Fields,
                  let rawSongID = item.string("songId"), !rawSongID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let platform = item.string("platform"), MusicModel.sites.contains(platform) else { continue }
            let songID = rawSongID.trimmingCharacters(in: .whitespacesAndNewlines)
            let rawProvider = item.string("provider")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let sourceKeyRaw = item["sourceKey"]
            let providerName = item.string("providerName") ?? ""
            let title = item.string("title") ?? ""
            let artist = item.string("artist") ?? ""
            let at = item.int64("excludedAtMs") ?? 0
            if sourceKeyRaw == nil || sourceKeyRaw is NSNull {
                guard !rawProvider.isEmpty else { continue }
                let provider = MusicSourceExclusion.providerID(rawProvider, platform: platform)
                let key = "\(songID)\u{0}\(provider)\u{0}\(platform)"
                guard providerKeys.insert(key).inserted else { continue }
                providers.append(.init(id: UUID().uuidString.lowercased(), songID: songID, provider: provider,
                    platform: platform, providerName: providerName, title: title, artist: artist, excludedAtMs: at))
            } else if let rawKey = sourceKeyRaw as? String {
                let sourceKey = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !sourceKey.isEmpty else { continue }
                let provider = rawProvider.isEmpty ? "" : MusicSourceExclusion.providerID(rawProvider, platform: platform)
                let key = "\(songID)\u{0}\(platform)\u{0}\(sourceKey)"
                guard recordingKeys.insert(key).inserted else { continue }
                recordings.append(.init(id: UUID().uuidString.lowercased(), songID: songID, provider: provider,
                    platform: platform, providerName: providerName, title: title, artist: artist,
                    sourceKey: sourceKey, excludedAtMs: at))
            }
        }
        try transaction([.playback]) { state in
            state.playback.sourceExclusions = providers
            state.playback.recordingExclusions = recordings
            state.playback.revision += 1
        }
        await sourceConfigurationChanged()
    }

    public func sourceExclusions() async throws -> [MusicSourceExclusion] {
        let playback = try read().playback
        return playback.sourceExclusions.map {
            MusicSourceExclusion(id: $0.id, songID: $0.songID, title: $0.title,
                  artist: $0.artist, provider: $0.provider, platform: $0.platform)
        } + playback.recordingExclusions.map {
            MusicSourceExclusion(id: $0.id, songID: $0.songID, title: $0.title,
                  artist: $0.artist, provider: $0.provider, platform: $0.platform,
                  scope: .recording(sourceKey: $0.sourceKey))
        }
    }

    public func excludeSource(for reference: MusicReference, provider: String, platform: String) async throws {
        _ = try musicText(provider, maximum: 128)
        try musicRequire(MusicModel.sites.contains(platform))
        let provider = MusicSourceExclusion.providerID(provider, platform: platform)
        let snapshot = try await queue.domainSnapshot()
        let resolved = try song(reference, snapshot)
        let songID = try transaction([.playback]) { d -> String in
            let song = try repositorySong(resolved.songID, d)
            if !d.playback.sourceExclusions.contains(where: {
                $0.songID == song.songID && $0.provider == provider && $0.platform == platform
            }) {
                d.playback.sourceExclusions.append(MusicSourceExclusionRecord(
                    id: UUID().uuidString.lowercased(),
                    songID: song.songID,
                    provider: provider,
                    platform: platform,
                    providerName: "",
                    title: song.title,
                    artist: song.artist,
                    excludedAtMs: Int64((now().timeIntervalSince1970 * 1000).rounded())
                ))
            }
            return song.songID
        }
        await queue.discardExcludedSources(songID: songID, provider: provider, platform: platform)
        if let session = await sourceSessionStore.current()?.session {
            await session.exclusionsChanged(songID: songID, provider: provider, platform: platform, excluded: true)
        }
    }

    public func restoreSourceExclusion(id: String) async throws {
        try musicRequire(!id.isEmpty)
        let row = try transaction([.playback]) { d -> MusicSourceExclusion? in
            let sourceRow = d.playback.sourceExclusions.first { $0.id == id }.map {
                MusicSourceExclusion(id: $0.id, songID: $0.songID, title: $0.title,
                    artist: $0.artist, provider: $0.provider, platform: $0.platform)
            }
            let recordingRow = d.playback.recordingExclusions.first { $0.id == id }.map {
                MusicSourceExclusion(id: $0.id, songID: $0.songID, title: $0.title,
                    artist: $0.artist, provider: $0.provider, platform: $0.platform,
                    scope: .recording(sourceKey: $0.sourceKey))
            }
            d.playback.sourceExclusions.removeAll { $0.id == id }
            d.playback.recordingExclusions.removeAll { $0.id == id }
            return sourceRow ?? recordingRow
        }
        if let row, let session = await sourceSessionStore.current()?.session {
            switch row.scope {
            case .providerPlatform:
                await session.exclusionsChanged(songID: row.songID, provider: row.provider, platform: row.platform, excluded: false)
            case .recording(let sourceKey):
                await session.recordingRestored(songID: row.songID, sourceKey: sourceKey)
            }
        }
    }

    public func checkOfficialSource(_ platform: MusicAccountPlatform) async throws {
        try check(); try requirePlatform(platform.rawValue)
        guard let accounts else { throw MusicServiceError.unsupported }
        try await requests.perform(label: "source-check:" + platform.rawValue) { try await accounts.checkOfficialSource(platform) }
    }

    func excludeRecordingSource(_ song: MusicSongRecord, sourceKey: String) async throws {
        try musicRequire(!song.songID.isEmpty && !sourceKey.isEmpty, .invalidRequest)
        let keyTree = try MusicWireCodec.decodeTree(Data(sourceKey.utf8))
        let platform: String
        if case .array(let items) = keyTree, let first = items.first, case .text(let s) = first {
            platform = s
        } else {
            platform = ""
        }
        try musicRequire(MusicModel.sites.contains(platform), .invalidRequest)
        try transaction([.playback]) { d in
            let currentSong = try repositorySong(song.songID, d)
            let existing = Set(d.playback.recordingExclusions.filter { $0.songID == song.songID }.map(\.sourceKey))
            let hasOtherPlayable = currentSong.sources.contains {
                $0.sourceKey != sourceKey && !existing.contains($0.sourceKey)
            }
            try musicRequire(hasOtherPlayable, .invalidRequest)
            guard !existing.contains(sourceKey) else { return }
            d.playback.recordingExclusions.append(MusicRecordingExclusionRecord(
                id: UUID().uuidString.lowercased(),
                songID: song.songID,
                provider: "",
                platform: platform,
                providerName: "",
                title: currentSong.title,
                artist: currentSong.artist,
                sourceKey: sourceKey,
                excludedAtMs: Int64((now().timeIntervalSince1970 * 1000).rounded())
            ))
        }
        await queue.discardRecordingSources(songID: song.songID, sourceKey: sourceKey)
        await sourceSessionStore.forget(sourceKey: sourceKey, songID: song.songID)
        if let session = await sourceSessionStore.current()?.session {
            await session.recordingExcluded(songID: song.songID, sourceKey: sourceKey)
        }
    }
}
