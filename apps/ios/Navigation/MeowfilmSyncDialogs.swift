#if os(iOS)
import UIKit
import UniformTypeIdentifiers
import MeowDebug
import MeowRuntime
import MeowStorage
import MeowUI

@MainActor
enum MeowfilmSyncDialogs {
    static func presentInitialDataConflict(
        on host: UIViewController,
        onUseRemote: @escaping @MainActor () -> Void,
        onUseLocal: @escaping @MainActor () -> Void,
        onCancel: @escaping @MainActor () -> Void
    ) {
        host.presentPageAlert(
            title: "远端已有同步数据",
            message: "检测到远端已有同步数据，请选择保留方式",
            actions: [
                PageAlertAction(title: "使用远端数据（下载覆盖本机）", handler: onUseRemote),
                PageAlertAction(title: "使用本机数据（上传覆盖远端）", style: .destructive, handler: onUseLocal),
                PageAlertAction(title: "取消", style: .cancel, handler: onCancel),
            ]
        )
    }

    static func presentServerSetupPrompt(
        on host: UIViewController,
        provider: SyncProviderKind,
        defaultUsername: String,
        onConfirm: @escaping @MainActor (_ username: String?, _ password: String?) -> Void,
        onCancel: @escaping @MainActor () -> Void = {}
    ) {
        if provider == .webdav {
            PageAlertPresenter.present(
                on: host,
                title: "初始化服务器",
                message: "远端尚未初始化多用户同步服务，是否作为管理员创建？",
                textFields: [
                    PageAlertTextField(placeholder: "管理员用户名", text: defaultUsername, accessibilityIdentifier: "sync.setup.username"),
                    PageAlertTextField(placeholder: "管理员密码（至少 6 位）", isSecureTextEntry: true, accessibilityIdentifier: "sync.setup.password"),
                ],
                actions: [PageAlertAction(title: "取消", style: .cancel, handler: onCancel)],
                inputSubmit: { values in
                    let user = values.indices.contains(0) ? values[0].trimmingCharacters(in: .whitespacesAndNewlines) : ""
                    let pass = values.indices.contains(1) ? values[1] : ""
                    onConfirm(user, pass)
                },
                inputSubmitTitle: "创建"
            )
            return
        }
        host.presentPageConfirmation(
            title: "初始化服务器",
            message: "远端尚未初始化多用户同步服务，是否作为管理员创建？",
            confirmTitle: "创建",
            cancelTitle: "取消",
            onConfirm: { onConfirm(nil, nil) },
            onCancel: onCancel
        )
    }

    static func presentMusicHandoffPrompt(
        on host: UIViewController,
        slot: SyncQueueSlotDTO,
        onTakeover: @escaping @MainActor () -> Void,
        onFinished: @escaping @MainActor (_ presented: Bool) -> Void
    ) {
        let title = slot.currentTrackTitle.isEmpty ? "音乐" : slot.currentTrackTitle
        let alert = host.presentPageConfirmation(
            title: "继续播放",
            message: "检测到 Windows 端正在播放《\(title)》，是否切换到本机继续播放？",
            confirmTitle: "切换播放",
            cancelTitle: "暂不",
            onConfirm: {
                onFinished(true)
                onTakeover()
            },
            onCancel: {
                onFinished(true)
            }
        )
        if alert == nil {
            onFinished(false)
        }
    }
}

// MARK: - Copy / Export Connect Package Dialog

@MainActor
final class MeowfilmSyncConnectPackageDialog: FloatingCardDialogController {
    private let username: String
    private let initialPassword: String
    private let sync: SyncCoordinator
    private let tempRoot: URL?
    private let onExportFile: @MainActor (_ fileName: String, _ data: Data) -> Void

    private let musicModeControl = SettingsCapsuleSegmentView(items: SyncMusicMode.allCases.map(\.title))
    private let novelFollowSwitch = SettingsSwitch()
    private let passwordField = SettingsTextField()
    private var copyButton: SettingsActionButton!
    private var exportButton: SettingsActionButton!
    private var busy = false

    override var showsFooter: Bool { true }
    override var showsFooterDivider: Bool { true }

    init(
        username: String,
        initialPassword: String,
        sync: SyncCoordinator,
        tempRoot: URL?,
        themeProvider: any PageThemeProviding,
        onExportFile: @escaping @MainActor (_ fileName: String, _ data: Data) -> Void
    ) {
        self.username = username
        self.initialPassword = initialPassword
        self.sync = sync
        self.tempRoot = tempRoot
        self.onExportFile = onExportFile
        super.init(title: "复制连接信息", themeProvider: themeProvider)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.accessibilityIdentifier = "sync.dialog.package_export"

        let userLabel = UILabel()
        userLabel.text = "目标账号：\(username)"
        userLabel.font = .preferredFont(forTextStyle: .subheadline)
        userLabel.adjustsFontForContentSizeCategory = true
        registerMutedLabel(userLabel)
        addBodyView(userLabel)

        let modeTitle = UILabel()
        modeTitle.text = "音乐同步模式"
        modeTitle.font = .preferredFont(forTextStyle: .subheadline)
        modeTitle.adjustsFontForContentSizeCategory = true
        registerMutedLabel(modeTitle)
        musicModeControl.selectedSegmentIndex = 0
        musicModeControl.accessibilityIdentifier = "sync.package.musicMode"
        registerThemeable(musicModeControl)
        let modeStack = UIStackView(arrangedSubviews: [modeTitle, musicModeControl])
        modeStack.axis = .vertical
        modeStack.spacing = 6
        addBodyView(modeStack)

        let novelLabel = UILabel()
        novelLabel.text = "书源跟随服务器"
        novelLabel.font = .preferredFont(forTextStyle: .body)
        novelLabel.adjustsFontForContentSizeCategory = true
        registerPrimaryLabel(novelLabel)
        novelFollowSwitch.isOn = true
        novelFollowSwitch.accessibilityIdentifier = "sync.package.novelFollow"
        registerThemeable(novelFollowSwitch)
        let novelRow = UIStackView(arrangedSubviews: [novelLabel, novelFollowSwitch])
        novelRow.alignment = .center
        novelRow.spacing = 12
        novelRow.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        addBodyView(novelRow)

        passwordField.inputAppearance = .outlined
        passwordField.isSecureTextEntry = true
        passwordField.autocapitalizationType = .none
        passwordField.autocorrectionType = .no
        passwordField.placeholder = "留空则导入时补填，或输入/重置密码"
        passwordField.text = initialPassword
        passwordField.font = .preferredFont(forTextStyle: .body)
        passwordField.accessibilityIdentifier = "sync.package.password"
        let passwordSection = SettingsInputSection(title: "账号密码（可选）", input: passwordField)
        addBodyView(passwordSection)

        copyButton = SettingsActionButton(title: "复制", style: .primary, size: .compactCapsule, theme: theme) { [weak self] in
            self?.runExport(toFile: false)
        }
        copyButton.accessibilityIdentifier = "sync.package.copy"
        exportButton = SettingsActionButton(title: "导出为文件", style: .secondary, size: .compactCapsule, theme: theme) { [weak self] in
            self?.runExport(toFile: true)
        }
        exportButton.accessibilityIdentifier = "sync.package.exportFile"
        registerThemeable(copyButton)
        registerThemeable(exportButton)
        footerStack.addArrangedSubview(exportButton)
        footerStack.addArrangedSubview(copyButton)
    }

    private func runExport(toFile: Bool) {
        guard !busy else { return }
        busy = true
        setErrorMessage(nil)
        copyButton.isBusy = !toFile
        exportButton.isBusy = toFile
        copyButton.isEnabled = false
        exportButton.isEnabled = false
        let musicMode = SyncMusicMode.allCases[safe: musicModeControl.selectedSegmentIndex] ?? .server
        let novelFollow = novelFollowSwitch.isOn
        let password = passwordField.text ?? ""
        runDialogTask(key: "export", onFinally: { [weak self] in
            guard let self else { return }
            self.busy = false
            self.copyButton.isBusy = false
            self.exportButton.isBusy = false
            self.copyButton.isEnabled = true
            self.exportButton.isEnabled = true
        }) { [weak self] in
            guard let self else { return }
            let result = try await self.sync.exportConnectPackage(
                username: self.username,
                password: password,
                musicSyncMode: musicMode,
                novelFollowServer: novelFollow
            )
            if toFile {
                let fileName = "meowfilm-sync-\(self.username)\(result.extensionName)"
                let data = Data(result.text.utf8)
                self.dismissSelf(animated: true) {
                    self.onExportFile(fileName, data)
                }
            } else {
                UIPasteboard.general.string = result.text
                self.noticeHost?.enqueueNotice(PageNoticeItem(key: "sync.package.copied", text: "已复制连接信息"))
                self.dismissSelf(animated: true)
            }
        }
    }

    override func debugDialogActions() -> [DebugDialogActionDescriptor] {
        [
            DebugDialogActionDescriptor(index: 0, label: "关闭", kind: "cancel", enabled: !busy),
            DebugDialogActionDescriptor(index: 1, label: "复制", kind: "default", enabled: !busy),
            DebugDialogActionDescriptor(index: 2, label: "导出为文件", kind: "default", enabled: !busy),
        ]
    }

    override func performDebugDialogAction(_ action: DebugDialogActionDescriptor) throws {
        switch action.label {
        case "复制": runExport(toFile: false)
        case "导出为文件": runExport(toFile: true)
        default: requestDismiss()
        }
    }
}

// MARK: - Quick Import Dialog

@MainActor
final class MeowfilmSyncQuickImportDialog: FloatingCardDialogController {
    private let sync: SyncCoordinator
    private let onImported: @MainActor (SyncImportedPackageInfo) -> Void
    private let onPickFile: @MainActor () -> Void

    private let textView = SettingsTextView()
    private var fileButton: SettingsActionButton!
    private var importButton: SettingsActionButton!
    private var busy = false

    override var showsFooter: Bool { true }
    override var showsFooterDivider: Bool { true }

    init(
        sync: SyncCoordinator,
        themeProvider: any PageThemeProviding,
        onPickFile: @escaping @MainActor () -> Void,
        onImported: @escaping @MainActor (SyncImportedPackageInfo) -> Void
    ) {
        self.sync = sync
        self.onPickFile = onPickFile
        self.onImported = onImported
        super.init(title: "快速导入", themeProvider: themeProvider)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.accessibilityIdentifier = "sync.dialog.quick_import"

        textView.inputAppearance = .outlined
        textView.autocapitalizationType = .none
        textView.autocorrectionType = .no
        textView.font = .preferredFont(forTextStyle: .body)
        textView.configureMinimumRows(5, minimumHeight: 112)
        textView.accessibilityIdentifier = "sync.import.text"
        let section = SettingsInputSection(title: "连接配置文本", input: textView)
        addBodyView(section)

        fileButton = SettingsActionButton(title: "选择文件", style: .secondary, size: .compactCapsule, theme: theme) { [weak self] in
            guard let self, !self.busy else { return }
            self.dismissSelf(animated: true) {
                self.onPickFile()
            }
        }
        fileButton.accessibilityIdentifier = "sync.import.pickFile"

        importButton = SettingsActionButton(title: "导入", style: .primary, size: .compactCapsule, theme: theme) { [weak self] in
            self?.submit()
        }
        importButton.accessibilityIdentifier = "sync.import.submit"
        registerThemeable(fileButton)
        registerThemeable(importButton)
        footerStack.addArrangedSubview(fileButton)
        footerStack.addArrangedSubview(importButton)
    }

    private func submit() {
        let raw = textView.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { setErrorMessage("请输入连接配置文本"); return }
        guard !busy else { return }
        busy = true
        setErrorMessage(nil)
        importButton.isBusy = true
        importButton.isEnabled = false
        fileButton.isEnabled = false
        runDialogTask(key: "import", onFinally: { [weak self] in
            guard let self else { return }
            self.busy = false
            self.importButton.isBusy = false
            self.importButton.isEnabled = true
            self.fileButton.isEnabled = true
        }) { [weak self] in
            guard let self else { return }
            let info = try await self.sync.importConnectPackage(text: raw, applyDraft: true)
            self.dismissSelf(animated: true) {
                self.onImported(info)
            }
        }
    }

    override func debugDialogActions() -> [DebugDialogActionDescriptor] {
        [
            DebugDialogActionDescriptor(index: 0, label: "关闭", kind: "cancel", enabled: !busy),
            DebugDialogActionDescriptor(index: 1, label: "导入", kind: "default", enabled: !busy),
            DebugDialogActionDescriptor(index: 2, label: "选择文件", kind: "default", enabled: !busy),
        ]
    }

    override func performDebugDialogAction(_ action: DebugDialogActionDescriptor) throws {
        switch action.label {
        case "导入": submit()
        case "选择文件":
            dismissSelf(animated: true) { self.onPickFile() }
        default: requestDismiss()
        }
    }
}

// MARK: - Change Password Dialog

@MainActor
final class MeowfilmSyncChangePasswordDialog: FloatingCardDialogController {
    private let sync: SyncCoordinator
    private let oldField = SettingsTextField()
    private let newField = SettingsTextField()
    private var submitButton: SettingsActionButton!
    private var busy = false

    override var showsFooter: Bool { true }
    override var showsFooterDivider: Bool { true }

    init(sync: SyncCoordinator, themeProvider: any PageThemeProviding) {
        self.sync = sync
        super.init(title: "修改密码", themeProvider: themeProvider)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.accessibilityIdentifier = "sync.dialog.change_password"

        for (field, placeholder, id) in [
            (oldField, "当前密码", "sync.password.old"),
            (newField, "新密码（至少 6 位）", "sync.password.new"),
        ] {
            field.inputAppearance = .outlined
            field.isSecureTextEntry = true
            field.autocapitalizationType = .none
            field.autocorrectionType = .no
            field.placeholder = placeholder
            field.font = .preferredFont(forTextStyle: .body)
            field.accessibilityIdentifier = id
        }
        addBodyView(SettingsInputSection(title: "当前密码", input: oldField))
        addBodyView(SettingsInputSection(title: "新密码", input: newField))

        submitButton = SettingsActionButton(title: "确认修改", style: .primary, size: .compactCapsule, theme: theme) { [weak self] in
            self?.submit()
        }
        submitButton.accessibilityIdentifier = "sync.password.submit"
        registerThemeable(submitButton)
        footerStack.addArrangedSubview(submitButton)
    }

    private func submit() {
        let oldPw = oldField.text ?? ""
        let newPw = newField.text ?? ""
        guard !oldPw.isEmpty, newPw.utf8.count >= 6 else {
            setErrorMessage("请输入当前密码及至少 6 位新密码")
            return
        }
        guard !busy else { return }
        busy = true
        setErrorMessage(nil)
        submitButton.isBusy = true
        submitButton.isEnabled = false
        runDialogTask(key: "change_password", onFinally: { [weak self] in
            guard let self else { return }
            self.busy = false
            self.submitButton.isBusy = false
            self.submitButton.isEnabled = true
        }) { [weak self] in
            guard let self else { return }
            try await self.sync.changePassword(oldPassword: oldPw, newPassword: newPw)
            self.noticeHost?.enqueueNotice(PageNoticeItem(key: "sync.password.changed", text: "密码已更新"))
            self.dismissSelf(animated: true)
        }
    }
}

// MARK: - Migrate Server Subdir Dialog (OpenList / WebDAV Admin Only)

@MainActor
final class MeowfilmSyncMigrateSubdirDialog: FloatingCardDialogController {
    private let currentPath: String
    private let sync: SyncCoordinator
    private let onMigrated: @MainActor () -> Void
    private let pathField = SettingsTextField()
    private var submitButton: SettingsActionButton!
    private var busy = false

    override var showsFooter: Bool { true }
    override var showsFooterDivider: Bool { true }

    init(currentPath: String, sync: SyncCoordinator, themeProvider: any PageThemeProviding, onMigrated: @escaping @MainActor () -> Void) {
        self.currentPath = currentPath
        self.sync = sync
        self.onMigrated = onMigrated
        super.init(title: "修改服务器子目录", themeProvider: themeProvider)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.accessibilityIdentifier = "sync.dialog.migrate_subdir"

        pathField.inputAppearance = .outlined
        pathField.autocapitalizationType = .none
        pathField.autocorrectionType = .no
        pathField.text = currentPath
        pathField.placeholder = "/new-path"
        pathField.font = .preferredFont(forTextStyle: .body)
        pathField.accessibilityIdentifier = "sync.migrate.path"
        addBodyView(SettingsInputSection(title: "新同步子目录", input: pathField))

        submitButton = SettingsActionButton(title: "开始迁移", style: .primary, size: .compactCapsule, theme: theme) { [weak self] in
            self?.confirmAndMigrate()
        }
        submitButton.accessibilityIdentifier = "sync.migrate.submit"
        registerThemeable(submitButton)
        footerStack.addArrangedSubview(submitButton)
    }

    private func confirmAndMigrate() {
        let nextPath = (pathField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !nextPath.isEmpty else { setErrorMessage("请输入新的同步子目录"); return }
        guard !busy else { return }
        presentPageConfirmation(
            title: "确认迁移服务器子目录？",
            message: "将复制服务器数据至 \(nextPath)，其他设备将在迁移期间暂停同步并在完成后自动切换。迁移完成后不会删除旧目录。",
            confirmTitle: "确认迁移",
            cancelTitle: "取消",
            onConfirm: { [weak self] in self?.executeMigrate(nextPath) }
        )
    }

    private func executeMigrate(_ nextPath: String) {
        busy = true
        setErrorMessage(nil)
        submitButton.isBusy = true
        submitButton.isEnabled = false
        runDialogTask(key: "migrate", onFinally: { [weak self] in
            guard let self else { return }
            self.busy = false
            self.submitButton.isBusy = false
            self.submitButton.isEnabled = true
        }) { [weak self] in
            guard let self else { return }
            _ = try await self.sync.migrateServerSubdir(newBasePath: nextPath)
            self.noticeHost?.enqueueNotice(PageNoticeItem(key: "sync.migrate.done", text: "服务器子目录迁移完成"))
            self.dismissSelf(animated: true) {
                self.onMigrated()
            }
        }
    }
}

// MARK: - Create / Edit User Dialog

@MainActor
final class MeowfilmSyncUserEditorDialog: FloatingCardDialogController {
    private let editingUser: SyncUserDTO?
    private let allowsRoleSelection: Bool
    private let sync: SyncCoordinator
    private let onSaved: @MainActor (_ username: String, _ createdPassword: String?) -> Void

    private let usernameField = SettingsTextField()
    private let passwordField = SettingsTextField()
    private let roleControl = SettingsCapsuleSegmentView(items: ["普通用户", "管理员"])
    private var submitButton: SettingsActionButton!
    private var busy = false

    override var showsFooter: Bool { true }
    override var showsFooterDivider: Bool { true }

    init(
        editingUser: SyncUserDTO?,
        allowsRoleSelection: Bool,
        sync: SyncCoordinator,
        themeProvider: any PageThemeProviding,
        onSaved: @escaping @MainActor (_ username: String, _ createdPassword: String?) -> Void
    ) {
        self.editingUser = editingUser
        self.allowsRoleSelection = allowsRoleSelection
        self.sync = sync
        self.onSaved = onSaved
        super.init(title: editingUser == nil ? "新建用户" : "编辑用户", themeProvider: themeProvider)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.accessibilityIdentifier = "sync.dialog.user_editor"

        usernameField.inputAppearance = .outlined
        usernameField.autocapitalizationType = .none
        usernameField.autocorrectionType = .no
        usernameField.font = .preferredFont(forTextStyle: .body)
        usernameField.text = editingUser?.username ?? ""
        usernameField.isEnabled = editingUser == nil
        usernameField.placeholder = "2-32 位字母或数字"
        usernameField.accessibilityIdentifier = "sync.user.username"
        addBodyView(SettingsInputSection(title: "用户名", input: usernameField))

        passwordField.inputAppearance = .outlined
        passwordField.isSecureTextEntry = true
        passwordField.autocapitalizationType = .none
        passwordField.autocorrectionType = .no
        passwordField.font = .preferredFont(forTextStyle: .body)
        passwordField.placeholder = editingUser == nil ? "至少 6 位密码" : "留空则不修改密码"
        passwordField.accessibilityIdentifier = "sync.user.password"
        addBodyView(SettingsInputSection(title: editingUser == nil ? "密码" : "新密码（可选）", input: passwordField))

        if allowsRoleSelection {
            let roleTitle = UILabel()
            roleTitle.text = "角色"
            roleTitle.font = .preferredFont(forTextStyle: .subheadline)
            roleTitle.adjustsFontForContentSizeCategory = true
            registerMutedLabel(roleTitle)
            roleControl.selectedSegmentIndex = editingUser?.role == "admin" ? 1 : 0
            roleControl.accessibilityIdentifier = "sync.user.role"
            registerThemeable(roleControl)
            let stack = UIStackView(arrangedSubviews: [roleTitle, roleControl])
            stack.axis = .vertical
            stack.spacing = 6
            addBodyView(stack)
        }

        submitButton = SettingsActionButton(title: editingUser == nil ? "创建" : "保存", style: .primary, size: .compactCapsule, theme: theme) { [weak self] in
            self?.submit()
        }
        submitButton.accessibilityIdentifier = "sync.user.submit"
        registerThemeable(submitButton)
        footerStack.addArrangedSubview(submitButton)
    }

    private func submit() {
        let username = (usernameField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let password = passwordField.text ?? ""
        let role = allowsRoleSelection ? (roleControl.selectedSegmentIndex == 1 ? "admin" : "user") : "user"
        if editingUser == nil {
            guard !username.isEmpty, password.utf8.count >= 6 else {
                setErrorMessage("请输入用户名与至少 6 位密码")
                return
            }
        } else if !password.isEmpty && password.utf8.count < 6 {
            setErrorMessage("密码至少 6 位")
            return
        }
        guard !busy else { return }
        busy = true
        setErrorMessage(nil)
        submitButton.isBusy = true
        submitButton.isEnabled = false
        runDialogTask(key: "save_user", onFinally: { [weak self] in
            guard let self else { return }
            self.busy = false
            self.submitButton.isBusy = false
            self.submitButton.isEnabled = true
        }) { [weak self] in
            guard let self else { return }
            if self.editingUser == nil {
                _ = try await self.sync.createUser(username: username, password: password, role: role)
                self.dismissSelf(animated: true) {
                    self.onSaved(username, password)
                }
            } else {
                _ = try await self.sync.updateUser(
                    username: username,
                    password: password.isEmpty ? nil : password,
                    role: self.allowsRoleSelection ? role : nil
                )
                self.dismissSelf(animated: true) {
                    self.onSaved(username, password.isEmpty ? nil : password)
                }
            }
        }
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
#endif
