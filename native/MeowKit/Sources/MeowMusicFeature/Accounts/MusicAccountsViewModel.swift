#if os(iOS) || os(macOS)
import Foundation
import Combine
import MeowMusicPlatform
import MeowMusicNativeService
import MeowContracts
import MeowUI

@MainActor public final class MusicAccountsViewModel: ObservableObject {
    public struct AccountState: Equatable {
        public var rows: [MusicAccountStatus] = []
        public var isBusy = false
        public var refreshingPlatform: MusicAccountPlatform?
        public var error: String?
        public var statusesRevision = 0
    }
    public struct LoginState: Equatable {
        public var platform: MusicAccountPlatform?
        public var method = MusicAccountLoginMethod.qr
        public var progress = MusicLoginProgress.waiting
        public var challenge: MusicLoginChallenge?
        public static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.platform == rhs.platform && lhs.method == rhs.method && lhs.progress == rhs.progress &&
            lhs.challenge?.id == rhs.challenge?.id && lhs.challenge?.image == rhs.challenge?.image &&
            lhs.challenge?.expiresAt == rhs.challenge?.expiresAt
        }
    }
    public struct SMSState: Equatable {
        public var countryCode = "86", phone = "", code = ""
        public var sending = false, submitting = false
        public var retryAt: Date?
    }
    @Published public private(set) var accountState = AccountState()
    @Published public private(set) var loginState = LoginState()
    @Published public private(set) var smsState = SMSState()
    public var rows: [MusicAccountStatus] { accountState.rows }
    public var isBusy: Bool { accountState.isBusy }
    public var refreshingPlatform: MusicAccountPlatform? { accountState.refreshingPlatform }
    public var statusesRevision: Int { accountState.statusesRevision }
    public var error: String? { get { accountState.error } set { accountState.error = newValue } }
    public var challenge: MusicLoginChallenge? { loginState.challenge }
    public var progress: MusicLoginProgress { loginState.progress }
    public var loginPlatform: MusicAccountPlatform? { loginState.platform }
    public var loginMethod: MusicAccountLoginMethod { loginState.method }
    public var countryCode: String { get { smsState.countryCode } set { smsState.countryCode = newValue } }
    public var phone: String { get { smsState.phone } set { smsState.phone = newValue } }
    public var code: String { get { smsState.code } set { smsState.code = newValue } }
    public var sendingSMS: Bool { smsState.sending }
    public var submittingSMS: Bool { smsState.submitting }
    public var resendSeconds: Int { max(0, Int(ceil(smsState.retryAt?.timeIntervalSinceNow ?? 0))) }
    private let service: MusicAccountSessionService
    private let onSessionChanged: @MainActor (MusicAccountPlatform) -> Void
    private var active = false
    private var smsAttempt: UUID?
    private final class Operation {
        var task: Task<Void, Never>?
    }
    private var operation: Operation?
    private var polling: Task<Void, Never>?
    private var retiring: Task<Void, Never>?

    public init(service: MusicAccountSessionService,
                onSessionChanged: @escaping @MainActor (MusicAccountPlatform) -> Void = { _ in }) {
        self.service = service; self.onSessionChanged = onSessionChanged
    }
    public func supportsSMS(_ platform: MusicAccountPlatform) -> Bool { platform != .qq }
    public var supportsProfileRefresh: Bool { true }
    public func showsSessionRefresh(_ platform: MusicAccountPlatform) -> Bool {
        rows.contains { $0.platform == platform && ($0.phase == .signedIn || $0.phase == .requiresValidation) }
    }
    public func canRefreshSession(_ platform: MusicAccountPlatform) -> Bool {
        active && !isBusy && loginPlatform == nil && showsSessionRefresh(platform)
    }
    public func activate(loginPlatform: MusicAccountPlatform? = nil) {
        guard !active else { return }
        active = true
        if let loginPlatform { selectLogin(loginPlatform) } else { reload() }
    }
    public func deactivate() {
        guard active else { return }
        active = false
        operation?.task?.cancel()
        polling?.cancel()
        let operation = operation, polling = polling, qr = challenge?.id, sms = smsAttempt, service = service, prior = retiring
        self.operation = nil; self.polling = nil; smsAttempt = nil
        loginState = LoginState(); smsState = SMSState(); accountState.isBusy = false
        retiring = Task {
            await prior?.value
            await operation?.task?.value
            await polling?.value
            if let qr { await service.cancelQR(challengeID: qr) }
            if let sms { await service.cancelSMS(attemptID: sms) }
        }
    }
    private func drainLogin() async {
        polling?.cancel()
        let old = polling, qr = challenge?.id, sms = smsAttempt
        polling = nil; loginState.challenge = nil; smsAttempt = nil
        await old?.value
        if let qr { await service.cancelQR(challengeID: qr) }
        if let sms { await service.cancelSMS(attemptID: sms) }
    }
    private func perform(transition: Bool = false, _ body: @escaping @MainActor () async throws -> Void) {
        guard active, transition || !isBusy else { return }
        if transition { operation?.task?.cancel(); polling?.cancel() }
        let previous = operation, drain = retiring
        accountState.isBusy = true; accountState.error = nil
        let request = Operation()
        operation = request
        request.task = Task { [self] in
            defer {
                if operation === request {
                    operation = nil
                    accountState.isBusy = false; smsState.sending = false; smsState.submitting = false
                }
            }
            await drain?.value
            await previous?.task?.value
            guard active, !Task.isCancelled else { return }
            accountState.isBusy = true
            do { try await body() }
            catch {
                if let failure = error as? MusicSMSFailure { smsState.retryAt = failure.retryAt }
                if active, !Task.isCancelled { accountState.error = MusicServiceError.sanitized(error).localizedDescription }
            }
        }
    }
    private func readStatuses() async throws {
        let values = try await service.statuses()
        guard active, !Task.isCancelled else { return }
        accountState.rows = values; accountState.statusesRevision += 1
    }
    public func reload() { perform { [self] in try await readStatuses() } }
    public func reloadStatuses() { reload() }
    public func refreshProfile(_ platform: MusicAccountPlatform) {
        perform { [self] in _ = try await service.refreshProfile(platform: platform); try await readStatuses() }
    }
    public func validate(_ platform: MusicAccountPlatform) {
        perform { [self] in _ = try await service.validate(platform: platform); onSessionChanged(platform); try await readStatuses() }
    }
    public func refreshSession(_ platform: MusicAccountPlatform) {
        guard canRefreshSession(platform) else { return }
        perform { [self] in
            accountState.refreshingPlatform = platform
            defer { accountState.refreshingPlatform = nil }
            _ = try await service.refreshCredential(platform: platform)
            onSessionChanged(platform); try await readStatuses()
        }
    }
    public func beginLogin(_ platform: MusicAccountPlatform) { selectLogin(platform) }
    public func selectLogin(_ platform: MusicAccountPlatform) {
        guard active else { return }
        perform(transition: true) { [self] in
            await drainLogin()
            guard active, !Task.isCancelled else { return }
            loginState.platform = platform; loginState.method = .qr; smsState.code = ""
            try await readStatuses()
            guard active, !Task.isCancelled else { return }
            let value = try await service.createQR(platform: platform)
            guard active, !Task.isCancelled else { await service.cancelQR(challengeID: value.id); return }
            loginState.challenge = value; loginState.progress = .waiting
            poll(value)
        }
    }
    public func selectMethod(_ method: MusicAccountLoginMethod) {
        guard active, let platform = loginPlatform, method != loginMethod,
              method != .sms || supportsSMS(platform) else { return }
        perform(transition: true) { [self] in
            await drainLogin()
            guard active, !Task.isCancelled else { return }
            loginState.method = method; loginState.platform = platform; smsState.code = ""
            if method == .qr {
                let value = try await service.createQR(platform: platform)
                guard active, !Task.isCancelled else { await service.cancelQR(challengeID: value.id); return }
                loginState.challenge = value; loginState.progress = .waiting; poll(value)
            }
        }
    }
    private func poll(_ value: MusicLoginChallenge) {
        polling = Task { [self] in
            do {
                while active, !Task.isCancelled, challenge?.id == value.id {
                    let wait = min(3.0, max(0, value.expiresAt.timeIntervalSinceNow))
                    if wait == 0 { loginState.progress = .expired; await service.cancelQR(challengeID: value.id); return }
                    try await Task.sleep(for: .seconds(wait))
                    try Task.checkCancellation()
                    let result = try await service.pollQR(challengeID: value.id)
                    guard active, !Task.isCancelled, challenge?.id == value.id else { return }
                    loginState.progress = result
                    if result == .confirmed || result == .expired {
                        if result == .confirmed { onSessionChanged(value.platform); loginState.challenge = nil; loginState.platform = nil }
                        await service.cancelQR(challengeID: value.id)
                        try await readStatuses(); return
                    }
                }
            } catch {
                if active, !Task.isCancelled {
                    accountState.error = MusicServiceError.sanitized(error).localizedDescription
                    loginState.progress = .expired
                    await service.cancelQR(challengeID: value.id)
                }
            }
        }
    }
    private var validPhone: Bool {
        let digits = { (value: String, count: ClosedRange<Int>) in count.contains(value.utf8.count) && value.utf8.allSatisfy { (48...57).contains($0) } }
        return loginPlatform != nil && digits(countryCode, 1...4) && countryCode.first != "0" && digits(phone, 5...15) &&
            (countryCode != "86" || phone.utf8.count == 11 && phone.first == "1") && (loginPlatform != .kugou || countryCode == "86")
    }
    public var canSendSMS: Bool { active && loginMethod == .sms && validPhone && !isBusy && resendSeconds == 0 }
    public var canSubmitSMS: Bool { active && loginMethod == .sms && validPhone && !isBusy && (4...8).contains(code.utf8.count) && code.utf8.allSatisfy { (48...57).contains($0) } }
    public func sendSMS() {
        guard canSendSMS, let platform = loginPlatform else { return }
        let id = smsAttempt ?? UUID(); smsAttempt = id
        let country = countryCode, number = phone
        perform { [self] in
            smsState.sending = true
            let result = try await service.sendSMS(platform: platform, countryCode: country, phone: number, attemptID: id)
            if smsAttempt == id { smsState.retryAt = result.retryAt }
        }
    }
    public func submitSMS() {
        guard canSubmitSMS, let platform = loginPlatform else { return }
        let id = smsAttempt ?? UUID(); smsAttempt = id
        let country = countryCode, number = phone, captcha = code
        perform { [self] in
            smsState.submitting = true
            _ = try await service.verifySMS(platform: platform, countryCode: country, phone: number, code: captcha, attemptID: id)
            onSessionChanged(platform)
            if smsAttempt == id { loginState.platform = nil; smsState.code = ""; smsState.phone = ""; smsAttempt = nil }
            try await readStatuses()
        }
    }
    public func cancelLogin() { deactivate() }
    public func logout(_ platform: MusicAccountPlatform) {
        perform { [self] in await drainLogin(); try await service.logout(platform: platform); onSessionChanged(platform); try await readStatuses() }
    }
    func flushCleanup() async { await retiring?.value }
    deinit { polling?.cancel() }
}
#endif
