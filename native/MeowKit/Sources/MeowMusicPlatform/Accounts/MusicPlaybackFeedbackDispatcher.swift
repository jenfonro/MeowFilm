import Foundation
import MeowStorage

struct MusicAccountFeedbackNativeSession: Sendable { let id: String }
struct MusicAccountFeedbackNativeResult: Sendable {
    let receipt: MusicPlaybackFeedbackReceipt
    var session: MusicAccountFeedbackNativeSession? = nil
}

/// Owns consent, feedback sessions and the durable outbox on one actor.
public actor MusicPlaybackFeedbackDispatcher {
    private struct Active {
        let account: MusicAccountSnapshot
        var start: MusicPlaybackFeedbackReport?
        var end: MusicPlaybackFeedbackReport?
        var receipt: MusicPlaybackFeedbackReceipt = .unconfirmed
        var remote: MusicAccountFeedbackNativeSession?
    }
    private let sessions: MusicAccountSessionService
    private let providers: [MusicAccountPlatform: MusicNodeAccountProvider]
    private let outbox: MusicNeteaseFeedbackOutbox
    private let registration = UUID()
    private var registered = false
    private var active: [UUID: Active] = [:]
    private var setting = MusicPlaybackFeedbackSetting()
    private var settingsRevision = -1
    private var draining: Task<Void, Error>?
    private var closing = false

    public init(sessions: MusicAccountSessionService, platformClient: MusicPlatformClient, database: SQLiteDatabase) {
        self.sessions = sessions
        outbox = MusicNeteaseFeedbackOutbox(database: database)
        providers = Dictionary(uniqueKeysWithValues: MusicAccountPlatform.allCases.map {
            ($0, MusicNodeAccountProvider(platform: $0, client: platformClient))
        })
    }
    private func bind() async {
        guard !registered else { return }
        registered = true
        await sessions.registerDrain(registration) { [weak self] platform in try await self?.retire(platform) }
    }
    public func configurePlaybackFeedback(_ settings: MusicPlaybackFeedbackSettings) throws {
        guard !closing else { throw MusicServiceError.closed }
        guard settings.revision >= settingsRevision else { throw MusicServiceError.staleRevision }
        let value = settings.platforms[.netease] ?? .init()
        try outbox.configure(value, at: Date().timeIntervalSince1970)
        setting = value; settingsRevision = settings.revision
    }
    private func retire(_ platform: MusicAccountPlatform) async throws {
        let removed = active.filter { $0.value.account.platform == platform }
        for (id, entry) in removed {
            active.removeValue(forKey: id)
            if let remote = entry.remote { await providers[platform]!.releaseFeedback(remote) }
        }
        if platform == .netease {
            outbox.suspend(preserving: closing)
            if let draining { _ = await draining.result }
        }
    }
    public func beginPlaybackFeedback(platform: MusicAccountPlatform) async throws -> MusicPlaybackFeedbackSession {
        guard !closing else { throw MusicServiceError.closed }
        await bind()
        let account = try await sessions.snapshot(platform: platform)
        guard account.validatedAt != nil else { throw MusicServiceError.authRequired }
        try await sessions.check(account)
        if platform == .netease {
            guard setting.enabled else { throw MusicServiceError.cancelled }
            try outbox.activate(scope: account.scope!, at: Date().timeIntervalSince1970)
        }
        let session = MusicPlaybackFeedbackSession(platform: platform, registersLocally: platform == .netease)
        active[session.id] = .init(account: account)
        return session
    }
    public func reportPlaybackFeedback(_ session: MusicPlaybackFeedbackSession, report: MusicPlaybackFeedbackReport) async throws -> MusicPlaybackFeedbackReceipt {
        guard var entry = active[session.id], report.target.platform == session.platform else { throw MusicServiceError.staleResult }
        try await sessions.check(entry.account)
        guard [report.duration, report.listened, report.mediaListened, report.position, report.startedAt, report.occurredAt]
            .allSatisfy({ $0.isFinite && $0 >= 0 }), report.rate.isFinite, report.rate > 0,
              report.event == .start ? report.listened == 0 && report.mediaListened == 0 && report.reason == nil : report.reason != nil else {
            throw MusicServiceError.invalidRequest
        }
        if report.event == .start {
            if let previous = entry.start {
                guard previous == report else { throw MusicServiceError.targetChanged }
                return entry.receipt
            }
            entry.start = report
        } else {
            guard let start = entry.start, start.instanceID == report.instanceID, start.target == report.target,
                  entry.receipt == .confirmed || entry.receipt == .registered else { return .unconfirmed }
            if let previous = entry.end {
                guard previous == report else { throw MusicServiceError.targetChanged }
                return entry.receipt
            }
            entry.end = report
        }
        active[session.id] = entry
        let receipt: MusicPlaybackFeedbackReceipt
        if session.platform == .netease {
            receipt = try outbox.enqueue(report, scope: entry.account.scope!, setting: setting, at: Date().timeIntervalSince1970)
        } else {
            let provider = providers[session.platform]!, remote = entry.remote
            let result = try await sessions.perform(platform: session.platform) { try await provider.feedback(report, session: remote) }
            try await sessions.check(entry.account)
            active[session.id]?.remote = result.session
            receipt = result.receipt
        }
        active[session.id]?.receipt = receipt
        if session.platform == .netease { try await drain() }
        return receipt
    }
    public func drain() async throws {
        guard !closing, setting.enabled else { return }
        if let draining { return try await draining.value }
        let task = Task { try await self.dispatchPending() }
        draining = task
        defer { draining = nil }
        try await task.value
    }
    private func dispatchPending() async throws {
        let account = try await sessions.snapshot(platform: .netease)
        guard account.validatedAt != nil, let scope = account.scope else { return }
        try outbox.activate(scope: scope, at: Date().timeIntervalSince1970)
        for id in try outbox.candidates(at: Date().timeIntervalSince1970) {
            try await sessions.check(account)
            guard !closing, let (entry, authorization) = try outbox.reserve(id) else { break }
            let provider = providers[.netease]!
            do {
                let result = try await sessions.perform(platform: .netease) {
                    try await provider.uploadPlaybackLog(entry.eventBody(), authorization: authorization)
                }
                try outbox.complete(entry, confirmed: result == .confirmed, notSent: false)
            } catch {
                let notSent = error is MusicAccountFeedbackNotSent
                try outbox.complete(entry, confirmed: false, notSent: notSent)
                throw error
            }
        }
    }
    public func endPlaybackFeedback(_ session: MusicPlaybackFeedbackSession) async {
        guard let entry = active.removeValue(forKey: session.id), let remote = entry.remote else { return }
        await providers[session.platform]!.releaseFeedback(remote)
    }
    public func flushPendingPlaybackFeedback() async throws { try await drain() }
    public func close() async throws {
        closing = true
        outbox.stopDispatching()
        if let draining { _ = await draining.result }
        outbox.suspend(preserving: true, closing: true)
        for platform in MusicAccountPlatform.allCases { try await retire(platform) }
        await sessions.unregisterDrain(registration)
    }
}
