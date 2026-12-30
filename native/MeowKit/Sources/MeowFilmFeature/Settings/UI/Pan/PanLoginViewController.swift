#if os(iOS)
import Combine
import UIKit
import MeowDebug
import MeowUI
import CoreImage
import ImageIO
import UniformTypeIdentifiers

/// Pure UIKit pan account login floating card backed by `FloatingCardDialogController`.
@MainActor
final class PanLoginViewController: FloatingCardDialogController {
    let model: PanLoginModel
    private let accounts: PanAccountsModel
    private var account: PanAccountRow? { accounts.rows.first { $0.id == model.provider.id } }
    override var showsCloseButton: Bool { true }
    override var showsFooter: Bool { account?.isConfigured == true }
    private let statusBadge = SettingsStatusBadge(status: .neutral, text: "", theme: PageTheme())
    private lazy var refreshButton = SettingsActionButton(title: "刷新", style: .tintedPrimary, size: .dialog) { [weak self] in
        self?.refreshAccount()
    }
    private lazy var logoutButton = SettingsActionButton(title: "退出登录", style: .tintedDestructive, size: .dialog) { [weak self] in
        self?.confirmLogout()
    }
    private let closeHandler: () -> Void
    private var qrImage: UIImage?
    private var observations = Set<AnyCancellable>()

    private let platformMark = SettingsBadgeView(symbol: .externaldrive)
    private let methodControl = SettingsCapsuleSegmentView(items: ["扫码登录", "Cookie 登录"])
    private let qrContainer = UIStackView()
    private let qrBox = UIView()
    private let qrImageView = UIImageView()
    private let qrSpinner = UIActivityIndicatorView(style: .medium)
    private let qrProgressLabel = UILabel()
    private lazy var retryButton = SettingsActionButton(title: "重试", style: .primary, theme: theme) { [weak self] in
        self?.model.retry()
    }
    private lazy var saveQRButton = SettingsActionButton(title: "保存二维码", style: .tintedPrimary, size: .dialog) { [weak self] in
        self?.saveQRCode()
    }

    private let manualContainer = UIStackView()
    private var manualFields: [(field: PanCredentialField, section: SettingsInputSection, input: SettingsTextField)] = []
    private lazy var saveButton = SettingsActionButton(title: "保存", style: .primary, theme: theme) { [weak self] in
        self?.view.endEditing(true)
        self?.model.save()
    }

    init(model: PanLoginModel, accounts: PanAccountsModel, themeProvider: any PageThemeProviding, close: @escaping () -> Void) {
        self.model = model
        self.accounts = accounts
        self.closeHandler = close
        let configured = accounts.rows.first { $0.id == model.provider.id }?.isConfigured == true
        super.init(title: model.provider.id.title + (configured ? "管理" : "登录"), themeProvider: themeProvider)
        model.validateChallenge = { [weak self] challenge in
            self?.qrImage = try PanQRCode.image(challenge)
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.accessibilityIdentifier = "pan.login"
        setHeaderLeading(platformMark)
        registerThemeable(platformMark)
        statusBadge.accessibilityIdentifier = "pan.login.status"
        setHeaderTrailing(statusBadge)
        registerThemeable(statusBadge)
        refreshButton.accessibilityIdentifier = "pan.login.refresh"
        logoutButton.accessibilityIdentifier = "pan.login.logout"
        footerStack.distribution = .fillEqually
        for button in [refreshButton, logoutButton] {
            registerThemeable(button)
            footerStack.addArrangedSubview(button)
        }

        if model.provider.login {
            methodControl.accessibilityIdentifier = "pan.login.method"
            methodControl.accessibilityLabel = "登录方式"
            methodControl.addAction(UIAction { [weak self] _ in
                guard let self else { return }
                let method: PanLoginMethod = self.methodControl.selectedSegmentIndex == 0 ? .qr : .manual
                self.model.selectMethod(method)
            }, for: .valueChanged)
            addBodyView(methodControl)
        }

        qrContainer.axis = .vertical
        qrContainer.alignment = .center
        qrContainer.spacing = 16
        qrBox.translatesAutoresizingMaskIntoConstraints = false
        qrImageView.contentMode = .scaleAspectFit
        qrImageView.layer.magnificationFilter = .nearest
        qrImageView.isAccessibilityElement = true
        qrImageView.accessibilityLabel = "登录二维码"
        qrImageView.accessibilityIdentifier = "pan.login.qr"
        qrImageView.translatesAutoresizingMaskIntoConstraints = false
        qrSpinner.accessibilityLabel = "读取二维码"
        qrSpinner.hidesWhenStopped = true
        qrSpinner.translatesAutoresizingMaskIntoConstraints = false
        qrBox.addSubview(qrImageView)
        qrBox.addSubview(qrSpinner)
        NSLayoutConstraint.activate([
            qrBox.widthAnchor.constraint(equalToConstant: 200),
            qrBox.heightAnchor.constraint(equalToConstant: 200),
            qrImageView.topAnchor.constraint(equalTo: qrBox.topAnchor),
            qrImageView.bottomAnchor.constraint(equalTo: qrBox.bottomAnchor),
            qrImageView.leadingAnchor.constraint(equalTo: qrBox.leadingAnchor),
            qrImageView.trailingAnchor.constraint(equalTo: qrBox.trailingAnchor),
            qrSpinner.centerXAnchor.constraint(equalTo: qrBox.centerXAnchor),
            qrSpinner.centerYAnchor.constraint(equalTo: qrBox.centerYAnchor),
        ])
        qrProgressLabel.font = .preferredFont(forTextStyle: .subheadline)
        qrProgressLabel.adjustsFontForContentSizeCategory = true
        qrProgressLabel.numberOfLines = 0
        qrProgressLabel.textAlignment = .center
        registerMutedLabel(qrProgressLabel)
        retryButton.accessibilityIdentifier = "pan.login.retry"
        registerThemeable(retryButton)
        qrContainer.addArrangedSubview(qrBox)
        qrContainer.addArrangedSubview(qrProgressLabel)
        qrContainer.addArrangedSubview(retryButton)
        qrContainer.addArrangedSubview(saveQRButton)
        retryButton.widthAnchor.constraint(equalTo: qrContainer.widthAnchor).isActive = true
        saveQRButton.widthAnchor.constraint(equalTo: qrContainer.widthAnchor).isActive = true
        addBodyView(qrContainer)

        manualContainer.axis = .vertical
        manualContainer.spacing = 12
        for field in model.provider.editableCredentialFields {
            let input = SettingsTextField()
            input.inputAppearance = .capsule
            input.font = .preferredFont(forTextStyle: .body)
            input.adjustsFontForContentSizeCategory = true
            input.autocapitalizationType = .none
            input.autocorrectionType = .no
            input.smartQuotesType = .no
            input.smartDashesType = .no
            input.isSecureTextEntry = field.isSecret
            input.keyboardType = field.isNumber ? .numberPad : .default
            input.accessibilityLabel = field.title
            input.accessibilityIdentifier = "pan.login.field." + field.rawValue
            input.addAction(UIAction { [weak self, weak input] _ in
                guard let self, let input else { return }
                self.model.draft[field.rawValue] = input.text ?? ""
            }, for: .editingChanged)
            let section = SettingsInputSection(title: field.title, input: input)
            registerThemeable(section)
            manualFields.append((field, section, input))
            manualContainer.addArrangedSubview(section)
        }
        saveButton.accessibilityIdentifier = "pan.login.save"
        registerThemeable(saveButton)
        manualContainer.addArrangedSubview(saveButton)
        addBodyView(manualContainer)

        model.$method.receive(on: RunLoop.main).removeDuplicates().sink { [weak self] _ in self?.render() }.store(in: &observations)
        model.$qrLoading.receive(on: RunLoop.main).removeDuplicates().sink { [weak self] _ in self?.render() }.store(in: &observations)
        model.$saving.receive(on: RunLoop.main).removeDuplicates().sink { [weak self] _ in self?.render() }.store(in: &observations)
        model.$challenge.receive(on: RunLoop.main).sink { [weak self] _ in self?.render() }.store(in: &observations)
        model.$progress.receive(on: RunLoop.main).sink { [weak self] _ in self?.render() }.store(in: &observations)
        model.$notice.receive(on: RunLoop.main).sink { [weak self] _ in self?.render() }.store(in: &observations)
        model.$confirmed.receive(on: RunLoop.main).sink { [weak self] _ in self?.render() }.store(in: &observations)
        model.$saved.receive(on: RunLoop.main).sink { [weak self] _ in self?.render() }.store(in: &observations)
        model.$draft.receive(on: RunLoop.main).sink { [weak self] _ in self?.render() }.store(in: &observations)
        accounts.$rows.receive(on: RunLoop.main).removeDuplicates().sink { [weak self] _ in self?.render() }.store(in: &observations)
        accounts.$notice.receive(on: RunLoop.main).sink { [weak self] _ in self?.render() }.store(in: &observations)
        registerThemeable(methodControl)
        registerThemeable(saveQRButton)
        applyTheme()
        render()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if model.completed {
            closeHandler()
        } else {
            model.setVisible(true)
            render()
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        model.setVisible(false)
        qrImage = nil
    }

    override func dialogWillClose() {
        super.dialogWillClose()
        observations.removeAll()
        model.close()
        qrImage = nil
    }

    override func requestDismiss() {
        closeHandler()
    }

    override func applyTheme() {
        super.applyTheme()
        guard isViewLoaded else { return }
        qrSpinner.color = UIColor(theme.settings.muted)
    }

    private func refreshAccount() {
        accounts.refresh(model.provider.id)
    }

    private func confirmLogout() {
        presentPageConfirmation(title: "退出登录？", confirmTitle: "退出", destructive: true) { [weak self] in
            guard let self else { return }
            accounts.logout(model.provider.id)
            closeHandler()
        }
    }

    private func render() {
        guard isViewLoaded else { return }
        let row = account
        row?.updateStatusBadge(statusBadge, theme: theme)
        footerContainer.isHidden = !showsFooter
        let accountBusy = row?.busy == true
        refreshButton.isBusy = row?.isRefreshing == true
        logoutButton.isBusy = row?.isLoggingOut == true
        refreshButton.isEnabled = !accountBusy && !model.saving
        logoutButton.isEnabled = !accountBusy && !model.saving
        if model.challenge == nil { qrImage = nil }
        if model.completed, view.window != nil {
            closeHandler()
            return
        }
        if model.provider.login {
            let targetIndex = model.method == .qr ? 0 : 1
            if methodControl.selectedSegmentIndex != targetIndex {
                methodControl.selectedSegmentIndex = targetIndex
            }
            methodControl.isEnabled = !accountBusy && !model.saving
        }

        let isQR = model.method == .qr
        qrContainer.isHidden = !isQR
        manualContainer.isHidden = isQR

        if isQR {
            if model.challenge != nil, let image = qrImage {
                qrImageView.image = image
                qrImageView.isHidden = false
                qrSpinner.stopAnimating()
            } else if model.qrLoading {
                qrImageView.image = nil
                qrImageView.isHidden = true
                qrSpinner.startAnimating()
            } else {
                qrImageView.image = nil
                qrImageView.isHidden = true
                qrSpinner.stopAnimating()
            }
            qrProgressLabel.text = model.progress?.title
            qrProgressLabel.isHidden = (model.progress == nil)
            retryButton.isHidden = !model.canRetry
            saveQRButton.isHidden = qrImage == nil || model.saving
        } else {
            for entry in manualFields {
                let value = model.draft[entry.field.rawValue] ?? ""
                if !entry.input.isFirstResponder, entry.input.text != value {
                    entry.input.text = value
                }
                entry.input.isEnabled = !model.saving
            }
            saveButton.isBusy = model.saving
            saveButton.isEnabled = !model.saving && !accountBusy
        }

        setErrorMessage(model.notice?.message ?? accounts.notice?.message)
    }

    private func saveQRCode() {
        guard let image = qrImage, !model.busy else { return }
        saveQRButton.isBusy = true
        Task { [weak self] in
            do {
                try await PhotoLibraryImageSaver.save(image)
                self?.noticeHost?.enqueueNotice(.init(key: "pan.login.qr.saved", text: "二维码已保存到相册"))
            } catch {
                self?.enqueueError(error.localizedDescription)
            }
            self?.saveQRButton.isBusy = false
        }
    }

    // MARK: - DebugDialogControllable

    override var debugDialogMessage: String? { statusBadge.accessibilityLabel }

    override func debugDialogActions() -> [DebugDialogActionDescriptor] {
        var items: [DebugDialogActionDescriptor] = [
            DebugDialogActionDescriptor(index: 0, label: "关闭", kind: "cancel", enabled: true)
        ]
        if model.method == .qr && model.canRetry {
            items.append(DebugDialogActionDescriptor(index: 1, label: "重试", kind: "default", enabled: true))
        } else if model.method == .manual {
            items.append(DebugDialogActionDescriptor(index: 1, label: "保存", kind: "default", enabled: saveButton.isEnabled))
        }
        if showsFooter {
            items.append(DebugDialogActionDescriptor(index: 2, label: "刷新", kind: "default", enabled: refreshButton.isEnabled))
            items.append(DebugDialogActionDescriptor(index: 3, label: "退出登录", kind: "destructive", enabled: logoutButton.isEnabled))
        }
        return items
    }

    override func performDebugDialogAction(_ action: DebugDialogActionDescriptor) throws {
        if action.index == 0 {
            requestDismiss()
            return
        }
        if action.index == 1, model.method == .qr, model.canRetry {
            model.retry()
            return
        }
        if action.index == 1, model.method == .manual {
            model.save()
            return
        }
        if action.index == 2, showsFooter { refreshAccount(); return }
        if action.index == 3, showsFooter { confirmLogout(); return }
        throw DebugAPIError.notFound("PanLoginViewController action not available")
    }
}
#endif

#if os(iOS)

/// Uses the same CoreImage QR encoder as the native music providers. Image
/// challenges remain images: their bytes are decoded according to the real type.
enum PanQRCode {
    private static let context = CIContext(options: [.cacheIntermediates: false])

    static func image(_ payload: PanLoginChallenge.Payload) throws -> UIImage {
        switch payload {
        case .url(let text):
            guard let filter = CIFilter(name: "CIQRCodeGenerator") else { throw PanAccountError.invalidQRCode }
            filter.setValue(Data(text.utf8), forKey: "inputMessage")
            filter.setValue("M", forKey: "inputCorrectionLevel")
            guard let code = filter.outputImage else { throw PanAccountError.invalidQRCode }
            let background = CIImage(color: CIColor(red: 1, green: 1, blue: 1))
                .cropped(to: code.extent.insetBy(dx: -4, dy: -4))
            let padded = code.composited(over: background).transformed(by: CGAffineTransform(scaleX: 6, y: 6))
            guard let image = context.createCGImage(padded, from: padded.extent) else {
                throw PanAccountError.invalidQRCode
            }
            return UIImage(cgImage: image)
        case .image(let bytes, _):
            guard let source = CGImageSourceCreateWithData(bytes as CFData, nil),
                  let identifier = CGImageSourceGetType(source), let type = UTType(identifier as String),
                  type.conforms(to: .image),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                throw PanAccountError.invalidQRCode
            }
            return UIImage(cgImage: image)
        }
    }
}
#endif
