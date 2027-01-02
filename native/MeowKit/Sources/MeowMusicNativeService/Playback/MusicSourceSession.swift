import Foundation
import MeowDebug
import MeowMusicPlatform

public struct MusicNoCopyrightError: LocalizedError, Sendable {
    public let platform: String
    public init(platform: String) { self.platform = platform }
    public var errorDescription: String? {
        let title = MusicPlatformID(rawValue: platform)?.title ?? platform
        return "\(title)无版权，并无其他音源可用"
    }
}

public actor MusicSourceSession {
    let id = UUID()
    enum Target: Sendable {
        case playback(occurrenceID: String)
        case inspection(accounts: [MusicAccountPlatform: MusicAccountSnapshot])
    }

    private let owner: MusicSourceResolver
    private var song: MusicSong
    private let target: Target
    private let settings: MusicPlaybackPreferences
    private var options: [MusicSourceProbe]?
    private var results: [MusicSourceResult] = []
    private var attempted = Set<String>()
    private var rejected = Set<String>()
    private var invalidMedia = Set<URL>()
    private var discovered = false
    private var closed = false
    private var activeLoads = 0
    private var isLoading: Bool { activeLoads > 0 }
    private var discoveryTask: Task<MusicSong, Error>?
    private var probes: [UUID: Task<Void, Never>] = [:]
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var probeErrors: [(platform: String, error: Error)] = []
    private var noCopyrightPlatforms = Set<String>()
    private var observers: [UUID: AsyncThrowingStream<MusicResolvedSourcesSnapshot, Error>.Continuation] = [:]

    init(owner: MusicSourceResolver, song: MusicSong, target: Target,
         settings: MusicPlaybackPreferences) {
        self.owner = owner
        self.song = song
        self.target = target
        self.settings = settings
    }
    func matches(occurrenceID: String, settings: MusicPlaybackPreferences) -> Bool {
        guard case .playback(let currentID) = target else { return false }
        return !closed && currentID == occurrenceID && self.settings.sourcePolicyMatches(settings)
    }
    private func check() async throws {
        try Task.checkCancellation()
        guard !closed else { throw MusicServiceError.closed }
        try await owner.check(target: target, songID: song.songID, settings: settings)
    }
    private static func qualityRank(_ source: MusicResolvedSource) -> Int {
        let quality = source.delivery?.quality.isEmpty == false ? source.delivery!.quality : source.selection.quality
        return MusicQualityPolicy.inspectionQualities.firstIndex(of: quality) ?? Int.max
    }
    private static func effectiveQuality(_ source: MusicResolvedSource) -> String {
        if let quality = source.delivery?.quality, !quality.isEmpty { return quality }
        return source.selection.quality
    }
    private static func measuredIdentity(_ source: MusicResolvedSource) -> String {
        source.selection.installationId + "\u{1F}" + source.selection.siteId + "\u{1F}" +
            source.selection.sourceKey + "\u{1F}" + effectiveQuality(source)
    }
    private static func measuredConfidence(_ source: MusicResolvedSource) -> Int {
        guard let delivery = source.delivery, !delivery.quality.isEmpty else { return 0 }
        switch delivery.evidence {
        case .decodedFile: return 4
        case .officialResponse: return 3
        case .decodedStream: return 2
        }
    }
    private func snapshot() -> MusicResolvedSourcesSnapshot {
        let visible = results.filter { !rejected.contains($0.selection.sourceKey) && !invalidMedia.contains($0.audio.url) }
        var deduped: [MusicSourceResult] = []
        var indexByIdentity: [String: Int] = [:]
        for result in visible {
            let identity = Self.measuredIdentity(result.display)
            if let index = indexByIdentity[identity] {
                if Self.measuredConfidence(result.display) > Self.measuredConfidence(deduped[index].display) {
                    deduped[index] = result
                }
            } else {
                indexByIdentity[identity] = deduped.count
                deduped.append(result)
            }
        }
        let sorted = deduped.map(\.display).enumerated().sorted { lhs, rhs in
            let lRank = Self.qualityRank(lhs.element), rRank = Self.qualityRank(rhs.element)
            return lRank != rRank ? lRank < rRank : lhs.offset < rhs.offset
        }.map(\.element)
        return .init(song: song, sources: sorted,
            hasMore: !closed && (!discovered || options == nil || options!.contains { probe in
                !rejected.contains(probe.source.sourceKey) && probe.option.qualities.contains { quality in
                    MusicQualityPolicy.inspectionQualities.contains(quality) &&
                        !attempted.contains(key(probe, quality: quality, cached: false))
                }
            }), isLoading: isLoading)
    }
    public func updates() -> AsyncThrowingStream<MusicResolvedSourcesSnapshot, Error> {
        let id = UUID()
        return AsyncThrowingStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            if closed { continuation.finish(); return }
            observers[id] = continuation
            continuation.yield(snapshot())
            continuation.onTermination = { [weak self] _ in Task { await self?.removeObserver(id) } }
        }
    }
    private func removeObserver(_ id: UUID) { observers.removeValue(forKey: id) }
    private func publish() { let value = snapshot(); for observer in observers.values { observer.yield(value) } }
    private func key(_ probe: MusicSourceProbe, quality: String, cached: Bool) -> String {
        probe.option.id + ":" + String(probe.option.generation) + ":" + quality + (cached ? ":history" : ":live")
    }
    private func complete(_ id: UUID, platform: String, result: Result<MusicSourceResult?, Error>) {
        probes.removeValue(forKey: id)
        switch result {
        case .success(let value):
            if let value, !closed, !rejected.contains(value.selection.sourceKey), !invalidMedia.contains(value.audio.url) {
                results.removeAll { $0.display.id == value.display.id }
                results.append(value)
            }
        case .failure(let error):
            probeErrors.append((platform, error))
            DebugRuntime.logError(.musicPlayback, sub: "source", event: "probe.failed", error: error)
        }
        let waiting = waiters.values
        waiters.removeAll()
        for waiter in waiting { waiter.resume() }
        publish()
    }
    private func changed() async {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled { continuation.resume() } else { waiters[id] = continuation }
            }
        } onCancel: { Task { await self.cancelWaiter(id) } }
    }
    private func cancelWaiter(_ id: UUID) { waiters.removeValue(forKey: id)?.resume() }
    private func ensureDiscovered() async throws {
        if discovered { return }
        try await check()
        if discovered { return }
        let task: Task<MusicSong, Error>
        if let existing = discoveryTask {
            task = existing
        } else {
            let owner = self.owner
            let currentSong = self.song
            let created = Task<MusicSong, Error> {
                try await owner.discover(currentSong, force: false)
            }
            discoveryTask = created
            task = created
        }
        let result = await task.result
        let wasCurrent = (discoveryTask == task)
        if wasCurrent {
            discoveryTask = nil
        }
        switch result {
        case .success(let updated):
            if wasCurrent && !closed {
                song = updated
                discovered = true
                options = nil
            }
            try await check()
        case .failure(let error):
            throw error
        }
    }
    private func consumeFatalProbeError() throws {
        if let fatal = probeErrors.first(where: {
            let failure = MusicServiceError.sanitized($0.error)
            return !MusicSourceFailureClassifier.mayTryAnother(failure) && !MusicSourceFailureClassifier.isContentFailure(failure)
        }) {
            probeErrors.removeAll()
            throw fatal.error
        }
    }
    private func explore(_ quality: String, cached: Bool) async throws -> MusicSourceResult? {
        if options == nil {
            let fetched = try await owner.probes(song, settings: settings)
            try await check()
            options = fetched.options
            noCopyrightPlatforms.formUnion(fetched.noCopyrightPlatforms)
        }
        let jobs = (options ?? []).filter {
            !rejected.contains($0.source.sourceKey) && $0.option.qualities.contains(quality) &&
                !attempted.contains(key($0, quality: quality, cached: cached))
        }
        var jobIndex = 0
        var localProbes = Set<UUID>()
        if let hit = validHit(quality: quality) { return hit }
        while true {
            try await check()
            localProbes.formIntersection(probes.keys)
            while localProbes.count < 3, jobIndex < jobs.count {
                let job = jobs[jobIndex]
                jobIndex += 1
                guard !rejected.contains(job.source.sourceKey) else { continue }
                guard attempted.insert(key(job, quality: quality, cached: cached)).inserted else { continue }
                let id = UUID()
                localProbes.insert(id)
                let owner = owner
                let song = song
                probes[id] = Task {
                    let result: Result<MusicSourceResult?, Error>
                    do { result = .success(try await owner.resolve(job, quality: quality, song: song, cached: cached)) }
                    catch { result = .failure(error) }
                    self.complete(id, platform: job.source.platform, result: result)
                }
            }
            if let hit = validHit(quality: quality) { return hit }
            if localProbes.isEmpty && jobIndex == jobs.count { break }
            await changed()
            localProbes.formIntersection(probes.keys)
        }
        try consumeFatalProbeError()
        return validHit(quality: quality)
    }
    private func validHit(quality: String) -> MusicSourceResult? { results.first { $0.selection.quality == quality && !invalidMedia.contains($0.audio.url) && !rejected.contains($0.selection.sourceKey) } }
    private func errorPriority(_ error: Error) -> Int {
        let failure = MusicServiceError.sanitized(error)
        switch failure { case .previewOnly: return 0; case .permissionDenied: return 1; case .noCopyright: return 2; case .audioUnavailable: return 3; case .rateLimited: return 4; case .timeout, .networkOffline, .connectionFailed: return 5; case .requestRejected, .upstreamFailed: return 6; case .qualityUnavailable: return 7; default: return 6 }
    }
    public func beginSelection() {
        invalidMedia.removeAll()
        attempted.removeAll()
    }
    public func match(quality: String?, sourceID: String? = nil) async throws -> MusicPlaybackCandidate {
        try await check()
        guard case .playback(let occurrenceID) = target else { throw MusicServiceError.unsupported }
        activeLoads += 1
        publish()
        defer { activeLoads -= 1; publish() }
        let qualities = quality.map { [$0] } ?? MusicQualityPolicy.ordered(settings, automatic: true)
        if sourceID == nil && qualities.isEmpty { throw MusicServiceError.qualityDisabled }
        probeErrors.removeAll()
        if let sourceID {
            guard let result = results.first(where: { $0.display.id == sourceID }), !rejected.contains(result.selection.sourceKey), !invalidMedia.contains(result.audio.url) else { throw MusicServiceError.notFound }
            return try await prepare(result)
        }
        for tier in qualities {
            if let cached = try await owner.playbackSession.prepareCachedSource(occurrenceID: occurrenceID, quality: tier) {
                if rejected.contains(cached.resolvedSelection.sourceKey) || invalidMedia.contains(cached.url) {
                    await owner.playbackSession.discardSource(attemptID: cached.attemptId)
                } else {
                    return cached
                }
            }
            if let hit = try await explore(tier, cached: true) { return try await prepare(hit) }
            if let hit = try await explore(tier, cached: false) { return try await prepare(hit) }
            if !discovered {
                try await ensureDiscovered()
                if let hit = try await explore(tier, cached: false) { return try await prepare(hit) }
            }
        }
        if let primary = song.sources.first?.platform,
           (noCopyrightPlatforms.contains(primary) ||
            probeErrors.contains(where: { $0.platform == primary && MusicServiceError.sanitized($0.error) == .noCopyright })) {
            throw MusicNoCopyrightError(platform: primary)
        }
        if let failure = probeErrors.sorted(by: { errorPriority($0.error) < errorPriority($1.error) }).first { throw failure.error }
        throw MusicServiceError.sourceUnavailable
    }
    private func prepare(_ result: MusicSourceResult) async throws -> MusicPlaybackCandidate {
        try await check()
        guard case .playback(let occurrenceID) = target else { throw MusicServiceError.unsupported }
        return try await owner.playbackSession.prepareSource(occurrenceID: occurrenceID, selection: result.selection, audio: result.audio)
    }
    public func loadMore() async throws -> MusicResolvedSourcesSnapshot {
        try await check()
        activeLoads += 1
        publish()
        defer { activeLoads -= 1; publish() }
        probeErrors.removeAll()
        if !discovered {
            try await ensureDiscovered()
        }
        try await check()
        if options == nil {
            let fetched = try await owner.probes(song, settings: settings)
            try await check()
            options = fetched.options
            noCopyrightPlatforms.formUnion(fetched.noCopyrightPlatforms)
        }
        let currentOptions = options ?? []
        var jobs: [(quality: String, probe: MusicSourceProbe)] = []
        for quality in MusicQualityPolicy.inspectionQualities {
            for probe in currentOptions where !rejected.contains(probe.source.sourceKey) &&
                probe.option.qualities.contains(quality) &&
                !attempted.contains(key(probe, quality: quality, cached: false)) {
                jobs.append((quality, probe))
            }
        }
        var jobIndex = 0
        var localProbes = Set<UUID>()
        while true {
            try await check()
            try consumeFatalProbeError()
            localProbes.formIntersection(probes.keys)
            while localProbes.count < 5, jobIndex < jobs.count {
                let job = jobs[jobIndex]
                jobIndex += 1
                guard !rejected.contains(job.probe.source.sourceKey) else { continue }
                guard attempted.insert(key(job.probe, quality: job.quality, cached: false)).inserted else { continue }
                let id = UUID()
                localProbes.insert(id)
                let owner = owner
                let song = song
                probes[id] = Task {
                    let result: Result<MusicSourceResult?, Error>
                    do { result = .success(try await owner.resolve(job.probe, quality: job.quality, song: song, cached: false)) }
                    catch { result = .failure(error) }
                    self.complete(id, platform: job.probe.source.platform, result: result)
                }
            }
            if localProbes.isEmpty && jobIndex == jobs.count { break }
            await changed()
            localProbes.formIntersection(probes.keys)
        }
        try consumeFatalProbeError()
        return snapshot()
    }
    public func adopt(sourceID: String) async throws -> MusicPlaybackCandidate {
        guard let result = results.first(where: { $0.display.id == sourceID }), !rejected.contains(result.selection.sourceKey), !invalidMedia.contains(result.audio.url) else { throw MusicServiceError.notFound }
        return try await prepare(result)
    }

    private func inspectedResult(sourceID: String, songID: String) async throws -> MusicSourceResult {
        try await check()
        guard self.song.songID == songID,
              let result = results.first(where: { $0.display.id == sourceID }) else {
            throw MusicServiceError.targetChanged
        }
        return result
    }

    public func include(sourceID: String, from inspection: MusicSourceSession) async throws {
        let result = try await inspection.inspectedResult(sourceID: sourceID, songID: song.songID)
        try await check()
        guard case .playback = target else { throw MusicServiceError.unsupported }
        results.removeAll { $0.display.id == sourceID }
        results.append(result)
        publish()
    }
    public func reject(sourceKey: String) async throws {
        try await check()
        try await owner.reject(songID: song.songID, sourceKey: sourceKey)
        rejected.insert(sourceKey)
        results.removeAll { $0.selection.sourceKey == sourceKey }
        publish()
    }
    public func rejectMedia(_ candidate: MusicPlaybackCandidate) async {
        invalidMedia.insert(candidate.url)
        results.removeAll { $0.audio.url == candidate.url }
        let selection = candidate.resolvedSelection
        let optionPrefix = selection.installationId + ":" + selection.siteId + ":" + selection.sourceKey + ":"
        let liveSuffix = ":" + selection.quality + ":live"
        attempted = Set(attempted.filter { !($0.hasPrefix(optionPrefix) && $0.hasSuffix(liveSuffix)) })
        await owner.rejectMedia(songID: song.songID, url: candidate.url)
        publish()
    }
    /// A view/selection lifetime ends immediately; already dispatched probes finish in the resolver's drain lane.
    public func close() {
        closed = true
        let waiting = waiters.values
        waiters.removeAll()
        for waiter in waiting { waiter.resume() }
        for observer in observers.values { observer.finish() }
        observers.removeAll()
        options = nil
        results = []
    }
    func drain() async {
        if let task = discoveryTask {
            _ = await task.result
            if discoveryTask == task {
                discoveryTask = nil
            }
        }
        for task in Array(probes.values) { await task.value }
        await owner.sessionDrained(id)
    }
}
