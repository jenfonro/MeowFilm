import Foundation
import MeowDebug
import MeowMusicPlatform

struct MusicSourceProbe: Sendable {
    let option: MusicPlaybackOption
    let source: MusicSongSource
    let script: MusicScriptDeclaration?
}
struct MusicSourceResult: Sendable {
    let option: MusicPlaybackOption
    let selection: MusicPlaybackSelection
    let audio: MusicAudioDeliveryResult
    let savedAt: Date
    var display: MusicResolvedSource {
        .init(id: option.id + ":" + selection.quality, selection: selection, title: option.title, delivery: audio.delivery)
    }
}
public struct MusicResolvedSource: Sendable, Identifiable {
    public let id: String
    public let selection: MusicPlaybackSelection
    public let title: String
    public let delivery: MusicAudioDelivery?
    public init(id: String, selection: MusicPlaybackSelection, title: String, delivery: MusicAudioDelivery?) {
        self.id = id
        self.selection = selection
        self.title = title
        self.delivery = delivery
    }
}
public struct MusicResolvedSourcesSnapshot: Sendable {
    public let song: MusicSong
    public let sources: [MusicResolvedSource]
    public let hasMore: Bool
    public let isLoading: Bool
}

public actor MusicSourceResolver {
    let songs: MusicSongService
    let preferences: MusicPreferencesService
    let exclusions: MusicExclusionService
    let matcher: MusicSongMatcher
    let queue: MusicQueueService
    let playbackSession: MusicPlaybackSessionService
    let officialAudio: MusicOfficialAudioClient
    let scripts: NativeMusicScriptService
    private var history: [String: [MusicSourceResult]] = [:]
    private var historyOrder: [String] = []
    private var current: MusicSourceSession?
    private var sessions: [UUID: MusicSourceSession] = [:]
    private var closed = false

    public init(songs: MusicSongService, preferences: MusicPreferencesService, exclusions: MusicExclusionService,
                matcher: MusicSongMatcher, queue: MusicQueueService, playbackSession: MusicPlaybackSessionService,
                officialAudio: MusicOfficialAudioClient, scripts: NativeMusicScriptService) {
        self.songs = songs
        self.preferences = preferences
        self.exclusions = exclusions
        self.matcher = matcher
        self.queue = queue
        self.playbackSession = playbackSession
        self.officialAudio = officialAudio
        self.scripts = scripts
    }
    public func sourceSession(occurrenceID: String) async throws -> MusicSourceSession {
        guard !closed else { throw MusicServiceError.closed }
        let state = try await queue.state()
        guard state.currentID == occurrenceID,
              let entry = state.entries.first(where: { $0.id == occurrenceID }) else { throw MusicServiceError.targetChanged }
        let settings = try preferences.playbackPreferencesSync()
        if let current, await current.matches(occurrenceID: occurrenceID, settings: settings) { return current }
        await current?.close()
        let session = MusicSourceSession(owner: self, song: try songs.readSongSync(entry.songID),
            target: .playback(occurrenceID: occurrenceID), settings: settings)
        current = session
        sessions[session.id] = session
        return session
    }
    public func inspectSources(for song: MusicSong) async throws -> MusicSourceSession {
        guard !closed else { throw MusicServiceError.closed }
        let settings = try preferences.playbackPreferencesSync()
        let access = try await inspectionAccounts()
        guard !closed else { throw MusicServiceError.closed }
        let session = MusicSourceSession(owner: self, song: song,
            target: .inspection(accounts: access), settings: settings)
        sessions[session.id] = session
        return session
    }

    private func inspectionAccounts() async throws -> [MusicAccountPlatform: MusicAccountSnapshot] {
        var result: [MusicAccountPlatform: MusicAccountSnapshot] = [:]
        for platform in MusicAccountPlatform.allCases {
            result[platform] = try await officialAudio.accountSessions.snapshot(platform: platform)
        }
        return result
    }

    func check(target: MusicSourceSession.Target, songID: String, settings: MusicPlaybackPreferences) async throws {
        guard !closed else { throw MusicServiceError.closed }
        guard try preferences.playbackPreferencesSync().sourcePolicyMatches(settings) else {
            throw MusicServiceError.targetChanged
        }
        switch target {
        case .playback(let occurrenceID):
            let state = try await queue.state()
            guard state.currentID == occurrenceID,
                  state.entries.first(where: { $0.id == occurrenceID })?.songID == songID else {
                throw MusicServiceError.targetChanged
            }
        case .inspection(let access):
            guard try await inspectionAccounts() == access else { throw MusicServiceError.staleAccess }
        }
    }
    func probes(_ song: MusicSong, settings: MusicPlaybackPreferences) async throws -> (options: [MusicSourceProbe], noCopyrightPlatforms: Set<String>) {
        let excluded = try exclusions.recordingExclusionsSync(for: song)
        let declarations: [MusicScriptDeclaration]
        do { declarations = try await scripts.sources() }
        catch {
            guard MusicSourceFailureClassifier.mayTryAnother(MusicServiceError.sanitized(error)) else { throw error }
            DebugRuntime.logError(.musicPlayback, sub: "source", event: "scriptOptions.failed", error: error)
            declarations = []
        }
        let eligibleSources = song.sources.filter { !excluded.contains($0.sourceKey) }
        let officialTargets: [(index: Int, source: MusicSongSource)] = eligibleSources.enumerated().compactMap { index, source in
            guard let platform = MusicAccountPlatform(rawValue: source.platform),
                  settings.officialSources.contains(platform) else { return nil }
            return (index, source)
        }
        var officialResults: [Int: Result<[MusicPlaybackOption], Error>] = [:]
        if !officialTargets.isEmpty {
            let officialAudio = self.officialAudio
            try await withThrowingTaskGroup(of: (Int, Result<[MusicPlaybackOption], Error>).self) { group in
                for target in officialTargets {
                    let index = target.index
                    let source = target.source
                    group.addTask {
                        do {
                            return (index, .success(try await officialAudio.options(source)))
                        } catch {
                            if error is CancellationError { throw error }
                            let failure = MusicServiceError.sanitized(error)
                            if failure == .cancelled || (!failure.isAuthenticationFailure && !MusicSourceFailureClassifier.mayTryAnother(failure)) {
                                throw error
                            }
                            return (index, .failure(error))
                        }
                    }
                }
                for try await (index, outcome) in group {
                    officialResults[index] = outcome
                }
            }
        }
        try Task.checkCancellation()
        var result: [MusicSourceProbe] = []
        var noCopyrightPlatforms = Set<String>()
        for (index, source) in eligibleSources.enumerated() {
            if let outcome = officialResults[index] {
                switch outcome {
                case .success(let options):
                    for option in options where try !exclusions.isSourceExcludedSync(songID: song.songID, provider: option.installationId, platform: source.platform) {
                        result.append(.init(option: option, source: source, script: nil))
                    }
                case .failure(let error):
                    if MusicServiceError.sanitized(error) == .noCopyright {
                        noCopyrightPlatforms.insert(source.platform)
                    }
                    DebugRuntime.logError(.musicPlayback, sub: "source", event: "officialOptions.failed", error: error)
                }
            }
            for declaration in declarations where declaration.item.enabled && [.idle, .starting, .ready].contains(declaration.item.state) {
                guard try !exclusions.isSourceExcludedSync(songID: song.songID, provider: declaration.item.id, platform: source.platform),
                      let capability = declaration.capabilities.first(where: { $0.siteID == source.platform && $0.actions.contains("musicUrl") }) else { continue }
                let qualities = capability.qualities.filter { source.qualities.isEmpty || source.qualities.contains($0) }
                let option = MusicPlaybackOption(installationId: declaration.item.id, generation: declaration.generation,
                    siteId: source.platform, sourceKey: source.sourceKey, qualities: qualities, title: capability.title,
                    version: declaration.identity.version, contentHash: declaration.identity.contentHash, revisionHash: declaration.identity.revisionHash)
                result.append(.init(option: option, source: source, script: declaration))
            }
        }
        return (result, noCopyrightPlatforms)
    }
    func resolve(_ probe: MusicSourceProbe, quality: String, song: MusicSong, cached: Bool) async throws -> MusicSourceResult? {
        let selection = probe.option.selection(quality: quality)
        var candidate: MusicAudioDeliveryResult?
        var savedAt: Date?
        do {
            if cached {
                if probe.script != nil {
                    let cutoff = Date().addingTimeInterval(10)
                    guard let hit = history[song.songID]?.first(where: { entry in
                        guard entry.selection == selection else { return false }
                        let effectiveExpiry = entry.audio.expiresAt ?? entry.savedAt.addingTimeInterval(30 * 86_400)
                        return effectiveExpiry > cutoff
                    }) else { return nil }
                    // A measured cached entry is reused as-is; the history lifetime is not extended.
                    if MusicAudioHeaderProbe.isMeasured(hit.audio.delivery) { return hit }
                    candidate = hit.audio
                    savedAt = hit.savedAt
                } else {
                    guard let hit = try await officialAudio.cached(probe.source, quality: quality) else { return nil }
                    candidate = hit
                }
            } else if let script = probe.script {
                candidate = try await scripts.resolve(source: script, songSource: probe.source, quality: quality)
            } else { candidate = try await officialAudio.resolve(probe.source, selection: selection) }
            let needsProbe = probe.script != nil || cached
            if needsProbe, let resolved = candidate, !MusicAudioHeaderProbe.isMeasured(resolved.delivery) {
                if let measured = try await MusicAudioHeaderProbe.probe(url: resolved.url, headers: resolved.headers) {
                    candidate = MusicAudioDeliveryResult(url: resolved.url, headers: resolved.headers,
                        expiresAt: resolved.expiresAt, fileCachePolicy: resolved.fileCachePolicy, delivery: measured,
                        playbackAuthorization: resolved.playbackAuthorization,
                        duration: resolved.duration ?? measured.duration)
                }
            }
        } catch {
            throw error
        }
        guard let audio = candidate else { return nil }
        if let measured = audio.duration, let baseline = song.baselineDuration ?? (song.durationSeconds > 0 ? song.durationSeconds : nil),
           abs(measured - baseline) > 10.0 { throw MusicServiceError.invalidMediaCandidate }
        let result = MusicSourceResult(option: probe.option, selection: selection, audio: audio, savedAt: savedAt ?? Date())
        var rows = history[song.songID, default: []]
        rows.removeAll { $0.display.id == result.display.id }
        rows.append(result)
        history[song.songID] = rows
        historyOrder.removeAll { $0 == song.songID }
        historyOrder.append(song.songID)
        while historyOrder.count > 128 { history.removeValue(forKey: historyOrder.removeFirst()) }
        return result
    }

    /// Resolves the human-readable source name for `selection`, never a synthetic cache label.
    public func displayTitle(for selection: MusicPlaybackSelection) async -> String {
        if selection.installationId.hasPrefix("official:") {
            if let platform = MusicAccountPlatform(rawValue: selection.siteId) {
                return platform.title + " 官方音源"
            }
            let suffix = String(selection.installationId.dropFirst("official:".count))
            switch suffix.lowercased() {
            case "netease", "wy": return "网易云音乐 官方音源"
            case "qq", "tx": return "QQ 音乐 官方音源"
            case "kugou", "kg": return "酷狗音乐 官方音源"
            default: return "官方音源"
            }
        }
        do {
            let declarations = try await scripts.sources()
            if let match = declarations.first(where: { $0.item.id == selection.installationId }) { return match.item.name }
        } catch { }
        do {
            let list = try await scripts.scriptSources()
            if let source = list.first(where: { $0.id == selection.installationId }) { return source.name }
        } catch { }
        return "音源"
    }
    func discover(_ song: MusicSong, force: Bool) async throws -> MusicSong {
        let settings = try preferences.playbackPreferencesSync()
        let declarations: [MusicScriptDeclaration]
        do {
            declarations = try await scripts.sources()
        } catch {
            DebugRuntime.logError(.musicPlayback, sub: "source", event: "discover.scriptsFailed", error: error)
            declarations = []
        }
        var platforms = settings.officialSources.map { MusicPlatformID(accountPlatform: $0) }
        for declaration in declarations where declaration.item.enabled && [.idle, .starting, .ready].contains(declaration.item.state) {
            for capability in declaration.capabilities where capability.actions.contains("musicUrl") {
                if let platform = MusicPlatformID(rawValue: capability.siteID), !platforms.contains(platform) { platforms.append(platform) }
            }
        }
        _ = try await matcher.discover(song, platforms: platforms, force: force)
        return try songs.readSongSync(song.songID)
    }
    func reject(songID: String, sourceKey: String) throws { try exclusions.excludeRecordingSourceSync(songID: songID, sourceKey: sourceKey) }
    public func rejectMedia(songID: String, url: URL) {
        guard var rows = history[songID] else { return }
        rows.removeAll { $0.audio.url == url }
        if rows.isEmpty { history.removeValue(forKey: songID); historyOrder.removeAll { $0 == songID } }
        else { history[songID] = rows }
    }
    public func scriptRemoved(_ installationID: String) async throws {
        try await scriptInvalidated(installationID)
    }
    public func scriptInvalidated(_ installationID: String) async throws {
        for songID in Array(history.keys) {
            guard var rows = history[songID] else { continue }
            rows.removeAll { $0.selection.installationId == installationID }
            if rows.isEmpty { history.removeValue(forKey: songID); historyOrder.removeAll { $0 == songID } }
            else { history[songID] = rows }
        }
        try await playbackSession.revoke(scriptInstallationID: installationID)
        await sourceConfigurationChanged()
    }
    public func sourceConfigurationChanged() async {
        let retiring = Array(sessions.values)
        for session in retiring { await session.close() }
        for session in retiring { await session.drain() }
        await playbackSession.discardUnarmedSources()
        current = nil
    }
    public func clear() {
        history.removeAll()
        historyOrder.removeAll()
    }
    public func close() async {
        closed = true
        let retiring = Array(sessions.values)
        for session in retiring { await session.close() }
        for session in retiring { await session.drain() }
        sessions.removeAll()
        current = nil
        clear()
    }

    func sessionDrained(_ id: UUID) { sessions.removeValue(forKey: id) }
}
