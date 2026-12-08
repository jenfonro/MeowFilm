#if os(iOS)
import Combine
import UIKit
import MeowDebug
import MeowMusicPlatform
import MeowUI

@MainActor
final class MusicAccountLoginViewController: FloatingCardDialogController {
    let model: MusicAccountsViewModel
    let platform: MusicAccountPlatform
    let accounts: MusicAccountAccessStore
    let methodControl = SettingsSegmentedControl(items: ["验证码登录", "扫码登录"])
    let phoneField = UITextField()
    let codeField = UITextField()
    let regionButton = UIButton(type: .system)
    let sendCodeButton = UIButton(type: .system)
    let qrImageView = UIImageView()
    private let qrContainer = UIStackView()
    private let smsContainer = UIStackView()
    private let qrStatus = UILabel()
    private let qrSpinner = UIActivityIndicatorView(style: .medium)
    private var qrAction: SettingsActionButton!
    private var qrRefresh: SettingsActionButton!
    private var submit: SettingsActionButton!
    private var subscriptions: Set<AnyCancellable> = []
    private var clock: AnyCancellable?
    private var renderedImage: Data?
    var image: UIImage? { qrImageView.image }
    var signedIn: Bool { accounts.snapshots[platform]?.status.phase == .signedIn }
    var canRetry: Bool { model.progress == .expired || model.error != nil }

    init(service: MusicAccountSessionService, accounts: MusicAccountAccessStore, platform: MusicAccountPlatform,
         appearance: MusicAppearancePreferencesStore, themeProvider: any PageThemeProviding) {
        self.accounts = accounts
        self.platform = platform
        model = MusicAccountsViewModel(service: service)
        super.init(title: platform.title + "登录", themeProvider: themeProvider)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.accessibilityIdentifier = "music.accounts.login"
        setHeaderLeading(SettingsBadgeView(assetName: platform.settingsLogoName, symbol: "music.note", size: 34))
        methodControl.accessibilityIdentifier = "music.accounts.login.method"
        methodControl.accessibilityLabel = "登录方式"
        methodControl.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            model.selectMethod(methodControl.selectedSegmentIndex == 0 ? .sms : .qr)
        }, for: .valueChanged)
        registerThemeable(methodControl)
        addBodyView(methodControl)
        buildQR()
        buildSMS()
        model.objectWillChange.receive(on: RunLoop.main).sink { [weak self] in
            self?.render()
            self?.finishIfSignedIn()
        }.store(in: &subscriptions)
        accounts.$snapshots.receive(on: RunLoop.main).sink { [weak self] _ in self?.finishIfSignedIn() }
            .store(in: &subscriptions)
        render()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        model.activate(loginPlatform: platform)
        clock = Timer.publish(every: 1, on: .main, in: .common).autoconnect()
            .sink { [weak self] _ in self?.renderSMS() }
        render()
    }
    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        clock = nil
        model.deactivate()
    }
    override func dialogWillClose() {
        super.dialogWillClose()
        clock = nil
        subscriptions.removeAll()
        model.deactivate()
    }
    override func requestDismiss() { closeCard() }

    private func buildQR() {
        qrContainer.axis = .vertical
        qrContainer.alignment = .center
        qrContainer.spacing = 16
        qrImageView.contentMode = .scaleAspectFit
        qrImageView.layer.magnificationFilter = .nearest
        qrImageView.isAccessibilityElement = true
        qrImageView.accessibilityLabel = "登录二维码"
        qrImageView.accessibilityIdentifier = "music.accounts.login.qr"
        qrImageView.addSubview(qrSpinner)
        qrSpinner.translatesAutoresizingMaskIntoConstraints = false
        qrSpinner.hidesWhenStopped = true
        NSLayoutConstraint.activate([
            qrImageView.widthAnchor.constraint(equalToConstant: 200),
            qrImageView.heightAnchor.constraint(equalToConstant: 200),
            qrSpinner.centerXAnchor.constraint(equalTo: qrImageView.centerXAnchor),
            qrSpinner.centerYAnchor.constraint(equalTo: qrImageView.centerYAnchor)
        ])
        qrStatus.font = .preferredFont(forTextStyle: .subheadline)
        qrStatus.adjustsFontForContentSizeCategory = true
        qrStatus.numberOfLines = 0
        qrStatus.textAlignment = .center
        registerMutedLabel(qrStatus)
        qrRefresh = SettingsActionButton(title: "刷新二维码", style: .secondary, theme: theme) { [weak self] in
            guard let self else { return }
            model.selectLogin(platform)
        }
        qrAction = SettingsActionButton(title: "保存二维码", style: .primary, theme: theme) { [weak self] in
            guard let self else { return }
            if canRetry { retry() }
            else if let image { presentQRShare(image) }
        }
        qrRefresh.accessibilityIdentifier = "music.accounts.login.qrRefresh"
        qrAction.accessibilityIdentifier = "music.accounts.login.qrAction"
        registerThemeable(qrRefresh)
        registerThemeable(qrAction)
        let buttons = UIStackView(arrangedSubviews: [qrRefresh, qrAction])
        buttons.spacing = 12
        buttons.distribution = .fillEqually
        for child in [qrImageView, qrStatus, buttons] { qrContainer.addArrangedSubview(child) }
        buttons.widthAnchor.constraint(equalTo: qrContainer.widthAnchor).isActive = true
        addBodyView(qrContainer)
    }

    private func buildSMS() {
        smsContainer.axis = .vertical
        smsContainer.spacing = 12
        configure(phoneField, label: "手机号", identifier: "phone", contentType: .telephoneNumber) { [weak self] text in
            self?.model.phone = String(text.prefix(15))
        }
        configure(codeField, label: "验证码", identifier: "code", contentType: .oneTimeCode) { [weak self] text in
            self?.model.code = String(text.prefix(8))
        }
        regionButton.showsMenuAsPrimaryAction = true
        regionButton.accessibilityLabel = "区号"
        regionButton.isEnabled = platform != .kugou
        regionButton.setContentHuggingPriority(.required, for: .horizontal)
        sendCodeButton.accessibilityIdentifier = "music.accounts.login.sendCode"
        sendCodeButton.addAction(UIAction { [weak self] _ in self?.model.sendSMS() }, for: .touchUpInside)
        sendCodeButton.setContentHuggingPriority(.required, for: .horizontal)
        for (field, accessory, leading) in [(phoneField, regionButton, true), (codeField, sendCodeButton, false)] {
            let divider = SettingsDividerView(axis: .vertical)
            divider.heightAnchor.constraint(equalToConstant: 22).isActive = true
            let row = UIStackView(arrangedSubviews: leading ? [accessory, divider, field] : [field, divider, accessory])
            row.alignment = .center
            row.spacing = 12
            row.isLayoutMarginsRelativeArrangement = true
            row.layoutMargins = .init(top: 0, left: 14, bottom: 0, right: 14)
            row.heightAnchor.constraint(greaterThanOrEqualToConstant: 48).isActive = true
            let surface = SettingsRowBackgroundView(theme: theme)
            row.insertSubview(surface, at: 0)
            surface.pinEdges(to: row)
            registerThemeable(surface)
            registerThemeable(divider)
            smsContainer.addArrangedSubview(SettingsInputSection(title: field.accessibilityLabel ?? "", input: row))
        }
        submit = SettingsActionButton(title: "登录", style: .primary, theme: theme) { [weak self] in self?.model.submitSMS() }
        submit.accessibilityIdentifier = "music.accounts.login.submit"
        registerThemeable(submit)
        smsContainer.addArrangedSubview(submit)
        addBodyView(smsContainer)
    }

    private func configure(_ field: UITextField, label: String, identifier: String, contentType: UITextContentType,
                           changed: @escaping (String) -> Void) {
        field.keyboardType = .numberPad
        field.textContentType = contentType
        field.font = .preferredFont(forTextStyle: .body)
        field.adjustsFontForContentSizeCategory = true
        field.accessibilityLabel = label
        field.accessibilityIdentifier = "music.accounts.login." + identifier
        field.addAction(UIAction { [weak field] _ in changed(field?.text ?? "") }, for: .editingChanged)
    }

    func retry() {
        model.error = nil
        if model.loginMethod == .qr { model.selectLogin(platform) }
        else { model.reload() }
    }
    private func render() {
        guard isViewLoaded else { return }
        setErrorMessage(model.error)
        methodControl.isHidden = !model.supportsSMS(platform)
        methodControl.selectedSegmentIndex = model.loginMethod == .sms ? 0 : 1
        qrContainer.isHidden = model.loginMethod != .qr
        smsContainer.isHidden = model.loginMethod != .sms
        let data = model.challenge?.image
        if renderedImage != data {
            renderedImage = data
            qrImageView.image = data.flatMap { UIImage(data: $0) }
        }
        qrStatus.text = model.progress.title
        qrAction.setTitle(canRetry ? "重试" : "保存二维码", for: .normal)
        qrAction.isHidden = !canRetry && image == nil
        qrRefresh.isEnabled = !model.isBusy
        if model.isBusy && image == nil { qrSpinner.startAnimating() }
        else { qrSpinner.stopAnimating() }
        renderSMS()
    }
    private func renderSMS() {
        guard isViewLoaded else { return }
        if !phoneField.isFirstResponder { phoneField.text = model.phone }
        if !codeField.isFirstResponder { codeField.text = model.code }
        let regions = [("中国大陆", "86"), ("中国香港", "852"), ("中国澳门", "853"), ("中国台湾", "886")]
        regionButton.setTitle("+" + model.countryCode, for: .normal)
        regionButton.menu = UIMenu(children: regions.map { name, code in
            UIAction(title: name + " +" + code, state: model.countryCode == code ? .on : .off) { [weak self] _ in
                self?.model.countryCode = code
            }
        })
        let seconds = model.retryAt.map { max(0, Int(ceil($0.timeIntervalSinceNow))) } ?? 0
        sendCodeButton.setTitle(seconds > 0 ? "\(seconds) 秒后重发" : model.retryAt == nil ? "获取验证码" : "重新获取", for: .normal)
        sendCodeButton.isEnabled = model.canSendSMS
        submit.isEnabled = model.canSubmitSMS
    }
    override func applyTheme() {
        super.applyTheme()
        for field in [phoneField, codeField] {
            field.textColor = UIColor(theme.settings.ink)
            field.tintColor = UIColor(theme.settings.accent)
        }
        regionButton.tintColor = UIColor(theme.settings.ink)
        sendCodeButton.tintColor = UIColor(theme.settings.accent)
        qrSpinner.color = UIColor(theme.settings.muted)
    }
    private func finishIfSignedIn() {
        if signedIn && !model.isBusy { closeCard() }
    }
    private func closeCard() {
        guard presentingViewController != nil, !isBeingDismissed else { return }
        dismissSelf(animated: true)
    }
    private func presentQRShare(_ image: UIImage) {
        guard presentedViewController == nil else { return }
        let activity = UIActivityViewController(activityItems: [image], applicationActivities: nil)
        activity.popoverPresentationController?.sourceView = qrAction
        activity.popoverPresentationController?.sourceRect = qrAction.bounds
        present(activity, animated: true)
    }

    // MARK: - DebugDialogControllable

    override func debugDialogActions() -> [DebugDialogActionDescriptor] {
        var actions: [DebugDialogActionDescriptor] = [
            DebugDialogActionDescriptor(index: 0, label: "关闭", kind: "cancel", enabled: true)
        ]
        if !signedIn {
            if model.loginMethod == .qr {
                if !model.isBusy {
                    actions.append(DebugDialogActionDescriptor(index: actions.count, label: "刷新二维码", kind: "default", enabled: true))
                }
                if canRetry {
                    actions.append(DebugDialogActionDescriptor(index: actions.count, label: "重试", kind: "default", enabled: true))
                } else if image != nil {
                    actions.append(DebugDialogActionDescriptor(index: actions.count, label: "保存二维码", kind: "default", enabled: true))
                }
            } else {
                actions.append(DebugDialogActionDescriptor(index: actions.count, label: "登录", kind: "default", enabled: model.canSubmitSMS))
                if canRetry {
                    actions.append(DebugDialogActionDescriptor(index: actions.count, label: "重试", kind: "default", enabled: true))
                }
            }
        }
        return actions
    }

    override func debugInvokeDialogAction(kind: String?, index: Int?, label: String?) throws -> String {
        let actions = debugDialogActions()
        let chosen: DebugDialogActionDescriptor?
        if let index {
            chosen = actions.first { $0.index == index }
        } else if let label {
            chosen = actions.first { $0.label == (label == "刷新" ? "刷新二维码" : label) }
        } else if let kind {
            chosen = actions.first { $0.kind == kind }
        } else {
            chosen = actions.first
        }
        guard let chosen else {
            throw DebugAPIError.notFound("Dialog action not found")
        }
        guard chosen.enabled else {
            throw DebugAPIError.invalidState("Dialog action '\(chosen.label)' is disabled")
        }
        switch chosen.label {
        case "关闭":
            closeCard()
        case "重试":
            retry()
        case "刷新二维码", "刷新":
            model.selectLogin(platform)
        case "登录":
            model.submitSMS()
        case "保存二维码":
            if let image = image {
                presentQRShare(image)
            }
        default:
            break
        }
        return chosen.label
    }
}
#endif
