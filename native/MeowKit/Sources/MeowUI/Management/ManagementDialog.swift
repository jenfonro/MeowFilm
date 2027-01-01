#if os(iOS)
import UIKit
import MeowDebug

/// A cancellable native modal shared by address input and import confirmation.
/// Built directly on `FloatingCardDialogController` with unified `DebugDialogControllable` support.
@MainActor
open class ManagementDialog: FloatingCardDialogController {
    public var submit: (() async throws -> Bool)?
    public var accepted: (() -> Void)?
    public var cancelled: (() -> Void)?
    public let acceptButton = SettingsActionButton(title: "确定", style: .primary, size: .dialog, theme: .light)
    public let cancelButton = SettingsActionButton(title: "取消", style: .secondary, size: .dialog, theme: .light)
    private let actionTitle: String
    private let buttonSpacer = UIView()
    private var didResolve = false
    private var isSubmitting = false
    private var checkOptions: [ManagementCheckOptionRow] = []

    open override var dismissesOnBackdropTap: Bool { false }
    open override var showsCloseButton: Bool { true }
    open override var showsFooter: Bool { true }
    open override var usesCompactHeader: Bool { true }
    open override var cardCornerRadius: CGFloat { 18 }

    public init(title: String, action: String = "确定", themeProvider: any PageThemeProviding) {
        self.actionTitle = action
        super.init(title: title, themeProvider: themeProvider)
        acceptButton.setButtonTitle(action)
        acceptButton.addAction(UIAction { [weak self] _ in self?.commit() }, for: .touchUpInside)
        cancelButton.addAction(UIAction { [weak self] _ in self?.requestDismiss() }, for: .touchUpInside)
    }

    open override func viewDidLoad() {
        super.viewDidLoad()
        backdropView.accessibilityIdentifier = "management.dialog.scrim"
        cardView.accessibilityIdentifier = "management.dialog.panel"
        errorLabel.accessibilityIdentifier = "management.dialog.error"
        bodyStack.spacing = 14
        bodyStack.heightAnchor.constraint(greaterThanOrEqualToConstant: 40).isActive = true

        cancelButton.accessibilityIdentifier = "management.dialog.cancel"
        acceptButton.accessibilityIdentifier = "management.dialog.confirm"

        footerStack.spacing = 10
        for child in [buttonSpacer, cancelButton, acceptButton] {
            footerStack.addArrangedSubview(child)
        }
        applyTypography()
        applyTheme()
    }

    open override func viewWillTransition(to size: CGSize, with coordinator: any UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        coordinator.animate(alongsideTransition: { _ in
            self.updateFooterAxis()
        })
    }

    private func updateFooterAxis() {
        let vertical = traitCollection.preferredContentSizeCategory.isAccessibilityCategory
        buttonSpacer.isHidden = vertical
        footerStack.axis = vertical ? .vertical : .horizontal
        footerStack.alignment = vertical ? .fill : .center
    }

    open override func applyTypography() {
        super.applyTypography()
        errorLabel.font = .preferredFont(forTextStyle: .subheadline, compatibleWith: traitCollection)
        updateFooterAxis()
        view.setNeedsLayout()
    }

    open override func applyTheme() {
        super.applyTheme()
        guard isViewLoaded else { return }
        acceptButton.applyTheme(theme)
        cancelButton.applyTheme(theme)
    }

    open override func dialogWillClose() {
        super.dialogWillClose()
        guard !didResolve else { return }
        didResolve = true
        let onCancel = cancelled
        accepted = nil
        cancelled = nil
        onCancel?()
    }

    public static func makeAddressImport(title: String = "网络导入", themeProvider: any PageThemeProviding, onImport: @escaping (String) async throws -> Bool) -> ManagementDialog {
        let dialog = ManagementDialog(title: title, action: "导入", themeProvider: themeProvider)
        let input = input(placeholder: "地址")
        input.inputAppearance = .capsule
        input.constraints.filter { $0.firstAttribute == .height }.forEach { $0.isActive = false }
        input.heightAnchor.constraint(equalToConstant: 42).isActive = true
        dialog.addInput(input, title: "地址")
        dialog.submit = { [weak input] in
            guard let value = input?.text else { return false }
            return try await onImport(value)
        }
        return dialog
    }

    public static func input(placeholder: String, multiline: Bool = false) -> SettingsTextField {
        let field = SettingsTextField()
        field.inputAppearance = .outlined
        field.cornerRadiusOverride = 10
        field.placeholder = placeholder
        field.font = UIFontMetrics(forTextStyle: .subheadline).scaledFont(for: .systemFont(ofSize: 14))
        field.adjustsFontForContentSizeCategory = true
        field.borderStyle = .none
        field.autocorrectionType = .no
        field.autocapitalizationType = .none
        field.smartQuotesType = .no
        field.smartDashesType = .no
        field.heightAnchor.constraint(equalToConstant: multiline ? 44 : 40).isActive = true
        field.accessibilityLabel = placeholder
        return field
    }

    public static func multilineInput(placeholder: String, minimumRows: Int = 4) -> SettingsTextView {
        let input = SettingsTextView()
        input.inputAppearance = .outlined
        input.font = UIFontMetrics(forTextStyle: .subheadline).scaledFont(for: .systemFont(ofSize: 14))
        input.adjustsFontForContentSizeCategory = true
        input.autocorrectionType = .no
        input.autocapitalizationType = .none
        input.smartQuotesType = .no
        input.smartDashesType = .no
        input.configureMinimumRows(minimumRows, minimumHeight: 96)
        input.accessibilityLabel = placeholder
        return input
    }

    public func addCheckOption(_ option: ManagementCheckOptionRow) {
        checkOptions.append(option)
        registerThemeable(option)
        addBodyView(option)
    }

    public func addInput(_ input: UITextField, title: String) {
        if input.accessibilityLabel?.isEmpty != false {
            input.accessibilityLabel = title
        }
        if input.placeholder == title {
            input.placeholder = nil
        }
        let section = SettingsInputSection(title: title, input: input)
        addBodyView(section)
    }

    public func addInput(_ input: UITextView, title: String) {
        if input.accessibilityLabel?.isEmpty != false { input.accessibilityLabel = title }
        let section = SettingsInputSection(title: title, input: input)
        addBodyView(section)
    }

    private func commit() {
        guard !didResolve, !hasActiveDialogTask(key: "submit") else { return }
        view.endEditing(true)
        setErrorMessage(nil)
        setSubmitting(true)
        guard let submit else {
            setSubmitting(false)
            didResolve = true
            let onAccept = accepted
            accepted = nil
            cancelled = nil
            dismissSelf(animated: true) { onAccept?() }
            return
        }
        runDialogTask(
            key: "submit",
            onFinally: { [weak self] in
                self?.setSubmitting(false)
            },
            onError: { [weak self] error in
                guard let self else { return }
                self.setErrorMessage(error.localizedDescription)
            }
        ) { [weak self] in
            if try await submit() {
                guard let self else { return }
                self.didResolve = true
                let onAccept = self.accepted
                self.accepted = nil
                self.cancelled = nil
                self.dismissSelf(animated: true) { onAccept?() }
            }
        }
    }

    private func setSubmitting(_ submitting: Bool) {
        isSubmitting = submitting
        acceptButton.isBusy = submitting
        acceptButton.isEnabled = !submitting
        cancelButton.isEnabled = !submitting
        closeButton.isEnabled = !submitting
    }

    open override func requestDismiss() {
        guard !didResolve, !hasActiveDialogTask(key: "submit") else { return }
        didResolve = true
        let onCancel = cancelled
        accepted = nil
        cancelled = nil
        dismissSelf(animated: true) { onCancel?() }
    }

    // MARK: - DebugDialogControllable

    open override func debugDialogActions() -> [DebugDialogActionDescriptor] {
        if checkOptions.isEmpty {
            return [
                DebugDialogActionDescriptor(index: 0, label: "取消", kind: "cancel", enabled: cancelButton.isEnabled),
                DebugDialogActionDescriptor(index: 1, label: actionTitle, kind: "default", enabled: acceptButton.isEnabled),
            ]
        }
        return checkOptions.enumerated().map { index, row in
            DebugDialogActionDescriptor(index: index, label: "\(row.accessibilityLabel ?? "选项")：\(row.isChecked ? "已选中" : "未选中")", kind: "toggle", enabled: true)
        } + [
            DebugDialogActionDescriptor(index: checkOptions.count, label: "取消", kind: "cancel", enabled: cancelButton.isEnabled),
            DebugDialogActionDescriptor(index: checkOptions.count + 1, label: actionTitle, kind: "default", enabled: acceptButton.isEnabled),
        ]
    }

    open override func performDebugDialogAction(_ action: DebugDialogActionDescriptor) throws {
        if !checkOptions.isEmpty, checkOptions.indices.contains(action.index) {
            checkOptions[action.index].toggle()
        } else if action.kind == "cancel" { requestDismiss() }
        else { commit() }
    }
}
#endif
