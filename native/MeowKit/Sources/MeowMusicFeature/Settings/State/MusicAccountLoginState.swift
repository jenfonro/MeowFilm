#if os(iOS)
import MeowMusicPlatform
import MeowMusicNativeService
import MeowContracts
import MeowUI
import Foundation
import UIKit
import Combine

struct MusicSMSLoginInputs: Equatable {
    let countryCode, phone, code: String
}

@MainActor
final class MusicSMSLoginFieldsState: ObservableObject {
    @Published private(set) var value: MusicSMSLoginInputs
    private let model: MusicAccountsViewModel
    private var subscription: AnyCancellable?

    init(model: MusicAccountsViewModel) {
        self.model = model
        value = .init(countryCode: model.countryCode, phone: model.phone, code: model.code)
        subscription = Publishers.CombineLatest3(model.$smsState.map(\.countryCode), model.$smsState.map(\.phone), model.$smsState.map(\.code))
            .dropFirst()
            .map { country, phone, code in MusicSMSLoginInputs(countryCode: country, phone: phone, code: code) }
            .removeDuplicates()
            .sink { [weak self] in self?.value = $0 }
    }

    func setCountryCode(_ value: String) { model.countryCode = String(value.prefix(4)) }
    func setPhone(_ value: String) { model.phone = String(value.prefix(15)) }
    func setCode(_ value: String) { model.code = String(value.prefix(8)) }
}

struct MusicSMSLoginActionsSnapshot: Equatable {
    let resendSeconds: Int
    let canSend, canSubmit: Bool
    /// A code was requested for the current phone number, so the action reads as a resend.
    var sent = false
}

@MainActor
final class MusicSMSLoginActionsState: ObservableObject {
    @Published private(set) var value: MusicSMSLoginActionsSnapshot
    private let model: MusicAccountsViewModel
    private var subscription: AnyCancellable?
    private var sentPhone: String?
    private var clock: AnyCancellable?

    init(model: MusicAccountsViewModel) {
        self.model = model
        value = .init(resendSeconds: model.resendSeconds, canSend: model.canSendSMS, canSubmit: model.canSubmitSMS)
        let changes = [
            model.$smsState.map { max(0, Int(ceil($0.retryAt?.timeIntervalSinceNow ?? 0))) }.dropFirst().map { _ -> Void in }.eraseToAnyPublisher(),
            model.$accountState.map(\.isBusy).dropFirst().map { _ -> Void in }.eraseToAnyPublisher(),
            model.$loginState.map(\.method).dropFirst().map { _ -> Void in }.eraseToAnyPublisher(),
            model.$loginState.map(\.platform).dropFirst().map { _ -> Void in }.eraseToAnyPublisher(),
            model.$smsState.map(\.countryCode).dropFirst().map { _ -> Void in }.eraseToAnyPublisher(),
            model.$smsState.map(\.phone).dropFirst().map { _ -> Void in }.eraseToAnyPublisher(),
            model.$smsState.map(\.code).dropFirst().map { _ -> Void in }.eraseToAnyPublisher()
        ]
        subscription = Publishers.MergeMany(changes).receive(on: RunLoop.main)
            .sink { [weak self] in self?.refresh() }
    }

    func setVisible(_ visible: Bool) {
        clock = nil
        guard visible else { return }
        clock = Timer.publish(every: 1, on: .main, in: .common).autoconnect()
            .sink { [weak self] _ in self?.refresh() }
        refresh()
    }

    func send() { model.sendSMS() }
    func submit() { model.submitSMS() }

    func refresh() {
        if model.resendSeconds > 0 { sentPhone = model.phone }
        if model.loginPlatform == nil || sentPhone != model.phone { sentPhone = nil }
        let next = MusicSMSLoginActionsSnapshot(
            resendSeconds: model.resendSeconds, canSend: model.canSendSMS, canSubmit: model.canSubmitSMS,
            sent: sentPhone != nil
        )
        if value != next { value = next }
    }
}

@MainActor
final class MusicAccountLoginState: ObservableObject {
    public struct SelectionState: Equatable {
        public var method: MusicAccountLoginMethod = MusicAccountLoginMethod.qr
        public static func == (lhs: Self, rhs: Self) -> Bool {
            (lhs.method == rhs.method)
        }
    }
    @Published private(set) var selectionState = SelectionState()
    public struct ContentState: Equatable {
        public var image: UIImage? = nil
        public static func == (lhs: Self, rhs: Self) -> Bool {
            (lhs.image == rhs.image)
        }
    }
    @Published private(set) var contentState = ContentState()
    public struct FeedbackState: Equatable {
        public var status: String? = nil
        public var canRetry: Bool = false
        public static func == (lhs: Self, rhs: Self) -> Bool {
            (lhs.status == rhs.status) &&
            (lhs.canRetry == rhs.canRetry)
        }
    }
    @Published private(set) var feedbackState = FeedbackState()
    public struct ActivityState: Equatable {
        public var signedIn: Bool = false
        public var checkingAccount: Bool = false
        public static func == (lhs: Self, rhs: Self) -> Bool {
            (lhs.signedIn == rhs.signedIn) &&
            (lhs.checkingAccount == rhs.checkingAccount)
        }
    }
    @Published private(set) var activityState = ActivityState()
    @Published private(set) var canRefreshQR = false

    private(set) var method: MusicAccountLoginMethod {
        get { selectionState.method }
        set { selectionState.method = newValue }
    }
    private(set) var image: UIImage? {
        get { contentState.image }
        set { contentState.image = newValue }
    }
    private(set) var status: String? {
        get { feedbackState.status }
        set { feedbackState.status = newValue }
    }
    private(set) var canRetry: Bool {
        get { feedbackState.canRetry }
        set { feedbackState.canRetry = newValue }
    }
    private(set) var signedIn: Bool {
        get { activityState.signedIn }
        set { activityState.signedIn = newValue }
    }
    private(set) var checkingAccount: Bool {
        get { activityState.checkingAccount }
        set { activityState.checkingAccount = newValue }
    }
    let fields: MusicSMSLoginFieldsState
    let actions: MusicSMSLoginActionsState
    let supportsSMS: Bool
    let model: MusicAccountsViewModel
    let platform: MusicAccountPlatform
    private let owner: MusicViewModel
    private var started = false
    private var activatedOnce = false
    private var imageData: Data?
    private var cachedImage: UIImage?
    private var subscriptions: Set<AnyCancellable> = []

    var isActive: Bool { started && !owner.isClosed }

    init(
        owner: MusicViewModel,
        service: MusicAccountSessionService,
        platform: MusicAccountPlatform
    ) {
        self.owner = owner; self.platform = platform
        model = MusicAccountsViewModel(service: service, onSessionChanged: { _ in })
        fields = MusicSMSLoginFieldsState(model: model)
        actions = MusicSMSLoginActionsState(model: model)
        supportsSMS = model.supportsSMS(platform)
        model.$loginState.map(\.challenge).dropFirst().map { $0?.image }.removeDuplicates()
            .sink { [weak self] in self?.updateImage($0) }
            .store(in: &subscriptions)
        let changes = [
            model.$loginState.map(\.method).dropFirst().map { _ -> Void in }.eraseToAnyPublisher(),
            model.$loginState.map(\.progress).dropFirst().map { _ -> Void in }.eraseToAnyPublisher(),
            model.$accountState.map(\.isBusy).dropFirst().map { _ -> Void in }.eraseToAnyPublisher(),
            model.$loginState.map(\.platform).dropFirst().map { _ -> Void in }.eraseToAnyPublisher(),
            model.$loginState.map(\.challenge).dropFirst().map { _ -> Void in }.eraseToAnyPublisher(),
            model.$accountState.map(\.rows).dropFirst().map { _ -> Void in }.eraseToAnyPublisher(),
            model.$smsState.map(\.submitting).dropFirst().map { _ -> Void in }.eraseToAnyPublisher()
        ]
        Publishers.MergeMany(changes).receive(on: RunLoop.main)
            .sink { [weak self] in self?.refreshPresentation() }
            .store(in: &subscriptions)
        model.$accountState.map(\.statusesRevision).dropFirst().receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.finishAccountCheck() }
            .store(in: &subscriptions)
        model.$accountState.map(\.error).dropFirst().compactMap { $0 }.receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.finishAccountCheck() }
            .store(in: &subscriptions)
    }

    var canFinish: Bool {
        isActive && signedIn && !checkingAccount
    }

    func start() {
        guard !started else { reconcileAccess(); return }
        started = true
        actions.setVisible(true)
        reconcileAccess()
        actions.refresh()
        refreshPresentation()
    }

    func reconcileAccess() {
        guard started else { return }
        let open = !owner.isClosed
        if !open {
            checkingAccount = false
            model.deactivate()
            actions.refresh()
            refreshPresentation()
            return
        }
        guard !activatedOnce else { return }
        activatedOnce = true
        checkingAccount = false
        model.activate(loginPlatform: platform)
        actions.refresh()
        refreshPresentation()
    }

    func selectMethod(_ value: MusicAccountLoginMethod) {
        guard isActive else { return }
        model.selectMethod(value)
    }

    func retry() {
        guard canRetry, isActive else { return }
        model.selectLogin(platform)
    }

    func refreshQR() {
        guard canRefreshQR, isActive else { return }
        model.selectLogin(platform)
    }

    func accountSessionChanged(_ changed: MusicAccountPlatform) {
        guard changed == platform, isActive else { return }
        checkingAccount = true
        model.reloadStatuses()
    }

    func close() {
        actions.setVisible(false)
        started = false; activatedOnce = false; checkingAccount = false
        model.deactivate()
        imageData = nil; cachedImage = nil; image = nil
        actions.refresh()
        refreshPresentation()
    }

    private func finishAccountCheck() {
        guard checkingAccount else { return }
        checkingAccount = false
        refreshPresentation()
    }

    private func updateImage(_ data: Data?) {
        guard let data else { image = nil; return }
        if imageData != data {
            imageData = data
            cachedImage = UIImage(data: data)
        }
        image = cachedImage
    }

    private func refreshPresentation() {
        if method != model.loginMethod { method = model.loginMethod }
        let nextSignedIn = model.rows.first { $0.platform == platform }?.phase == .signedIn
        if signedIn != nextSignedIn { signedIn = nextSignedIn }
        let nextStatus: String? = !isActive ? MusicAccountStatus.Phase.unavailable.title
            : signedIn ? MusicLoginProgress.confirmed.title
            : method == .qr ? (model.challenge == nil ? nil : model.progress.title)
            : model.submittingSMS ? MusicAccountStatus.Phase.signingIn.title : nil
        if status != nextStatus { status = nextStatus }
        let retry = isActive && !model.isBusy && !signedIn &&
            (model.loginPlatform == nil || method == .qr && (model.challenge == nil || model.progress == .expired))
        if canRetry != retry { canRetry = retry }
        let refresh = isActive && !model.isBusy && !signedIn && method == .qr && model.challenge != nil && !canRetry
        if canRefreshQR != refresh { canRefreshQR = refresh }
    }
}
#endif
