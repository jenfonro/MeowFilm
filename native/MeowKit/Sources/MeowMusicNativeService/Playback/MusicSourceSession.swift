import Foundation
import MeowDebug
import MeowMusicPlatform

public actor MusicSourceSession {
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
    private var files: [MusicResolvedSource] = []
    private var attempted = Set<String>()
    private var rejected = Set<String>()
    private var invalidMedia = Set<URL>()
    private var discovered = false
    private var closed = false
    private var loading = false
    private var probes: [UUID: Task<Void, Never>] = [:]
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var errors: [Error] = []
    private var observers: [UUID: AsyncThrowingStream<MusicResolvedSourcesSnapshot, Error>.Continuation] = [:]

    init(owner: MusicSourceResolver, song: MusicSong, target: Target,
         settings: MusicPlaybackPreferences) {
        self.owner = owner
        self.song = song
        self.target = target
        self.settings = settings
    }
    func matches(occurrenceID: String, settingsRevision: Int) -> Bool {
        guard case .playback(let currentID) = target else { return false }
        return !closed && currentID == occurrenceID && settings.revision == settingsRevision
    }
    private func check() async throws {
        try Task.checkCancellation()
        guard !closed else { throw MusicServiceError.closed }
        try await owner.check(target: target, songID: song.songID, settingsRevision: settings.revision)
    }
    private func snapshot() -> MusicResolvedSourcesSnapshot {
        .init(sources: files + results.filter { !rejected.contains($0.selection.sourceKey) && !invalidMedia.contains($0.audio.url) }.map(\.display),
            hasMore: !closed && (!discovered || options == nil || options!.contains { probe in
                probe.option.qualities.contains { !attempted.contains(key(probe, quality: $0, cached: false)) }
            }), isLoading: loading)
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
    private func complete(_ id: UUID, result: Result<MusicSourceResult?, Error>) {
        probes.removeValue(forKey: id)
        switch result {
        case .success(let value):
            if let value, !closed, !rejected.contains(value.selection.sourceKey), !invalidMedia.contains(value.audio.url) {
                results.removeAll { $0.display.id == value.display.id }
                results.append(value)
            }
        case .failure(let error):
            errors.append(error)
            DebugRuntime.logError(.musicPlayback, sub: "source", event: "probe.failed", error: error)
        }
        let waiting = waiters
        waiters.removeAll()
        for waiter in waiting { waiter.resume() }
        publish()
    }
    private func changed() async {
        await withCheckedContinuation { waiters.append($0) }
    }
    private func explore(_ quality: String, cached: Bool, firstOnly: Bool) async throws -> MusicSourceResult? {
        if options == nil { options = try await owner.probes(song, settings: settings) }
        let jobs = (options ?? []).filter {
            !rejected.contains($0.source.sourceKey) && $0.option.qualities.contains(quality) &&
                !attempted.contains(key($0, quality: quality, cached: cached))
        }
        var jobIndex = 0
        while true {
            try await check()
            while probes.count < 3, jobIndex < jobs.count {
                let job = jobs[jobIndex]
                jobIndex += 1
                guard attempted.insert(key(job, quality: quality, cached: cached)).inserted else { continue }
                let id = UUID()
                let owner = owner
                let song = song
                probes[id] = Task {
                    let result: Result<MusicSourceResult?, Error>
                    do { result = .success(try await owner.resolve(job, quality: quality, song: song, cached: cached)) }
                    catch { result = .failure(error) }
                    self.complete(id, result: result)
                }
            }
            if firstOnly, let hit = results.first(where: { $0.selection.quality == quality && !invalidMedia.contains($0.audio.url) && !rejected.contains($0.selection.sourceKey) }) { return hit }
            if probes.isEmpty && jobIndex == jobs.count { break }
            await changed()
        }
        if let fatal = errors.first(where: {
            let failure = MusicServiceError.sanitized($0)
            return !MusicSourceFailureClassifier.mayTryAnother(failure) && !MusicSourceFailureClassifier.isContentFailure(failure)
        }) { errors.removeAll(); throw fatal }
        errors.removeAll()
        return results.first { $0.selection.quality == quality && !invalidMedia.contains($0.audio.url) && !rejected.contains($0.selection.sourceKey) }
    }
    public func beginSelection() {
        invalidMedia.removeAll()
    }
    public func match(quality: String?, sourceID: String? = nil) async throws -> MusicPlaybackCandidate {
        try await check()
        guard case .playback(let occurrenceID) = target else { throw MusicServiceError.unsupported }
        loading = true
        defer { loading = false; publish() }
        let qualities = quality.map { [$0] } ?? MusicQualityPolicy.ordered(settings, automatic: true)
        if let sourceID {
            guard let result = results.first(where: { $0.display.id == sourceID }) else { throw MusicServiceError.notFound }
            return try await prepare(result)
        }
        for tier in qualities {
            if let cached = try await owner.playbackSession.prepareCachedSource(occurrenceID: occurrenceID, quality: tier) {
                if rejected.contains(cached.resolvedSelection.sourceKey) {
                    await owner.playbackSession.discardSource(attemptID: cached.attemptId)
                } else {
                    files.append(.init(id: cached.attemptId, selection: cached.resolvedSelection, title: "本地缓存", delivery: cached.delivery))
                    return cached
                }
            }
            if let hit = try await explore(tier, cached: true, firstOnly: true) { return try await prepare(hit) }
            if let hit = try await explore(tier, cached: false, firstOnly: true) { return try await prepare(hit) }
            if !discovered {
                song = try await owner.discover(song, force: false)
                discovered = true
                options = nil
                if let hit = try await explore(tier, cached: false, firstOnly: true) { return try await prepare(hit) }
            }
        }
        throw MusicServiceError.sourceUnavailable
    }
    private func prepare(_ result: MusicSourceResult) async throws -> MusicPlaybackCandidate {
        try await check()
        guard case .playback(let occurrenceID) = target else { throw MusicServiceError.unsupported }
        return try await owner.playbackSession.prepareSource(occurrenceID: occurrenceID, selection: result.selection, audio: result.audio)
    }
    public func loadMore() async throws -> MusicResolvedSourcesSnapshot {
        try await check()
        loading = true
        defer { loading = false; publish() }
        for quality in MusicQualityPolicy.inspectionQualities {
            _ = try await explore(quality, cached: false, firstOnly: false)
        }
        if !discovered {
            song = try await owner.discover(song, force: false)
            discovered = true
            options = nil
            for quality in MusicQualityPolicy.inspectionQualities { _ = try await explore(quality, cached: false, firstOnly: false) }
        }
        return snapshot()
    }
    public func adopt(sourceID: String) async throws -> MusicPlaybackCandidate {
        guard let result = results.first(where: { $0.display.id == sourceID }) else { throw MusicServiceError.notFound }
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
    public func rejectMedia(_ candidate: MusicPlaybackCandidate) {
        invalidMedia.insert(candidate.url)
        results.removeAll { $0.audio.url == candidate.url }
        publish()
    }
    /// A view/selection lifetime ends immediately; already dispatched probes finish in the resolver's drain lane.
    public func close() {
        closed = true
        let waiting = waiters
        waiters.removeAll()
        for waiter in waiting { waiter.resume() }
        for observer in observers.values { observer.finish() }
        observers.removeAll()
        options = nil
        results = []
        files = []
    }
    func drain() async {
        for task in Array(probes.values) { await task.value }
    }
}
