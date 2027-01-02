#if os(iOS)
import Combine
import Foundation
import UIKit
import MeowDebug
import MeowMusicFeature
import MeowMusicNativeService
import MeowMusicPlatform
import MeowPlayback
import MeowRuntime
import MeowStorage
import MeowUI

/// App-level multi-backend synchronization & multi-user coordinator.
/// Owns outbox push serialization, remote apply dispatch, shared VIP cookie pool,
/// admin shared config publishing, and 5-page cross-device music handoff detection.
@MainActor
final class SyncCoordinator: ObservableObject {
    @Published private(set) var profile: SyncProfileDTO?
    @Published private(set) var isBusy = false
    @Published private(set) var lastError: String?

    let client: SyncRuntimeClient
    private weak var assembly: MeowfilmAssembly?
    private let resources: MeowfilmResources

    var isHandoffPageEligible: (@MainActor () -> Bool)?
    var onPromptMusicHandoff: (@MainActor (SyncQueueSlotDTO, @escaping @MainActor (_ presented: Bool) -> Void) -> Void)?

    private var closed = false
    private var wasInBackground = false
    private var hasCheckedColdStartHandoff = false
    private var consumedHandoffKey: String?
    private var isProbingMusicHandoff = false
    private var isPresentingMusicHandoffPrompt = false
    private var isPushing = false
    private var pushRequestedAgain = false
    private var pushTask: Task<Void, Never>?
    private var throttledWakeTask: Task<Void, Never>?
    private var queueUploadTask: Task<Void, Never>?
    private var queueHeartbeatTask: Task<Void, Never>?
    private var subscriptions: Set<AnyCancellable> = []
    private var lifecycleObservers: [NSObjectProtocol] = []
    private var lifecycleTail: Task<Void, Never>?

    private func runLifecycleSerialized<T: Sendable>(_ operation: @escaping @MainActor () async throws -> T) async throws -> T {
        let previous = lifecycleTail
        let task = Task<T, Error> { @MainActor in
            await previous?.value
            return try await operation()
        }
        lifecycleTail = Task<Void, Never> { @MainActor in
            _ = await task.result
        }
        return try await task.value
    }

    private static let adminSharedConfigKeys = [
        "film_scraper",
        "film_cat_sources",
        "film_pan_accounts",
        "music_sources",
        "novel_sources",
    ]

    private static func isAccountIdentityChanged(_ error: Error) -> Bool {
        guard let httpError = error as? RuntimeHTTPError,
              case .remote(let code) = httpError else { return false }
        return code == "ACCOUNT_IDENTITY_CHANGED"
    }

    private func handleAccountIdentityChangedIfNeeded(_ error: Error) async {
        guard Self.isAccountIdentityChanged(error) else { return }
        throttledWakeTask?.cancel(); throttledWakeTask = nil
        queueUploadTask?.cancel(); queueUploadTask = nil
        queueHeartbeatTask?.cancel(); queueHeartbeatTask = nil
        consumedHandoffKey = nil
        try? await resources.music.officialAudio.clearSharedLeases()
        if let updated = try? await client.getProfile() {
            profile = updated
        }
        lastError = "同步账号身份已变更，已自动断开，请重新登录连接"
    }

    var isServerStandardUser: Bool {
        profile?.isServerStandardUser ?? false
    }

    var isServerAdmin: Bool {
        profile?.isServerAdmin ?? false
    }

    init(assembly: MeowfilmAssembly, resources: MeowfilmResources) {
        self.assembly = assembly
        self.resources = resources
        self.client = SyncRuntimeClient { [scriptSession = resources.scriptSession] in
            try await scriptSession.connection()
        }
    }

    func start() {
        guard !closed else { return }

        SyncOutboxWriter.setMutationHandler { [weak self] domain in
            Task { @MainActor [weak self] in
                self?.handleLocalMutation(domain: domain)
            }
        }

        Task { [weak self] in
            guard let self else { return }
            await self.resources.accountSessions.setOnShareableAccountsChanged { [weak self] in
                await self?.publishOwnShareableMusicCookies()
            }
        }

        bindMusicQueueObservers()
        bindLifecycleObservers()

        Task { @MainActor [weak self] in
            guard let self, !self.closed else { return }
            do {
                let loaded = try await self.client.getProfile()
                guard !self.closed else { return }
                self.profile = loaded
                if loaded.enabled && !loaded.pendingInitialConnection {
                    await self.scheduleNextPendingOutboxWake()
                    await self.triggerSyncOnLifecycle(isColdStart: true)
                }
            } catch {
                DebugRuntime.logError(.runtimeBridge, sub: "sync.coordinator", event: "start.profile.failed", error: error)
            }
        }
    }

    func close() async {
        guard !closed else { return }
        closed = true
        SyncOutboxWriter.setMutationHandler(nil)
        await resources.accountSessions.setOnShareableAccountsChanged(nil)
        for observer in lifecycleObservers { NotificationCenter.default.removeObserver(observer) }
        lifecycleObservers.removeAll()
        subscriptions.removeAll()
        throttledWakeTask?.cancel(); throttledWakeTask = nil
        queueUploadTask?.cancel(); queueUploadTask = nil
        queueHeartbeatTask?.cancel(); queueHeartbeatTask = nil
        consumedHandoffKey = nil
        isPresentingMusicHandoffPrompt = false
        // Report isPlaying: false on normal shutdown if sync was enabled.
        if profile?.enabled == true {
            await uploadCurrentQueue(forceNotPlaying: true)
        }
        await pushTask?.value
        pushTask = nil
        await lifecycleTail?.value
        lifecycleTail = nil
        try? await resources.music.officialAudio.clearSharedLeases()
    }

    // MARK: - Lifecycle & Queue Observation

    private func bindLifecycleObservers() {
        let center = NotificationCenter.default
        lifecycleObservers.append(center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.closed else { return }
                self.wasInBackground = true
                Task { [weak self] in
                    try? await self?.client.setAppForeground(false)
                }
            }
        })
        lifecycleObservers.append(center.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.closed else { return }
                let returningFromBackground = self.wasInBackground
                self.wasInBackground = false
                Task { [weak self] in
                    guard let self, !self.closed else { return }
                    try? await self.client.setAppForeground(true)
                    if returningFromBackground, self.profile?.enabled == true, self.profile?.pendingInitialConnection == false {
                        await self.triggerSyncOnLifecycle(isColdStart: false)
                    }
                }
            }
        })
    }

    private func bindMusicQueueObservers() {
        guard let music = assembly?.music else { return }
        Publishers.MergeMany([
            music.queue.$queueState.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            music.playback.$phase.removeDuplicates().dropFirst().map { _ in () }.eraseToAnyPublisher(),
        ])
        .receive(on: RunLoop.main)
        .sink { [weak self] in
            self?.handleMusicQueueOrPlaybackChanged()
        }
        .store(in: &subscriptions)
    }

    private func handleMusicQueueOrPlaybackChanged() {
        guard !closed, profile?.enabled == true, profile?.pendingInitialConnection == false,
              let music = assembly?.music else { return }
        let phase = music.playback.phase
        if phase == .playing {
            startQueueHeartbeatIfNeeded()
            scheduleDebouncedQueueUpload(immediateNotPlaying: false)
        } else {
            queueHeartbeatTask?.cancel()
            queueHeartbeatTask = nil
            // Pause / stop / idle -> report isPlaying: false immediately (still debounced minimally or immediate).
            scheduleDebouncedQueueUpload(immediateNotPlaying: phase == .paused || phase == .idle || phase == .ended)
        }
    }

    private func startQueueHeartbeatIfNeeded() {
        guard queueHeartbeatTask == nil else { return }
        queueHeartbeatTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(300)) } catch { return }
                guard let self, !self.closed, self.assembly?.music?.playback.phase == .playing else { return }
                await self.uploadCurrentQueue(forceNotPlaying: false)
            }
        }
    }

    private func scheduleDebouncedQueueUpload(immediateNotPlaying: Bool) {
        queueUploadTask?.cancel()
        queueUploadTask = Task { @MainActor [weak self] in
            if !immediateNotPlaying {
                do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            }
            guard let self, !self.closed else { return }
            await self.uploadCurrentQueue(forceNotPlaying: immediateNotPlaying)
        }
    }

    private func uploadCurrentQueue(forceNotPlaying: Bool) async {
        guard let assembly, profile?.enabled == true, profile?.pendingInitialConnection == false else { return }
        guard let projected = SyncNativeStoreBridge.projectCurrentQueue(assembly: assembly) else { return }
        let nowMs = SyncOutboxWriter.nowMillis()
        do {
            _ = try await client.putQueue(
                platform: "ios",
                isPlaying: forceNotPlaying ? false : projected.isPlaying,
                currentEntryId: projected.currentEntryId,
                currentTrackTitle: projected.currentTrackTitle,
                currentTrackArtist: projected.currentTrackArtist,
                trackCount: projected.trackCount,
                updatedAtMs: nowMs,
                payload: projected.payload
            )
        } catch {
            await handleAccountIdentityChangedIfNeeded(error)
            DebugRuntime.logError(.runtimeBridge, sub: "sync.queue", event: "put.failed", error: error)
        }
    }

    // MARK: - Local Mutation Handling & Single-Flight Push

    private func handleLocalMutation(domain: String) {
        guard !closed, let profile, profile.enabled, !profile.pendingInitialConnection else { return }
        if domain == "novel_book.throttled" {
            Task { @MainActor [weak self] in
                await self?.scheduleNextPendingOutboxWake()
            }
            return
        }
        schedulePush()
    }

    private func scheduleNextPendingOutboxWake(allowImmediatePush: Bool = true) async {
        guard !closed, profile?.enabled == true, profile?.pendingInitialConnection == false else {
            throttledWakeTask?.cancel()
            throttledWakeTask = nil
            return
        }
        let nowMs = SyncOutboxWriter.nowMillis()
        let nextMs = try? await SyncNativeStoreBridge.nextPendingAvailableAtMs(database: resources.database)
        throttledWakeTask?.cancel()
        throttledWakeTask = nil
        guard let nextMs else { return }
        if nextMs <= nowMs {
            if allowImmediatePush {
                schedulePush()
            }
            return
        }
        let delayMs = max(200, nextMs - nowMs + 100)
        throttledWakeTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(delayMs)) } catch { return }
            guard let self, !self.closed, !Task.isCancelled else { return }
            self.throttledWakeTask = nil
            self.schedulePush()
        }
    }

    func schedulePush() {
        guard !closed, profile?.enabled == true, profile?.pendingInitialConnection == false else { return }
        if isPushing {
            pushRequestedAgain = true
            return
        }
        pushTask = Task { @MainActor [weak self] in
            await self?.runPushLoop()
        }
    }

    private func runPushLoop() async {
        guard !isPushing else { return }
        isPushing = true
        var lastPassFailed = false
        repeat {
            pushRequestedAgain = false
            lastPassFailed = false
            guard !closed, let profile, profile.enabled, !profile.pendingInitialConnection else { break }
            do {
                try await executeSinglePushPass(profile: profile)
            } catch {
                lastPassFailed = true
                await handleAccountIdentityChangedIfNeeded(error)
                DebugRuntime.logError(.runtimeBridge, sub: "sync.push", event: "pass.failed", error: error)
                break
            }
        } while pushRequestedAgain && !closed
        // S2-05 (#18): Release isPushing BEFORE inspecting remaining/newly-due outbox rows so concurrent requests are never dropped.
        isPushing = false
        await scheduleNextPendingOutboxWake(allowImmediatePush: !lastPassFailed)
    }

    private func executeSinglePushPass(profile: SyncProfileDTO) async throws {
        let prepared = try await client.preparePush()
        let nodeDomainSet = Set(prepared.nodeDomains)
        let nativeCandidates = prepared.candidates.filter { !nodeDomainSet.contains($0.domain) }
        let nowMs = SyncOutboxWriter.nowMillis()

        // S2-03 (#13) + R2-05: Admin shared configs (including film_pan_accounts!) flow strictly through G6-fix2 outbox claim -> publish -> delete/revert.
        if profile.isServerAdmin {
            let pureSharedDomains = Set(Self.adminSharedConfigKeys)
            let sortedDirtyKeys = Set(nativeCandidates.map(\.domain)).intersection(pureSharedDomains).sorted()
            if profile.providerKind == .http && sortedDirtyKeys.count > 1 {
                var claimedList: [SyncClaimedAdminSharedConfig] = []
                do {
                    for key in sortedDirtyKeys {
                        if let claimed = try await SyncNativeStoreBridge.claimAndProjectAdminSharedConfig(
                            database: resources.database, key: key, nowMs: nowMs, markInflight: true
                        ) {
                            claimedList.append(claimed)
                        }
                    }
                } catch {
                    for claimed in claimedList {
                        await SyncNativeStoreBridge.revertAdminSharedConfig(
                            database: resources.database, key: claimed.key, maxSeqIncluded: claimed.maxSeqIncluded
                        )
                    }
                    throw error
                }

                if !claimedList.isEmpty {
                    let client = self.client
                    var resultsByKey: [String: Result<RuntimeValue, Error>] = [:]
                    await withTaskGroup(of: (String, Result<RuntimeValue, Error>).self) { group in
                        for claimed in claimedList {
                            group.addTask {
                                do {
                                    let res = try await client.publishSharedConfig(
                                        key: claimed.key,
                                        data: claimed.data,
                                        expectedSha256: claimed.expectedSha256
                                    )
                                    return (claimed.key, .success(res))
                                } catch {
                                    return (claimed.key, .failure(error))
                                }
                            }
                        }
                        for await (key, result) in group {
                            resultsByKey[key] = result
                        }
                    }

                    var identityError: Error?
                    var firstError: Error?
                    for claimed in claimedList {
                        guard let result = resultsByKey[claimed.key] else { continue }
                        switch result {
                        case .success(let res):
                            do {
                                try await SyncNativeStoreBridge.completeAdminSharedConfig(
                                    database: resources.database,
                                    key: claimed.key,
                                    maxSeqIncluded: claimed.maxSeqIncluded,
                                    nextSha256: res["sha256"].stringValue,
                                    nowMs: SyncOutboxWriter.nowMillis(),
                                    deleteOutbox: true
                                )
                            } catch {
                                await SyncNativeStoreBridge.revertAdminSharedConfig(
                                    database: resources.database, key: claimed.key, maxSeqIncluded: claimed.maxSeqIncluded
                                )
                                if firstError == nil { firstError = error }
                            }
                        case .failure(let error):
                            await SyncNativeStoreBridge.revertAdminSharedConfig(
                                database: resources.database, key: claimed.key, maxSeqIncluded: claimed.maxSeqIncluded
                            )
                            if Self.isAccountIdentityChanged(error), identityError == nil {
                                identityError = error
                            }
                            if firstError == nil { firstError = error }
                        }
                    }

                    if let errToThrow = identityError ?? firstError {
                        throw errToThrow
                    }
                }
            } else {
                for key in sortedDirtyKeys {
                    guard let claimed = try await SyncNativeStoreBridge.claimAndProjectAdminSharedConfig(
                        database: resources.database, key: key, nowMs: nowMs, markInflight: true
                    ) else { continue }
                    do {
                        let res = try await client.publishSharedConfig(key: key, data: claimed.data, expectedSha256: claimed.expectedSha256)
                        try await SyncNativeStoreBridge.completeAdminSharedConfig(
                            database: resources.database,
                            key: key,
                            maxSeqIncluded: claimed.maxSeqIncluded,
                            nextSha256: res["sha256"].stringValue,
                            nowMs: SyncOutboxWriter.nowMillis(),
                            deleteOutbox: true
                        )
                    } catch {
                        await SyncNativeStoreBridge.revertAdminSharedConfig(database: resources.database, key: key, maxSeqIncluded: claimed.maxSeqIncluded)
                        throw error
                    }
                }
            }
        }

        // R2-07: Claim loop + executePush share one do/catch so any mid-loop error reverts all inflight rows.
        var claimedEvents: [SyncClaimedOutboxEvent] = []
        var skippedCandidates: [(domain: String, entityKey: String, seq: Int64)] = []
        do {
            for cand in nativeCandidates {
                if profile.mode == .server {
                    if profile.isServerAdmin {
                        if cand.domain == "film_scraper" || cand.domain == "film_cat_sources" ||
                           cand.domain == "film_pan_accounts" || cand.domain == "music_sources" ||
                           cand.domain == "novel_sources" {
                            continue
                        }
                    } else if cand.domain == "film_scraper" ||
                              cand.domain == "film_cat_sources" ||
                              (cand.domain == "music_sources" && profile.musicSyncMode == .server) ||
                              (cand.domain == "novel_sources" && profile.novelFollowServer) {
                        skippedCandidates.append((domain: cand.domain, entityKey: cand.entityKey, seq: cand.seq))
                        continue
                    }
                } else if cand.domain == "film_cat_sources" && cand.entityKey == "__shared_meta__" {
                    skippedCandidates.append((domain: cand.domain, entityKey: cand.entityKey, seq: cand.seq))
                    continue
                }
                if let claimed = try await SyncNativeStoreBridge.claimAndProject(
                    database: resources.database,
                    domain: cand.domain,
                    entityKey: cand.entityKey,
                    nowMs: nowMs
                ) {
                    claimedEvents.append(claimed)
                }
            }

            if !skippedCandidates.isEmpty {
                try await SyncNativeStoreBridge.discardSkippedOutboxCandidates(
                    database: resources.database,
                    candidates: skippedCandidates
                )
            }

            let hasNodeCandidates = prepared.candidates.contains { nodeDomainSet.contains($0.domain) }
            guard !claimedEvents.isEmpty || hasNodeCandidates else { return }

            let result = try await client.executePush(
                events: claimedEvents.map(\.runtimeValue),
                includeNodeOutbox: true
            )
            if !result.rejectedNative.isEmpty, let assembly {
                try await SyncNativeStoreBridge.applyRemoteRecords(
                    assembly: assembly,
                    resources: resources,
                    records: result.rejectedNative,
                    fullReplace: false,
                    forceOverwrite: false,
                    profile: profile
                )
            }
            if let partial = result.partialError {
                throw RuntimeHTTPError.remote(partial.code)
            }
        } catch {
            await SyncNativeStoreBridge.revertInflight(database: resources.database, events: claimedEvents)
            throw error
        }
    }

    // MARK: - Full Sync Trigger, Shared Pool & 5-Page Music Handoff

    private func triggerSyncOnLifecycle(isColdStart: Bool) async {
        _ = try? await triggerSync()
        if isColdStart {
            guard !hasCheckedColdStartHandoff else { return }
            hasCheckedColdStartHandoff = true
            await checkMusicHandoffIfEligible()
        } else {
            await checkMusicHandoffIfEligible()
        }
    }

    @discardableResult
    func triggerSync() async throws -> SyncTriggerResult {
        try await runLifecycleSerialized { [self] in
            try await self.triggerSyncUnlocked()
        }
    }

    private func triggerSyncUnlocked() async throws -> SyncTriggerResult {
        guard !closed else { throw RuntimeHTTPError.closed }
        isBusy = true
        lastError = nil
        defer { isBusy = false }
        do {
            let result = try await client.trigger(includeShared: true, includeCookies: true)
            let updatedProfile = try await client.getProfile()
            profile = updatedProfile
            if updatedProfile.mode == .server && updatedProfile.enabled {
                try await applySharedMusicCookiesPool(result.sharedMusicCookies)
            } else {
                try? await resources.music.officialAudio.clearSharedLeases()
            }
            if let assembly, !result.pendingSharedApply.isEmpty {
                try await SyncNativeStoreBridge.applyRemoteSharedConfigs(
                    assembly: assembly,
                    resources: resources,
                    items: result.pendingSharedApply,
                    profile: updatedProfile,
                    forceOverwrite: false
                )
            }
            if let assembly, let pending = result.pendingNativeApply {
                let allIncoming = pending.records + pending.events
                if !allIncoming.isEmpty || pending.fullReplace {
                    try await SyncNativeStoreBridge.applyRemoteRecords(
                        assembly: assembly,
                        resources: resources,
                        records: allIncoming,
                        fullReplace: pending.fullReplace,
                        forceOverwrite: false,
                        profile: updatedProfile
                    )
                }
                let ackSeq = pending.nextSeq ?? pending.snapshotBaseSeq
                try await client.ackPull(
                    nextSeq: ackSeq,
                    nextPeerCursors: pending.nextPeerCursors,
                    nextReplaceEpoch: pending.nextReplaceEpoch,
                    resetPeerCursors: pending.resetPeerCursors,
                    sharedCursors: result.sharedCursors.isEmpty ? nil : result.sharedCursors
                )
            } else if !result.sharedCursors.isEmpty {
                try await client.ackPull(sharedCursors: result.sharedCursors)
            }
            if !result.pendingOutboxCandidates.isEmpty {
                schedulePush()
            }
            await scheduleNextPendingOutboxWake()
            return result
        } catch {
            lastError = error.localizedDescription
            await handleAccountIdentityChangedIfNeeded(error)
            throw error
        }
    }

    func checkMusicHandoffIfEligible() async {
        guard !closed, let profile, profile.enabled, !profile.pendingInitialConnection, !profile.migrationPaused else { return }
        guard !isProbingMusicHandoff, !isPresentingMusicHandoffPrompt else { return }
        guard isHandoffPageEligible?() == true else { return }
        isProbingMusicHandoff = true
        defer { isProbingMusicHandoff = false }
        do {
            let response = try await client.getQueues(summaryOnly: true)
            guard !closed, !isPresentingMusicHandoffPrompt, isHandoffPageEligible?() == true else { return }
            let nowMs = SyncOutboxWriter.nowMillis()
            let effectiveNowMs = profile.providerKind == .http ? (nowMs + response.clockSkewMs) : nowMs
            guard let peer = response.windows,
                  peer.isPlaying,
                  peer.trackCount > 0,
                  effectiveNowMs - peer.updatedAtMs <= 10 * 60 * 1000 else {
                consumedHandoffKey = nil
                return
            }
            let handoffKey = "\(peer.platform)\u{1F}\(peer.currentEntryId)\u{1F}\(peer.currentTrackTitle)\u{1F}\(peer.currentTrackArtist)"
            guard handoffKey != consumedHandoffKey else { return }
            guard let prompt = onPromptMusicHandoff else { return }
            isPresentingMusicHandoffPrompt = true
            consumedHandoffKey = handoffKey
            prompt(peer) { [weak self] presented in
                guard let self else { return }
                self.isPresentingMusicHandoffPrompt = false
                if !presented, self.consumedHandoffKey == handoffKey {
                    self.consumedHandoffKey = nil
                }
            }
        } catch {
            await handleAccountIdentityChangedIfNeeded(error)
            DebugRuntime.logError(.runtimeBridge, sub: "sync.handoff", event: "probe.failed", error: error)
        }
    }

    func takeoverWindowsQueue() async throws {
        guard let assembly else { return }
        let full = try await client.getQueues(summaryOnly: false)
        guard let peer = full.windows, peer.trackCount > 0 else { return }
        try await SyncNativeStoreBridge.applyRemoteQueue(
            assembly: assembly,
            resources: resources,
            slot: peer,
            startPlayback: true
        )
    }

    // MARK: - Shared VIP Music Cookies & Admin Shared Configs

    private func applySharedMusicCookiesPool(_ pool: SyncSharedMusicCookiesPoolDTO) async throws {
        let leases = pool.cookies.compactMap { entry -> MusicSharedAudioCookieLease? in
            guard let platform = MusicAccountPlatform(rawValue: entry.platform), !entry.cookie.isEmpty else { return nil }
            return MusicSharedAudioCookieLease(
                platform: platform,
                accountID: entry.accountId,
                cookie: entry.cookie,
                vipExpiresAtMs: entry.vipExpiresAtMs,
                ownerUsername: entry.ownerUsername
            )
        }
        try await resources.music.officialAudio.updateSharedLeases(leases)
    }

    func publishOwnShareableMusicCookies() async {
        guard !closed, let profile, profile.enabled, profile.mode == .server, !profile.pendingInitialConnection else { return }
        do {
            let now = Date()
            let nowMs = Int64((now.timeIntervalSince1970 * 1000.0).rounded())
            let eligible = try await resources.accountSessions.shareableVIPAccounts(now: now)
            let accountsPayload: [RuntimeValue] = eligible.map { item in
                .object([
                    "platform": .string(item.platform.rawValue),
                    "accountId": .string(item.userID),
                    "label": .string(item.nickname),
                    "cookie": .string(item.cookie),
                    "vipExpiresAtMs": .number(Double(item.vipExpiresAtMs)),
                    "updatedAtMs": .number(Double(nowMs)),
                ])
            }
            _ = try await client.publishSharedMusicCookies(accounts: accountsPayload, updatedAtMs: nowMs)
        } catch {
            await handleAccountIdentityChangedIfNeeded(error)
            DebugRuntime.logError(.runtimeBridge, sub: "sync.music_cookies", event: "publish.failed", error: error)
        }
    }

    func publishAdminSharedConfig(key: String) async {
        do {
            try await publishAdminSharedConfigOrThrow(key: key)
        } catch {
            DebugRuntime.logError(.runtimeBridge, sub: "sync.shared_config", event: "publish.failed", error: error)
        }
    }

    private func publishAdminSharedConfigOrThrow(key: String) async throws {
        guard !closed, let profile, profile.enabled, profile.isServerAdmin else { return }
        do {
            let data = try await SyncNativeStoreBridge.projectAdminSharedConfig(database: resources.database, key: key)
            let expectedSha = try await SyncNativeStoreBridge.readSharedCursor(database: resources.database, key: key)
            let res = try await client.publishSharedConfig(key: key, data: data, expectedSha256: expectedSha)
            if let nextSha = res["sha256"].stringValue, !nextSha.isEmpty {
                try await SyncNativeStoreBridge.saveSharedCursor(
                    database: resources.database, key: key, sha256: nextSha, nowMs: SyncOutboxWriter.nowMillis()
                )
            }
        } catch {
            await handleAccountIdentityChangedIfNeeded(error)
            throw error
        }
    }

    private func publishAllAdminSharedConfigs(profile: SyncProfileDTO) async throws {
        guard !closed, profile.enabled, profile.isServerAdmin else { return }
        if profile.providerKind == .http {
            var payloads: [(key: String, data: RuntimeValue, expectedSha: String?)] = []
            for key in Self.adminSharedConfigKeys {
                let data = try await SyncNativeStoreBridge.projectAdminSharedConfig(database: resources.database, key: key)
                let expectedSha = try await SyncNativeStoreBridge.readSharedCursor(database: resources.database, key: key)
                payloads.append((key: key, data: data, expectedSha: expectedSha))
            }

            let client = self.client
            var resultsByKey: [String: Result<RuntimeValue, Error>] = [:]
            await withTaskGroup(of: (String, Result<RuntimeValue, Error>).self) { group in
                for item in payloads {
                    group.addTask {
                        do {
                            let res = try await client.publishSharedConfig(
                                key: item.key,
                                data: item.data,
                                expectedSha256: item.expectedSha
                            )
                            return (item.key, .success(res))
                        } catch {
                            return (item.key, .failure(error))
                        }
                    }
                }
                for await (key, result) in group {
                    resultsByKey[key] = result
                }
            }

            var identityError: Error?
            var firstError: Error?
            for key in Self.adminSharedConfigKeys {
                guard let result = resultsByKey[key] else { continue }
                switch result {
                case .success(let res):
                    if let nextSha = res["sha256"].stringValue, !nextSha.isEmpty {
                        do {
                            try await SyncNativeStoreBridge.saveSharedCursor(
                                database: resources.database,
                                key: key,
                                sha256: nextSha,
                                nowMs: SyncOutboxWriter.nowMillis()
                            )
                        } catch {
                            if firstError == nil { firstError = error }
                        }
                    }
                case .failure(let error):
                    if Self.isAccountIdentityChanged(error), identityError == nil {
                        identityError = error
                    }
                    if firstError == nil { firstError = error }
                }
            }

            if let errToThrow = identityError ?? firstError {
                await handleAccountIdentityChangedIfNeeded(errToThrow)
                throw errToThrow
            }
            return
        }

        for key in Self.adminSharedConfigKeys {
            try await publishAdminSharedConfigOrThrow(key: key)
        }
    }

    // MARK: - Profile, Server Setup, Initial Resolution, Users, Packages & Migration

    @discardableResult
    func refreshProfile() async throws -> SyncProfileDTO {
        let loaded = try await client.getProfile()
        profile = loaded
        if !loaded.enabled || loaded.mode != .server {
            try? await resources.music.officialAudio.clearSharedLeases()
        }
        return loaded
    }

    func saveProfile(_ input: SyncProfileSaveInput) async throws -> SyncProfileSaveResult {
        try await runLifecycleSerialized { [self] in
            self.isBusy = true
            self.lastError = nil
            defer { self.isBusy = false }
            let previous = self.profile
            do {
                let result = try await self.client.saveProfile(input)
                self.profile = result.profile
                let identityOrModeChanged = previous?.providerKind != result.profile.providerKind ||
                    previous?.mode != result.profile.mode ||
                    previous?.endpoint != result.profile.endpoint ||
                    previous?.basePath != result.profile.basePath ||
                    previous?.effectiveUsername != result.profile.effectiveUsername
                if identityOrModeChanged || result.profile.mode != .server || !result.profile.enabled {
                    try? await self.resources.music.officialAudio.clearSharedLeases()
                }
                if identityOrModeChanged || !result.profile.enabled {
                    self.consumedHandoffKey = nil
                }
                if result.needsInitialUpload {
                    // Joining an existing server (or empty single remote): resolveInitialUnlocked handles upload + server shared pull.
                    let resolved = try await self.resolveInitialUnlocked(strategy: "use_local", isColdServerSetup: false)
                    let finalProfile = self.profile ?? resolved.profile
                    return SyncProfileSaveResult(
                        saved: true,
                        enabled: finalProfile.enabled,
                        needsServerSetup: false,
                        canInitializeServer: result.canInitializeServer,
                        needsInitialResolution: false,
                        needsInitialUpload: false,
                        migrationPaused: finalProfile.migrationPaused,
                        remoteInfo: nil,
                        profile: finalProfile
                    )
                }
                if result.enabled && !result.needsInitialResolution && !result.needsServerSetup {
                    if result.profile.mode == .server {
                        await self.publishOwnShareableMusicCookies()
                    }
                    _ = try? await self.triggerSyncUnlocked()
                }
                return result
            } catch {
                self.lastError = error.localizedDescription
                await self.handleAccountIdentityChangedIfNeeded(error)
                throw error
            }
        }
    }

    func setupServer(mode: SyncMode, username: String? = nil, password: String? = nil) async throws -> SyncProfileDTO {
        try await runLifecycleSerialized { [self] in
            self.isBusy = true
            self.lastError = nil
            defer { self.isBusy = false }
            do {
                let setupResult = try await self.client.setupServer(mode: mode, username: username, password: password)
                self.profile = setupResult.profile
                self.consumedHandoffKey = nil
                if setupResult.profile.mode != .server {
                    try? await self.resources.music.officialAudio.clearSharedLeases()
                }
                if setupResult.needsInitialUpload {
                    let resolved = try await self.resolveInitialUnlocked(strategy: "use_local", isColdServerSetup: true)
                    self.profile = resolved.profile
                    return resolved.profile
                }
                if setupResult.profile.isServerAdmin {
                    try await self.publishAllAdminSharedConfigs(profile: setupResult.profile)
                    await self.publishOwnShareableMusicCookies()
                }
                return setupResult.profile
            } catch {
                self.lastError = error.localizedDescription
                await self.handleAccountIdentityChangedIfNeeded(error)
                throw error
            }
        }
    }

    func resolveInitial(strategy: String) async throws -> SyncResolveInitialResult {
        try await runLifecycleSerialized { [self] in
            try await self.resolveInitialUnlocked(strategy: strategy, isColdServerSetup: false)
        }
    }

    private func resolveInitialUnlocked(strategy: String, isColdServerSetup: Bool) async throws -> SyncResolveInitialResult {
        isBusy = true
        lastError = nil
        defer { isBusy = false }
        do {
            var localRecords: [RuntimeValue] = []
            var localQueue: RuntimeObject? = nil
            if strategy == "use_local", let currentProfile = profile {
                localRecords = try await SyncNativeStoreBridge.projectAllLocalRecords(database: resources.database, profile: currentProfile)
                if let assembly, let q = SyncNativeStoreBridge.projectCurrentQueue(assembly: assembly) {
                    localQueue = [
                        "isPlaying": .bool(q.isPlaying),
                        "currentEntryId": .string(q.currentEntryId),
                        "currentTrackTitle": .string(q.currentTrackTitle),
                        "currentTrackArtist": .string(q.currentTrackArtist),
                        "trackCount": .number(Double(q.trackCount)),
                        "updatedAtMs": .number(Double(SyncOutboxWriter.nowMillis())),
                        "payload": q.payload,
                    ]
                }
            }
            let result = try await client.resolveInitial(strategy: strategy, localRecords: localRecords, localQueue: localQueue)
            profile = result.profile
            if result.profile.mode == .server && (result.profile.enabled || strategy == "use_remote") {
                try await applySharedMusicCookiesPool(result.sharedMusicCookies)
            } else {
                try? await resources.music.officialAudio.clearSharedLeases()
            }
            if strategy == "use_remote", let assembly {
                if !result.pendingSharedApply.isEmpty {
                    try await SyncNativeStoreBridge.applyRemoteSharedConfigs(
                        assembly: assembly,
                        resources: resources,
                        items: result.pendingSharedApply,
                        profile: result.profile,
                        forceOverwrite: true
                    )
                }
                if let pending = result.pendingNativeApply {
                    try await SyncNativeStoreBridge.applyRemoteRecords(
                        assembly: assembly,
                        resources: resources,
                        records: pending.records + pending.events,
                        fullReplace: true,
                        forceOverwrite: true,
                        profile: result.profile
                    )
                }
                // R2-04 / G8: First-connect use_remote restores own-platform remote queue (including explicit empty queue) and propagates errors.
                if let ownQueue = result.remoteOwnQueue {
                    try await SyncNativeStoreBridge.applyRemoteQueue(assembly: assembly, resources: resources, slot: ownQueue, startPlayback: false)
                }
                // S2-02 (#3 + #5): Finalize initial connection ONLY AFTER shared configs, native records, and queue all applied cleanly.
                let pending = result.pendingNativeApply
                try await client.ackPull(
                    nextSeq: pending?.nextSeq ?? pending?.snapshotBaseSeq,
                    nextPeerCursors: pending?.nextPeerCursors,
                    nextReplaceEpoch: pending?.nextReplaceEpoch,
                    resetPeerCursors: pending?.resetPeerCursors ?? false,
                    sharedCursors: result.sharedCursors.isEmpty ? nil : result.sharedCursors,
                    finalizeInitial: true
                )
                if let refreshed = try? await client.getProfile() {
                    profile = refreshed
                }
            } else if strategy == "use_local" && isColdServerSetup && result.profile.isServerAdmin {
                // S2-05 (#16): Only cold server creation publishes all 5 admin shared configs (propagating errors).
                try await publishAllAdminSharedConfigs(profile: result.profile)
            } else if strategy == "use_local" && !isColdServerSetup && result.profile.mode == .server && result.profile.enabled {
                // S2-05 (#16): Joining an existing server pulls existing shared configs & shared VIP cookie pool.
                _ = try await triggerSyncUnlocked()
            }
            if profile?.mode == .server && profile?.enabled == true {
                await publishOwnShareableMusicCookies()
            }
            await scheduleNextPendingOutboxWake()
            return profile.map(result.withProfile) ?? result
        } catch {
            if strategy == "use_remote" {
                try? await resources.music.officialAudio.clearSharedLeases()
            }
            lastError = error.localizedDescription
            await handleAccountIdentityChangedIfNeeded(error)
            throw error
        }
    }

    func cancelPendingConnection() async throws -> SyncProfileDTO {
        try await runLifecycleSerialized { [self] in
            self.consumedHandoffKey = nil
            try? await self.resources.music.officialAudio.clearSharedLeases()
            let updated = try await self.client.cancelPendingConnection()
            self.profile = updated
            return updated
        }
    }

    func changePassword(oldPassword: String, newPassword: String) async throws {
        do {
            try await client.changePassword(oldPassword: oldPassword, newPassword: newPassword)
        } catch {
            await handleAccountIdentityChangedIfNeeded(error)
            throw error
        }
    }

    func listUsers() async throws -> [SyncUserDTO] {
        do {
            return try await client.listUsers()
        } catch {
            await handleAccountIdentityChangedIfNeeded(error)
            throw error
        }
    }

    func createUser(username: String, password: String, role: String = "user") async throws -> SyncUserDTO {
        do {
            return try await client.createUser(username: username, password: password, role: role)
        } catch {
            await handleAccountIdentityChangedIfNeeded(error)
            throw error
        }
    }

    func updateUser(username: String, password: String? = nil, role: String? = nil) async throws -> SyncUserDTO {
        do {
            return try await client.updateUser(username: username, password: password, role: role)
        } catch {
            await handleAccountIdentityChangedIfNeeded(error)
            throw error
        }
    }

    func deleteUser(username: String) async throws {
        do {
            try await client.deleteUser(username: username)
        } catch {
            await handleAccountIdentityChangedIfNeeded(error)
            throw error
        }
    }

    func exportConnectPackage(
        username: String,
        password: String,
        musicSyncMode: SyncMusicMode,
        novelFollowServer: Bool
    ) async throws -> SyncConnectPackageExportResult {
        do {
            return try await client.exportPackage(
                username: username,
                password: password,
                musicSyncMode: musicSyncMode,
                novelFollowServer: novelFollowServer
            )
        } catch {
            await handleAccountIdentityChangedIfNeeded(error)
            throw error
        }
    }

    func importConnectPackage(text: String, applyDraft: Bool = true) async throws -> SyncImportedPackageInfo {
        try await runLifecycleSerialized { [self] in
            if applyDraft {
                self.consumedHandoffKey = nil
                try? await self.resources.music.officialAudio.clearSharedLeases()
            }
            let info = try await self.client.importPackage(text: text, applyDraft: applyDraft)
            _ = try? await self.refreshProfile()
            return info
        }
    }

    func migrateServerSubdir(newBasePath: String) async throws -> SyncSubdirMigrateResult {
        try await runLifecycleSerialized { [self] in
            self.isBusy = true
            self.lastError = nil
            defer { self.isBusy = false }
            do {
                let res = try await self.client.migrateServerSubdir(newBasePath: newBasePath)
                self.profile = res.profile
                return res
            } catch {
                self.lastError = error.localizedDescription
                await self.handleAccountIdentityChangedIfNeeded(error)
                throw error
            }
        }
    }

    private func disconnectUnlocked() async throws -> SyncProfileDTO {
        isBusy = true
        lastError = nil
        defer { isBusy = false }
        throttledWakeTask?.cancel(); throttledWakeTask = nil
        queueUploadTask?.cancel(); queueUploadTask = nil
        queueHeartbeatTask?.cancel(); queueHeartbeatTask = nil
        consumedHandoffKey = nil
        try? await resources.music.officialAudio.clearSharedLeases()
        let updated = try await client.disconnect()
        profile = updated
        return updated
    }

    func disconnect() async throws -> SyncProfileDTO {
        try await runLifecycleSerialized { [self] in
            try await self.disconnectUnlocked()
        }
    }

    func prepareForImportedCloudSyncConfig() async throws {
        try await runLifecycleSerialized { [self] in
            do {
                _ = try await self.resources.scriptSession.connection()
            } catch {
                try await self.prepareImportedCloudSyncConfigOffline()
                return
            }
            let loaded = try await self.client.getProfile()
            if loaded.enabled || loaded.pendingInitialConnection {
                _ = try await self.disconnectUnlocked()
            } else {
                self.profile = loaded
            }
        }
    }

    private func prepareImportedCloudSyncConfigOffline() async throws {
        let deviceID = "ios-" + UUID().uuidString.lowercased()
        try await resources.database.transaction { db in
            let enabled = try db.queryOne("SELECT enabled FROM sync_profile WHERE singleton = 1") { try $0.bool(0) } ?? false
            guard enabled else { return }
            try db.execute("UPDATE sync_profile SET enabled=0, device_id=?, cached_token='', last_server_seq=0, server_role='none', migration_paused=0, migration_status_text='', last_synced_at_ms=0, updated_at_ms=? WHERE singleton=1",
                           [.text(deviceID), .integer(Int64(Date().timeIntervalSince1970 * 1000))])
            try db.execute("DELETE FROM sync_outbox_events")
            try db.execute("DELETE FROM sync_peer_cursors")
            try db.execute("DELETE FROM sync_domain_cursors")
            try db.execute("DELETE FROM sync_tombstones")
        }
    }

    func reloadProfileAfterSettingsImport() async {
        guard !closed else { return }
        do { profile = try await client.getProfile() }
        catch { DebugRuntime.logError(.runtimeBridge, sub: "sync.coordinator", event: "settings.import.profile.reload.failed", error: error) }
    }
}
#endif
