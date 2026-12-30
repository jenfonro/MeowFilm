import Foundation
import MeowMusicPlatform
import MeowDebug

public struct MusicPlaybackFact: Sendable {
    public enum Kind: Sendable, Equatable { case ready, playing, progress, paused, stopped, ended, failed, seek }
    public let attemptId: String
    public let occurrenceId: String
    public let resourceId: String
    public let kind: Kind
    public let position: Double
    public let duration: Double?
    public init(attemptId: String, occurrenceId: String, resourceId: String, kind: Kind,
                position: Double, duration: Double? = nil) {
        self.attemptId = attemptId
        self.occurrenceId = occurrenceId
        self.resourceId = resourceId
        self.kind = kind
        self.position = position
        self.duration = duration
    }
}

public actor MusicPlaybackSessionService {
    private func coldResumePosition(_ seconds: Double, occurrenceMatches: Bool, duration: Double?) -> Double {
        guard occurrenceMatches else { return 0 }
        guard let duration, duration.isFinite, duration > 0 else { return seconds }
        return duration <= 1 || seconds >= duration - 1 ? 0 : seconds
    }
    public struct RestoredPlaybackInfo: Sendable, Equatable {
        public let occurrenceID: String
        public let songID: String
        public let selection: MusicPlaybackSelection
        public let delivery: MusicAudioDelivery
        public let position: Double
        public init(occurrenceID: String, songID: String, selection: MusicPlaybackSelection, delivery: MusicAudioDelivery, position: Double) {
            self.occurrenceID = occurrenceID; self.songID = songID; self.selection = selection
            self.delivery = delivery; self.position = position
        }
    }
    public struct Attempt: Sendable {
        public let id: String
        public let occurrenceID: String
        public let songID: String
        public let selection: MusicPlaybackSelection
        public let candidate: MusicPlaybackCandidate
        public var started = false
        public var ended = false
        public var terminal = false
        public var position: Double = 0
    }
    private struct Prepared: Sendable {
        let source: MusicPlaybackCandidate
        var song: MusicSong
        let queueRevision: Int
        let settings: MusicPlaybackPreferences
        let authorization: MusicQueueAuthorization
        let captureAuthorization: MusicQueueAuthorization?
        let sink: NativeMusicAudioCacheSink?
        let file: MusicAudioFileCacheEntry?
        let identity: MusicAudioFileCacheIdentity?
        var armed = false
        var captureCompleted = false
    }
    private let songs: MusicSongService
    private let preferences: MusicPreferencesService
    private let exclusions: MusicExclusionService
    private let queue: MusicQueueService
    private let history: MusicHistoryService
    private let officialAudio: MusicOfficialAudioClient
    private let accountSessions: MusicAccountSessionService
    private let platformCatalog: MusicPlatformCatalog
    private let chorusCache: MusicChorusCache
    private let audioFileCache: NativeMusicAudioFileCache?
    private let presentationCache: MusicNativePresentationCache
    private let recommendations: MusicRecommendationService
    private var prepared: [String: Prepared] = [:]
    private var active: Prepared?
    private var attempt: Attempt?
    private var retiredAttempts: [String: Attempt] = [:]
    private var captures: [UUID: Task<Void, Never>] = [:]
    private var closed = false

    public init(songs: MusicSongService, preferences: MusicPreferencesService, exclusions: MusicExclusionService, queue: MusicQueueService,
                history: MusicHistoryService, officialAudio: MusicOfficialAudioClient,
                accountSessions: MusicAccountSessionService, platformCatalog: MusicPlatformCatalog,
                chorusCache: MusicChorusCache, audioFileCache: NativeMusicAudioFileCache?,
                presentationCache: MusicNativePresentationCache, recommendations: MusicRecommendationService) {
        self.songs = songs
        self.preferences = preferences
        self.exclusions = exclusions
        self.queue = queue
        self.history = history
        self.officialAudio = officialAudio
        self.accountSessions = accountSessions
        self.platformCatalog = platformCatalog
        self.chorusCache = chorusCache
        self.audioFileCache = audioFileCache
        self.presentationCache = presentationCache
        self.recommendations = recommendations
    }
    private func observeCapture(_ sink: NativeMusicAudioCacheSink?, attemptID: String, authorization: MusicQueueAuthorization) {
        guard let sink else { return }
        let id = UUID()
        captures[id] = Task {
            _ = await sink.result()
            self.finishCapture(id: id, attemptID: attemptID, sink: sink, authorization: authorization)
        }
    }
    private func finishCapture(id: UUID, attemptID: String, sink: NativeMusicAudioCacheSink,
                               authorization: MusicQueueAuthorization) {
        captures.removeValue(forKey: id)
        if active?.source.attemptId == attemptID {
            active?.captureCompleted = true
        } else if prepared[attemptID] != nil {
            prepared[attemptID]?.captureCompleted = true
        } else if !sink.hasReboundReader {
            authorization.revoke()
        }
    }
    private func admit(_ song: MusicSong, selection: MusicPlaybackSelection) throws {
        guard try !exclusions.recordingExclusionsSync(for: song).contains(selection.sourceKey),
              try !exclusions.isSourceExcludedSync(songID: song.songID, provider: selection.installationId, platform: selection.siteId) else {
            throw MusicServiceError.sourceUnavailable
        }
        if selection.installationId.hasPrefix("official:") {
            guard let platform = MusicAccountPlatform(rawValue: selection.siteId),
                  try preferences.playbackPreferencesSync().officialSources.contains(platform) else { throw MusicServiceError.sourceUnavailable }
        }
    }
    public func activeAttempt(_ attemptID: String? = nil) -> Attempt? {
        guard let attemptID else { return attempt }
        return attempt?.id == attemptID ? attempt : retiredAttempts[attemptID]
    }
    public func finishFeedback(attemptID: String) { retiredAttempts[attemptID] = nil }
    public func restoredPlaybackInfo(occurrenceID: String) async throws -> RestoredPlaybackInfo? {
        guard !closed else { throw MusicServiceError.closed }
        let state = try await queue.state()
        guard state.currentID == occurrenceID, let entry = state.entries.first(where: { $0.id == occurrenceID }) else { return nil }
        let song = try songs.readSongSync(entry.songID)
        let settings = try preferences.playbackPreferencesSync()
        let excludedRecordings = try exclusions.recordingExclusionsSync(for: song)
        let durable = try preferences.durablePositionSync()
        let position = durable.occurrenceID == occurrenceID ? durable.seconds : 0
        var scopes = ["script-history"]
        var accounts: [MusicAccountPlatform: MusicAccountSnapshot] = [:]
        for source in song.sources {
            guard let platform = MusicAccountPlatform(rawValue: source.platform), settings.officialSources.contains(platform), accounts[platform] == nil else { continue }
            let account = try await accountSessions.acquireSession(platform: platform, authenticated: false)
            accounts[platform] = account
            scopes.append(account.scope ?? "guest:" + platform.rawValue)
        }
        @Sendable func isSourceAllowed(exclusions: MusicExclusionService, songID: String, provider: String, platform: String) -> Bool {
            do { return try !exclusions.isSourceExcludedSync(songID: songID, provider: provider, platform: platform) }
            catch { return false }
        }
        let accepts: @Sendable (MusicAudioFileCacheIdentity) -> Bool = { [exclusions, song, excludedRecordings, settings] id in
            song.sources.contains { $0.sourceKey == id.sourceKey && $0.platform == id.platform } &&
                !excludedRecordings.contains(id.sourceKey) &&
                isSourceAllowed(exclusions: exclusions, songID: song.songID, provider: id.provider, platform: id.platform) &&
                (!id.provider.hasPrefix("official:") || MusicAccountPlatform(rawValue: id.platform).map { settings.officialSources.contains($0) } == true)
        }
        if let cached = try await audioFileCache?.latestMetadata(songID: song.songID, scopes: scopes, accepts: accepts) {
            let id = cached.identity
            let selection: MusicPlaybackSelection
            if id.provider.hasPrefix("official:"), let platform = MusicAccountPlatform(rawValue: id.platform), let account = accounts[platform] {
                selection = .init(installationId: "official:" + (account.scope ?? platform.rawValue), generation: account.generation,
                    siteId: id.platform, sourceKey: id.sourceKey, quality: id.requestedQuality)
            } else {
                selection = .init(installationId: id.provider, generation: 0, siteId: id.platform, sourceKey: id.sourceKey, quality: id.requestedQuality)
            }
            return RestoredPlaybackInfo(occurrenceID: occurrenceID, songID: song.songID, selection: selection, delivery: cached.delivery, position: position)
        }
        for source in song.sources {
            guard let platform = MusicAccountPlatform(rawValue: source.platform), settings.officialSources.contains(platform), !excludedRecordings.contains(source.sourceKey) else { continue }
            if let measured = try await officialAudio.latestMeasured(for: source),
               try !exclusions.isSourceExcludedSync(songID: song.songID, provider: measured.selection.installationId, platform: measured.selection.siteId) {
                return RestoredPlaybackInfo(occurrenceID: occurrenceID, songID: song.songID, selection: measured.selection, delivery: measured.delivery, position: position)
            }
        }
        return nil
    }
    private func current(_ occurrenceID: String) async throws -> (MusicQueueState, MusicSong) {
        guard !closed else { throw MusicServiceError.closed }
        let state = try await queue.state()
        guard state.currentID == occurrenceID, let entry = state.entries.first(where: { $0.id == occurrenceID }) else { throw MusicServiceError.targetChanged }
        return (state, try songs.readSongSync(entry.songID))
    }
    public func prepareSource(occurrenceID: String, selection: MusicPlaybackSelection,
                              audio: MusicAudioDeliveryResult) async throws -> MusicPlaybackCandidate {
        let (state, song) = try await current(occurrenceID)
        let settings = try preferences.playbackPreferencesSync()
        guard let source = song.sources.first(where: { $0.sourceKey == selection.sourceKey && $0.platform == selection.siteId }) else { throw MusicServiceError.sourceUnavailable }
        try admit(song, selection: selection)
        guard audio.expiresAt.map({ $0 > Date() }) ?? true else { throw MusicServiceError.invalidMediaCandidate }
        try audio.playbackAuthorization?.check()
        let authorization = audio.playbackAuthorization.map(MusicQueueAuthorization.init(parent:)) ?? MusicQueueAuthorization()
        let id = UUID().uuidString.lowercased()
        let official = selection.installationId.hasPrefix("official:")
        let scope: String
        if official, let platform = MusicAccountPlatform(rawValue: selection.siteId) {
            let account = try await accountSessions.acquireSession(platform: platform, authenticated: false)
            scope = account.scope ?? "guest:" + selection.siteId
        } else { scope = "script-history" }
        let identity = MusicAudioFileCacheIdentity(scope: scope, songID: song.songID, sourceKey: source.sourceKey,
            platform: source.platform, nativeID: source.nativeID, requestedQuality: selection.quality, provider: selection.installationId)
        let captureAuthorization = MusicQueueAuthorization()
        var sink: NativeMusicAudioCacheSink?
        do {
            if let audioFileCache, audioFileCache.isDatabaseAvailable, !["m3u", "m3u8"].contains(audio.url.pathExtension.lowercased()) {
                sink = try await audioFileCache.preparePlayback(.init(identity: identity, audio: audio,
                    expectedDuration: song.baselineDuration ?? song.durationSeconds, authorization: captureAuthorization,
                    playbackAuthorization: authorization))
            }
            let latest = try await current(occurrenceID).0
            guard latest.revision == state.revision, try preferences.playbackPreferencesSync().sourcePolicyMatches(settings) else { throw MusicServiceError.staleRevision }
            try authorization.check()
            let position = try preferences.durablePositionSync()
            let candidate = MusicPlaybackCandidate(attemptId: id, occurrenceId: occurrenceID, resourceId: "music:" + id,
                url: audio.url, headers: audio.headers, title: song.title,
                startPosition: coldResumePosition(position.seconds, occurrenceMatches: position.occurrenceID == occurrenceID,
                    duration: song.baselineDuration ?? song.durationSeconds), requestedQuality: selection.quality,
                resolvedSelection: selection, expiresAt: audio.expiresAt.map { $0.timeIntervalSince1970 * 1000 },
                delivery: audio.delivery, playbackAuthorization: authorization, byteSource: sink)
            let value = candidate
            prepared[id] = .init(source: value, song: song, queueRevision: state.revision, settings: settings,
                authorization: authorization, captureAuthorization: captureAuthorization, sink: sink, file: nil, identity: identity)
            observeCapture(sink, attemptID: id, authorization: captureAuthorization)
            return value
        } catch {
            sink?.retire()
            captureAuthorization.revoke()
            authorization.revoke()
            throw error
        }
    }
    public func prepareCachedSource(occurrenceID: String, quality: String,
                                    selection: MusicPlaybackSelection? = nil) async throws -> MusicPlaybackCandidate? {
        guard let audioFileCache else { return nil }
        let (state, song) = try await current(occurrenceID)
        let settings = try preferences.playbackPreferencesSync()
        let excluded = try exclusions.recordingExclusionsSync(for: song)
        let providerExclusions = try exclusions.sourceExclusionsSync().filter { $0.songID == song.songID && $0.sourceKey == nil }
        var scopes = ["script-history"]
        for platform in settings.officialSources {
            let account = try await accountSessions.acquireSession(platform: platform, authenticated: false)
            scopes.append(account.scope ?? "guest:" + platform.rawValue)
        }
        for scope in scopes {
            let authorization = MusicQueueAuthorization()
            let accepts: @Sendable (MusicAudioFileCacheIdentity, String?) -> Bool = { identity, measuredQuality in
                (identity.requestedQuality == quality || measuredQuality.map(MusicQualityPolicy.canonical) == quality) && !excluded.contains(identity.sourceKey) &&
                    song.sources.contains { $0.sourceKey == identity.sourceKey && $0.platform == identity.platform } &&
                    !providerExclusions.contains { $0.platform == identity.platform && $0.provider == MusicSourceExclusion.providerID(identity.provider, platform: identity.platform) } &&
                    (selection == nil || selection!.sourceKey == identity.sourceKey && selection!.installationId == identity.provider)
            }
            // An in-flight capture of this exact identity keeps feeding the new
            // playback directly, with no second search or download.
            if let pending = try await audioFileCache.pendingPlayback(scope: scope, songID: song.songID,
                authorization: authorization, accepts: accepts) {
                do {
                    let latest = try await current(occurrenceID).0
                    guard latest.revision == state.revision, try preferences.playbackPreferencesSync().sourcePolicyMatches(settings) else { throw MusicServiceError.staleRevision }
                    let id = UUID().uuidString.lowercased()
                    let position = try preferences.durablePositionSync()
                    let candidate = MusicPlaybackCandidate(attemptId: id, occurrenceId: occurrenceID, resourceId: "music:" + id,
                        url: pending.url, headers: pending.headers, title: song.title,
                        startPosition: coldResumePosition(position.seconds, occurrenceMatches: position.occurrenceID == occurrenceID,
                            duration: pending.delivery?.duration ?? song.baselineDuration ?? song.durationSeconds),
                        requestedQuality: quality, resolvedSelection: pending.identity.selection,
                        expiresAt: pending.expiresAt.map { $0.timeIntervalSince1970 * 1000 },
                        delivery: pending.delivery, playbackAuthorization: pending.playbackAuthorization,
                        byteSource: pending.reader)
                    let value = candidate
                    prepared[id] = .init(source: value, song: song, queueRevision: state.revision, settings: settings,
                        authorization: authorization, captureAuthorization: nil, sink: nil,
                        file: nil, identity: pending.identity)
                    return value
                } catch {
                    authorization.revoke()
                    throw error
                }
            }
            let hit = try await audioFileCache.lookup(scope: scope, songID: song.songID, authorization: authorization, accepts: accepts)
            guard let hit else { continue }
            do {
                let latest = try await current(occurrenceID).0
                guard latest.revision == state.revision, try preferences.playbackPreferencesSync().sourcePolicyMatches(settings) else { throw MusicServiceError.staleRevision }
                let id = UUID().uuidString.lowercased()
                let position = try preferences.durablePositionSync()
                let candidate = MusicPlaybackCandidate(attemptId: id, occurrenceId: occurrenceID, resourceId: "music:" + id,
                    url: hit.fileURL, title: song.title,
                    startPosition: coldResumePosition(position.seconds, occurrenceMatches: position.occurrenceID == occurrenceID,
                        duration: hit.duration),
                    requestedQuality: quality, resolvedSelection: hit.identity.selection,
                    expiresAt: hit.expiresAt.timeIntervalSince1970 * 1000, fileAuthorization: authorization,
                    delivery: .init(quality: hit.measuredQuality, evidence: .decodedFile, duration: hit.duration))
                let value = candidate
                prepared[id] = .init(source: value, song: song, queueRevision: state.revision, settings: settings,
                    authorization: authorization, captureAuthorization: nil, sink: nil, file: hit, identity: hit.identity)
                return value
            } catch {
                hit.readLease?.release()
                authorization.revoke()
                throw error
            }
        }
        return nil
    }
    public func activateSource(attemptID: String) async throws {
        guard let value = prepared[attemptID] else { throw MusicServiceError.staleResult }
        let state = try await current(value.source.occurrenceId).0
        guard state.revision == value.queueRevision, try preferences.playbackPreferencesSync().sourcePolicyMatches(value.settings) else { throw MusicServiceError.staleRevision }
        try value.authorization.check()
        try admit(value.song, selection: value.source.resolvedSelection)
        prepared[attemptID]?.armed = true
    }
    func discardUnarmedSources() {
        for (id, value) in prepared where !value.armed { discardSource(attemptID: id) }
    }
    public func discardSource(attemptID: String) {
        guard let value = prepared.removeValue(forKey: attemptID) else { return }
        release(value)
    }
    private func release(_ value: Prepared) {
        value.sink?.retire()
        value.file?.readLease?.release()
        value.authorization.revoke()
        if value.sink == nil || value.captureCompleted {
            // A capture rebound to a newer playback reader outlives this attempt.
            if value.sink?.hasReboundReader != true { value.captureAuthorization?.revoke() }
        }
    }
    public func record(_ fact: MusicPlaybackFact) async throws -> Bool {
        guard !closed else { throw MusicServiceError.closed }
        if let value = prepared[fact.attemptId], value.armed {
            guard fact.occurrenceId == value.source.occurrenceId,
                  fact.resourceId == value.source.resourceId else { throw MusicServiceError.staleResult }
            try value.authorization.check()
            if let old = attempt {
                retiredAttempts[old.id] = old
                if !old.ended { try preferences.saveDurablePositionSync(occurrenceID: old.occurrenceID, seconds: old.position) }
            }
            if let active { release(active) }
            active = value
            prepared.removeValue(forKey: fact.attemptId)
            attempt = .init(id: fact.attemptId, occurrenceID: fact.occurrenceId, songID: value.song.songID,
                selection: value.source.resolvedSelection, candidate: value.source)
        }
        guard var attempt = (self.attempt?.id == fact.attemptId ? self.attempt : retiredAttempts[fact.attemptId]),
              attempt.occurrenceID == fact.occurrenceId,
              fact.resourceId == "music:" + attempt.id else { throw MusicServiceError.staleResult }
        if self.attempt?.id != fact.attemptId {
            guard fact.kind == .ended || fact.kind == .stopped else { return false }
            let state = try await queue.state()
            if fact.kind == .ended, state.currentID == fact.occurrenceId, self.attempt?.occurrenceID != fact.occurrenceId {
                try preferences.saveDurablePositionSync(occurrenceID: fact.occurrenceId, seconds: 0)
            }
            attempt.position = 0
            attempt.ended = true
            attempt.terminal = fact.kind == .stopped
            retiredAttempts[fact.attemptId] = attempt
            if fact.kind == .ended { try await recommendations.record(fact) }
            return true
        }
        guard let active else { throw MusicServiceError.staleResult }
        try active.authorization.check()
        let state = try await queue.state()
        let lateTerminal = (fact.kind == .ended || fact.kind == .stopped) && state.currentID != fact.occurrenceId
        guard state.currentID == fact.occurrenceId || lateTerminal else { throw MusicServiceError.targetChanged }
        guard !attempt.terminal else { return false }
        if fact.kind == .playing { _ = try await queue.clearFailed(fact.occurrenceId) }
        attempt.position = fact.kind == .ended ? 0 : fact.position
        self.attempt = attempt
        if fact.kind == .playing, !attempt.started {
            attempt.started = true
            let state = try await queue.state()
            guard let entry = state.entries.first(where: { $0.id == fact.occurrenceId }) else { throw MusicServiceError.targetChanged }
            self.attempt = attempt
            try await history.recordPlayedSong(songID: attempt.songID, context: entry.context)
            guard self.attempt?.id == attempt.id else { throw MusicServiceError.targetChanged }
            try await presentationCache.played(songID: attempt.songID, confirmedAt: Date())
            active.sink?.confirmPlayback(at: Date())
            if let file = active.file, let cache = audioFileCache {
                try await cache.touch(file.identity, version: file.version, confirmedAt: Date(), authorization: active.authorization)
            }
        }
        if [.ready, .playing].contains(fact.kind),
           let measured = fact.duration, measured.isFinite, measured > 0,
           active.song.durationSeconds <= 0 {
            do {
                _ = try await songs.recordMeasuredDuration(songID: attempt.songID, durationSeconds: measured)
                if self.active?.source.attemptId == attempt.id { self.active?.song.durationSeconds = measured }
            } catch { DebugRuntime.logError(.musicPlayback, sub: "session", event: "recordDuration.failed", error: error) }
        }
        guard self.attempt?.id == attempt.id else { throw MusicServiceError.targetChanged }
        // No database operation is reachable from the progress-only path.
        if [.paused, .stopped, .ended, .seek].contains(fact.kind), state.currentID == fact.occurrenceId {
            try preferences.saveDurablePositionSync(occurrenceID: attempt.occurrenceID, seconds: attempt.position)
        }
        if fact.kind == .failed {
            let state = try await queue.state()
            _ = try await queue.markFailed(fact.occurrenceId, expectedRevision: state.revision)
        }
        if [.ended, .stopped, .failed].contains(fact.kind) { attempt.ended = true }
        if [.stopped, .failed].contains(fact.kind) { attempt.terminal = true }
        if fact.kind == .playing { attempt.ended = false }
        self.attempt = attempt
        if fact.kind == .stopped, let currentActive = self.active { self.active = nil; release(currentActive) }
        if fact.kind == .playing || fact.kind == .ended || fact.kind == .failed { try await recommendations.record(fact) }
        return true
    }
    public func recordSourceFailure(occurrenceID: String) async throws {
        guard !closed else { return }
        try await recommendations.recordPlaybackFailure(occurrenceID: occurrenceID)
    }
    public func recoverPlayback(attemptID: String, position: Double) async throws -> MusicPlaybackCandidate {
        guard let current = attempt, current.id == attemptID, let active,
              current.selection.installationId.hasPrefix("official:"),
              let source = active.song.sources.first(where: { $0.sourceKey == current.selection.sourceKey }) else { throw MusicServiceError.sourceUnavailable }
        let audio = try await officialAudio.resolve(source, selection: current.selection, rejecting: current.candidate.url)
        guard attempt?.id == attemptID else { throw MusicServiceError.staleResult }
        try preferences.saveDurablePositionSync(occurrenceID: current.occurrenceID, seconds: position)
        return try await prepareSource(occurrenceID: current.occurrenceID, selection: current.selection, audio: audio)
    }
    public func cancel(attemptID: String? = nil) throws {
        if let attemptID { discardSource(attemptID: attemptID) }
        else { for id in Array(prepared.keys) { discardSource(attemptID: id) } }
        if attemptID == nil || attempt?.id == attemptID {
            if let attempt { try preferences.saveDurablePositionSync(occurrenceID: attempt.occurrenceID, seconds: attempt.position) }
            if let active { release(active) }
            active = nil
            attempt = nil
        }
    }
    public func chorus(attemptID: String, actualDuration: Double) async throws -> MusicChorusPoint? {
        guard let current = attempt, current.id == attemptID, !current.ended, let active,
              let source = active.song.sources.first(where: { $0.sourceKey == current.selection.sourceKey }),
              let platform = MusicAccountPlatform(rawValue: source.platform), platform != .qq else { return nil }
        let duration = active.song.baselineDuration ?? active.song.durationSeconds
        let account = try await accountSessions.acquireSession(platform: platform, authenticated: false)
        let key = MusicChorusCache.Key(scope: account.scope ?? "guest:" + source.platform, platform: source.platform,
            nativeID: source.nativeID, duration: duration)
        if let value = try await chorusCache.value(key, actualDuration: actualDuration) { return value }
        if current.candidate.isCachedAudio { return nil }
        let catalog = platformCatalog
        let value = try await accountSessions.perform(account: account) { try await catalog.chorus(platform: platform, nativeID: source.nativeID) }
        guard attempt?.id == attemptID else { throw MusicServiceError.staleResult }
        guard let value, value.fits(recordingDuration: duration, actualDuration: actualDuration) else { return nil }
        try await chorusCache.put(value, key: key)
        return value
    }
    public func metadataCandidates(occurrenceID: String) async throws -> [MusicMetadataCandidate] {
        let (_, song) = try await current(occurrenceID)
        let policy = try preferences.metadataPreferencesSync()
        let rows = policy.platforms.filter(policy.enabledPlatforms.contains).flatMap { platform in
            song.sources.filter { $0.platform == platform.rawValue }.sorted { $0.sourceKey < $1.sourceKey }.map {
                MusicMetadataCandidate(source: $0, artwork: MusicArtworkURL.normalized($0.text("img")))
            }
        }
        return rows
    }
    public func revoke(platform: MusicAccountPlatform) async throws {
        let provider = "official:"
        for (id, value) in prepared where !value.armed && value.source.resolvedSelection.siteId == platform.rawValue && value.source.resolvedSelection.installationId.hasPrefix(provider) {
            discardSource(attemptID: id)
        }
        try await officialAudio.revoke(platform: platform)
    }
    public func revoke(scriptInstallationID id: String) throws {
        for (attemptID, value) in prepared where !value.armed && value.source.resolvedSelection.installationId == id && value.file == nil {
            discardSource(attemptID: attemptID)
        }
    }
    public func recordMeasuredDelivery(attemptID: String, delivery: MusicAudioDelivery) async {
        let match = (active?.source.attemptId == attemptID ? active : nil) ?? prepared[attemptID]
        guard let match, match.source.resolvedSelection.installationId.hasPrefix("official:"),
              let source = match.song.sources.first(where: { $0.sourceKey == match.source.resolvedSelection.sourceKey }),
              let platform = MusicAccountPlatform(rawValue: source.platform) else { return }
        await officialAudio.updateMeasuredDelivery(platform: platform, nativeID: source.nativeID,
            quality: match.source.resolvedSelection.quality, delivery: delivery)
    }
    public func close() async throws {
        try cancel()
        closed = true
        retiredAttempts.removeAll()
        await audioFileCache?.cancelPending()
        for task in Array(captures.values) { await task.value }
    }
}
