#if os(iOS)
import Combine
import UIKit
import MeowDebug
import MeowMusicPlatform
import MeowMusicNativeService
import MeowUI

struct MusicAccountDetailActions {
    let perform: (MusicAccountSettingsAction) -> Void
    let logout: () -> Void
    let recommend: (String, String) -> Void
    let confirmDestructiveSync: () -> Void
    let resetSync: () -> Void
    let close: () -> Void
}

@MainActor
final class MusicAccountDetailViewController: FloatingCardDialogController {
    let platform: MusicAccountPlatform
    let accounts: MusicAccountsViewModel
    let access: MusicAccountAccessStore
    let sync: MusicLibrarySyncViewModel
    let preferences: MusicPreferencesService
    let feedbackService: MusicFeedbackService
    let artworkImages: MusicArtworkImages
    let actions: MusicAccountDetailActions
    var feedback: MusicPlaybackFeedbackSettings?
    private let moreButton = UIButton(type: .system)
    private let avatar = UIImageView()
    private let nameLabel = UILabel()
    private let membershipLabel = UILabel()
    private let expiryLabel = UILabel()
    private let validationLabel = UILabel()
    private let syncStatusLabel = UILabel()
    let syncFavoritesSwitch = SettingsSwitch()
    let syncPlaylistsSwitch = SettingsSwitch()
    private let syncContainer = UIStackView()
    private var refreshProfileButton: SettingsActionButton!
    private var logoutButton: SettingsActionButton!
    private var syncConfirmButton: SettingsActionButton!
    private var syncResetButton: SettingsActionButton!
    private var currentAvatarURL: URL?
    private var subscriptions: Set<AnyCancellable> = []
    private var displayedAccount: MusicAccountStatus?
    private var displayedSync: MusicLibrarySyncSelection?
    private var displayedBusy: Bool?
    private var displayedCanRefresh: Bool?
    private var displayedCanSync: Bool?
    private var displayedCanResetSync: Bool?
    private var localError: String?
    enum SyncAction { case confirmDestructive, reset }
    private var activeSyncAction: SyncAction?
    private var syncWasBusy = false

    init(accounts: MusicAccountsViewModel, access: MusicAccountAccessStore, sync: MusicLibrarySyncViewModel,
         preferences: MusicPreferencesService, feedbackService: MusicFeedbackService, platform: MusicAccountPlatform,
         appearance: MusicAppearancePreferencesStore, themeProvider: any PageThemeProviding,
         artworkImages: MusicArtworkImages, actions: MusicAccountDetailActions) {
        self.accounts = accounts
        self.access = access
        self.sync = sync
        self.preferences = preferences
        self.feedbackService = feedbackService
        self.platform = platform
        self.artworkImages = artworkImages
        self.actions = actions
        super.init(title: platform.title, themeProvider: themeProvider)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.accessibilityIdentifier = "music.accounts.detail"
        setHeaderLeading(SettingsBadgeView(assetName: platform.settingsLogoName, symbol: "music.note", size: 34))
        moreButton.setImage(
            UIImage(systemName: "ellipsis.circle",
                    withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .regular)),
            for: .normal
        )
        moreButton.accessibilityLabel = "更多"
        moreButton.accessibilityIdentifier = "music.accounts.detail.more"
        setHeaderTrailing(moreButton)
        avatar.contentMode = .scaleAspectFill
        avatar.layer.cornerRadius = 30
        avatar.clipsToBounds = true
        NSLayoutConstraint.activate([
            avatar.widthAnchor.constraint(equalToConstant: 60),
            avatar.heightAnchor.constraint(equalToConstant: 60)
        ])
        let copy = UIStackView(arrangedSubviews: [nameLabel, validationLabel, membershipLabel])
        copy.axis = .vertical
        copy.spacing = 4
        let profile = UIStackView(arrangedSubviews: [avatar, copy])
        profile.spacing = 14
        profile.alignment = .center
        addBodyView(profile)
        let divider = SettingsDividerView()
        addBodyView(divider)
        registerThemeable(divider)
        nameLabel.font = .preferredFont(forTextStyle: .title3)
        for label in [nameLabel, validationLabel, membershipLabel, expiryLabel] {
            label.adjustsFontForContentSizeCategory = true
            label.numberOfLines = 0
            if label !== nameLabel { label.font = .preferredFont(forTextStyle: .subheadline) }
        }
        registerPrimaryLabel(nameLabel)
        registerMutedLabel(expiryLabel)
        addBodyView(expiryLabel)
        syncContainer.axis = .vertical
        addSwitch("收藏歌曲", control: syncFavoritesSwitch, identifier: "syncFavorites") { [weak self] in
            self?.actions.perform(.favorites($0))
        }
        addSwitch("歌单", control: syncPlaylistsSwitch, identifier: "syncPlaylists") { [weak self] in
            self?.actions.perform(.playlists($0))
        }
        addBodyView(syncContainer)
        syncStatusLabel.font = .preferredFont(forTextStyle: .subheadline)
        syncStatusLabel.adjustsFontForContentSizeCategory = true
        syncStatusLabel.numberOfLines = 0
        registerMutedLabel(syncStatusLabel)
        addBodyView(syncStatusLabel)
        syncConfirmButton = button("继续同步", id: "confirmDestructiveSync", style: .primary) { [weak self] in
            self?.actions.confirmDestructiveSync()
        }
        syncResetButton = button("重置同步状态", id: "resetSync", style: .destructive) { [weak self] in self?.actions.resetSync() }
        refreshProfileButton = button("刷新资料", id: "refreshProfile", style: .primary) { [weak self] in self?.actions.perform(.refreshProfile) }
        logoutButton = button("退出登录", id: "logout", style: .destructive) { [weak self] in self?.actions.logout() }
        Publishers.MergeMany([
            accounts.$rows.map { _ -> Void in }.eraseToAnyPublisher(),
            accounts.$isBusy.map { _ -> Void in }.eraseToAnyPublisher(),
            accounts.$error.map { _ -> Void in }.eraseToAnyPublisher(),
            accounts.$refreshingProfilePlatform.map { _ -> Void in }.eraseToAnyPublisher(),
            accounts.$loggingOutPlatform.map { _ -> Void in }.eraseToAnyPublisher(),
            access.$displaySnapshots.map { _ -> Void in }.eraseToAnyPublisher(),
            sync.$state.map { _ -> Void in }.eraseToAnyPublisher(),
            sync.$selections.map { _ -> Void in }.eraseToAnyPublisher(),
            sync.$busy.map { _ -> Void in }.eraseToAnyPublisher(),
            sync.$error.map { _ -> Void in }.eraseToAnyPublisher()
        ]).receive(on: RunLoop.main).sink { [weak self] in
            guard let self else { return }
            if sync.busy { syncWasBusy = true }
            else if syncWasBusy { syncWasBusy = false; activeSyncAction = nil }
            render()
        }.store(in: &subscriptions)
        render()
    }
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        render()
        Task { [weak self] in
            guard let self else { return }
            do {
                self.feedback = try await self.preferences.playbackFeedbackSettings()
                self.render()
                if let account = self.summary?.account {
                    self.moreButton.setPageMenu(self.buildMoreMenu(accounts: self.accounts, account: account, signedIn: account.phase == .signedIn))
                }
            } catch { self.localError = MusicServiceError.sanitized(error).localizedDescription; self.render() }
        }
    }

    private func addSwitch(_ title: String, control: SettingsSwitch, identifier: String,
                           changed: @escaping (Bool) -> Void) {
        let label = UILabel()
        label.text = title
        label.font = .preferredFont(forTextStyle: .body)
        label.adjustsFontForContentSizeCategory = true
        registerPrimaryLabel(label)
        control.accessibilityLabel = title
        control.accessibilityIdentifier = "music.accounts.detail." + identifier
        control.changed = changed
        registerThemeable(control)
        let row = UIStackView(arrangedSubviews: [label, control])
        row.alignment = .center
        row.spacing = 12
        row.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        syncContainer.addArrangedSubview(row)
    }
    private func button(_ title: String, id: String, style: SettingsActionButton.Style,
                        action: @escaping @MainActor () -> Void) -> SettingsActionButton {
        let button = SettingsActionButton(title: title, style: style, theme: theme, action: action)
        button.accessibilityIdentifier = "music.accounts.detail." + id
        registerThemeable(button)
        addBodyView(button)
        return button
    }
    override func requestDismiss() { actions.close() }
    func beginSyncAction(_ action: SyncAction) {
        activeSyncAction = action
        render()
    }
    override func dialogWillClose() {
        super.dialogWillClose()
        subscriptions.removeAll()
    }
    var summary: MusicAccountSettingsSummary? {
        access.displaySnapshots[platform].map { MusicAccountSettingsSummary(account: $0.status) }
    }
    var canResetSync: Bool {
        sync.state.phase == .blocked && (sync.state.hasUnresolvedFences || sync.state.issues.contains {
            ($0.platform == nil || $0.platform == platform) && ["accountChanged", "automaticBindingRequired", "unconfirmed"].contains($0.code)
        })
    }
    override func applyTheme() {
        super.applyTheme()
        moreButton.tintColor = UIColor(theme.settings.muted)
        syncStatusLabel.textColor = UIColor(theme.settings.muted)
        validationLabel.textColor = UIColor(theme.settings.danger)
        avatar.backgroundColor = UIColor(theme.settings.input)
        if let membership = summary?.membership(at: Date()) {
            switch membership.tone {
            case .accent: membershipLabel.textColor = UIColor(theme.settings.accent)
            case .muted: membershipLabel.textColor = UIColor(theme.settings.muted)
            case .danger: membershipLabel.textColor = UIColor(theme.settings.danger)
            }
        }
    }
    private func render() {
        guard isViewLoaded, let summary else { return }
        setErrorMessage(accounts.error ?? sync.error ?? localError)
        let account = summary.account
        let membership = summary.membership(at: Date())
        nameLabel.text = summary.detail(at: Date()).name ?? platform.title
        membershipLabel.text = membership.title
        expiryLabel.text = "会员有效期  " + membership.expiry
        validationLabel.text = account.phase == .requiresValidation ? account.phase.title : nil
        if view.window != nil, presentedViewController == nil { loadAvatar(account.profile?.avatarURL) }
        let signedIn = account.phase == .signedIn
        let ready = signedIn && !accounts.isBusy && !sync.busy && sync.automaticRevision != nil
        let selection = sync.selection(platform)
        syncFavoritesSwitch.isOn = selection.favorites
        syncPlaylistsSwitch.isOn = selection.playlists
        syncFavoritesSwitch.isEnabled = ready
        syncPlaylistsSwitch.isEnabled = ready
        syncConfirmButton.isHidden = !sync.needsDestructiveConfirmation
        syncConfirmButton.isBusy = sync.busy && activeSyncAction == .confirmDestructive
        syncConfirmButton.isEnabled = sync.canSync
        syncResetButton.isHidden = !canResetSync
        syncResetButton.isBusy = sync.busy && activeSyncAction == .reset
        syncResetButton.isEnabled = canResetSync && !sync.busy
        let syncIssue = sync.state.issues.first {
            ($0.platform == nil || $0.platform == platform) && ["accountChanged", "automaticBindingRequired", "unconfirmed"].contains($0.code)
        }
        let syncStatus = canResetSync ? (syncIssue?.title ?? sync.state.phase.title) :
            ([.pulling, .pushing].contains(sync.state.phase) ? sync.state.phase.title : nil)
        syncStatusLabel.text = syncStatus
        syncStatusLabel.isHidden = syncStatus == nil
        refreshProfileButton.isBusy = accounts.refreshingProfilePlatform == platform
        refreshProfileButton.isEnabled = (signedIn || account.phase == .requiresValidation) && !accounts.isBusy
        logoutButton.isBusy = accounts.loggingOutPlatform == platform
        logoutButton.isEnabled = !accounts.isBusy
        let canRefresh = accounts.canRefreshSession(platform)
        if displayedAccount != account || displayedSync != selection || displayedBusy != sync.busy ||
            displayedCanRefresh != canRefresh || displayedCanSync != sync.canSync || displayedCanResetSync != canResetSync {
            displayedAccount = account
            displayedSync = selection
            displayedBusy = sync.busy
            displayedCanRefresh = canRefresh
            displayedCanSync = sync.canSync
            displayedCanResetSync = canResetSync
            moreButton.setPageMenu(buildMoreMenu(accounts: accounts, account: account, signedIn: signedIn))
        }
        applyTheme()
    }
    func updateFeedback(_ enabled: Bool) {
        guard let feedback else { return }
        let account = access.snapshots[platform]
        let save: () -> Void = { [weak self] in
            Task { [weak self] in
                guard let self, self.access.snapshots[self.platform] == account else { return }
                do {
                    self.feedback = try await self.feedbackService.setPlaybackFeedback(platform: self.platform,
                        enabled: enabled, expectedRevision: feedback.revision)
                    self.localError = nil
                    if let account = self.summary?.account {
            self.moreButton.setPageMenu(self.buildMoreMenu(accounts: self.accounts, account: account, signedIn: account.phase == .signedIn))
                    }
                } catch { self.localError = MusicServiceError.sanitized(error).localizedDescription; self.render() }
            }
        }
        if platform == .kugou, enabled {
            presentPageConfirmation(title: "允许通过HTTP发送酷狗听音记录？",
                message: "HTTP传输会暴露记录、设备标识及CSCC会话信息，可能被窃取或伪造。",
                confirmTitle: "允许", onConfirm: save)
        } else { save() }
    }
    private func buildMoreMenu(
        accounts: MusicAccountsViewModel,
        account: MusicAccountStatus,
        signedIn: Bool
    ) -> PageMenu {
        var primary: [PageMenuItem] = [
            PageMenuItem(title: "验证登录会话") { [weak self] in
                self?.actions.perform(.validate)
            }
        ]
        if accounts.canRefreshSession(account.platform) {
            primary.append(PageMenuItem(title: "刷新登录会话") { [weak self] in
                self?.actions.perform(.refreshSession)
            })
        }
        if signedIn, sync.canSync {
            primary.append(PageMenuItem(title: "立即同步") { [weak self] in
                self?.actions.perform(.synchronize)
            })
        }
        if canResetSync && !sync.busy {
            primary.append(PageMenuItem(title: "重置同步状态", isDestructive: true) { [weak self] in
                self?.actions.resetSync()
            })
        }
        if let feedback,
           account.platform == .netease || account.playbackFeedbackAvailable,
           let setting = feedback.platforms[account.platform] {
            primary.append(PageMenuItem(
                title: "播放上报",
                isSelected: setting.enabled
            ) { [weak self] in
                self?.updateFeedback(!setting.enabled)
            })
        }
        var sections = [PageMenuSection(items: primary)]
        if signedIn, account.platform != .netease {
            let choices: [(String, String)] = account.platform == .qq
                ? [("guess", "猜你喜欢"), ("radar", "雷达推荐")]
                : [("daily", "每日推荐"), ("fm", "红心 Radio · 本次推荐")]
            sections.append(PageMenuSection(items: choices.map { kind, title in
                PageMenuItem(title: title, id: kind) { [weak self] in
                    self?.actions.recommend(kind, title)
                }
            }))
        }
        return PageMenu(sections: sections)
    }

    private func loadAvatar(_ url: URL?) {
        guard url != currentAvatarURL else { return }
        currentAvatarURL = url
        avatar.image = nil
        guard let url else { return }
        let images = artworkImages
        runDialogTask { [weak self] in
            do {
                let result = try await images.read(url)
                guard let self, self.currentAvatarURL == url else { return }
                self.avatar.image = result.0
                self.localError = nil
                self.render()
            } catch { self?.localError = MusicServiceError.sanitized(error).localizedDescription; self?.render() }
        }
    }
    // MARK: - DebugDialogControllable

    override func debugDialogActions() -> [DebugDialogActionDescriptor] {
        var items = [
            DebugDialogActionDescriptor(index: 0, label: "关闭", kind: "cancel", enabled: true),
            DebugDialogActionDescriptor(index: 1, label: "刷新资料", kind: "default", enabled: refreshProfileButton?.isEnabled ?? false),
            DebugDialogActionDescriptor(index: 2, label: "退出登录", kind: "destructive", enabled: logoutButton?.isEnabled ?? false),
        ]
        if let button = syncConfirmButton, !button.isHidden {
            items.append(DebugDialogActionDescriptor(index: items.count, label: "继续同步", kind: "default", enabled: button.isEnabled))
        }
        if let button = syncResetButton, !button.isHidden {
            items.append(DebugDialogActionDescriptor(index: items.count, label: "重置同步状态", kind: "destructive", enabled: button.isEnabled))
        }
        return items
    }

    override func performDebugDialogAction(_ action: DebugDialogActionDescriptor) throws {
        switch action.label {
        case "关闭": actions.close()
        case "刷新资料": actions.perform(.refreshProfile)
        case "退出登录": actions.logout()
        case "继续同步": actions.confirmDestructiveSync()
        case "重置同步状态": actions.resetSync()
        default: break
        }
    }
}
#endif
