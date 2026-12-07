import Foundation
import MeowMusicPlatform

extension MusicQueueService {
    func checkSourceSeed(_ seed: MusicSourceInspectionSeed) throws {
        try check(); try seed.lifetime.check()
        let state = try read()
        try musicRequire(state.queue.currentID == seed.ref.id && state.queue.revision == seed.state.revision &&
            state.playback.revision == seed.state.settingsRevision, .staleRevision)
        try musicRequire(try song(seed.ref, state).songID == seed.song.songID, .targetChanged)
    }
    func discardUnarmedSources() {
        for id in preparedSources.filter({ !$0.value.armed }).keys { discardSource(attemptID: id) }
        for id in preparedCacheSources.filter({ !$0.value.armed }).keys { discardSource(attemptID: id) }
    }
    func prepareSource(_ value: MusicNativeResolvedSource, seed: MusicSourceInspectionSeed)
        async throws -> MusicPreparedSource {
        try checkSourceSeed(seed)
        let song = try currentSongMetadata(seed.song)
        try admitSource(song, selection: value.choice.selection)
        try value.audio.playbackAuthorization?.check()
        try musicRequire(value.audio.expiresAt.map { $0 > now() } ?? true, .invalidMediaCandidate)
        let id = UUID().uuidString.lowercased(), audio = value.audio
        let authorization = audio.playbackAuthorization.map { MusicQueueAuthorization(parent: $0) } ?? MusicQueueAuthorization()
        var cache: MusicNativeAudioCacheAttempt?
        do {
            cache = try await prepareAudioCache(audio: audio, song: song, selection: value.choice.selection,
                attemptID: id, playbackAuthorization: authorization, preparing: true)
            try checkSourceSeed(seed)
            let song = try currentSongMetadata(seed.song)
            let candidate = MusicPlaybackCandidate(attemptId: id, occurrenceId: seed.ref.id, resourceId: "music:" + id,
                url: audio.url, headers: audio.headers, title: song.title,
                startPosition: try read().playback.positionSeconds, requestedQuality: value.quality,
                resolvedSelection: value.choice.selection,
                expiresAt: audio.expiresAt.map { $0.timeIntervalSince1970 * 1000 }, delivery: audio.delivery,
                playbackAuthorization: authorization, byteSource: cache?.source)
            _ = try candidate.resource()
            preparedSources[id] = .init(seed: seed, result: value, candidate: candidate, cache: cache)
            observeAudioCacheCapture(cache)
            return .init(candidate: candidate, selection: value.choice.selection)
        } catch {
            authorization.revoke(); cache?.source?.retire()
            if let cache { cache.authorization.revoke() }
            throw error
        }
    }

    public func activateSource(attemptID: String) async throws {
        if let value = preparedCacheSources[attemptID] {
            let d = try read(), song = try song(.init(kind: .queue, id: value.playback.candidate.occurrenceId), d)
            try musicRequire(!recordingSourceExclusions(song).contains(value.playback.selection.sourceKey), .sourceUnavailable)
            try musicRequire(preparedCacheSources[attemptID] != nil, .staleResult)
            try checkPreparedCache(value); preparedCacheSources[attemptID]?.armed = true; return
        }
        guard let value = preparedSources[attemptID] else { throw MusicServiceError.staleResult }
        try musicRequire(!recordingSourceExclusions(value.seed.song).contains(value.result.option.sourceKey), .sourceUnavailable)
        try musicRequire(preparedSources[attemptID] != nil, .staleResult)
        try checkSourceSeed(value.seed)
        let song = try currentSongMetadata(value.seed.song)
        try admitSource(song, selection: value.result.choice.selection)
        try value.candidate.playbackAuthorization?.check()
        try musicRequire(value.result.audio.expiresAt.map { $0 > now() } ?? true, .invalidMediaCandidate)
        preparedSources[attemptID]?.armed = true
    }

    func commitPreparedSource(_ fact: MusicPlaybackFact) async throws {
        if let value = preparedCacheSources[fact.attemptId], value.armed {
            let candidate = value.playback.candidate, selection = value.playback.selection
            try value.cache.authorization.check()
            let d = try activeSourceState(occurrenceID: candidate.occurrenceId,
                                          songID: value.songID, selection: selection)
            try musicRequire(fact.resourceId == candidate.resourceId && fact.occurrenceId == candidate.occurrenceId, .staleResult)
            let song = try repositorySong(value.songID, d)
            let isSeamlessHandoff = attempt?.occurrence == candidate.occurrenceId &&
                attempt?.ended == false && attempt?.ready == true &&
                playbackFeedbackAdmission?.retiringReason == nil
            await replaceFeedbackAttempt(attemptID: fact.attemptId, occurrenceID: candidate.occurrenceId,
                                   song: song, sourceKey: selection.sourceKey, authorization: value.cache.authorization,
                                   preservingListen: isSeamlessHandoff)
            retireAudioCacheAttempt()
            spent.insert(fact.attemptId)
            attempt = .init(id: fact.attemptId, occurrence: candidate.occurrenceId, sourceKey: selection.sourceKey,
                            selection: selection, ready: true, authorization: value.cache.authorization)
            audioCacheAttempt = value.cache; preparedCacheSources[fact.attemptId] = nil
            return
        }
        guard let value = preparedSources[fact.attemptId], value.armed else { return }
        try check()
        let selection = value.result.choice.selection
        let d = try activeSourceState(occurrenceID: value.seed.ref.id,
                                      songID: value.seed.song.songID, selection: selection)
        let song = try repositorySong(value.seed.song.songID, d)
        try musicRequire(fact.occurrenceId == value.seed.ref.id && fact.resourceId == value.candidate.resourceId, .staleResult)
        try value.candidate.playbackAuthorization?.check()
        let isSeamlessHandoff = attempt?.occurrence == value.seed.ref.id &&
            attempt?.ended == false && attempt?.ready == true &&
            playbackFeedbackAdmission?.retiringReason == nil
        await replaceFeedbackAttempt(attemptID: fact.attemptId, occurrenceID: value.seed.ref.id,
                               song: song, sourceKey: value.result.option.sourceKey,
                               authorization: value.candidate.playbackAuthorization,
                               preservingListen: isSeamlessHandoff)
        retireAudioCacheAttempt()
        spent.insert(fact.attemptId)
        attempt = .init(id: fact.attemptId, occurrence: value.seed.ref.id, sourceKey: value.result.option.sourceKey,
            selection: selection, authorization: value.candidate.playbackAuthorization)
        preparedSources[fact.attemptId] = nil
        if selection.installationId.hasPrefix("official:"), platformEnabled(selection.siteId),
           Self.officialEnabled(selection.siteId, d.playback) {
            try pinPlaybackRecovery(candidate: value.candidate, song: song, state: d)
        }
        attempt?.ready = true
        audioCacheAttempt = value.cache
    }

    private func activeSourceState(occurrenceID: String, songID: String,
                                   selection: MusicPlaybackSelection) throws -> MusicDomainState {
        let d = try read()
        try musicRequire(d.queue.currentID == occurrenceID, .targetChanged)
        let song = try song(.init(kind: .queue, id: occurrenceID), d)
        try musicRequire(song.songID == songID, .targetChanged)
        let (source, _) = try target(song, selection.sourceKey)
        try musicRequire(source.platform == selection.siteId, .targetChanged)
        try admitSource(song, selection: selection)
        return d
    }

    public func discardSource(attemptID: String) {
        if let value = preparedSources.removeValue(forKey: attemptID) {
            value.candidate.playbackAuthorization?.revoke()
            value.cache?.source?.retire()
            if let cache = value.cache, cache.captureCompleted {
                cache.authorization.revoke()
            }
        }
        if let value = preparedCacheSources.removeValue(forKey: attemptID) {
            value.cache.readLease?.release()
            value.cache.authorization.revoke()
        }
    }

    func clearPreparedSources() {
        for value in preparedSources.values {
            value.candidate.playbackAuthorization?.revoke()
            value.cache?.source?.retire()
            if let cache = value.cache, cache.captureCompleted {
                cache.authorization.revoke()
            }
        }
        preparedSources = [:]
        for value in preparedCacheSources.values {
            value.cache.readLease?.release()
            value.cache.authorization.revoke()
        }
        preparedCacheSources = [:]
    }

    private func checkPreparedCache(_ value: MusicNativePreparedCacheSource) throws {
        let d = try read(), candidate = value.playback.candidate
        try musicRequire(d.queue.currentID == candidate.occurrenceId &&
            d.queue.revision == value.queueRevision && d.playback.revision == value.settingsRevision, .staleRevision)
        try value.cache.authorization.check()
        let song = try song(.init(kind: .queue, id: candidate.occurrenceId), d)
        try admitSource(song, selection: value.playback.selection)
    }

}
