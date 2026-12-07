import Foundation
import Combine
import MeowDebug
import MeowRuntime

public enum PanLoginMethod: Sendable, Hashable { case qr, manual }

@MainActor
public final class PanLoginModel: ObservableObject {
    public struct State: Equatable {
        public var method: PanLoginMethod
        public var challenge: PanLoginChallenge?
        public var progress: PanLoginProgress?
        public var busy = false
        public var confirmed = false
        public var saved = false
    }
    public let provider: PanProvider
    @Published public private(set) var state: State
    @Published public var draft: [String: String] = [:]
    @Published private(set) var notice: PanAccountNotice?
    public var method: PanLoginMethod { state.method }
    public var challenge: PanLoginChallenge? { state.challenge }
    public var progress: PanLoginProgress? { state.progress }
    public var busy: Bool { state.busy }
    public var confirmed: Bool { state.confirmed }
    public var saved: Bool { state.saved }
    public var completed: Bool { confirmed || saved }
    public var validateChallenge: (PanLoginChallenge.Payload) throws -> Void = { _ in }
    private let service: PanAccountService
    private let operations: PanAccountOperations
    private let update: (PanAccount) -> Void
    private var visible = false
    private var closed = false
    private var starting: Task<Void, Never>?
    private var saving: Task<Void, Never>?
    private(set) var polling: Task<Void, Never>?
    private(set) var closing: Task<Void, Never>?

    init(provider: PanProvider, service: PanAccountService, operations: PanAccountOperations,
         manual: Bool = false, update: @escaping (PanAccount) -> Void) {
        self.provider = provider; self.service = service; self.operations = operations; self.update = update
        state = State(method: manual || !provider.login ? .manual : .qr)
    }
    public var canRetry: Bool { method == .qr && !busy && !completed && (progress == .expired || progress == .cancelled || notice != nil) }
    private var acceptsQR: Bool { !closed && visible && method == .qr && !completed }

    public func setVisible(_ value: Bool) {
        guard !closed else { return }
        visible = value
        if value {
            if method == .qr, !completed, challenge == nil { start() }
        } else if method == .qr { stopQR() }
    }
    public func selectMethod(_ value: PanLoginMethod) {
        guard !closed, !completed, !busy || method == .qr, value != method,
              value == .manual || provider.login else { return }
        stopQR(); state.method = value; notice = nil; state.progress = nil; draft.removeAll()
        if visible, method == .qr { start() }
    }
    @discardableResult
    public func retry() -> Task<Void, Never>? {
        guard acceptsQR else { return nil }
        stopQR(); return start()
    }
    @discardableResult
    public func start() -> Task<Void, Never>? {
        guard acceptsQR, starting == nil, polling == nil else { return starting }
        notice = nil; state.busy = true; state.progress = nil
        let provider = provider.id
        let receipt = operations.perform(provider) { [weak self, service] in
            guard let self else { return }
            defer { self.starting = nil }
            guard self.acceptsQR else { return }
            do {
                let challenge = try await service.start(provider)
                guard self.acceptsQR else {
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
                self.state.challenge = challenge; self.state.progress = .pending; self.state.busy = false
                self.beginPolling(challenge)
            } catch {
                guard self.acceptsQR else { return }
                self.state.busy = false
                if panCancelled(error) { self.state.progress = .cancelled }
                else { self.notice = PanAccountNotice(error) }
            }
        }
        let task = Task { _ = await receipt.result }
        starting = task
        return task
    }

    public func save() {
        guard visible, !closed, method == .manual, !busy, !completed, saving == nil else { return }
        notice = nil; state.busy = true
        let credentials: RuntimeValue
        do { credentials = try provider.credentials(from: draft) }
        catch { state.busy = false; notice = PanAccountNotice(error); return }
        let receipt = operations.performLocal(provider.id) { [weak self, service, provider] in
            do {
                let account = try await service.replace(provider.id, credentials: credentials)
                guard let self else { return }
                self.saving = nil; self.update(account); self.state.saved = true
                self.draft.removeAll(); self.state.busy = false
            } catch {
                guard let self else { return }
                self.saving = nil; self.state.busy = false
                if !panCancelled(error) { self.notice = PanAccountNotice(error) }
            }
        }
        saving = Task { _ = await receipt.result }
    }

    public func close() {
        guard !closed else { return }
        closed = true; visible = false; stopQR(); draft.removeAll()
    }

    private func beginPolling(_ challenge: PanLoginChallenge) {
        polling = Task { [weak self, service] in
            do {
                while !Task.isCancelled {
                    guard let self, self.acceptsQR, self.challenge?.sessionID == challenge.sessionID else { return }
                    if Date() >= challenge.expiresAt {
                        self.state.challenge = nil; self.polling = nil; self.state.progress = .expired
                        self.cancel(challenge.sessionID); return
                    }
                    let receipt = try await service.poll(challenge.sessionID, provider: challenge.provider)
                    guard self.acceptsQR, self.challenge?.sessionID == challenge.sessionID else { return }
                    self.state.progress = receipt.progress
                    switch receipt.progress {
                    case .confirmed:
                        guard let account = receipt.account else { throw PanAccountError.unconfirmed }
                        self.update(account); self.state.confirmed = true; self.state.challenge = nil
                        self.state.busy = false; self.draft.removeAll(); self.polling = nil; return
                    case .expired, .cancelled:
                        self.state.challenge = nil; self.polling = nil; self.cancel(challenge.sessionID); return
                    case .pending, .scanned: break
                    }
                    try await Task.sleep(for: .seconds(2))
                }
            } catch {
                guard let self, self.acceptsQR, self.challenge?.sessionID == challenge.sessionID else { return }
                self.polling = nil; self.state.challenge = nil; self.cancel(challenge.sessionID)
                if error as? RuntimeHTTPError == .remote("LOGIN_EXPIRED") { self.state.progress = .expired }
                else if panCancelled(error) { self.state.progress = .cancelled }
                else { self.notice = PanAccountNotice(error) }
            }
        }
    }
    private func stopQR() {
        let runningPoll = polling
        runningPoll?.cancel(); polling = nil
        if let challenge, !confirmed { cancel(challenge.sessionID, after: runningPoll) }
        state.challenge = nil
        closing = operations.drain(provider.id)
        state.busy = false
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
