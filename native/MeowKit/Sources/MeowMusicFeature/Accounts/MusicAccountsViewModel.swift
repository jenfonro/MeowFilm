#if os(iOS) || os(macOS)
import Foundation
import Combine
import MeowMusicPlatform
import MeowMusicNativeService
import MeowContracts
import MeowDebug
import MeowUI

@MainActor public final class MusicAccountsViewModel: ObservableObject {
    @Published public private(set) var rows: [MusicAccountStatus] = []
    @Published public private(set) var isBusy = false
    @Published public private(set) var refreshingPlatform: MusicAccountPlatform?
    @Published public private(set) var refreshingProfilePlatform: MusicAccountPlatform?
    @Published public private(set) var loggingOutPlatform: MusicAccountPlatform?
    @Published public var error: String?
    @Published public private(set) var challenge: MusicLoginChallenge?
    @Published public private(set) var progress = MusicLoginProgress.waiting
    @Published public private(set) var loginPlatform: MusicAccountPlatform?
    @Published public private(set) var loginMethod = MusicAccountLoginMethod.qr
    @Published public var countryCode = "86"
    @Published public var phone = ""
    @Published public var code = ""
    @Published public private(set) var sendingSMS = false
    @Published public private(set) var submittingSMS = false
    @Published public private(set) var retryAt: Date?
    public var resendSeconds: Int { max(0, Int(ceil(retryAt?.timeIntervalSinceNow ?? 0))) }
    private let service: MusicAccountSessionService
    private var active = false
    private var smsAttempt: UUID?
    private final class Operation {
        var task: Task<Void, Never>?
    }
    private var operation: Operation?
    private var polling: Task<Void, Never>?
    private var retiring: Task<Void, Never>?

    public init(service: MusicAccountSessionService) {
        self.service = service
    }
    public func supportsSMS(_ platform: MusicAccountPlatform) -> Bool { platform != .qq }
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
        polling?.cancel()
        let operation = operation, polling = polling, qr = challenge?.id, sms = smsAttempt, service = service, prior = retiring
        self.operation = nil
        self.polling = nil
        smsAttempt = nil
        refreshingPlatform = nil
        refreshingProfilePlatform = nil
        loggingOutPlatform = nil
        sendingSMS = false
        submittingSMS = false
        loginPlatform = nil
        challenge = nil
        loginMethod = .qr
        phone = ""
        code = ""
        retryAt = nil
        isBusy = false
        retiring = Task { [weak self] in
            await prior?.value
            await operation?.task?.value
            await polling?.value
            do {
                if let qr { try await service.cancelQR(challengeID: qr) }
                _ = sms
            } catch { DebugRuntime.logError(.musicAccount, sub: "login", event: "cancel.error", error: error) }
        }
    }
    private func drainLogin() async throws {
        let old = polling
        pauseQRPolling()
        let qr = challenge?.id
        challenge = nil
        smsAttempt = nil
        await old?.value
        if let qr { try await service.cancelQR(challengeID: qr) }
    }
    /// Pauses QR polling without cancelling the unexpired challenge so a tab
    /// switch back to QR resumes the same login session.
    private func pauseQRPolling() {
        polling?.cancel()
        polling = nil
    }
    private var hasResumableChallenge: Bool {
        guard let challenge else { return false }
        return Date() < challenge.expiresAt && progress != .expired && progress != .confirmed
    }
    private func perform(transition: Bool = false, _ body: @escaping @MainActor () async throws -> Void) {
        guard active, transition || !isBusy else { return }
        if transition {
            polling?.cancel()
        }
        let previous = operation, drain = retiring
        isBusy = true
        error = nil
        let request = Operation()
        operation = request
        request.task = Task { [self] in
            defer {
                if operation === request {
                    operation = nil
                    isBusy = false
                    sendingSMS = false
                    submittingSMS = false
                }
            }
            await drain?.value
            await previous?.task?.value
            guard active, !Task.isCancelled else { return }
            isBusy = true
            do { try await body() }
            catch {
                if let failure = error as? MusicSMSFailure { retryAt = failure.retryAt }
                if active, !Task.isCancelled {
                    self.error = (error as? MusicSMSFailure)?.localizedDescription ?? MusicServiceError.sanitized(error).localizedDescription
                }
            }
        }
    }
    private func readStatuses() async throws {
        let values = try await service.statuses()
        guard active, !Task.isCancelled else { return }
        rows = values
    }
    public func reload() { perform { [self] in try await readStatuses() } }
    public func refreshProfile(_ platform: MusicAccountPlatform) {
        perform { [self] in
            refreshingProfilePlatform = platform
            defer { refreshingProfilePlatform = nil }
            _ = try await service.refreshProfile(platform: platform)
            try await readStatuses()
        }
    }
    public func validate(_ platform: MusicAccountPlatform) {
        perform { [self] in
            _ = try await service.validate(platform: platform)
            try await readStatuses()
        }
    }
    public func refreshSession(_ platform: MusicAccountPlatform) {
        guard canRefreshSession(platform) else { return }
        perform { [self] in
            refreshingPlatform = platform
            defer { refreshingPlatform = nil }
            _ = try await service.refreshCredential(platform: platform)
            try await readStatuses()
        }
    }
    public func setShareEnabled(_ platform: MusicAccountPlatform, enabled: Bool) {
        perform { [self] in
            _ = try await service.setShareEnabled(enabled, platform: platform)
            try await readStatuses()
        }
    }
    public func selectLogin(_ platform: MusicAccountPlatform) {
        guard active else { return }
        perform(transition: true) { [self] in
            try await drainLogin()
            guard active, !Task.isCancelled else { return }
            loginPlatform = platform
            loginMethod = .qr
            code = ""
            try await readStatuses()
            guard active, !Task.isCancelled else { return }
            let value = try await service.createQR(platform: platform)
            guard active, !Task.isCancelled else {
                try await service.cancelQR(challengeID: value.id)
                return
            }
            challenge = value
            progress = .waiting
            poll(value)
        }
    }
    public func selectMethod(_ method: MusicAccountLoginMethod) {
        guard active, let platform = loginPlatform, method != loginMethod,
              method != .sms || supportsSMS(platform) else { return }
        if method == .sms {
            pauseQRPolling()
            loginMethod = .sms
            code = ""
            error = nil
            return
        }
        loginMethod = .qr
        code = ""
        if hasResumableChallenge, let challenge {
            perform(transition: true) { [self] in
                guard active, !Task.isCancelled, loginMethod == .qr, self.challenge?.id == challenge.id else { return }
                poll(challenge)
            }
            return
        }
        perform(transition: true) { [self] in
            try await drainLogin()
            guard active, !Task.isCancelled else { return }
            let value = try await service.createQR(platform: platform)
            guard active, !Task.isCancelled else {
                try await service.cancelQR(challengeID: value.id)
                return
            }
            challenge = value
            progress = .waiting
            poll(value)
        }
    }
    private func poll(_ value: MusicLoginChallenge) {
        polling = Task { [self] in
            do {
                while active, !Task.isCancelled, loginMethod == .qr, challenge?.id == value.id {
                    let wait = min(3.0, max(0, value.expiresAt.timeIntervalSinceNow))
                    if wait == 0 {
                        progress = .expired
                        try await service.cancelQR(challengeID: value.id)
                        return
                    }
                    try await Task.sleep(for: .seconds(wait))
                    try Task.checkCancellation()
                    let result = try await service.pollQR(challengeID: value.id)
                    guard active, !Task.isCancelled, loginMethod == .qr, challenge?.id == value.id else { return }
                    progress = result
                    if result == .confirmed || result == .expired {
                        if result == .confirmed {
                            challenge = nil
                            loginPlatform = nil
                        }
                        try await service.cancelQR(challengeID: value.id)
                        try await readStatuses()
                        return
                    }
                }
            } catch {
                if active, !Task.isCancelled {
                    self.error = MusicServiceError.sanitized(error).localizedDescription
                    progress = .expired
                    do { try await service.cancelQR(challengeID: value.id) }
                    catch { DebugRuntime.logError(.musicAccount, sub: "login", event: "cancel.error", error: error) }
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
        let id = smsAttempt ?? UUID()
        smsAttempt = id
        let country = countryCode, number = phone
        perform { [self] in
            sendingSMS = true
            let result = try await service.sendSMS(platform: platform, countryCode: country, phone: number, attemptID: id)
            if smsAttempt == id { retryAt = result.retryAt }
        }
    }
    public func submitSMS() {
        guard canSubmitSMS, let platform = loginPlatform else { return }
        let id = smsAttempt ?? UUID()
        smsAttempt = id
        let country = countryCode, number = phone, captcha = code
        perform { [self] in
            submittingSMS = true
            _ = try await service.verifySMS(platform: platform, countryCode: country, phone: number, code: captcha, attemptID: id)
            if smsAttempt == id {
                loginPlatform = nil
                code = ""
                phone = ""
                smsAttempt = nil
            }
            try await readStatuses()
        }
    }
    public func logout(_ platform: MusicAccountPlatform) {
        perform { [self] in
            loggingOutPlatform = platform
            defer { loggingOutPlatform = nil }
            try await drainLogin()
            try await service.signOut(platform: platform)
            try await readStatuses()
        }
    }
    deinit { polling?.cancel() }
}
#endif
