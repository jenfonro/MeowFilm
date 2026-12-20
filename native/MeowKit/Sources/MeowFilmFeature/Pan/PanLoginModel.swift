import Foundation
import Combine
import MeowDebug
import MeowRuntime

public enum PanLoginMethod: Sendable, Hashable { case qr, manual }

@MainActor
public final class PanLoginModel: ObservableObject {
    @MainActor private final class ActiveQRStart {}
    public let provider: PanProvider
    @Published public private(set) var method: PanLoginMethod
    @Published public private(set) var challenge: PanLoginChallenge?
    @Published public private(set) var progress: PanLoginProgress?
    @Published public private(set) var busy = false
    @Published public private(set) var confirmed = false
    @Published public private(set) var saved = false
    @Published public var draft: [String: String] = [:]
    @Published private(set) var notice: PanAccountNotice?
    public var completed: Bool { confirmed || saved }
    public var validateChallenge: (PanLoginChallenge.Payload) throws -> Void = { _ in }
    private let service: PanAccountService
    private let operations: PanAccountOperations
    private let update: (PanAccount) -> Void
    private var visible = false
    private var closed = false
    private var starting: Task<Void, Never>?
    private var activeQRStart: ActiveQRStart?
    private var saveTask: Task<Void, Never>?
    private(set) var polling: Task<Void, Never>?
    private(set) var closing: Task<Void, Never>?

    init(provider: PanProvider, service: PanAccountService, operations: PanAccountOperations,
         manual: Bool = false, update: @escaping (PanAccount) -> Void) {
        self.provider = provider; self.service = service; self.operations = operations; self.update = update
        method = manual || !provider.login ? .manual : .qr
    }
    public var canRetry: Bool { method == .qr && !busy && !completed && (progress == .expired || progress == .cancelled || notice != nil) }
    public var saving: Bool { saveTask != nil }
    private var acceptsQR: Bool { !closed && visible && method == .qr && !completed }
    private var acceptsChallenge: Bool { !closed && visible && !completed }
    private var hasResumableChallenge: Bool {
        guard let challenge, Date() < challenge.expiresAt else { return false }
        return progress != .expired && progress != .cancelled && progress != .confirmed
    }

    public func setVisible(_ value: Bool) {
        guard !closed else { return }
        visible = value
        if value {
            if method == .qr, !completed {
                if hasResumableChallenge { resumePolling() }
                else {
                    if challenge != nil { stopQR() }
                    start()
                }
            }
        } else if method == .qr { stopQR() }
    }
    public func selectMethod(_ value: PanLoginMethod) {
        guard !closed, !completed, !(busy && method == .manual), value != method,
              value == .manual || provider.login else { return }
        notice = nil
        switch value {
        case .manual:
            // Pause polling only. The unexpired challenge, QR image and manual
            // draft survive so switching back resumes the same login session.
            pausePolling()
            method = .manual
        case .qr:
            method = .qr
            if hasResumableChallenge { resumePolling() }
            else {
                if challenge != nil { stopQR() }
                progress = nil
                if visible { start() }
            }
        }
    }
    @discardableResult
    public func retry() -> Task<Void, Never>? {
        guard acceptsQR else { return nil }
        stopQR(); return start()
    }
    @discardableResult
    public func start() -> Task<Void, Never>? {
        guard acceptsQR, starting == nil, polling == nil else { return starting }
        let activeStart = ActiveQRStart()
        activeQRStart = activeStart
        notice = nil; busy = true; progress = nil
        let provider = provider.id
        let receipt = operations.perform(provider) { [weak self, service] in
            guard let self else { return }
            defer { if self.activeQRStart === activeStart { self.starting = nil; self.activeQRStart = nil } }
            guard self.acceptsChallenge else { return }
            do {
                let challenge = try await service.start(provider)
                guard self.acceptsChallenge, self.activeQRStart === activeStart else {
                    try await service.cancel(challenge.sessionID)
                    return
                }
                do { try self.validateChallenge(challenge.payload) }
                catch {
                    do { try await service.cancel(challenge.sessionID) }
                    catch let cancelError {
                        DebugRuntime.logError(.storage, sub: "pan.login", event: "invalid-challenge.cancel.error", error: cancelError)
                    }
                    throw error
                }
                self.challenge = challenge; self.progress = .pending; self.busy = false
                if self.acceptsQR { self.beginPolling(challenge) }
            } catch {
                guard self.acceptsChallenge, self.activeQRStart === activeStart else { return }
                self.busy = false
                if panCancelled(error) { self.progress = .cancelled }
                else { self.notice = PanAccountNotice(error) }
            }
        }
        let task = Task { _ = await receipt.result }
        starting = task
        return task
    }

    public func save() {
        guard visible, !closed, method == .manual, !busy, !completed, saveTask == nil else { return }
        notice = nil; busy = true
        let credentials: RuntimeValue
        do { credentials = try provider.credentials(from: draft) }
        catch { busy = false; notice = PanAccountNotice(error); return }
        let receipt = operations.performLocal(provider.id) { [weak self, service, provider] in
            let pending: PanAccount
            do {
                pending = try await service.replace(provider.id, credentials: credentials)
            } catch {
                guard let self else { return }
                self.saveTask = nil; self.busy = false
                if !panCancelled(error) { self.notice = PanAccountNotice(error) }
                return
            }
            guard let self else { return }
            self.update(pending)
            do {
                let account = try await service.refresh(provider.id)
                self.saveTask = nil; self.update(account); self.saved = true
                self.draft.removeAll(); self.busy = false
            } catch {
                self.saveTask = nil; self.busy = false
                guard !panCancelled(error) else { return }
                self.notice = PanAccountNotice(error)
                // Reflect the stored outcome (an auth refusal already expired the
                // credentials) before leaving the modal open for correction.
                do {
                    if let current = try await service.accounts().first(where: { $0.provider == provider.id }) {
                        self.update(current)
                    }
                } catch let reloadError {
                    DebugRuntime.logError(.storage, sub: "pan.login", event: "refresh.reload.error", error: reloadError,
                                          data: .object(["provider": .string(provider.id.rawValue)]))
                }
                guard Self.transientRefreshFailure(error) else { return }
                // The credentials are stored but online verification did not complete;
                // close leaving the account `unverified` instead of claiming signed in.
                self.saved = true; self.draft.removeAll()
            }
        }
        saveTask = Task { _ = await receipt.result }
    }

    public func close() {
        guard !closed else { return }
        closed = true; visible = false; stopQR(); draft.removeAll()
    }

    private static func transientRefreshFailure(_ error: Error) -> Bool {
        guard let error = error as? RuntimeHTTPError else { return false }
        switch error {
        case .timeout, .connectionFailed, .closed: return true
        case .remote(let code): return ["NETWORK_ERROR", "TIMEOUT", "UPSTREAM_HTTP", "UPSTREAM_ERROR"].contains(code)
        default: return false
        }
    }

    private func pausePolling() {
        polling?.cancel()
        polling = nil
    }

    private func resumePolling() {
        guard acceptsQR, polling == nil, hasResumableChallenge, let challenge else { return }
        beginPolling(challenge)
    }

    private func beginPolling(_ challenge: PanLoginChallenge) {
        polling = Task { [weak self, service] in
            do {
                while !Task.isCancelled {
                    guard let self, self.acceptsQR, self.challenge?.sessionID == challenge.sessionID else { return }
                    if Date() >= challenge.expiresAt {
                        self.challenge = nil; self.polling = nil; self.progress = .expired
                        self.cancel(challenge.sessionID); return
                    }
                    let receipt = try await service.poll(challenge.sessionID, provider: challenge.provider)
                    guard !Task.isCancelled, self.acceptsQR, self.challenge?.sessionID == challenge.sessionID else { return }
                    self.progress = receipt.progress
                    switch receipt.progress {
                    case .confirmed:
                        guard let account = receipt.account else { throw PanAccountError.unconfirmed }
                        self.update(account); self.confirmed = true; self.challenge = nil
                        self.busy = false; self.draft.removeAll(); self.polling = nil; return
                    case .expired, .cancelled:
                        self.challenge = nil; self.polling = nil; self.cancel(challenge.sessionID); return
                    case .pending, .scanned: break
                    }
                    try await ContinuousClock().sleep(for: .seconds(2))
                }
            } catch {
                guard !Task.isCancelled, let self, self.acceptsQR, self.challenge?.sessionID == challenge.sessionID else { return }
                self.polling = nil; self.challenge = nil; self.cancel(challenge.sessionID)
                if error as? RuntimeHTTPError == .remote("LOGIN_EXPIRED") { self.progress = .expired }
                else if panCancelled(error) { self.progress = .cancelled }
                else { self.notice = PanAccountNotice(error) }
            }
        }
    }
    private func stopQR() {
        activeQRStart = nil
        starting = nil
        let runningPoll = polling
        runningPoll?.cancel(); polling = nil
        if let challenge, !confirmed { cancel(challenge.sessionID, after: runningPoll) }
        challenge = nil
        closing = operations.drain(provider.id)
        busy = false
    }
    private func cancel(_ id: String, after poll: Task<Void, Never>? = nil) {
        _ = operations.perform(provider.id) { [weak self, service] in
            await poll?.value
            do { try await service.cancel(id) }
            catch { if let self, !self.closed, !panCancelled(error) { self.notice = PanAccountNotice(error) } }
        }
    }
    deinit { polling?.cancel() }
}
