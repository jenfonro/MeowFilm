#if os(iOS)
import Combine
import UIKit
import UniformTypeIdentifiers
import MeowDebug
import MeowRuntime
import MeowStorage
import MeowUI

@MainActor
final class MeowfilmSyncSettingsViewController: SettingsFormViewController {
    private let sync: SyncCoordinator
    private let tempRoot: URL?
    var openUsers: (() -> Void)?

    private var selectedProvider: SyncProviderKind = .http
    private var selectedMode: SyncMode = .single
    private var selectedMusicMode: SyncMusicMode = .server
    private var novelFollowServer: Bool = true
    private var credentialsHidden: Bool = false

    private var endpointText = ""
    private var basePathText = ""
    private var usernameText = ""
    private var passwordText = ""
    private var serverUsernameText = ""
    private var serverPasswordText = ""

    private lazy var statusBadge = SettingsStatusBadge(status: .neutral, text: "未启用", theme: theme)
    private let statusDetailLabel = UILabel()
    private let migrationLabel = UILabel()
    private let novelTitleLabel = UILabel()
    private var providerButton: UIButton?
    private let modeSegment = SettingsCapsuleSegmentView(items: SyncMode.allCases.map(\.title))
    private let musicModeSegment = SettingsCapsuleSegmentView(items: SyncMusicMode.allCases.map(\.title))
    private let novelFollowSwitch = SettingsSwitch()

    private let endpointField = SettingsTextField()
    private let basePathField = SettingsTextField()
    private let usernameField = SettingsTextField()
    private let passwordField = SettingsTextField()
    private let serverUsernameField = SettingsTextField()
    private let serverPasswordField = SettingsTextField()
    private let hiddenCredsLabel = UILabel()

    private var endpointContainer: UIView!
    private var basePathContainer: UIView!
    private var usernameContainer: UIView!
    private var passwordContainer: UIView!
    private var serverUsernameContainer: UIView!
    private var serverPasswordContainer: UIView!
    private var hiddenCredsContainer: UIView!
    private var serverSubOptionsContainer: UIStackView!

    private var saveButton: SettingsActionButton!
    private var syncNowButton: SettingsActionButton!
    private var usersButton: SettingsActionButton!
    private var migrateSubdirButton: SettingsActionButton!
    private var changePasswordButton: SettingsActionButton!
    private var quickImportButton: SettingsActionButton!
    private var disconnectButton: SettingsActionButton!

    private var busyAction: String?
    private var initializedFromProfile = false
    private var hasLoadedInitial = false

    override var usesFormCardSurface: Bool { false }

    init(sync: SyncCoordinator, tempRoot: URL?, themeProvider: any PageThemeProviding) {
        self.sync = sync
        self.tempRoot = tempRoot
        super.init(themeProvider: themeProvider)
        pageTitle = "云同步"
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.accessibilityIdentifier = "settings.sync"
        buildForm()
        if let profile = sync.profile {
            hydrate(from: profile, overwriteInputs: true)
            initializedFromProfile = true
            updateVisibilityAndState()
        }
        observe(sync.$profile.receive(on: RunLoop.main).eraseToAnyPublisher(), whenVisible: true) { [weak self] profile in
            guard let self, let profile else { return }
            self.hydrate(from: profile, overwriteInputs: !self.initializedFromProfile)
            self.initializedFromProfile = true
            self.updateVisibilityAndState()
        }
        observe(sync.$isBusy.removeDuplicates().receive(on: RunLoop.main).eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in
            self?.updateVisibilityAndState()
        }
    }

    override func pageDidBecomeActive() {
        super.pageDidBecomeActive()
        guard !hasLoadedInitial else { return }
        hasLoadedInitial = true
        runPageTask(key: "sync.load") { [weak self] in
            guard let self else { return }
            let loaded = try await self.sync.refreshProfile()
            self.hydrate(from: loaded, overwriteInputs: true)
            self.initializedFromProfile = true
            self.updateVisibilityAndState()
        }
    }

    private func hydrate(from profile: SyncProfileDTO, overwriteInputs: Bool) {
        if overwriteInputs {
            selectedProvider = profile.providerKind
            selectedMode = profile.mode
            selectedMusicMode = profile.musicSyncMode
            novelFollowServer = profile.novelFollowServer
            credentialsHidden = profile.credentialsHidden
            endpointText = profile.endpoint
            basePathText = profile.basePath
            usernameText = profile.username
            passwordText = ""
            serverUsernameText = profile.serverUsername
            serverPasswordText = ""
            endpointField.text = endpointText
            basePathField.text = basePathText
            usernameField.text = usernameText
            passwordField.text = ""
            serverUsernameField.text = serverUsernameText
            serverPasswordField.text = ""
        } else {
            credentialsHidden = profile.credentialsHidden
            selectedMusicMode = profile.musicSyncMode
            novelFollowServer = profile.novelFollowServer
        }
        modeSegment.selectedSegmentIndex = selectedMode == .server ? 1 : 0
        musicModeSegment.selectedSegmentIndex = selectedMusicMode == .shared ? 1 : 0
        novelFollowSwitch.setOn(novelFollowServer, animated: false)
    }

    private func buildForm() {
        // Status Row
        statusDetailLabel.font = .preferredFont(forTextStyle: .subheadline)
        statusDetailLabel.adjustsFontForContentSizeCategory = true
        statusDetailLabel.numberOfLines = 0
        registerMutedLabel(statusDetailLabel)
        registerThemeable(statusBadge)

        let statusRow = UIStackView(arrangedSubviews: [statusBadge, statusDetailLabel, UIView()])
        statusRow.axis = .horizontal
        statusRow.alignment = .center
        statusRow.spacing = 10
        form.addSection(statusRow)

        migrationLabel.font = .preferredFont(forTextStyle: .subheadline)
        migrationLabel.adjustsFontForContentSizeCategory = true
        migrationLabel.numberOfLines = 0
        migrationLabel.isHidden = true
        registerMutedLabel(migrationLabel)
        form.addSection(migrationLabel)

        // Provider Picker (strict default order: HTTP -> OpenList -> WebDAV)
        let providerBtn = addCapsuleMenuField(label: "同步后端", value: selectedProvider.title) { [weak self] in
            self?.presentProviderPicker()
        }
        providerBtn.accessibilityIdentifier = "sync.provider"
        providerButton = providerBtn

        // Mode Segment
        let modeTitle = makeFieldLabel("同步模式")
        modeSegment.selectedSegmentIndex = 0
        modeSegment.accessibilityIdentifier = "sync.mode"
        modeSegment.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            self.selectedMode = self.modeSegment.selectedSegmentIndex == 1 ? .server : .single
            self.updateVisibilityAndState()
        }, for: .valueChanged)
        registerThemeable(modeSegment)
        let modeStack = UIStackView(arrangedSubviews: [modeTitle, modeSegment])
        modeStack.axis = .vertical
        modeStack.spacing = 6
        form.addSection(modeStack)

        // Hidden credentials notice (for imported encrypted WebDAV server packages)
        hiddenCredsLabel.text = "WebDAV 地址与凭据已隐藏保护"
        hiddenCredsLabel.font = .preferredFont(forTextStyle: .subheadline)
        hiddenCredsLabel.adjustsFontForContentSizeCategory = true
        registerMutedLabel(hiddenCredsLabel)
        hiddenCredsContainer = hiddenCredsLabel
        form.addSection(hiddenCredsContainer)

        // Connection Input Fields
        endpointContainer = makeFieldSection(title: "服务地址", field: endpointField, placeholder: "https://sync.example.com", id: "sync.endpoint") { [weak self] in
            self?.endpointText = $0
        }
        basePathContainer = makeFieldSection(title: "同步子目录", field: basePathField, placeholder: "/meowfilm", id: "sync.basePath") { [weak self] in
            self?.basePathText = $0
        }
        usernameContainer = makeFieldSection(title: "用户名", field: usernameField, placeholder: "用户名", id: "sync.username") { [weak self] in
            self?.usernameText = $0
        }
        passwordContainer = makeFieldSection(title: "密码", field: passwordField, placeholder: "密码", id: "sync.password", secure: true) { [weak self] in
            self?.passwordText = $0
        }
        serverUsernameContainer = makeFieldSection(title: "服务器用户名", field: serverUsernameField, placeholder: "MeowFilm 服务器用户名", id: "sync.serverUsername") { [weak self] in
            self?.serverUsernameText = $0
        }
        serverPasswordContainer = makeFieldSection(title: "服务器密码", field: serverPasswordField, placeholder: "MeowFilm 服务器密码", id: "sync.serverPassword", secure: true) { [weak self] in
            self?.serverPasswordText = $0
        }

        // Server Mode Sub-Options (Music Mode + Novel Follow Server)
        let musicModeTitle = makeFieldLabel("音乐模式")
        musicModeSegment.accessibilityIdentifier = "sync.musicMode"
        musicModeSegment.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            self.selectedMusicMode = self.musicModeSegment.selectedSegmentIndex == 1 ? .shared : .server
        }, for: .valueChanged)
        registerThemeable(musicModeSegment)
        let musicModeStack = UIStackView(arrangedSubviews: [musicModeTitle, musicModeSegment])
        musicModeStack.axis = .vertical
        musicModeStack.spacing = 6

        novelTitleLabel.text = "书源跟随服务器"
        novelTitleLabel.font = .preferredFont(forTextStyle: .body)
        novelTitleLabel.adjustsFontForContentSizeCategory = true
        novelTitleLabel.textColor = UIColor(theme.settings.ink)
        novelFollowSwitch.isOn = novelFollowServer
        novelFollowSwitch.accessibilityIdentifier = "sync.novelFollow"
        novelFollowSwitch.changed = { [weak self] isOn in
            self?.novelFollowServer = isOn
        }
        registerThemeable(novelFollowSwitch)
        let novelRow = UIStackView(arrangedSubviews: [novelTitleLabel, novelFollowSwitch])
        novelRow.axis = .horizontal
        novelRow.alignment = .center
        novelRow.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true

        serverSubOptionsContainer = UIStackView(arrangedSubviews: [musicModeStack, novelRow])
        serverSubOptionsContainer.axis = .vertical
        serverSubOptionsContainer.spacing = 12
        form.addSection(serverSubOptionsContainer)

        // Action Buttons
        let actionsStack = UIStackView()
        actionsStack.axis = .vertical
        actionsStack.spacing = 10
        actionsStack.isLayoutMarginsRelativeArrangement = true
        actionsStack.directionalLayoutMargins = .init(top: 6, leading: 0, bottom: 0, trailing: 0)

        saveButton = makeActionButton(title: "保存并连接", style: .primary, id: "sync.save", in: actionsStack) { [weak self] in self?.saveAndConnect() }
        syncNowButton = makeActionButton(title: "立即同步", style: .secondary, id: "sync.trigger", in: actionsStack) { [weak self] in self?.triggerSyncNow() }
        usersButton = makeActionButton(title: "用户管理", style: .secondary, id: "sync.users", in: actionsStack) { [weak self] in self?.openUsers?() }
        migrateSubdirButton = makeActionButton(title: "修改服务器子目录", style: .secondary, id: "sync.migrateSubdir", in: actionsStack) { [weak self] in self?.openMigrateSubdir() }
        changePasswordButton = makeActionButton(title: "修改密码", style: .secondary, id: "sync.changePassword", in: actionsStack) { [weak self] in self?.openChangePassword() }
        quickImportButton = makeActionButton(title: "快速导入", style: .secondary, id: "sync.quickImport", in: actionsStack) { [weak self] in self?.openQuickImport() }
        disconnectButton = makeActionButton(title: "断开同步", style: .destructive, id: "sync.disconnect", in: actionsStack) { [weak self] in self?.confirmDisconnect() }

        form.addSection(actionsStack)

        updateVisibilityAndState()
    }

    override func applyTheme() {
        super.applyTheme()
        novelTitleLabel.textColor = UIColor(theme.settings.ink)
    }

    private func makeFieldLabel(_ text: String) -> UILabel {
        let label = UILabel()
        label.text = text
        label.font = .systemFont(ofSize: 13, weight: .regular)
        registerMutedLabel(label)
        return label
    }

    private func makeFieldSection(
        title: String,
        field: SettingsTextField,
        placeholder: String,
        id: String,
        secure: Bool = false,
        changed: @escaping (String) -> Void
    ) -> UIView {
        field.inputAppearance = .capsule
        field.autocapitalizationType = .none
        field.autocorrectionType = .no
        field.isSecureTextEntry = secure
        field.placeholder = placeholder
        field.font = .preferredFont(forTextStyle: .body)
        field.accessibilityIdentifier = id
        field.addAction(UIAction { [weak field] _ in changed(field?.text ?? "") }, for: .editingChanged)
        registerInteractiveBackExclusion(field)
        registerThemeable(field)
        let titleLabel = makeFieldLabel(title)
        let stack = UIStackView(arrangedSubviews: [titleLabel, field])
        stack.axis = .vertical
        stack.spacing = 6
        form.addSection(stack)
        return stack
    }

    private func makeActionButton(
        title: String,
        style: SettingsActionButton.Style,
        id: String,
        in container: UIStackView,
        action: @escaping @MainActor () -> Void
    ) -> SettingsActionButton {
        let button = SettingsActionButton(title: title, style: style, size: .compactCapsule, theme: theme, action: action)
        button.heightAnchor.constraint(equalToConstant: 42).isActive = true
        button.accessibilityIdentifier = id
        container.addArrangedSubview(button)
        registerThemeable(button)
        return button
    }

    private func presentProviderPicker() {
        guard canPresentPageAlert else { return }
        let actions = SyncProviderKind.defaultOrder.map { provider in
            PageAlertAction(title: provider.title) { [weak self] in
                guard let self else { return }
                self.selectedProvider = provider
                if provider != .webdav { self.credentialsHidden = false }
                self.updateVisibilityAndState()
            }
        }
        presentPageActionSheet(title: "选择同步后端", sourceView: providerButton, actions: actions)
    }

    private func updateVisibilityAndState() {
        let p = sync.profile
        let enabled = p?.enabled == true
        let isServer = selectedMode == .server
        let isHttp = selectedProvider == .http
        let isWebDAV = selectedProvider == .webdav
        let isOpenList = selectedProvider == .openlist
        let hideWebDAVCreds = isWebDAV && isServer && credentialsHidden
        let isOpenListStandardUser = isOpenList && isServer && p?.serverRole == .user && enabled

        if var cfg = providerButton?.configuration {
            cfg.title = selectedProvider.title
            providerButton?.configuration = cfg
        }

        // Status badge
        if p?.migrationPaused == true {
            statusBadge.update(status: .warning, text: "迁移等待中", theme: theme)
            migrationLabel.text = p?.migrationStatusText.isEmpty == false ? p?.migrationStatusText : "管理员正在迁移服务器目录，同步已暂停等待完成"
            migrationLabel.isHidden = false
        } else if p?.pendingInitialConnection == true {
            statusBadge.update(status: .warning, text: "待确认覆盖方式", theme: theme)
            migrationLabel.isHidden = true
        } else if enabled {
            let roleText = p?.mode == .server ? " · \(p?.serverRole.title ?? "")" : ""
            statusBadge.update(status: .success, text: "已连接\(roleText)", theme: theme)
            migrationLabel.isHidden = true
        } else {
            statusBadge.update(status: .neutral, text: "未启用", theme: theme)
            migrationLabel.isHidden = true
        }
        statusDetailLabel.text = enabled && !(p?.effectiveUsername.isEmpty ?? true) ? (p?.effectiveUsername ?? "") : ""

        // Backend-specific field visibility
        hiddenCredsContainer.isHidden = !hideWebDAVCreds
        endpointContainer.isHidden = hideWebDAVCreds
        usernameContainer.isHidden = hideWebDAVCreds
        passwordContainer.isHidden = hideWebDAVCreds
        // HTTP completely hides subdir; OpenList standard user leaves subdir hidden/blank
        basePathContainer.isHidden = isHttp || hideWebDAVCreds || isOpenListStandardUser
        serverUsernameContainer.isHidden = !(isWebDAV && isServer)
        serverPasswordContainer.isHidden = !(isWebDAV && isServer)
        serverSubOptionsContainer.isHidden = !isServer

        // Dynamic field titles / placeholders
        if p?.hasPassword == true && passwordText.isEmpty {
            passwordField.placeholder = "已保存（留空保持不变）"
        } else {
            passwordField.placeholder = "密码"
        }
        if p?.hasServerPassword == true && serverPasswordText.isEmpty {
            serverPasswordField.placeholder = "已保存（留空保持不变）"
        } else {
            serverPasswordField.placeholder = "MeowFilm 服务器密码"
        }

        // Action button visibility
        let busy = sync.isBusy || busyAction != nil
        saveButton.isBusy = busyAction == "save"
        saveButton.isEnabled = !busy
        syncNowButton.isHidden = !enabled || p?.pendingInitialConnection == true
        syncNowButton.isBusy = busyAction == "trigger"
        syncNowButton.isEnabled = !busy
        usersButton.isHidden = !(p?.isServerAdmin == true)
        usersButton.isEnabled = !busy
        // Strictly hidden for HTTP! Only OpenList/WebDAV admin can migrate subdir.
        migrateSubdirButton.isHidden = !(p?.isServerAdmin == true && (p?.providerKind == .openlist || p?.providerKind == .webdav))
        migrateSubdirButton.isEnabled = !busy && p?.migrationPaused != true
        changePasswordButton.isHidden = !(enabled && p?.mode == .server)
        changePasswordButton.isEnabled = !busy
        quickImportButton.isEnabled = !busy
        disconnectButton.isHidden = !enabled && p?.pendingInitialConnection != true
        disconnectButton.isBusy = busyAction == "disconnect"
        disconnectButton.isEnabled = !busy
    }

    private func saveAndConnect() {
        guard isPageActive, busyAction == nil else { return }
        let hideWebDAVCreds = selectedProvider == .webdav && selectedMode == .server && credentialsHidden
        let input = SyncProfileSaveInput(
            providerKind: selectedProvider,
            mode: selectedMode,
            endpoint: hideWebDAVCreds ? nil : endpointText.trimmingCharacters(in: .whitespacesAndNewlines),
            basePath: selectedProvider == .http ? "" : (hideWebDAVCreds ? nil : basePathText.trimmingCharacters(in: .whitespacesAndNewlines)),
            username: hideWebDAVCreds ? nil : usernameText.trimmingCharacters(in: .whitespacesAndNewlines),
            password: hideWebDAVCreds ? nil : (passwordText.isEmpty ? nil : passwordText),
            serverUsername: (selectedProvider == .webdav && selectedMode == .server) ? serverUsernameText.trimmingCharacters(in: .whitespacesAndNewlines) : nil,
            serverPassword: (selectedProvider == .webdav && selectedMode == .server && !serverPasswordText.isEmpty) ? serverPasswordText : nil,
            credentialsHidden: hideWebDAVCreds ? true : nil,
            musicSyncMode: selectedMusicMode,
            novelFollowServer: novelFollowServer
        )
        busyAction = "save"
        updateVisibilityAndState()
        runPageTask(key: "sync.save", onFinally: { [weak self] in
            self?.busyAction = nil
            self?.updateVisibilityAndState()
        }) { [weak self] in
            guard let self else { return }
            let result = try await self.sync.saveProfile(input)
            self.hydrate(from: result.profile, overwriteInputs: false)
            self.updateVisibilityAndState()
            if result.needsServerSetup {
                if self.selectedProvider == .openlist && !result.canInitializeServer {
                    self.enqueueError("当前 OpenList 账号非管理员，无法创建多用户服务")
                    return
                }
                self.promptServerSetup()
            } else if result.needsInitialResolution {
                self.promptInitialConflict()
            } else if result.migrationPaused {
                self.enqueueNotice(title: "云同步", message: "管理员正在迁移服务器目录，已进入等待状态")
            } else {
                self.enqueueNotice(title: "云同步", message: "同步已就绪")
            }
        }
    }

    private func promptServerSetup() {
        let defaultUser = selectedProvider == .webdav ? serverUsernameText : usernameText
        MeowfilmSyncDialogs.presentServerSetupPrompt(
            on: self,
            provider: selectedProvider,
            defaultUsername: defaultUser,
            onConfirm: { [weak self] user, pass in
                guard let self else { return }
                self.runPageTask(key: "sync.setup") { [weak self] in
                    guard let self else { return }
                    _ = try await self.sync.setupServer(mode: self.selectedMode, username: user, password: pass)
                    self.updateVisibilityAndState()
                    self.enqueueNotice(title: "云同步", message: "服务器初始化完成")
                }
            }
        )
    }

    private func promptInitialConflict() {
        MeowfilmSyncDialogs.presentInitialDataConflict(
            on: self,
            onUseRemote: { [weak self] in self?.resolveInitial(strategy: "use_remote") },
            onUseLocal: { [weak self] in self?.resolveInitial(strategy: "use_local") },
            onCancel: { [weak self] in
                guard let self else { return }
                self.runPageTask(key: "sync.cancel_pending") { [weak self] in
                    guard let self else { return }
                    _ = try await self.sync.cancelPendingConnection()
                    self.updateVisibilityAndState()
                }
            }
        )
    }

    private func resolveInitial(strategy: String) {
        guard isPageActive else { return }
        busyAction = "save"
        updateVisibilityAndState()
        runPageTask(key: "sync.resolve_initial", onFinally: { [weak self] in
            self?.busyAction = nil
            self?.updateVisibilityAndState()
        }) { [weak self] in
            guard let self else { return }
            _ = try await self.sync.resolveInitial(strategy: strategy)
            self.updateVisibilityAndState()
            let msg = strategy == "use_remote" ? "已使用远端数据覆盖本机" : "已使用本机数据覆盖远端"
            self.enqueueNotice(title: "云同步", message: msg)
        }
    }

    private func triggerSyncNow() {
        guard isPageActive, busyAction == nil else { return }
        busyAction = "trigger"
        updateVisibilityAndState()
        runPageTask(key: "sync.trigger", onFinally: { [weak self] in
            self?.busyAction = nil
            self?.updateVisibilityAndState()
        }) { [weak self] in
            guard let self else { return }
            _ = try await self.sync.triggerSync()
            self.enqueueNotice(title: "云同步", message: "同步完成")
        }
    }

    private func openMigrateSubdir() {
        guard let profile = sync.profile, profile.isServerAdmin else { return }
        let dialog = MeowfilmSyncMigrateSubdirDialog(
            currentPath: profile.basePath,
            sync: sync,
            themeProvider: themeProvider
        ) { [weak self] in
            guard let self else { return }
            self.runPageTask(key: "sync.refresh_after_migrate") { [weak self] in
                guard let self else { return }
                let loaded = try await self.sync.refreshProfile()
                self.hydrate(from: loaded, overwriteInputs: true)
                self.updateVisibilityAndState()
            }
        }
        dialog.noticeHost = noticeHost
        _ = presentPageModal(dialog)
    }

    private func openChangePassword() {
        let dialog = MeowfilmSyncChangePasswordDialog(sync: sync, themeProvider: themeProvider)
        dialog.noticeHost = noticeHost
        _ = presentPageModal(dialog)
    }

    private func openQuickImport() {
        let dialog = MeowfilmSyncQuickImportDialog(
            sync: sync,
            themeProvider: themeProvider,
            onPickFile: { [weak self] in self?.pickImportFile() },
            onImported: { [weak self] info in self?.handleImportedPackage(info) }
        )
        dialog.noticeHost = noticeHost
        _ = presentPageModal(dialog)
    }

    private func pickImportFile() {
        guard canPresentPageAlert else { return }
        _ = presentImportDocumentPicker(contentTypes: [.json, .plainText, .data], allowsMultiple: false, onPick: { [weak self] urls in
            guard let self, let file = urls.first else { return }
            self.runPageTask(key: "sync.import_file") { [weak self] in
                guard let self else { return }
                let bytes = try await ImportedFileReader.read(file)
                let text = String(decoding: bytes, as: UTF8.self)
                let info = try await self.sync.importConnectPackage(text: text, applyDraft: true)
                self.handleImportedPackage(info)
            }
        }, onCancel: {})
    }

    private func handleImportedPackage(_ info: SyncImportedPackageInfo) {
        if let profile = sync.profile {
            hydrate(from: profile, overwriteInputs: true)
        } else {
            selectedProvider = info.providerKind
            selectedMode = info.mode
            credentialsHidden = info.credentialsHidden
            selectedMusicMode = info.musicSyncMode
            novelFollowServer = info.novelFollowServer
            endpointText = info.endpoint
            basePathText = info.basePath
            usernameText = info.username
            serverUsernameText = info.serverUsername
            endpointField.text = endpointText
            basePathField.text = basePathText
            usernameField.text = usernameText
            serverUsernameField.text = serverUsernameText
        }
        updateVisibilityAndState()
        if info.needsPasswordInput {
            enqueueNotice(title: "快速导入", message: "已填充配置，请输入密码后点击保存并连接")
        } else {
            saveAndConnect()
        }
    }

    private func confirmDisconnect() {
        presentPageConfirmation(
            title: "断开云同步？",
            message: "断开后将停止多端同步并清除本地同步状态与共享凭据缓存，不会删除本地业务数据。",
            confirmTitle: "断开",
            cancelTitle: "取消",
            destructive: true,
            onConfirm: { [weak self] in
                guard let self else { return }
                self.busyAction = "disconnect"
                self.updateVisibilityAndState()
                self.runPageTask(key: "sync.disconnect", onFinally: { [weak self] in
                    self?.busyAction = nil
                    self?.updateVisibilityAndState()
                }) { [weak self] in
                    guard let self else { return }
                    let updated = try await self.sync.disconnect()
                    self.hydrate(from: updated, overwriteInputs: true)
                    self.updateVisibilityAndState()
                    self.enqueueNotice(title: "云同步", message: "已断开同步")
                }
            }
        )
    }
}

extension MeowfilmSyncSettingsViewController: DebugPageInspectable, DebugPageActionable {
    var debugPageStatus: DebugPageStatus {
        DebugPageStatus(
            target: "settings.general",
            moduleId: "settings",
            route: "settings.general.sync",
            title: pageTitle ?? "云同步",
            isBusy: sync.isBusy || busyAction != nil,
            settingsDomain: "general",
            settingsSection: "sync"
        )
    }

    func debugContent(maxItems: Int, includeRaw: Bool) -> DebugContentSnapshot {
        let p = sync.profile
        return DebugContentSnapshot(
            target: "settings.general",
            kind: "settings",
            loading: sync.isBusy || busyAction != nil,
            error: sync.lastError,
            settings: .object([
                "domain": .string("general"),
                "section": .string("sync"),
                "providerOrder": .array(SyncProviderKind.defaultOrder.map { .string($0.rawValue) }),
                "selectedProvider": .string(selectedProvider.rawValue),
                "selectedMode": .string(selectedMode.rawValue),
                "enabled": .bool(p?.enabled ?? false),
                "serverRole": .string(p?.serverRole.rawValue ?? "none"),
                "credentialsHidden": .bool(credentialsHidden),
                "musicSyncMode": .string(selectedMusicMode.rawValue),
                "novelFollowServer": .bool(novelFollowServer),
                "migrationPaused": .bool(p?.migrationPaused ?? false),
                "pendingInitialConnection": .bool(p?.pendingInitialConnection ?? false),
                "subdirHidden": .bool(basePathContainer?.isHidden ?? true),
                "migrateButtonVisible": .bool(!(migrateSubdirButton?.isHidden ?? true)),
                "usersButtonVisible": .bool(!(usersButton?.isHidden ?? true)),
            ])
        )
    }

    func debugPerformAction(_ request: DebugActionRequest) async throws -> DebugJSONValue {
        switch request.action {
        case "setting.set":
            guard let key = request.params["key"]?.stringValue, let val = request.params["value"] else {
                throw DebugAPIError.invalidArgument("Missing 'key' or 'value'")
            }
            switch key {
            case "providerKind":
                guard let raw = val.stringValue, let kind = SyncProviderKind(rawValue: raw) else {
                    throw DebugAPIError.invalidArgument("Invalid providerKind")
                }
                selectedProvider = kind
                updateVisibilityAndState()
                return .object(["key": .string(key), "value": .string(kind.rawValue)])
            case "mode":
                guard let raw = val.stringValue, let mode = SyncMode(rawValue: raw) else {
                    throw DebugAPIError.invalidArgument("Invalid mode")
                }
                selectedMode = mode
                modeSegment.selectedSegmentIndex = mode == .server ? 1 : 0
                updateVisibilityAndState()
                return .object(["key": .string(key), "value": .string(mode.rawValue)])
            case "musicSyncMode":
                guard let raw = val.stringValue, let mode = SyncMusicMode(rawValue: raw) else {
                    throw DebugAPIError.invalidArgument("Invalid musicSyncMode")
                }
                selectedMusicMode = mode
                musicModeSegment.selectedSegmentIndex = mode == .shared ? 1 : 0
                updateVisibilityAndState()
                return .object(["key": .string(key), "value": .string(mode.rawValue)])
            case "novelFollowServer":
                guard let b = val.boolValue else { throw DebugAPIError.invalidArgument("Expected bool") }
                novelFollowServer = b
                novelFollowSwitch.setOn(b, animated: false)
                updateVisibilityAndState()
                return .object(["key": .string(key), "value": .bool(b)])
            default:
                throw DebugAPIError.invalidArgument("Unsupported sync setting key: \(key)")
            }
        case "setting.action":
            let cmd = request.params["command"]?.stringValue ?? ""
            switch cmd {
            case "open_users":
                openUsers?()
                return .object(["opened": .string("settings.general.sync.users")])
            case "open_quick_import":
                openQuickImport()
                return .object(["opened": .string("dialog.quick_import")])
            case "open_change_password":
                openChangePassword()
                return .object(["opened": .string("dialog.change_password")])
            case "open_migrate_subdir":
                openMigrateSubdir()
                return .object(["opened": .string("dialog.migrate_subdir")])
            default:
                throw DebugAPIError.invalidArgument("Unsupported sync settings command: \(cmd)")
            }
        default:
            throw DebugAPIError.invalidArgument("Unsupported action '\(request.action)' on sync settings")
        }
    }
}
#endif
