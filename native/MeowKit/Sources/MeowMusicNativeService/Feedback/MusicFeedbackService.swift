import Foundation
import MeowContracts
import MeowDebug
import MeowJSON
import MeowMusicPlatform
import MeowRuntime
import MeowStorage

public actor MusicFeedbackService {
    private struct Listen {
        let instance = UUID()
        let account: MusicAccountSnapshot
        let target: MusicPlaybackFeedbackTarget
        let setting: MusicPlaybackFeedbackSetting
        let startedAt: TimeInterval
        var listened = 0.0
        var media = 0.0
        var receipt: MusicPlaybackFeedbackReceipt = .unconfirmed
        var remote: String?
        var ended = false
        var starting = true
        var end: (sample: MusicPlaybackFeedbackSample, reason: MusicPlaybackFeedbackReport.Reason)?
    }
    private let dataDatabase: SQLiteDatabase
    private let accountSessions: MusicAccountSessionService
    private let platformClient: MusicPlatformClient
    private let preferences: MusicPreferencesService
    private let songs: MusicSongService
    private let queue: MusicQueueService
    private let recommendations: MusicRecommendationService
    private let playbackSession: MusicPlaybackSessionService
    private let outbox: MusicNeteaseFeedbackOutbox
    private var currentAttempt: String?
    private var occurrence: String?
    private var last: MusicPlaybackFeedbackSample?
    private var listens: [MusicAccountPlatform: Listen] = [:]
    private var frozenEnds: [UUID: Listen] = [:]
    private var spent = Set<MusicAccountPlatform>()
    private var workers: [UUID: (platform: MusicAccountPlatform, task: Task<Void, Never>)] = [:]
    private var draining = false
    private var closed = false
    private var closing = false

    public init(dataDatabase: SQLiteDatabase, accountSessions: MusicAccountSessionService, platformClient: MusicPlatformClient,
                preferences: MusicPreferencesService, songs: MusicSongService, queue: MusicQueueService,
                recommendations: MusicRecommendationService, playbackSession: MusicPlaybackSessionService) {
        self.dataDatabase = dataDatabase
        self.accountSessions = accountSessions
        self.platformClient = platformClient
        self.preferences = preferences
        self.songs = songs
        self.queue = queue
        self.recommendations = recommendations
        self.playbackSession = playbackSession
        outbox = .init(database: dataDatabase)
    }
    public func prepare() throws {
        try outbox.prepare(enabled: preferences.playbackFeedbackSettingsSync().platforms[.netease]?.enabled == true)
    }
    public func setPlaybackFeedback(platform: MusicAccountPlatform, enabled: Bool, expectedRevision: Int) async throws -> MusicPlaybackFeedbackSettings {
        let settings = try preferences.setPlaybackFeedbackSync(platform: platform, enabled: enabled, expectedRevision: expectedRevision)
        let retired = [listens[platform]].compactMap { $0 } + frozenEnds.values.filter { $0.target.platform == platform }
        try await revoke(platform: platform)
        for listen in retired { await release(listen) }
        if platform == .netease { try prepare() }
        return settings
    }
    public func importFeedbackTransferFields(_ fields: JSONObject.Fields) async throws -> SettingsTransferGroupResult {
        let before = try preferences.playbackFeedbackSettingsSync()
        let result = try await preferences.importFeedbackTransferFields(fields)
        let after = try preferences.playbackFeedbackSettingsSync()
        for platform in MusicAccountPlatform.allCases where before.platforms[platform]?.enabled == true && after.platforms[platform]?.enabled != true {
            try await revoke(platform: platform)
        }
        if before.platforms[.netease]?.enabled != after.platforms[.netease]?.enabled { try prepare() }
        return result
    }
    public func replaceAttempt(attemptID: String, occurrenceID: String, preserving: Bool) async throws {
        if preserving, occurrence == occurrenceID {
            currentAttempt = attemptID
            last = nil
            return
        }
        try await finishCurrent(reason: .ui)
        currentAttempt = attemptID
        occurrence = occurrenceID
        last = nil
        spent.removeAll()
    }
    private static func interval(_ old: MusicPlaybackFeedbackSample, _ next: MusicPlaybackFeedbackSample) -> (wall: Double, media: Double) {
        let elapsed = next.observedAt - old.observedAt
        let delta = next.position - old.position
        guard old.attemptID == next.attemptID, old.nativeAttemptID == next.nativeAttemptID,
              old.resourceID == next.resourceID, old.running, old.hasPlayed, old.rate > 0,
              !next.discontinuity, next.kind != .playing, next.rate == old.rate, elapsed >= 0,
              delta >= 0, delta <= elapsed * old.rate + 0.25 else { return (0, 0) }
        return (min(elapsed, delta / old.rate), min(elapsed * old.rate, delta))
    }
    public func consumePlaybackFeedback(_ sample: MusicPlaybackFeedbackSample) async throws {
        guard !closed else { throw MusicServiceError.closed }
        guard sample.resourceID == "music:" + sample.attemptID else { throw MusicServiceError.invalidRequest }
        guard Self.valid(sample), let attempt = await playbackSession.activeAttempt(sample.attemptID),
              attempt.id == sample.attemptID, attempt.occurrenceID == sample.occurrenceID else {
            last = nil
            return
        }
        let terminal = [.ended, .failed, .stopped].contains(sample.kind)
        defer {
            if terminal { Task { await playbackSession.finishFeedback(attemptID: sample.attemptID) } }
        }
        if currentAttempt != sample.attemptID {
            if terminal, currentAttempt != nil {
                guard let attempt = await playbackSession.activeAttempt(),
                      attempt.id == sample.attemptID, attempt.occurrenceID == sample.occurrenceID else { return }
                try await replaceAttempt(attemptID: sample.attemptID, occurrenceID: sample.occurrenceID,
                    preserving: occurrence == sample.occurrenceID)
            } else {
            guard sample.kind == .playing else { return }
            try await replaceAttempt(attemptID: sample.attemptID, occurrenceID: sample.occurrenceID, preserving: occurrence == sample.occurrenceID)
            }
        }
        guard !Task.isCancelled, occurrence == sample.occurrenceID,
              last == nil || sample.sequence > last!.sequence else { return }
        if sample.kind != .playing {
            let interval = last.map { Self.interval($0, sample) } ?? (wall: 0.0, media: 0.0)
            for platform in Array(listens.keys) {
                guard var listen = listens[platform], !listen.ended else { continue }
                if platform != .kugou || sample.rate >= 0.25 {
                    listen.listened += interval.wall
                    listen.media += interval.media
                }
                listens[platform] = listen
            }
            last = sample
            if [.ended, .failed, .stopped].contains(sample.kind) {
                try await finishCurrent(reason: sample.reason ?? (sample.kind == .ended ? .playend : sample.kind == .failed ? .exception : .interrupt))
            }
            return
        }
        let state = try await queue.state()
        guard currentAttempt == sample.attemptID, !Task.isCancelled else { return }
        guard let entry = state.entries.first(where: { $0.id == sample.occurrenceID }) else { throw MusicServiceError.targetChanged }
        let song = try songs.readSongSync(entry.songID)
        let settings = try preferences.playbackFeedbackSettingsSync()
        var targets = Self.targets(song, context: entry.context, automatic: sample.automatic ?? false,
            selectedSourceKey: attempt.selection.sourceKey)
        if listens[.netease] == nil, let index = targets.firstIndex(where: { $0.platform == .netease }),
           let proof = try await recommendations.feedbackTarget(occurrenceID: entry.id,
               nativeID: targets[index].nativeID, automatic: sample.automatic ?? false) {
            targets[index] = proof
        }
        guard currentAttempt == sample.attemptID, !Task.isCancelled else { return }
        let interval = last.map { Self.interval($0, sample) } ?? (wall: 0.0, media: 0.0)
        for platform in Array(listens.keys) {
            guard var listen = listens[platform] else { continue }
            if settings.platforms[platform] != listen.setting || !targets.contains(where: { $0.isSameRecording(as: listen.target) }) {
                try await revoke(platform: platform)
                continue
            }
            if platform != .kugou || sample.rate >= 0.25 {
                listen.listened += interval.wall
                listen.media += interval.media
            }
            listens[platform] = listen
        }
        last = sample
        if [.ended, .failed, .stopped].contains(sample.kind) {
            try await finishCurrent(reason: sample.reason ?? (sample.kind == .ended ? .playend : sample.kind == .failed ? .exception : .interrupt))
            return
        }
        guard sample.kind == .playing, sample.hasPlayed, sample.running else { return }
        for target in targets where !spent.contains(target.platform) && settings.platforms[target.platform]?.enabled == true {
            if target.platform == .kugou && (sample.duration <= 0 || sample.rate < 0.25) { continue }
            spent.insert(target.platform)
            do {
                let account = try await accountSessions.acquireSession(platform: target.platform)
                guard currentAttempt == sample.attemptID, !Task.isCancelled else { return }
                let listen = Listen(account: account, target: target, setting: settings.platforms[target.platform]!, startedAt: sample.occurredAt)
                listens[target.platform] = listen
                try await dispatch(listen, sample: sample, event: .start, reason: nil)
            } catch {
                DebugRuntime.logError(.musicPlayback, sub: "feedback", event: "start.failed", error: error)
            }
        }
    }
    private func dispatch(_ listen: Listen, sample: MusicPlaybackFeedbackSample, event: MusicPlaybackFeedbackReport.Event,
                          reason: MusicPlaybackFeedbackReport.Reason?) async throws {
        let report = MusicPlaybackFeedbackReport(instanceID: listen.instance, target: listen.target, event: event,
            duration: sample.duration, listened: event == .start ? 0 : listen.listened,
            mediaListened: event == .start ? 0 : listen.media, position: sample.position, rate: sample.rate,
            reason: reason, startedAt: listen.startedAt, occurredAt: sample.occurredAt)
        let id = UUID()
        let task = Task { [self] in
            defer { workers.removeValue(forKey: id) }
            do {
                try await MusicDomainWork.run(id) {
                    try await self.send(report, listen: listen)
                    if event == .start {
                        var current = self.frozenEnds[listen.instance] ?? self.listens[listen.target.platform]
                        guard current?.instance == listen.instance else { return }
                        current?.starting = false
                        if let current, let end = current.end {
                            self.frozenEnds[current.instance] = current
                            try await self.finish(current, sample: end.sample, reason: end.reason)
                        } else if let current { self.listens[current.target.platform] = current }
                    } else {
                        await self.release(listen)
                    }
                }
            } catch {
                if !closing {
                    if listens[listen.target.platform]?.instance == listen.instance { listens.removeValue(forKey: listen.target.platform) }
                    frozenEnds.removeValue(forKey: listen.instance)
                }
                DebugRuntime.logError(.musicPlayback, sub: "feedback", event: "send.failed", error: error)
            }
        }
        workers[id] = (listen.target.platform, task)
    }
    private func send(_ report: MusicPlaybackFeedbackReport, listen: Listen) async throws {
        try await accountSessions.check(listen.account)
        if report.target.platform == .netease {
            guard let scope = listen.account.scope else { throw MusicServiceError.authRequired }
            try outbox.activate(scope: scope)
            let receipt = try outbox.enqueue(report, scope: scope)
            if frozenEnds[listen.instance] != nil { frozenEnds[listen.instance]?.receipt = receipt }
            else if listens[.netease]?.instance == listen.instance { listens[.netease]?.receipt = receipt }
            if !closing {
                let flushID = UUID()
                let flush = Task { [self] in
                    defer { workers.removeValue(forKey: flushID) }
                    do { try await flushPendingPlaybackFeedback() }
                    catch { DebugRuntime.logError(.musicPlayback, sub: "feedback", event: "flush.failed", error: error) }
                }
                workers[flushID] = (.netease, flush)
            }
            return
        }
        let target = report.target
        var fields: RuntimeObject = ["event": .string(report.event == .start ? "start" : "end"),
            "duration": .number(report.duration), "listened": .number(report.listened), "mediaListened": .number(report.mediaListened),
            "position": .number(report.position), "rate": .number(report.rate), "occurredAt": .number(report.occurredAt),
            "reason": report.reason.map { .string($0.rawValue) } ?? .null,
            "target": .object(["nativeId": .string(target.nativeID), "source": .string(target.source), "sourceId": .string(target.sourceID),
                "algorithm": .string(target.algorithm), "mixsongId": target.mixsongID.map(RuntimeValue.string) ?? .null,
                "automatic": .bool(target.automatic), "origin": .object(["kind": .string(target.origin?.kind.rawValue ?? "")])])]
        if let remote = listen.remote { fields["sessionId"] = .string(remote) }
        let parameters = fields
        let client = platformClient
        let result = try await accountSessions.perform(account: listen.account) {
            try await client.request(platform: target.platform.rawValue, operation: "feedback.send", parameters: parameters)
        }
        let receipt: MusicPlaybackFeedbackReceipt
        switch result[music: "status"].musicText {
        case "confirmed": receipt = .confirmed
        case "registered": receipt = .registered
        case "notSent", "rejected": throw MusicPlatformClient.error(RuntimeHTTPError.remote(result[music: "errorCode"].musicText))
        default: receipt = .unconfirmed
        }
        if frozenEnds[listen.instance] != nil {
            frozenEnds[listen.instance]?.receipt = receipt
            frozenEnds[listen.instance]?.remote = result[music: "sessionId"].stringValue
        } else if listens[target.platform]?.instance == listen.instance {
            listens[target.platform]?.receipt = receipt
            listens[target.platform]?.remote = result[music: "sessionId"].stringValue
        } else if let remote = result[music: "sessionId"].stringValue {
            var retired = listen
            retired.remote = remote
            await release(retired)
        }
    }
    public func finishCurrent(reason: MusicPlaybackFeedbackReport.Reason) async throws {
        guard let sample = last else { return }
        for platform in Array(listens.keys) {
            guard var listen = listens[platform], !listen.ended else { continue }
            listen.ended = true
            listen.end = (sample, reason)
            listens.removeValue(forKey: platform)
            frozenEnds[listen.instance] = listen
            if !listen.starting {
                do { try await finish(listen, sample: sample, reason: reason) }
                catch { DebugRuntime.logError(.musicPlayback, sub: "feedback", event: "finish.failed", error: error) }
            }
        }
        last = nil
        if reason == .playend { spent.removeAll() }
    }
    public func rejectPlaybackFeedback(attemptID: String?) async {
        guard attemptID == nil || currentAttempt == attemptID else { return }
        let retired = Array(listens.values) + Array(frozenEnds.values)
        listens.removeAll()
        frozenEnds.removeAll()
        currentAttempt = nil
        occurrence = nil
        last = nil
        spent.removeAll()
        for listen in retired { await release(listen) }
    }
    private func finish(_ listen: Listen, sample: MusicPlaybackFeedbackSample,
                        reason: MusicPlaybackFeedbackReport.Reason) async throws {
        defer {
            if listens[listen.target.platform]?.instance == listen.instance { listens.removeValue(forKey: listen.target.platform) }
            frozenEnds.removeValue(forKey: listen.instance)
        }
        let dispatched = listen.receipt == .confirmed || listen.target.platform != .kugou && listen.receipt == .registered
        if dispatched {
            try await dispatch(listen, sample: sample, event: .end, reason: reason)
        }
        if !dispatched { await release(listen) }
    }
    private func release(_ listen: Listen) async {
        guard let remote = listen.remote else { return }
        let client = platformClient
        do {
            _ = try await accountSessions.perform(account: listen.account) {
                try await client.request(platform: listen.target.platform.rawValue, operation: "feedback.release",
                    parameters: ["sessionId": .string(remote)])
            }
        } catch {
            DebugRuntime.logError(.musicPlayback, sub: "feedback", event: "release.failed", error: error)
        }
    }
    public func flushPendingPlaybackFeedback() async throws {
        guard !draining, !closed, try preferences.playbackFeedbackSettingsSync().platforms[.netease]?.enabled == true else { return }
        let account = try await accountSessions.acquireSession(platform: .netease)
        guard let scope = account.scope else { throw MusicServiceError.authRequired }
        try outbox.activate(scope: scope)
        draining = true
        defer { draining = false }
        while let (entry, authorization) = try outbox.next() {
            let client = platformClient
            let event = try RuntimeJSON.decode(entry.eventBody())
            let result: RuntimeValue
            do {
                try await accountSessions.check(account)
                result = try await client.request(platform: "wy", operation: "feedback.upload", parameters: ["events": .array([event])],
                    authorize: { try authorization.check() })
            } catch {
                let notSent = (error as? RuntimeHTTPError).map { $0.isCancellationError } == true || error is CancellationError ||
                    ((error as? MusicServiceError).map { [.cancelled, .authRequired, .sessionExpired, .accessUnavailable, .staleAccess, .staleResult, .targetChanged, .closed].contains($0) } ?? false)
                try outbox.complete(entry, confirmed: false, notSent: notSent)
                if notSent { return }
                throw error
            }
            let status = result[music: "status"].musicText
            try outbox.complete(entry, confirmed: status == "confirmed", notSent: status == "notSent")
            if status == "notSent" { return }
            if status == "rejected" {
                throw MusicPlatformClient.error(RuntimeHTTPError.remote(result[music: "errorCode"].musicText))
            }
        }
    }
    public func revoke(platform: MusicAccountPlatform) async throws {
        listens.removeValue(forKey: platform)
        let retired = frozenEnds.values.filter { $0.target.platform == platform }
        for listen in retired {
            frozenEnds.removeValue(forKey: listen.instance)
        }
        let suspended = Result { if platform == .netease { try outbox.suspend(preserving: false) } }
        for (id, work) in Array(workers) where work.platform == platform {
            work.task.cancel()
            if !MusicDomainWork.runIDs.contains(id) { _ = await work.task.result }
        }
        try suspended.get()
    }
    public func close() async throws {
        if !dataDatabase.isAvailable {
            closing = true
            for work in Array(workers.values) { work.task.cancel() }
            listens.removeAll()
            frozenEnds.removeAll()
            currentAttempt = nil
            occurrence = nil
            last = nil
            spent.removeAll()
            try outbox.suspend(preserving: true)
            closed = true
            return
        }
        closing = true
        for work in Array(workers.values) { work.task.cancel() }
        try await finishCurrentLocallyForClose(reason: .interrupt)
        try outbox.suspend(preserving: true)
        closed = true
    }
    public func finishCurrentLocallyForClose(reason: MusicPlaybackFeedbackReport.Reason = .interrupt) async throws {
        closing = true
        for work in Array(workers.values) { work.task.cancel() }
        guard let sample = last else {
            listens.removeAll()
            frozenEnds.removeAll()
            return
        }
        for platform in Array(listens.keys) {
            guard let listen = listens.removeValue(forKey: platform) else { continue }
            if platform == .netease, let scope = listen.account.scope,
               listen.receipt == .confirmed || listen.receipt == .registered {
                let report = MusicPlaybackFeedbackReport(instanceID: listen.instance, target: listen.target, event: .end,
                    duration: sample.duration, listened: listen.listened, mediaListened: listen.media,
                    position: sample.position, rate: sample.rate, reason: reason, startedAt: listen.startedAt,
                    occurredAt: sample.occurredAt)
                try outbox.enqueue(report, scope: scope)
            }
            frozenEnds.removeValue(forKey: listen.instance)
        }
        last = nil
        spent.removeAll()
    }
    private static func valid(_ sample: MusicPlaybackFeedbackSample) -> Bool {
        [sample.observedAt, sample.occurredAt, sample.position, sample.duration, sample.rate].allSatisfy { $0.isFinite && $0 >= 0 }
    }
    private static func targets(_ song: MusicSong, context: MusicPlayContext, automatic: Bool, selectedSourceKey: String) -> [MusicPlaybackFeedbackTarget] {
        MusicAccountPlatform.allCases.compactMap { platform in
            let sources = song.sources.filter { $0.platform == platform.rawValue }
            var values: [MusicPlaybackFeedbackTarget] = []
            for source in sources {
                let id = platform == .kugou ? source.text("hash") : source.nativeID
                guard !id.isEmpty else { continue }
                let target = MusicPlaybackFeedbackTarget(platform: platform, nativeID: id,
                    mixsongID: platform == .kugou ? source.optionalText("albumAudioId") : nil)
                if !values.contains(target) { values.append(target) }
            }
            if platform == .kugou {
                let known = Set(values.filter { $0.mixsongID != nil }.map(\.nativeID))
                values.removeAll { $0.mixsongID == nil && known.contains($0.nativeID) }
            }
            let preferred = sources.first { $0.sourceKey == selectedSourceKey } ?? song.primarySource
            let id = preferred.map { platform == .kugou ? $0.text("hash") : $0.nativeID }
            let chosen = values.first { $0.nativeID == id } ?? (values.count == 1 ? values.first : nil) ??
                (platform == .kugou && !values.isEmpty && values.allSatisfy { $0.mixsongID != nil } &&
                 Set(values.compactMap(\.mixsongID)).count == 1 ? values.sorted { $0.nativeID < $1.nativeID }.first : nil)
            guard let chosen else { return nil }
            let type = context.sourceType ?? ""
            let origin: MusicPlaybackFeedbackOrigin.Kind
            switch type {
            case "search", "search-song": origin = .search
            case "playlist", "collection": origin = .playlist
            case "album": origin = .album
            case "fm": origin = .fm
            case "heartbeat": origin = .heartbeat
            case "queue-recommendations": origin = .recommendations
            case "song-roaming", "artist-roaming": origin = .similar
            case "daily": origin = .daily
            default: origin = .song
            }
            let feedbackSource: String
            if platform != .netease { feedbackSource = "" }
            else {
                switch origin {
                case .playlist: feedbackSource = context.platform == "wy" ? "list" : ""
                case .album: feedbackSource = context.platform == "wy" ? "album" : ""
                case .search: feedbackSource = "search"
                case .daily: feedbackSource = "dailySongRecommend"
                case .fm: feedbackSource = ""
                case .song: feedbackSource = "song"
                default: feedbackSource = ""
                }
            }
            return .init(platform: platform, nativeID: chosen.nativeID, mixsongID: chosen.mixsongID,
                source: feedbackSource, sourceID: origin == .search ? context.searchKeyword ?? "" :
                    (context.platform == "wy" && ["list", "album"].contains(feedbackSource) ? context.sourceId ?? "" : ""),
                automatic: automatic, origin: .init(kind: origin, platform: .init(accountPlatform: platform),
                    sourceID: context.sourceId ?? "", searchKeyword: context.searchKeyword ?? ""))
        }
    }
}
