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

    private let connectedHeroView = SyncConnectedStatusView()
    private var unconnectedContainer: UIStackView!
    private var connectedContainer: UIStackView!
    private var unconnectedActionsStack: UIStackView!
    private var connectedControlsStack: UIStackView!
    private var disconnectStack: UIStackView!
    private let migrationBannerContainer = UIView()
    private var migrationBannerThemeView: SyncMigrationBannerThemeView!
    private let migrationLabel = UILabel()
    private let novelTitleLabel = UILabel()
    private var providerButton: SyncProviderCapsuleButton?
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
    private var wasConnected = false
    private var disconnectDivider: SettingsDividerView!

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
            let isConnected = profile.enabled
            self.hydrate(from: profile, overwriteInputs: !self.initializedFromProfile || (self.wasConnected && !isConnected))
            self.wasConnected = isConnected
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
            if busyAction != "suboptions" {
                selectedMusicMode = profile.musicSyncMode
                novelFollowServer = profile.novelFollowServer
            }
        }
        modeSegment.selectedSegmentIndex = selectedMode == .server ? 1 : 0
        if busyAction != "suboptions" {
            musicModeSegment.selectedSegmentIndex = selectedMusicMode == .shared ? 1 : 0
            novelFollowSwitch.setOn(novelFollowServer, animated: false)
        }
    }

    private func buildForm() {
        migrationLabel.font = .preferredFont(forTextStyle: .subheadline)
        migrationLabel.adjustsFontForContentSizeCategory = true
        migrationLabel.numberOfLines = 0
        migrationBannerContainer.addSubview(migrationLabel)
        migrationLabel.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            migrationLabel.topAnchor.constraint(equalTo: migrationBannerContainer.topAnchor, constant: 10),
            migrationLabel.bottomAnchor.constraint(equalTo: migrationBannerContainer.bottomAnchor, constant: -10),
            migrationLabel.leadingAnchor.constraint(equalTo: migrationBannerContainer.leadingAnchor, constant: 12),
            migrationLabel.trailingAnchor.constraint(equalTo: migrationBannerContainer.trailingAnchor, constant: -12)
        ])
        migrationBannerThemeView = SyncMigrationBannerThemeView(container: migrationBannerContainer, label: migrationLabel, theme: theme)
        registerThemeable(migrationBannerThemeView)

        let provider = SyncProviderCapsuleButton(theme: theme)
        provider.accessibilityIdentifier = "sync.provider"
        provider.addAction(UIAction { [weak self] _ in self?.presentProviderPicker() }, for: .primaryActionTriggered)
        providerButton = provider
        registerThemeable(provider)
        registerInteractiveBackExclusion(provider)
        let providerRow = UIStackView(arrangedSubviews: [makeFieldLabel("同步后端"), provider])
        providerRow.axis = .vertical
        providerRow.spacing = 6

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

        hiddenCredsLabel.text = "WebDAV 地址与凭据已隐藏保护"
        hiddenCredsLabel.font = .preferredFont(forTextStyle: .subheadline)
        hiddenCredsLabel.adjustsFontForContentSizeCategory = true
        registerMutedLabel(hiddenCredsLabel)
        hiddenCredsContainer = hiddenCredsLabel

        endpointContainer = makeFieldSection(title: "服务地址", field: endpointField, placeholder: "https://sync.example.com", id: "sync.endpoint") { [weak self] in self?.endpointText = $0 }
        basePathContainer = makeFieldSection(title: "同步子目录", field: basePathField, placeholder: "/meowfilm", id: "sync.basePath") { [weak self] in self?.basePathText = $0 }
        usernameContainer = makeFieldSection(title: "用户名", field: usernameField, placeholder: "用户名", id: "sync.username") { [weak self] in self?.usernameText = $0 }
        passwordContainer = makeFieldSection(title: "密码", field: passwordField, placeholder: "密码", id: "sync.password", secure: true) { [weak self] in self?.passwordText = $0 }
        serverUsernameContainer = makeFieldSection(title: "服务器用户名", field: serverUsernameField, placeholder: "MeowFilm 服务器用户名", id: "sync.serverUsername") { [weak self] in self?.serverUsernameText = $0 }
        serverPasswordContainer = makeFieldSection(title: "服务器密码", field: serverPasswordField, placeholder: "MeowFilm 服务器密码", id: "sync.serverPassword", secure: true) { [weak self] in self?.serverPasswordText = $0 }

        let musicModeTitle = makeFieldLabel("音乐模式")
        musicModeSegment.accessibilityIdentifier = "sync.musicMode"
        musicModeSegment.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            self.selectedMusicMode = self.musicModeSegment.selectedSegmentIndex == 1 ? .shared : .server
            if self.sync.profile?.enabled == true { self.saveSubOptionsOnly() }
        }, for: .valueChanged)
        registerThemeable(musicModeSegment)
        let musicModeStack = UIStackView(arrangedSubviews: [musicModeTitle, musicModeSegment])
        musicModeStack.axis = .vertical
        musicModeStack.spacing = 6
        novelTitleLabel.text = "书源跟随服务器"
        novelTitleLabel.font = .preferredFont(forTextStyle: .body)
        novelTitleLabel.adjustsFontForContentSizeCategory = true
        novelFollowSwitch.accessibilityIdentifier = "sync.novelFollow"
        novelFollowSwitch.changed = { [weak self] on in
            guard let self else { return }
            self.novelFollowServer = on
            if self.sync.profile?.enabled == true { self.saveSubOptionsOnly() }
        }
        registerThemeable(novelFollowSwitch)
        let novelRow = UIStackView(arrangedSubviews: [novelTitleLabel, novelFollowSwitch])
        novelRow.axis = .horizontal
        novelRow.alignment = .center
        novelRow.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        serverSubOptionsContainer = UIStackView(arrangedSubviews: [musicModeStack, novelRow])
        serverSubOptionsContainer.axis = .vertical
        serverSubOptionsContainer.spacing = 12

        let unconnectedActions = UIStackView()
        unconnectedActions.axis = .vertical
        unconnectedActions.spacing = 10
        unconnectedActions.isLayoutMarginsRelativeArrangement = true
        unconnectedActions.directionalLayoutMargins = .init(top: 6, leading: 0, bottom: 0, trailing: 0)
        unconnectedActionsStack = unconnectedActions
        saveButton = makeActionButton(title: "保存并连接", style: .primary, id: "sync.save", in: unconnectedActions) { [weak self] in self?.saveAndConnect() }
        quickImportButton = makeActionButton(title: "快速导入", style: .secondary, id: "sync.quickImport", in: unconnectedActions) { [weak self] in self?.openQuickImport() }

        let connectedActions = UIStackView()
        connectedActions.axis = .vertical
        connectedActions.spacing = 10
        connectedControlsStack = connectedActions
        syncNowButton = makeActionButton(title: "立即同步", style: .primary, id: "sync.trigger", in: connectedActions) { [weak self] in self?.triggerSyncNow() }
        connectedActions.addArrangedSubview(serverSubOptionsContainer)
        usersButton = makeActionButton(title: "用户管理", style: .secondary, id: "sync.users", in: connectedActions) { [weak self] in self?.openUsers?() }
        changePasswordButton = makeActionButton(title: "修改密码", style: .secondary, id: "sync.changePassword", in: connectedActions) { [weak self] in self?.openChangePassword() }
        migrateSubdirButton = makeActionButton(title: "修改服务器子目录", style: .secondary, id: "sync.migrateSubdir", in: connectedActions) { [weak self] in self?.openMigrateSubdir() }
        disconnectStack = UIStackView()
        disconnectStack.axis = .vertical
        let disconnect = makeActionButton(title: "退出", style: .tintedDestructive, id: "sync.disconnect", in: disconnectStack) { [weak self] in self?.confirmDisconnect() }
        disconnectButton = disconnect

        unconnectedContainer = UIStackView(arrangedSubviews: [providerRow, modeStack, hiddenCredsContainer, endpointContainer, basePathContainer, usernameContainer, passwordContainer, serverUsernameContainer, serverPasswordContainer, unconnectedActions])
        unconnectedContainer.axis = .vertical
        unconnectedContainer.spacing = 14
        unconnectedContainer.accessibilityIdentifier = "sync.unconnected"
        disconnectDivider = SettingsDividerView(theme: theme)
        registerThemeable(disconnectDivider)
        connectedContainer = UIStackView(arrangedSubviews: [connectedHeroView, migrationBannerContainer, connectedControlsStack, disconnectDivider, disconnectStack])
        connectedContainer.axis = .vertical
        connectedContainer.spacing = 16
        connectedContainer.accessibilityIdentifier = "sync.connected"
        registerThemeable(connectedHeroView)
        form.addSection(unconnectedContainer)
        form.addSection(connectedContainer)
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
        if enabled, let p {
            selectedProvider = p.providerKind
            selectedMode = p.mode
            if busyAction != "suboptions" { selectedMusicMode = p.musicSyncMode; novelFollowServer = p.novelFollowServer }
        }
        let isServer = selectedMode == .server
        let isHttp = selectedProvider == .http
        let isWebDAV = selectedProvider == .webdav
        let isOpenList = selectedProvider == .openlist
        let hideWebDAVCreds = isWebDAV && isServer && credentialsHidden
        let isOpenListStandardUser = isOpenList && isServer && p?.serverRole == .user && enabled
        providerButton?.configure(title: selectedProvider.title)
        connectedHeroView.configure(providerTitle: p?.providerKind.title ?? selectedProvider.title, modeTitle: p?.mode.title ?? selectedMode.title)
        unconnectedContainer.isHidden = enabled
        connectedContainer.isHidden = !enabled
        migrationBannerContainer.isHidden = !enabled || p?.migrationPaused != true
        migrationLabel.text = p?.migrationStatusText.isEmpty == false ? p?.migrationStatusText : "管理员正在迁移服务器目录，同步已暂停等待完成"
        hiddenCredsContainer.isHidden = !hideWebDAVCreds
        endpointContainer.isHidden = hideWebDAVCreds
        usernameContainer.isHidden = hideWebDAVCreds
        passwordContainer.isHidden = hideWebDAVCreds
        basePathContainer.isHidden = enabled || isHttp || hideWebDAVCreds || isOpenListStandardUser
        serverUsernameContainer.isHidden = !isWebDAV || !isServer
        serverPasswordContainer.isHidden = !isWebDAV || !isServer
        serverSubOptionsContainer.isHidden = !isServer
        if p?.hasPassword == true && passwordText.isEmpty { passwordField.placeholder = "已保存（留空保持不变）" } else { passwordField.placeholder = "密码" }
        if p?.hasServerPassword == true && serverPasswordText.isEmpty { serverPasswordField.placeholder = "已保存（留空保持不变）" } else { serverPasswordField.placeholder = "MeowFilm 服务器密码" }
        let busy = sync.isBusy || busyAction != nil
        saveButton.isBusy = busyAction == "save"
        saveButton.isEnabled = !busy
        syncNowButton.isHidden = !enabled || p?.pendingInitialConnection == true
        syncNowButton.isBusy = busyAction == "trigger"
        syncNowButton.isEnabled = !busy
        musicModeSegment.isUserInteractionEnabled = !busy
        musicModeSegment.alpha = busy ? 0.45 : 1
        novelFollowSwitch.isEnabled = !busy
        usersButton.isHidden = !(enabled && p?.isServerAdmin == true)
        usersButton.isEnabled = !busy
        migrateSubdirButton.isHidden = !(enabled && p?.isServerAdmin == true && (p?.providerKind == .openlist || p?.providerKind == .webdav))
        migrateSubdirButton.isEnabled = !busy && p?.migrationPaused != true
        changePasswordButton.isHidden = !(enabled && p?.mode == .server)
        changePasswordButton.isEnabled = !busy
        quickImportButton.isEnabled = !busy
        disconnectStack.isHidden = !enabled
        disconnectButton.isBusy = busyAction == "disconnect"
        disconnectButton.isEnabled = !busy
        if busyAction != "suboptions" {
            musicModeSegment.selectedSegmentIndex = selectedMusicMode == .shared ? 1 : 0
            novelFollowSwitch.setOn(novelFollowServer, animated: false)
        }
    }

    private func saveSubOptionsOnly() {
        guard isPageActive, busyAction == nil, !sync.isBusy, sync.profile?.enabled == true, let profile = sync.profile else {
            restoreSubOptionsFromProfile()
            return
        }
        let music = selectedMusicMode
        let follow = novelFollowServer
        busyAction = "suboptions"
        updateVisibilityAndState()
        runPageTask(key: "sync.suboptions", onFinally: { [weak self] in
            self?.busyAction = nil
            self?.restoreSubOptionsFromProfile()
            self?.updateVisibilityAndState()
        }) { [weak self] in
            guard let self else { return }
            _ = try await self.sync.saveProfile(SyncProfileSaveInput(providerKind: profile.providerKind, mode: profile.mode, endpoint: nil, basePath: nil, username: nil, password: nil, serverUsername: nil, serverPassword: nil, credentialsHidden: nil, musicSyncMode: music, novelFollowServer: follow))
            self.enqueueNotice(title: "云同步", message: "同步选项已更新")
        }
    }

    private func restoreSubOptionsFromProfile() {
        guard let p = sync.profile else { return }
        selectedMusicMode = p.musicSyncMode
        novelFollowServer = p.novelFollowServer
        musicModeSegment.selectedSegmentIndex = p.musicSyncMode == .shared ? 1 : 0
        novelFollowSwitch.setOn(p.novelFollowServer, animated: false)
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
            title: "退出云同步",
            message: "断开后将停止多端同步并清除本地同步状态与共享凭据缓存，不会删除本地业务数据。",
            confirmTitle: "退出",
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
                    self.enqueueNotice(title: "云同步", message: "已退出云同步")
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
                "subdirHidden": .bool(sync.profile?.enabled == true || (basePathContainer?.isHidden ?? true)),
                "viewState": .string(sync.profile?.enabled == true ? "connected" : "unconnected"),
                "connectedProviderTitle": .string(p?.enabled == true ? (p?.providerKind ?? selectedProvider).title : ""),
                "connectedModeTitle": .string(p?.enabled == true ? (p?.mode ?? selectedMode).title : ""),
                "formHidden": .bool(unconnectedContainer?.isHidden ?? false),
                "connectedCardVisible": .bool(!(connectedContainer?.isHidden ?? true)),
                "syncNowButtonVisible": .bool(!(syncNowButton?.isHidden ?? true)),
                "disconnectButtonVisible": .bool(p?.enabled == true && !(disconnectStack?.isHidden ?? true) && !(disconnectButton?.isHidden ?? true)),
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
                if sync.profile?.enabled == true {
                    do { _ = try await sync.saveProfile(SyncProfileSaveInput(musicSyncMode: mode)) }
                    catch { restoreSubOptionsFromProfile(); throw error }
                }
                updateVisibilityAndState()
                return .object(["key": .string(key), "value": .string(mode.rawValue)])
            case "novelFollowServer":
                guard let b = val.boolValue else { throw DebugAPIError.invalidArgument("Expected bool") }
                novelFollowServer = b
                novelFollowSwitch.setOn(b, animated: false)
                if sync.profile?.enabled == true {
                    do { _ = try await sync.saveProfile(SyncProfileSaveInput(novelFollowServer: b)) }
                    catch { restoreSubOptionsFromProfile(); throw error }
                }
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
            case "request_disconnect":
                confirmDisconnect()
                return .object(["opened": .string("dialog.disconnect_confirm")])
            default:
                throw DebugAPIError.invalidArgument("Unsupported sync settings command: \(cmd)")
            }
        default:
            throw DebugAPIError.invalidArgument("Unsupported action '\(request.action)' on sync settings")
        }
    }
}
#endif

#if os(iOS)
@MainActor
private final class SyncConnectedStatusView: UIView, PageThemeable {
    private let outerRing = UIView()
    private let innerCircle = UIView()
    private let statusLabel = UILabel()
    private let providerLabel = UILabel()
    private let modeLabel = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        let ringStack = UIStackView(arrangedSubviews: [outerRing])
        ringStack.axis = .vertical
        outerRing.translatesAutoresizingMaskIntoConstraints = false
        innerCircle.translatesAutoresizingMaskIntoConstraints = false
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        outerRing.addSubview(innerCircle)
        innerCircle.addSubview(statusLabel)
        NSLayoutConstraint.activate([
            outerRing.widthAnchor.constraint(equalToConstant: 136), outerRing.heightAnchor.constraint(equalToConstant: 136),
            innerCircle.widthAnchor.constraint(equalToConstant: 120), innerCircle.heightAnchor.constraint(equalToConstant: 120),
            innerCircle.centerXAnchor.constraint(equalTo: outerRing.centerXAnchor), innerCircle.centerYAnchor.constraint(equalTo: outerRing.centerYAnchor),
            statusLabel.leadingAnchor.constraint(equalTo: innerCircle.leadingAnchor, constant: 12), statusLabel.trailingAnchor.constraint(equalTo: innerCircle.trailingAnchor, constant: -12),
            statusLabel.centerYAnchor.constraint(equalTo: innerCircle.centerYAnchor)
        ])
        outerRing.layer.cornerRadius = 68
        innerCircle.layer.cornerRadius = 60
        innerCircle.layer.borderWidth = 1.5
        statusLabel.text = "已连接"
        statusLabel.textAlignment = .center
        statusLabel.numberOfLines = 1
        statusLabel.font = UIFontMetrics(forTextStyle: .title2).scaledFont(for: .systemFont(ofSize: 22, weight: .regular))
        statusLabel.adjustsFontForContentSizeCategory = true
        statusLabel.adjustsFontSizeToFitWidth = true
        statusLabel.minimumScaleFactor = 0.7
        statusLabel.accessibilityIdentifier = "sync.connected.status"
        providerLabel.font = UIFontMetrics(forTextStyle: .body).scaledFont(for: .systemFont(ofSize: 16, weight: .regular))
        providerLabel.adjustsFontForContentSizeCategory = true
        providerLabel.textAlignment = .center
        providerLabel.accessibilityIdentifier = "sync.connected.provider"
        modeLabel.font = UIFontMetrics(forTextStyle: .subheadline).scaledFont(for: .systemFont(ofSize: 14, weight: .regular))
        modeLabel.adjustsFontForContentSizeCategory = true
        modeLabel.textAlignment = .center
        modeLabel.accessibilityIdentifier = "sync.connected.mode"
        let stack = UIStackView(arrangedSubviews: [ringStack, providerLabel, modeLabel])
        stack.axis = .vertical
        stack.alignment = .center
        stack.setCustomSpacing(16, after: ringStack)
        stack.setCustomSpacing(4, after: providerLabel)
        addSubview(stack)
        stack.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([stack.topAnchor.constraint(equalTo: topAnchor, constant: 16), stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8), stack.centerXAnchor.constraint(equalTo: centerXAnchor), stack.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor), stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor)])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(providerTitle: String, modeTitle: String) {
        providerLabel.text = providerTitle
        modeLabel.text = modeTitle
        accessibilityLabel = "已连接，\(providerTitle)，\(modeTitle)"
    }

    func applyTheme(_ theme: PageTheme) {
        let green = theme.settings.success
        outerRing.backgroundColor = UIColor(green).withAlphaComponent(theme.dark ? 0.08 : 0.06)
        innerCircle.backgroundColor = UIColor(theme.settings.surface.mixed(with: green, ratio: theme.dark ? 0.18 : 0.11))
        innerCircle.layer.borderColor = UIColor(green).withAlphaComponent(theme.dark ? 0.45 : 0.32).cgColor
        statusLabel.textColor = UIColor(green)
        providerLabel.textColor = UIColor(theme.settings.ink)
        modeLabel.textColor = UIColor(theme.settings.muted)
    }
}

@MainActor
private final class SyncProviderCapsuleButton: UIButton, PageThemeable {
    override init(frame: CGRect) {
        super.init(frame: frame)
        var config = UIButton.Configuration.plain()
        config.image = PageIcon.image(.down, size: 13)
        config.imagePlacement = .trailing
        config.imagePadding = 8
        config.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 14, bottom: 0, trailing: 14)
        configuration = config
        titleLabel?.font = .preferredFont(forTextStyle: .body)
        heightAnchor.constraint(equalToConstant: SettingsVisualMetrics.rowHeight).isActive = true
    }
    convenience init(theme: PageTheme) { self.init(frame: .zero); applyTheme(theme) }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    func configure(title: String) { configuration?.title = title }
    override func layoutSubviews() { super.layoutSubviews(); layer.cornerRadius = bounds.height / 2 }
    func applyTheme(_ theme: PageTheme) {
        var config = configuration ?? UIButton.Configuration.plain()
        config.baseForegroundColor = UIColor(theme.settings.ink)
        config.image = PageIcon.image(.down, size: 13).withTintColor(UIColor(theme.settings.muted), renderingMode: .alwaysOriginal)
        configuration = config
        backgroundColor = UIColor(theme.settings.surface)
        layer.borderWidth = SettingsVisualMetrics.cardBorderWidth
        layer.borderColor = UIColor(theme.settings.border).cgColor
    }
}

@MainActor
private final class SyncMigrationBannerThemeView: PageThemeable {
    private let container: UIView
    private let label: UILabel
    init(container: UIView, label: UILabel, theme: PageTheme) { self.container = container; self.label = label; applyTheme(theme) }
    func applyTheme(_ theme: PageTheme) {
        label.textColor = UIColor(theme.settings.warning)
        container.backgroundColor = UIColor(theme.settings.warning.mixed(with: theme.settings.surface, ratio: 0.88))
        container.layer.cornerRadius = SettingsVisualMetrics.cardCornerRadius
        container.layer.borderWidth = SettingsVisualMetrics.cardBorderWidth
        container.layer.borderColor = UIColor(theme.settings.warning.mixed(with: theme.settings.surface, ratio: 0.65)).cgColor
    }
}
#endif
