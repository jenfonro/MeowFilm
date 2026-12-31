// SPDX-License-Identifier: Apache-2.0
// Queue checkpoint and continuation semantics adapted from iWebPlus similar-mode.js.
import Foundation
import MeowDebug
import MeowMusicPlatform

public actor MusicRecommendationService {
    private enum Kind: Sendable, Equatable {
        case fm(MusicHomeAction)
        case similar(MusicSimilarModeProvider)
        var isSimilar: Bool {
            if case .similar = self { return true }
            return false
        }
    }
    private final class Session: Sendable {
        let id = UUID()
        let kind: Kind
        let seed: MusicSong
        let seedEntryID: String?
        let sourceIDs: [String]
        let account: MusicAccountSnapshot
        let authorization = MusicQueueAuthorization()
        let fromHome: Bool
        init(kind: Kind, seed: MusicSong, seedEntryID: String?, sourceIDs: [String],
             account: MusicAccountSnapshot, fromHome: Bool) {
            self.kind = kind
            self.seed = seed
            self.seedEntryID = seedEntryID
            self.sourceIDs = sourceIDs
            self.account = account
            self.fromHome = fromHome
        }
    }
    private let songs: MusicSongService
    private let preferences: MusicPreferencesService
    private let queue: MusicQueueService
    private let platformCatalog: MusicPlatformCatalog
    private let accountSessions: MusicAccountSessionService
    private var session: Session?
    private var candidates: [MusicSong] = []
    private var active = false
    private var continueEnabled = false
    private var offset = 0
    private var exhausted = false
    private var heartbeatContext: MusicSimilarHeartbeatContext?
    private var batches: [MusicQueueSimilarState.Batch] = []
    private var returnQueue: MusicQueueSimilarState.ReturnQueue?
    private var attempted: Set<String> = []
    private var status: MusicSimilarModeSnapshot.Status = .ready
    private var failure: MusicServiceError?
    private var pending: (id: UUID, task: Task<MusicSongPage, Error>)?
    private var retiring: [(id: UUID, task: Task<MusicSongPage, Error>)] = []
    private var metadata: [String: MusicRecommendationMetadata] = [:]
    private struct Proof: Sendable {
        let metadata: MusicRecommendationMetadata
        let session: Session
    }
    private var proofs: [String: Proof] = [:]
    private var boundaries: [UUID: Task<Void, Error>] = [:]
    private var playing: (attempt: String, occurrence: String)?
    private struct PlaybackIdentity: Hashable { let attempt: String; let occurrence: String }
    private var retiredPlaying = Set<PlaybackIdentity>()
    private var observers: [UUID: AsyncStream<Void>.Continuation] = [:]
    private let restoredSnapshotID = UUID()
    private var closed = false

    public init(songs: MusicSongService, preferences: MusicPreferencesService, queue: MusicQueueService,
                platformCatalog: MusicPlatformCatalog, accountSessions: MusicAccountSessionService) {
        self.songs = songs
        self.preferences = preferences
        self.queue = queue
        self.platformCatalog = platformCatalog
        self.accountSessions = accountSessions
    }
    public func changes() -> AsyncStream<Void> {
        let id = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            if closed { continuation.finish(); return }
            observers[id] = continuation
            continuation.onTermination = { [weak self] _ in Task { await self?.removeObserver(id) } }
        }
    }
    private func removeObserver(_ id: UUID) { observers.removeValue(forKey: id) }
    private func publish() { for observer in observers.values { observer.yield(()) } }
    private func retireCurrentSession() {
        session?.authorization.revoke()
        session = nil
        if let pending {
            retiring.append(pending)
            Task {
                _ = await pending.task.result
                retiring.removeAll { $0.id == pending.id }
            }
        }
        pending = nil
        candidates = []
        metadata = [:]
        returnQueue = nil
        active = false
        continueEnabled = false
        offset = 0
        exhausted = false
        heartbeatContext = nil
        batches = []
        attempted = []
        status = .ready
        failure = nil
        playing = nil
        retiredPlaying.removeAll()
    }
    public func retire() {
        retireCurrentSession()
        publish()
    }
    private func ensureLoopMode() throws {
        let settings = try preferences.playbackPreferencesSync()
        if settings.mode != .loop { _ = try preferences.updatePlaybackPreferencesSync(.init(ifRevision: settings.revision, mode: .loop)) }
    }
    private func install(kind: Kind, seed: MusicSong, entry: String?, ids: [String], fromHome: Bool,
                         account suppliedAccount: MusicAccountSnapshot? = nil) async throws -> Session {
        guard !closed else { throw MusicServiceError.closed }
        let authenticated: Bool
        switch kind {
        case .fm: authenticated = false
        case .similar(let provider): authenticated = provider == .heartbeat || provider == .queueRecommendations
        }
        let account: MusicAccountSnapshot
        if let suppliedAccount { account = suppliedAccount }
        else { account = try await accountSessions.acquireSession(platform: .netease, authenticated: authenticated) }
        retireCurrentSession()
        let value = Session(kind: kind, seed: seed, seedEntryID: entry, sourceIDs: ids, account: account, fromHome: fromHome)
        session = value
        return value
    }
    private func nativeID(_ song: MusicSong) -> String? {
        song.sources.first { $0.platform == "wy" && !$0.nativeID.isEmpty }?.nativeID
    }
    private func check(_ value: Session) async throws {
        guard !closed, session === value else { throw MusicServiceError.targetChanged }
        try value.authorization.check()
        try await accountSessions.check(value.account)
    }
    private func request(_ value: Session, state: MusicQueueState) throws -> MusicSimilarModeRequest {
        guard case .similar(let provider) = value.kind else { throw MusicServiceError.invalidRequest }
        switch provider {
        case .heartbeat:
            let last = active ? try state.entries.last.map { try songs.readSongSync($0.songID) }.flatMap(nativeID) : nil
            return .heartbeat(lastID: last ?? nativeID(value.seed), fromHome: value.fromHome, context: heartbeatContext)
        case .songRoaming: return .songRoaming(sourceIDs: value.sourceIDs)
        case .artistRoaming: return .artistRoaming(sourceIDs: value.sourceIDs)
        case .queueRecommendations:
            guard let id = nativeID(value.seed) else { throw MusicServiceError.sourceUnavailable }
            return .songRecommendations(seedID: id, offset: offset)
        }
    }
    private func fetch(_ value: Session) async throws -> [MusicSong] {
        try await check(value)
        let state = try await queue.state()
        let catalog = platformCatalog
        let sessions = accountSessions
        let task: Task<MusicSongPage, Error>
        if let pending { task = pending.task }
        else {
            let runID = UUID()
            switch value.kind {
            case .fm(let action):
                let ids = active ? try state.entries.compactMap { try nativeID(songs.readSongSync($0.songID)) } : []
                task = Task {
                    try await MusicDomainWork.run(runID) {
                        try await sessions.perform(account: value.account) {
                            try await catalog.fm(action, unplaySongIDs: ids)
                        }
                    }
                }
            case .similar:
                let request = try request(value, state: state)
                task = Task {
                    try await MusicDomainWork.run(runID) {
                        try await sessions.perform(account: value.account) { try await catalog.similarMode(request) }
                    }
                }
            }
            pending = (runID, task)
            status = .loading
            failure = nil
            publish()
        }
        do {
            let page = try await task.value
            try await check(value)
            let current = try await queue.state()
            if active {
                guard current.source == state.source else { throw MusicServiceError.targetChanged }
            }
            guard pending != nil else { return candidates }
            let adopted = try songs.adoptSongsSync(page.items, authoritative: true, durable: value.kind.isSimilar, metadataPolicy: preferences.metadataPreferencesSync())
            pending = nil
            offset = page.offset ?? offset
            metadata = Dictionary(page.recommendations.map { ($0.id, $0) }, uniquingKeysWith: { _, new in new })
            heartbeatContext = page.heartbeatContext ?? heartbeatContext
            let known = try current.entries.map { try songs.readSongSync($0.songID) }
            candidates = unique(adopted, excluding: known)
            exhausted = page.hasMore == false
            status = candidates.isEmpty ? .empty : .ready
            publish()
            return candidates
        } catch {
            if session === value {
                pending = nil
                status = .error
                failure = MusicServiceError.sanitized(error)
                publish()
            }
            throw error
        }
    }
    private func fetchBeforeInstall(kind: Kind, seed: MusicSong, ids: [String], fromHome: Bool,
                                    account: MusicAccountSnapshot, state: MusicQueueState) async throws -> (page: MusicSongPage, songs: [MusicSong]) {
        let catalog = platformCatalog
        let page: MusicSongPage
        switch kind {
        case .fm(let action):
            page = try await accountSessions.perform(account: account) {
                try await catalog.fm(action, unplaySongIDs: [])
            }
        case .similar(let provider):
            let request: MusicSimilarModeRequest
            switch provider {
            case .heartbeat:
                request = .heartbeat(lastID: nativeID(seed), fromHome: fromHome, context: nil)
            case .songRoaming: request = .songRoaming(sourceIDs: ids)
            case .artistRoaming: request = .artistRoaming(sourceIDs: ids)
            case .queueRecommendations:
                guard let id = nativeID(seed) else { throw MusicServiceError.sourceUnavailable }
                request = .songRecommendations(seedID: id, offset: 0)
            }
            page = try await accountSessions.perform(account: account) {
                try await catalog.similarMode(request)
            }
        }
        let adopted = try songs.adoptSongsSync(page.items, authoritative: true, durable: kind.isSimilar, metadataPolicy: preferences.metadataPreferencesSync())
        let known = try state.entries.map { try songs.readSongSync($0.songID) }
        let result = unique(adopted, excluding: known)
        guard !result.isEmpty else { throw MusicServiceError.contentUnavailable }
        return (page, result)
    }
    private func apply(_ page: MusicSongPage, songs rows: [MusicSong]) {
        offset = page.offset ?? 0
        metadata = Dictionary(page.recommendations.map { ($0.id, $0) }, uniquingKeysWith: { _, new in new })
        heartbeatContext = page.heartbeatContext
        exhausted = page.hasMore == false
        candidates = rows
        status = .ready
        publish()
    }
    private func unique(_ incoming: [MusicSong], excluding existing: [MusicSong]) -> [MusicSong] {
        var known = existing
        return incoming.filter { song in
            guard !known.contains(where: { old in
                old.songID == song.songID || old.sources.contains { source in song.sources.contains { $0.sourceKey == source.sourceKey } } ||
                    old.recording.matches(song.recording)
            }) else { return false }
            known.append(song)
            return true
        }
    }
    public func fmPreview(_ action: MusicHomeAction) async throws -> MusicFMPreview {
        let account = try await accountSessions.acquireSession(platform: .netease, authenticated: false)
        let catalog = platformCatalog
        let page = try await accountSessions.perform(account: account) { try await catalog.fm(action, preview: true) }
        return .init(artwork: page.artwork, authorization: .init())
    }
    private func fmScope(_ account: MusicAccountSnapshot) -> String {
        account.userID.map { "wy-fm:" + musicSHA256Hex($0) } ?? "wy-fm:guest"
    }
    public func rememberedFM() async throws -> MusicHomeAction {
        let account = try await accountSessions.acquireSession(platform: .netease, authenticated: false)
        return try preferences.rememberedFMSync(scope: fmScope(account))
    }
    public func startFM(_ action: MusicHomeAction, continueEnabled: Bool = true,
                        intent: MusicQueueAuthorization) async throws -> MusicQueueState {
        guard action.isPersonalFM else { throw MusicServiceError.invalidRequest }
        let before = try await queue.state()
        let account = try await accountSessions.acquireSession(platform: .netease, authenticated: false)
        let kind = Kind.fm(action)
        let fetched = try await fetchBeforeInstall(kind: kind, seed: .init(), ids: [], fromHome: true,
            account: account, state: before)
        try ensureLoopMode()
        let value = try await install(kind: kind, seed: .init(), entry: nil, ids: [], fromHome: true, account: account)
        apply(fetched.page, songs: fetched.songs)
        try await check(value)
        let result = try await queue.replace(songs: fetched.songs, context: .init(sourceTitle: "私人 FM", sourceType: "fm",
            platform: "wy", remoteSession: value.id.uuidString.lowercased()), expectedRevision: before.revision, intent: intent)
        try preferences.saveFMSelectionSync(action, scope: fmScope(value.account))
        try retainProofs(result, session: value, addedIDs: Set(result.entries.map(\.id)))
        active = true
        self.continueEnabled = continueEnabled
        candidates = []
        publish()
        if continueEnabled && !exhausted && result.entries.count < 3 {
            scheduleFMPrefetch(value, targetCount: 3)
        }
        return result
    }
    private func scheduleFMPrefetch(_ value: Session, targetCount: Int) {
        let id = UUID()
        boundaries[id] = Task {
            defer { boundaries.removeValue(forKey: id) }
            try await MusicDomainWork.run(id) {
                for _ in 0..<2 {
                    guard !closed, session === value, continueEnabled, !exhausted,
                          try preferences.playbackPreferencesSync().mode == .loop else { return }
                    let current = try await queue.state()
                    guard current.entries.count < targetCount else { return }
                    let fetched = try await fetch(value)
                    guard !closed, session === value, continueEnabled, !exhausted, !fetched.isEmpty,
                          try preferences.playbackPreferencesSync().mode == .loop else { return }
                    let latest = try await queue.state()
                    guard latest.entries.count < targetCount, continueEnabled,
                          try preferences.playbackPreferencesSync().mode == .loop else { return }
                    _ = try await append(value, state: latest)
                    publish()
                }
            }
        }
    }
    public func fmPlaybackSnapshot() -> MusicFMPlaybackSnapshot? {
        guard let session, case .fm(let action) = session.kind else { return nil }
        return .init(id: session.id, action: action, continueEnabled: continueEnabled,
            loading: pending != nil, error: failure, errorID: failure == nil ? nil : session.id, exhausted: exhausted)
    }
    public func startSimilarMode(_ start: MusicSimilarModeStart) async throws -> MusicSimilarModeResult {
        let state = try await queue.state()
        let current = state.entries.first { $0.id == state.currentID }
        var seed = try current.map { try songs.readSongSync($0.songID) } ?? MusicSong()
        let provider: MusicSimilarModeProvider
        let ids: [String]
        let fromHome: Bool
        switch start {
        case .heartbeat:
            provider = .heartbeat
            ids = []
            fromHome = true
            seed = MusicSong()
        case .heartbeatSong(let id):
            provider = .heartbeat
            ids = [id]
            fromHome = true
            if nativeID(seed) != id {
                let rows = try await platformCatalog.songs(platform: .netease, ids: [id])
                guard let first = try songs.adoptSongsSync(rows, durable: true, metadataPolicy: preferences.metadataPreferencesSync()).first else { throw MusicServiceError.notFound }
                seed = first
            }
        case .recommendations(let occurrence, let revision), .currentHeartbeat(let occurrence, let revision):
            guard state.currentID == occurrence, state.revision == revision else { throw MusicServiceError.staleRevision }
            if case .recommendations = start { provider = .queueRecommendations } else { provider = .heartbeat }
            guard let id = nativeID(seed) else { throw MusicServiceError.sourceUnavailable }
            ids = [id]
            fromHome = false
        case .songRoaming(let sourceIDs, let name):
            provider = .songRoaming
            ids = sourceIDs
            fromHome = true
            seed = .init(title: name)
        case .artistRoaming(let sourceIDs, let name):
            provider = .artistRoaming
            ids = sourceIDs
            fromHome = true
            seed = .init(title: name)
        }
        let checkpoint = MusicQueueSimilarState.ReturnQueue(entries: state.entries, currentID: state.currentID,
            priority: state.priority, history: state.history, source: state.source)
        let kind = Kind.similar(provider)
        let authenticated = provider == .heartbeat || provider == .queueRecommendations
        let account = try await accountSessions.acquireSession(platform: .netease, authenticated: authenticated)
        let fetched = try await fetchBeforeInstall(kind: kind, seed: seed, ids: ids, fromHome: fromHome,
            account: account, state: state)
        let currentState = try await queue.state()
        guard currentState.revision == state.revision, currentState.currentID == state.currentID else {
            throw currentState.currentID == state.currentID ? MusicServiceError.staleRevision : MusicServiceError.targetChanged
        }
        try ensureLoopMode()
        let value = try await install(kind: kind, seed: seed,
            entry: start == .heartbeat ? nil : current?.id, ids: ids, fromHome: fromHome, account: account)
        returnQueue = provider == .heartbeat || provider == .queueRecommendations ? checkpoint : nil
        apply(fetched.page, songs: fetched.songs)
        return try await enterSimilarMode(expectedRevision: state.revision)
    }
    public func previewSimilarMode() async throws -> MusicSimilarModeSnapshot? {
        let state = try await queue.state()
        guard let entry = state.entries.first(where: { $0.id == state.currentID }),
              entry.context.collectionId == "favorites" || entry.context.sourceId == "favorites" else { return nil }
        let seed = try songs.readSongSync(entry.songID)
        guard let id = nativeID(seed) else { return nil }
        if let session, case .similar = session.kind,
           active || session.seedEntryID == entry.id { return try await similarModeSnapshot() }
        let value = try await install(kind: .similar(.heartbeat), seed: seed, entry: entry.id, ids: [id], fromHome: false)
        returnQueue = .init(entries: state.entries, currentID: state.currentID,
            priority: state.priority, history: state.history, source: state.source)
        _ = try await fetch(value)
        return try await similarModeSnapshot()
    }
    public func enterSimilarMode(expectedRevision: Int) async throws -> MusicSimilarModeResult {
        guard let session, case .similar(let provider) = session.kind else { throw MusicServiceError.targetChanged }
        try await check(session)
        guard !candidates.isEmpty else { throw MusicServiceError.contentUnavailable }
        let before = try await queue.state()
        guard before.revision == expectedRevision else { throw MusicServiceError.staleRevision }
        try ensureLoopMode()
        let seed = session.fromHome ? nil : before.entries.first { $0.id == session.seedEntryID }
        let rows = seed.map { seed in candidates.filter { $0.songID != seed.songID } } ?? candidates
        let context = MusicPlayContext(sourceTitle: provider == .heartbeat ? "心动" : "推荐",
            sourceType: provider.rawValue, platform: "wy", similarBasedOnSongId: session.seed.songID.isEmpty ? nil : session.seed.songID,
            similarProvider: provider.rawValue)
        var entries = rows.enumerated().map {
            MusicQueueEntry(id: "entry-\(before.serial + $0.offset + 1)", songID: $0.element.songID, context: context)
        }
        if let seed { entries.insert(seed, at: 0) }
        let result = try await queue.replaceEntries(entries, startIndex: 0, source: context,
            expectedRevision: expectedRevision, serial: before.serial + rows.count)
        try retainProofs(result, session: session, addedIDs: Set(entries.filter { $0.id != seed?.id }.map(\.id)))
        active = true
        continueEnabled = true
        candidates = []
        let saved = try await persist(result)
        publish()
        return .init(state: saved, action: seed == nil ? .playCurrent : .keepCurrent)
    }
    public func playSimilarCandidate(snapshotID: UUID, candidateID: String) async throws -> MusicSimilarModeResult {
        guard let session, session.id == snapshotID,
              let index = candidates.indices.first(where: { candidateID == "\(session.id):\($0)" }) else { throw MusicServiceError.targetChanged }
        candidates = Array(candidates[index...]) + Array(candidates[..<index])
        let state = try await queue.state()
        return try await enterSimilarMode(expectedRevision: state.revision)
    }
    public func previewQueueRecommendations() async throws -> MusicQueueRecommendationSnapshot? {
        let state = try await queue.state()
        guard state.source?.sourceType == "search-song", let entry = state.entries.first(where: { $0.id == state.source?.seedEntryId }) else { return nil }
        if session == nil {
            guard playing?.occurrence == entry.id else { return nil }
            let seed = try songs.readSongSync(entry.songID)
            guard let id = nativeID(seed) else { return nil }
            let value = try await install(kind: .similar(.queueRecommendations), seed: seed, entry: entry.id, ids: [id], fromHome: false)
            _ = try await fetch(value)
        }
        return try await queueRecommendationSnapshot()
    }
    public func queueRecommendationSnapshot() async throws -> MusicQueueRecommendationSnapshot? {
        guard let session, session.kind == .similar(.queueRecommendations) else { return nil }
        return .init(id: session.id, status: status, currentEntryID: try await queue.state().currentID ?? "",
            continueEnabled: continueEnabled, candidates: candidates.enumerated().map { .init(id: "\(session.id):\($0.offset)", song: $0.element) },
            exhausted: exhausted, error: failure, canRetry: pending == nil && (failure != nil || exhausted), active: active,
            errorID: failure == nil ? nil : session.id)
    }
    public func playQueueRecommendation(snapshotID: UUID, candidateID: String) async throws -> MusicSimilarModeResult {
        guard let session, session.id == snapshotID, session.kind == .similar(.queueRecommendations),
              let index = candidates.indices.first(where: { candidateID == "\(session.id):\($0)" }) else { throw MusicServiceError.targetChanged }
        let target = candidates[index].songID
        let before = try await queue.state()
        let appended = try await append(session, state: before)
        guard let selected = appended.entries.first(where: { $0.songID == target })?.id else {
            throw MusicServiceError.targetChanged
        }
        let result = try await queue.selectEntry(selected, expectedRevision: appended.revision)
        return .init(state: result, action: .playCurrent)
    }
    public func restore() async throws {
        guard session == nil else { return }
        let before = try await queue.state()
        guard let saved = before.similar,
              let provider = MusicSimilarModeProvider(rawValue: saved.provider) else { return }
        let account: MusicAccountSnapshot
        do {
            account = try await accountSessions.acquireSession(platform: .netease,
                authenticated: provider == .heartbeat || provider == .queueRecommendations)
            guard (account.scope ?? "guest:wy") == saved.similarScope else { throw MusicServiceError.staleAccess }
        } catch {
            let failure = MusicServiceError.sanitized(error)
            guard failure.isAuthenticationFailure || failure == .staleAccess else { throw error }
            var cleared = before
            cleared.similar = nil
            _ = try await queue.updateState(cleared, expectedRevision: before.revision)
            return
        }
        guard try await queue.state().similar == saved else { throw MusicServiceError.targetChanged }
        let seed = try saved.seedSongID.map(songs.readSongSync) ?? MusicSong(title: saved.seedTitle)
        session = Session(kind: .similar(provider), seed: seed, seedEntryID: saved.seedEntryID,
            sourceIDs: saved.sourceIDs, account: account, fromHome: saved.fromHome)
        active = true
        let settings = try preferences.playbackPreferencesSync()
        continueEnabled = saved.continueEnabled && settings.mode == .loop
        offset = saved.offsetVal
        exhausted = saved.exhausted
        returnQueue = saved.returnQueue
        batches = saved.batches
        attempted = Set(saved.attempted)
        if let playlist = saved.providerPID, let seed = saved.providerSID, let count = saved.providerCount {
            heartbeatContext = .init(playlistID: playlist, seedID: seed, count: count)
        }
        guard let restoredStatus = MusicSimilarModeSnapshot.Status(rawValue: saved.status) else { throw MusicServiceError.corruptStorage }
        status = restoredStatus
    }
    public func similarModeSnapshot() async throws -> MusicSimilarModeSnapshot? {
        let state = try await queue.state()
        if session == nil, let saved = state.similar {
            guard let provider = MusicSimilarModeProvider(rawValue: saved.provider) else { throw MusicServiceError.corruptStorage }
            let seed = try saved.seedSongID.map(songs.readSongSync) ?? .init(title: saved.seedTitle)
            return .init(id: restoredSnapshotID, active: true, status: .ready, seed: seed, seedEntryID: saved.seedEntryID,
                continueEnabled: false, candidates: [], batches: [], sourceIDs: saved.sourceIDs, fromHome: saved.fromHome,
                provider: provider, error: nil, canRetry: false)
        }
        guard let session, case .similar(let provider) = session.kind else { return nil }
        return .init(id: session.id, active: active, status: status, seed: session.seed, seedEntryID: session.seedEntryID,
            continueEnabled: continueEnabled, candidates: candidates.enumerated().map { .init(id: "\(session.id):\($0.offset)", song: $0.element) },
            batches: batches.map { .init(id: $0.id, basedOn: session.seed, provider: provider, entryIDs: $0.entryIDs) },
            sourceIDs: session.sourceIDs, fromHome: session.fromHome, provider: provider,
            error: failure, canRetry: pending == nil && (failure != nil || exhausted), errorID: failure == nil ? nil : session.id, exhausted: exhausted)
    }
    private func persist(_ state: MusicQueueState) async throws -> MusicQueueState {
        guard let session, active, case .similar(let provider) = session.kind else { return state }
        var next = state
        next.similar = .init(seedSongID: session.seed.songID.isEmpty ? nil : session.seed.songID,
            seedTitle: session.seed.title, seedEntryID: session.seedEntryID, fromHome: session.fromHome,
            provider: provider.rawValue, continueEnabled: continueEnabled, offsetVal: offset, exhausted: exhausted,
            similarScope: session.account.scope ?? "guest:wy", status: status.rawValue,
            providerPID: heartbeatContext?.playlistID, providerSID: heartbeatContext?.seedID, providerCount: heartbeatContext?.count,
            returnQueue: returnQueue, sourceIDs: session.sourceIDs, attempted: attempted.sorted(), batches: batches)
        return try await queue.updateState(next, expectedRevision: state.revision)
    }
    public func exitSimilarMode() async throws -> MusicSimilarModeResult {
        let old = try await queue.state()
        guard let checkpoint = returnQueue ?? old.similar?.returnQueue else {
            retireCurrentSession()
            return .init(state: old, action: .keepCurrent)
        }
        var next = old
        next.entries = checkpoint.entries
        next.currentID = checkpoint.currentID
        next.priority = checkpoint.priority
        next.history = checkpoint.history
        next.source = checkpoint.source
        next.failed = []
        next.similar = nil
        if let current = old.entries.first(where: { $0.id == old.currentID }) {
            let duplicates = Set(next.entries.filter { $0.songID == current.songID }.map(\.id))
            next.priority.removeAll { duplicates.contains($0) }
            next.history.removeAll { duplicates.contains($0) }
            if let index = next.entries.firstIndex(where: { $0.songID == current.songID }) {
                next.entries[index] = current
            } else {
                let anchor = next.entries.firstIndex { $0.id == checkpoint.currentID } ?? -1
                next.entries.insert(current, at: anchor + 1)
            }
            next.currentID = current.id
        }
        let result = try await queue.updateState(next, expectedRevision: old.revision)
        retireCurrentSession()
        returnQueue = nil
        publish()
        return .init(state: result, action: result.currentID == old.currentID ? .keepCurrent : .restoreOnly)
    }
    public func setContinue(_ enabled: Bool, sessionID: UUID) async throws {
        if session == nil && sessionID == restoredSnapshotID { try await restore() }
        guard let session, session.id == sessionID else { throw MusicServiceError.targetChanged }
        try await check(session)
        let previousContinue = continueEnabled
        if enabled { try ensureLoopMode() }
        continueEnabled = enabled
        var state = try await queue.state()
        do { state = try await persist(state) }
        catch { continueEnabled = previousContinue; throw error }
        publish()
        guard enabled, let current = state.entries.first(where: { $0.id == state.currentID }),
              state.entries.last(where: { !state.failed.contains($0.id) })?.id == current.id else { return }
        if !candidates.isEmpty { do { _ = try await append(session, state: state) } catch { return } }
        else { schedule(session, occurrenceID: current.id, preview: false) }
    }
    @discardableResult
    private func append(_ value: Session, state: MusicQueueState) async throws -> MusicQueueState {
        try await check(value)
        guard continueEnabled, try preferences.playbackPreferencesSync().mode == .loop else {
            throw MusicServiceError.staleRevision
        }
        let type: String
        switch value.kind {
        case .fm: type = "fm"
        case .similar(let provider): type = provider.rawValue
        }
        let next = try await queue.append(songs: candidates,
            context: .init(sourceTitle: state.source?.sourceTitle, sourceType: type, platform: "wy",
                similarBasedOnSongId: value.seed.songID.isEmpty ? nil : value.seed.songID, similarProvider: type),
            expectedRevision: state.revision, intent: value.authorization)
        if case .similar = value.kind {
            batches.append(.init(id: "batch-\(batches.count + 1)", basedOnSongID: value.seed.songID.isEmpty ? nil : value.seed.songID,
                basedOnTitle: value.seed.title, provider: type, entryIDs: Array(next.entries.dropFirst(state.entries.count)).map(\.id)))
        }
        try retainProofs(next, session: value, addedIDs: Set(next.entries.dropFirst(state.entries.count).map(\.id)))
        active = true
        candidates = []
        return try await persist(next)
    }
    private func retainProofs(_ state: MusicQueueState, session: Session, addedIDs: Set<String>) throws {
        let ids = Set(state.entries.map(\.id))
        proofs = proofs.filter { ids.contains($0.key) }
        for entry in state.entries where addedIDs.contains(entry.id) {
            let song = try songs.readSongSync(entry.songID)
            if let id = nativeID(song), let value = metadata[id] {
                proofs[entry.id] = .init(metadata: value, session: session)
            }
        }
    }
    public func feedbackTarget(occurrenceID: String, nativeID: String, automatic: Bool) async throws -> MusicPlaybackFeedbackTarget? {
        let state = try await queue.state()
        let ids = Set(state.entries.map(\.id))
        proofs = proofs.filter { ids.contains($0.key) }
        guard let proof = proofs[occurrenceID], proof.metadata.id == nativeID,
              proof.session.authorization.isActive else { return nil }
        try await accountSessions.check(proof.session.account)
        let value = proof.metadata
        let kind: MusicPlaybackFeedbackOrigin.Kind
        let action: MusicHomeAction?
        switch proof.session.kind {
        case .fm(let configuration):
            kind = .fm
            action = configuration
        case .similar(let provider):
            kind = provider == .heartbeat ? .heartbeat : provider == .queueRecommendations ? .recommendations : .similar
            action = provider == .heartbeat ? heartbeatContext.map { .heartbeatSong(songID: $0.seedID) } : nil
        }
        return .init(platform: .netease, nativeID: nativeID, source: value.feedbackSource,
            sourceID: value.feedbackSourceID, algorithm: value.algorithm, automatic: automatic,
            origin: .init(kind: kind, platform: .netease, action: action, seedIDs: proof.session.sourceIDs))
    }
    public func consumeBufferedCandidates(expectedRevision: Int) async throws -> (consumed: Bool, revision: Int) {
        guard let value = session, continueEnabled,
              try preferences.playbackPreferencesSync().mode == .loop else { return (false, expectedRevision) }
        try await check(value)
        let state = try await queue.state()
        guard state.revision == expectedRevision, session === value else { return (false, state.revision) }
        guard !candidates.isEmpty else {
            if exhausted {
                continueEnabled = false
                let updated = try await persist(state)
                publish()
                return (false, updated.revision)
            }
            return (false, state.revision)
        }
        let updated = try await append(value, state: state)
        publish()
        return (updated.revision != state.revision, updated.revision)
    }

    public func prefetchTail() async {
        guard let value = session, continueEnabled, !exhausted, pending == nil,
              (try? preferences.playbackPreferencesSync().mode) == .loop else { return }
        let occurrenceID = playing?.occurrence ?? ""
        schedule(value, occurrenceID: occurrenceID, preview: false)
    }

    /// Triggers continuation prefetch when source resolution or playback fails on a continuing session.
    public func recordPlaybackFailure(occurrenceID: String) async throws {
        let state = try await queue.state()
        guard let value = session, continueEnabled, !exhausted, pending == nil,
              state.currentID == occurrenceID,
              try preferences.playbackPreferencesSync().mode == .loop else { return }
        let lastEligible = state.entries.last(where: { !state.failed.contains($0.id) })?.id
        let atTail = lastEligible == nil || lastEligible == occurrenceID || state.entries.last?.id == occurrenceID
        guard atTail else { return }
        let boundary = occurrenceID + ":fail:" + String(offset)
        guard attempted.insert(boundary).inserted else { return }
        schedule(value, occurrenceID: occurrenceID, preview: false)
    }

    /// A fact schedules work without delaying the already admitted audio attempt.
    public func record(_ fact: MusicPlaybackFact) async throws {
        if fact.kind == .failed {
            try await recordPlaybackFailure(occurrenceID: fact.occurrenceId)
            return
        }
        guard fact.kind == .playing || fact.kind == .ended else { return }
        let playingKey = PlaybackIdentity(attempt: fact.attemptId, occurrence: fact.occurrenceId)
        let belongsToPlaying = playing?.attempt == fact.attemptId && playing?.occurrence == fact.occurrenceId ||
            fact.kind == .ended && retiredPlaying.contains(playingKey)
        if fact.kind == .playing {
            guard playing?.attempt != fact.attemptId || playing?.occurrence != fact.occurrenceId else { return }
            if let playing { retiredPlaying.insert(.init(attempt: playing.attempt, occurrence: playing.occurrence)) }
            let sameOccurrence = playing?.occurrence == fact.occurrenceId
            playing = (fact.attemptId, fact.occurrenceId)
            if sameOccurrence { return }
        }
        if fact.kind == .ended, !belongsToPlaying { return }
        if fact.kind == .ended { retiredPlaying.remove(playingKey) }
        let state = try await queue.state()
        if session == nil, fact.kind == .playing,
           (try await accountSessions.snapshot(platform: .netease)).status.phase == .signedIn,
           state.source?.sourceType == "search-song", state.source?.seedEntryId == fact.occurrenceId,
           let entry = state.entries.first(where: { $0.id == fact.occurrenceId }) {
            let seed = try songs.readSongSync(entry.songID)
            if let id = nativeID(seed) {
                let value = try await install(kind: .similar(.queueRecommendations), seed: seed, entry: entry.id, ids: [id], fromHome: false)
                playing = (fact.attemptId, fact.occurrenceId)
                schedule(value, occurrenceID: fact.occurrenceId, preview: true)
            }
            return
        }
        guard let value = session, continueEnabled, !exhausted, pending == nil,
              (fact.kind == .ended || state.currentID == fact.occurrenceId),
              try preferences.playbackPreferencesSync().mode == .loop else { return }
        let tail = state.entries.last(where: { !state.failed.contains($0.id) })?.id == fact.occurrenceId
        let remaining = state.entries.drop(while: { $0.id != fact.occurrenceId }).filter { !state.failed.contains($0.id) }.count
        let fmPrefetch = { if case .fm = value.kind { return remaining < 3 }; return false }()
        guard tail || fmPrefetch else { return }
        let boundary = fact.occurrenceId + ":" + String(offset)
        guard attempted.insert(boundary).inserted else { return }
        schedule(value, occurrenceID: fact.occurrenceId, preview: fmPrefetch && !tail)
    }
    private func schedule(_ value: Session, occurrenceID: String, preview: Bool) {
        let id = UUID()
        boundaries[id] = Task {
            defer { boundaries.removeValue(forKey: id) }
            try await MusicDomainWork.run(id) {
            do {
                if candidates.isEmpty { _ = try await fetch(value) }
                guard !preview, continueEnabled, session === value,
                      try preferences.playbackPreferencesSync().mode == .loop else { return }
                let current = try await queue.state()
                let lastEligible = current.entries.last(where: { !current.failed.contains($0.id) })?.id
                let atTail = lastEligible == nil || lastEligible == occurrenceID || current.entries.last?.id == occurrenceID
                guard current.currentID == occurrenceID, atTail else { return }
                if !candidates.isEmpty { _ = try await append(value, state: current) }
                publish()
            } catch {
                DebugRuntime.logError(.musicPlayback, sub: "recommendations", event: "boundary.failed", error: error)
                throw error
            }
            }
        }
    }
    public func retry(sessionID: UUID) async throws {
        guard let session, session.id == sessionID else { throw MusicServiceError.targetChanged }
        exhausted = false
        _ = try await fetch(session)
    }
    public func revoke(platform: MusicAccountPlatform) async {
        if session?.account.platform == platform { retireCurrentSession() }
        proofs = proofs.filter { $0.value.session.account.platform != platform }
        for (id, task) in Array(boundaries) {
            task.cancel()
            if !MusicDomainWork.runIDs.contains(id) { _ = await task.result }
        }
        for work in retiring {
            work.task.cancel()
            if !MusicDomainWork.runIDs.contains(work.id) { _ = await work.task.result }
        }
        retiring.removeAll()
        publish()
    }
    public func close() async {
        closed = true
        retireCurrentSession()
        proofs.removeAll()
        for (id, task) in Array(boundaries) {
            task.cancel()
            if !MusicDomainWork.runIDs.contains(id) { _ = await task.result }
        }
        for work in retiring {
            work.task.cancel()
            if !MusicDomainWork.runIDs.contains(work.id) { _ = await work.task.result }
        }
        retiring.removeAll()
        for observer in observers.values { observer.finish() }
        observers.removeAll()
    }
}
