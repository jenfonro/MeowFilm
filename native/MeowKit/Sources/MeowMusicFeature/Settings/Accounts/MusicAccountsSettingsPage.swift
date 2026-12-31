#if os(iOS)
import MeowMusicPlatform
import MeowMusicNativeService
import MeowContracts
import UIKit
import Combine
import UniformTypeIdentifiers
import MeowUI
import MeowDebug
import MeowStorage

struct MusicAccountSettingsSummary: Equatable, Identifiable {
    let account: MusicAccountStatus
    var id: MusicAccountPlatform { account.platform }

    func detail(at date: Date) -> MusicAccountSettingsDetail {
        guard account.phase == .signedIn else {
            return .init(status: account.phase.title)
        }
        let nickname = account.nickname.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = nickname.isEmpty ? account.phase.title : nickname
        guard let membership = account.profile?.membership, let vip = membership.vip else {
            return .init(name: name, status: "会员状态未知")
        }
        if !vip || membership.expiresAt.map({ $0 <= date }) == true {
            return .init(name: name, status: "无VIP", isNonVIP: true)
        }
        guard let expiresAt = membership.expiresAt else {
            return .init(name: name, status: "VIP · 到期时间未知")
        }
        return .init(name: name, status: Self.day(expiresAt) + " 到期")
    }

    /// Detail-card membership; unknown fields stay unknown and never read as non-VIP.
    func membership(at date: Date) -> MusicAccountSettingsMembership {
        guard let membership = account.profile?.membership, let vip = membership.vip else {
            return .init(title: "会员状态未知", tone: .muted, expiry: "—")
        }
        if !vip || membership.expiresAt.map({ $0 <= date }) == true {
            return .init(title: "无VIP", tone: .danger, expiry: "—")
        }
        let tier = membership.tier.trimmingCharacters(in: .whitespacesAndNewlines)
        return .init(title: tier.isEmpty ? "VIP" : tier, tone: .accent,
                     expiry: membership.expiresAt.map(Self.day) ?? "—")
    }

    private static func day(_ date: Date) -> String {
        date.formatted(Date.ISO8601FormatStyle(timeZone: .current).year().month().day())
    }
}

struct MusicAccountSettingsDetail: Equatable {
    var name: String?
    let status: String
    var isNonVIP = false
}

struct MusicAccountSettingsMembership: Equatable {
    enum Tone { case accent, muted, danger }
    let title: String
    let tone: Tone
    let expiry: String
}

enum MusicAccountSettingsAction {
    case validate, refreshSession, refreshProfile, logout
    case favorites(Bool), playlists(Bool), shareEnabled(Bool), synchronize, downloadPlaylists
}

@MainActor
final class MusicAccountsViewController: SettingsListViewController {
    let model: MusicFeature
    let accounts: MusicAccountsViewModel
    let sync: MusicLibrarySyncViewModel
    let tempRoot: URL
    var transferBusy = false
    var importPlan: MusicAccountImportPlan?
    private var transferTask: Task<Void, Never>?
    private var committingImport = false
    private var transferRow: TransferRow?
    private let appearance: MusicAppearancePreferencesStore
    private weak var router: (any MusicUIRouting)?
    weak var confirmationDialog: MusicSyncOverwriteConfirmationDialog?
    weak var detail: MusicAccountDetailViewController?

    private enum TransferRow { case importing, exporting }

    init(model: MusicFeature, appearance: MusicAppearancePreferencesStore, themeProvider: any PageThemeProviding, tempRoot: URL, router: (any MusicUIRouting)?) {
        self.model = model
        self.tempRoot = tempRoot
        self.appearance = appearance
        accounts = MusicAccountsViewModel(service: model.services.accountSessions)
        sync = MusicLibrarySyncViewModel(service: model.services.sync, accounts: model.services.accountSessions) { [weak model] in
            do { try await model?.library.load() }
            catch { DebugRuntime.logError(.musicLibrary, sub: "accounts", event: "sync.reload.error", error: error) }
        }
        self.router = router
        super.init(themeProvider: themeProvider)
        pageTitle = "平台账号"
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        table.accessibilityIdentifier = "music.accounts.list"
        observeDistinct(model.accounts.$snapshots.dropFirst().eraseToAnyPublisher()) { [weak self] _ in
            guard let self else { return }
            if !committingImport { selectionCancelled() }
            dismissPresentedAlert()
            closeDetailIfSignedOut()
            render()
        }
        observeDistinct(model.accounts.$displaySnapshots.dropFirst().eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in
            self?.render()
        }
        observeDistinct(accounts.$isBusy.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }
        observeDistinct(accounts.$error.eraseToAnyPublisher()) { [weak self] _ in self?.showFailure() }
        observeDistinct(sync.$state.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }
        observeDistinct(sync.$busy.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }
        observeDistinct(sync.$error.eraseToAnyPublisher()) { [weak self] _ in self?.showFailure() }
        render()
    }

    override func pageDidBecomeActive() {
        super.pageDidBecomeActive()
        accounts.activate()
        sync.activate()
        runPageTask { [sync] in await sync.load() }
        render()
    }

    override func pageDidBecomeVisible() {
        super.pageDidBecomeVisible()
        showFailure()
    }

    override func pageDidFinishAppearing() {
        super.pageDidFinishAppearing()
    }

    override func pageDidBecomeInactive() {
        accounts.deactivate()
        sync.deactivate()
        selectionCancelled()
        dismissPresentedOverlays()
        super.pageDidBecomeInactive()
    }

    private func dismissPresentedAlert() {
        confirmationDialog?.requestDismiss()
        let host: UIViewController = detail ?? self
        if let alert = host.presentedViewController as? UIAlertController { alert.dismissSelf(animated: false) }
        if let dialog = host.presentedViewController as? MusicAccountConflictDialog {
            dialog.requestDismiss()
        }
    }

    private func dismissPresentedOverlays() {
        dismissPresentedAlert()
        closeDetail(animated: false)
    }

    func render() {
        guard isViewLoaded else { return }
        let accountRows = MusicAccountPlatform.allCases.map { platform in
            let account = (model.accounts.displaySnapshots[platform] ?? model.accounts.snapshots[platform])?.status
            let summary = account.map { MusicAccountSettingsSummary(account: $0).detail(at: Date()) }
            let loading = account == nil && accounts.isBusy
            let text = loading ? "读取账号" : summary.map {
                [$0.name, $0.status].compactMap { $0 }.joined(separator: " · ")
            } ?? "不可用"
            let accessory: SettingsListRow.Accessory
            if loading { accessory = .loading(accessibilityLabel: "读取账号") }
            else if let account, account.phase == .signedOut, account.canLogin { accessory = .hint("登录") }
            else if let account, account.phase != .unavailable { accessory = .disclosure }
            else { accessory = .none }
            return SettingsListRow(id: "music.accounts." + platform.rawValue, title: platform.title,
                detail: text, detailDestructive: summary?.isNonVIP == true,
                leadingIcon: .badge(assetName: platform.settingsLogoName), accessory: accessory,
                enabled: account != nil && isPageActive && !transferBusy,
                accessibilityLabel: platform.title, accessibilityValue: text,
                action: { [weak self] in
                    if let account { self?.openAccount(account) }
                })
        }
        var sections = [SettingsListSection(id: "accounts", rows: accountRows)]
        if sync.state.phase == .blocked {
            var rows: [SettingsListRow] = []
            if sync.needsDestructiveConfirmation {
                rows.append(SettingsListRow(id: "music.accounts.sync.confirmDestructive", title: "继续同步",
                    detail: destructiveConfirmationSummary, detailDestructive: true, enabled: sync.canSync,
                    action: { [weak self] in self?.confirmDestructiveSync() }))
            }
            rows += MusicAccountPlatform.allCases.filter { canResetSync(for: $0) }.map { platform in
                SettingsListRow(id: "music.accounts.sync.reset." + platform.rawValue, title: "重置\(platform.title)同步状态",
                    detail: syncBlockedIssue(for: platform)?.title ?? "同步待处理", detailDestructive: true,
                    enabled: canExecuteSyncReset(for: platform), action: { [weak self] in self?.confirmResetSync(platform) })
            }
            if !rows.isEmpty { sections.append(SettingsListSection(id: "sync", title: "歌单同步", rows: rows)) }
        }
        let transferRows = [
            SettingsListRow(id: "music.accounts.import", title: "导入账号",
                accessory: transferBusy && transferRow == .importing
                    ? .loading(accessibilityLabel: "导入账号") : .none,
                enabled: isPageActive && !transferBusy,
                action: { [weak self] in self?.openAccountFile() }),
            SettingsListRow(id: "music.accounts.export", title: "导出账号",
                accessory: transferBusy && transferRow == .exporting
                    ? .loading(accessibilityLabel: "导出账号") : .none,
                enabled: isPageActive && !transferBusy,
                action: { [weak self] in self?.exportFile() })
        ]
        sections.append(SettingsListSection(id: "transfer", rows: transferRows))
        applySections(sections)
    }

    func openAccountFile() {
        guard canPresentPageAlert, beginSelection() else { return }
        transferRow = .importing
        render()
        presentImportDocumentPicker(contentTypes: [.json], onPick: { [weak self] urls in
            guard let self, isPageActive, let file = urls.first else { self?.selectionCancelled(); return }
            importFile(file)
        }, onCancel: { [weak self] in self?.selectionCancelled() })
    }

    private func confirmImport(_ plan: MusicAccountImportPlan) {
        let dialog = MusicAccountConflictDialog(plan: plan, themeProvider: themeProvider)
        dialog.resolve = { [weak self] policy in self?.commitImport(policy) }
        dialog.cancelled = { [weak self] in self?.selectionCancelled() }
        if !presentPageModal(dialog) { selectionCancelled() }
    }

    private func showTransferResult(_ message: String) {
        guard isPageActive else { return }
        enqueueNotice(title: "账号导入导出", message: message)
    }

    func openAccount(_ row: MusicAccountStatus) {
        let context = model.accounts.snapshots[row.platform]
        switch row.phase {
        case .signedIn, .requiresValidation:
            openDetail(row.platform)
        default:
            if row.canLogin { openLogin(row, context: context) }
        }
    }

    private func openDetail(_ platform: MusicAccountPlatform) {
        let controller = MusicAccountDetailViewController(
            accounts: accounts, access: model.accounts, sync: sync, preferences: model.services.preferences, feedbackService: model.services.feedback,
            platform: platform,
            appearance: appearance, themeProvider: themeProvider,
            artworkImages: model.artworkImages,
            actions: MusicAccountDetailActions(
                perform: { [weak self] in self?.performCurrent($0, platform: platform) },
                logout: { [weak self] in self?.confirmLogout(platform) },
                recommend: { [weak self] kind, title in self?.recommend(platform, kind: kind, title: title) },
                confirmDestructiveSync: { [weak self] in self?.confirmDestructiveSync() },
                resetSync: { [weak self] in self?.confirmResetSync(platform) },
                close: { [weak self] in self?.closeDetail(animated: true) }
            )
        )
        detail = controller
        if !presentPageModal(controller) { detail = nil }
    }

    private func closeDetail(animated: Bool, completion: (() -> Void)? = nil) {
        guard let detail else {
            completion?()
            return
        }
        detail.dismissSelf(animated: animated, completion: completion)
    }

    private func closeDetailIfSignedOut() {
        guard let platform = detail?.platform else { return }
        let phase = model.accounts.snapshots[platform]?.status.phase
        if phase != .signedIn, phase != .requiresValidation { closeDetail(animated: true) }
    }

    /// Detail actions always rebuild their context from the current row, never from the opening snapshot.
    private func performCurrent(_ action: MusicAccountSettingsAction, platform: MusicAccountPlatform) {
        perform(action, context: model.accounts.snapshots[platform])
    }

    func confirmLogout(_ platform: MusicAccountPlatform) {
        guard let context = model.accounts.snapshots[platform] else { return }
        let name = MusicAccountSettingsSummary(account: context.status).detail(at: Date()).name
        confirm(title: "退出登录？", message: [platform.title, name].compactMap { $0 }.joined(separator: " · "),
            action: "退出登录") { [weak self] in
                self?.perform(.logout, context: context)
            }
    }
    func confirmDestructiveSync() {
        guard sync.needsDestructiveConfirmation else { return }
        runPageTask { [weak self, host = detail] in
            guard let self else { return }
            let preview = try await sync.loadConfirmationPreview()
            guard isPageActive, detail === host, !Task.isCancelled else { return }
            review(preview) { [weak self] in
                guard let self else { return }
                detail?.beginSyncAction(.confirmDestructive)
                Task { [sync] in await sync.confirmSync(token: preview.planDigest) }
            }
        }
    }

    private func review(_ preview: MusicSyncConfirmationPreview, accepted: @escaping () -> Void) {
        let dialog = MusicSyncOverwriteConfirmationDialog(preview: preview, themeProvider: themeProvider)
        dialog.accepted = accepted
        confirmationDialog = dialog
        if let detail {
            dialog.noticeHost = detail.noticeHost
            detail.present(dialog, animated: true)
        } else {
            presentPageModal(dialog)
        }
    }

    func confirmResetSync(_ platform: MusicAccountPlatform) {
        guard canExecuteSyncReset(for: platform) else { return }
        let message = [platform.title, syncBlockedIssue(for: platform)?.title].compactMap { $0 }.joined(separator: " · ")
        confirm(title: "重置同步状态？", message: message, action: "重置") { [weak self] in
            self?.detail?.beginSyncAction(.reset)
            self?.runPageTask { [weak self] in await self?.sync.resetAccount(platform) }
        }
    }
    private func confirm(title: String, message: String, action: String,
                         accepted: @escaping @MainActor () -> Void) {
        guard isPageActive else { return }
        let host: UIViewController = detail ?? self
        host.presentPageConfirmation(title: title, message: message, confirmTitle: action, cancelTitle: "取消",
            destructive: true, onConfirm: accepted)
    }

    private func recommend(_ platform: MusicAccountPlatform, kind: String, title: String) {
        guard let context = model.accounts.snapshots[platform], context.status.phase == .signedIn else { return }
        closeDetail(animated: true) { [weak self] in
            guard let self, model.accounts.snapshots[platform] == context else { return }
            router?.showPublicBrowse(.accountRecommendation(platform, kind: kind, title: title), title: title)
        }
    }

    private func openLogin(_ row: MusicAccountStatus, context: MusicAccountSnapshot?) {
        guard row.canLogin, model.accounts.snapshots[row.platform] == context else { return }
        presentPageModal(MusicAccountLoginViewController(service: model.services.accountSessions,
            accounts: model.accounts, platform: row.platform, appearance: appearance, themeProvider: themeProvider))
    }

    func perform(_ action: MusicAccountSettingsAction, context: MusicAccountSnapshot?) {
        guard let context, model.accounts.snapshots[context.platform] == context else { return }
        let platform = context.platform
        switch action {
        case .validate: accounts.validate(platform)
        case .refreshSession: accounts.refreshSession(platform)
        case .refreshProfile: accounts.refreshProfile(platform)
        case .logout: accounts.logout(platform)
        case .favorites(let enabled): requestSyncSelection(platform, kind: .favorites, enabled: enabled)
        case .playlists(let enabled): requestSyncSelection(platform, kind: .playlist, enabled: enabled)
        case .shareEnabled(let enabled): accounts.setShareEnabled(platform, enabled: enabled)
        case .downloadPlaylists:
            detail?.beginSyncAction(.downloadPlaylists)
            runPageTask { [weak self] in
                guard let self else { return }
                if await sync.downloadPlatformPlaylists(platform: platform) { detail?.noticeHost?.enqueueNotice(.init(key: "music.account.library.downloaded", text: "已下载\(platform.title)歌单")) }
            }
        case .synchronize:
            if sync.needsDestructiveConfirmation { confirmDestructiveSync() }
            else { runPageTask { [sync] in await sync.synchronize() } }
        }
    }

    private func requestSyncSelection(_ platform: MusicAccountPlatform, kind: MusicLibrarySyncKind, enabled: Bool) {
        guard enabled else {
            sync.select(platform, kind: kind, enabled: false)
            return
        }
        runPageTask { [weak self, weak host = detail] in
            guard let self, let host else { return }
            let hasContent = try await sync.hasLocalContent(for: kind, platform: platform)
            guard isPageActive, detail === host, !Task.isCancelled else { return }
            guard hasContent else {
                sync.select(platform, kind: kind, enabled: true)
                return
            }
            let merge = PageAlertAction(title: "与平台合并") { [sync] in
                sync.select(platform, kind: kind, enabled: true)
            }
            let overwrite = PageAlertAction(title: "以本地覆盖平台", style: .destructive) { [weak self, weak host] in
                guard let self, let host else { return }
                let prepare = { [weak self, weak host] in
                    guard let self, let host, let revision = self.sync.automaticRevision else { return }
                    self.runPageTask { [weak self, weak host] in
                        guard let self, let host else { return }
                        let preview = try await sync.prepareOverwritePreview(platform: platform, kind: kind)
                        guard isPageActive, detail === host, !Task.isCancelled else { return }
                        review(preview) { [sync] in sync.approveOverwrite(preview, ifRevision: revision) }
                    }
                }
                if let alert = host.presentedViewController as? UIAlertController {
                    alert.dismissSelf(completion: prepare)
                } else { prepare() }
            }
            host.presentPageAlert(
                title: "开启\(platform.title)\(kind == .favorites ? "收藏同步" : "歌单同步")",
                message: "本地已有内容，选择同步方式。",
                actions: [merge, overwrite, PageAlertAction(title: "取消", style: .cancel)]
            )
        }
    }

    private func showFailure() {
        guard isPageVisible || detail != nil else { return }
        let message = (accounts.error ?? sync.error).map { "音乐账号同步：" + $0 }
        syncErrorSource("accounts", message: message)
    }

    var destructiveConfirmationSummary: String {
        sync.state.issues.filter { $0.code == "emptyRemote" || $0.code == "bulkRemoteDelete" }
            .map { [$0.platform?.title, $0.title].compactMap { $0 }.joined(separator: " · ") }.joined(separator: "\n")
    }
    func syncBlockedIssue(for platform: MusicAccountPlatform) -> MusicLibrarySyncIssue? {
        sync.state.issues.first { ($0.platform == nil || $0.platform == platform) &&
            ["accountChanged", "accountRebindRequired", "automaticBindingRequired", "unconfirmed"].contains($0.code) }
    }
    func canResetSync(for platform: MusicAccountPlatform) -> Bool {
        sync.state.phase == .blocked && (syncBlockedIssue(for: platform) != nil || sync.state.hasUnresolvedFences)
    }
    func canExecuteSyncReset(for platform: MusicAccountPlatform) -> Bool {
        isPageActive && !sync.busy && canResetSync(for: platform)
    }

    func beginSelection() -> Bool {
        guard isPageActive, !transferBusy else { return false }
        transferBusy = true
        render()
        return true
    }
    func selectionCancelled() {
        importPlan = nil
        transferTask = nil
        transferBusy = false
        transferRow = nil
        render()
    }
    func importFile(_ url: URL) {
        guard transferBusy else { return }
        transferRow = .importing
        render()
        let access = model.accounts.snapshots
        var task: Task<Void, Never>?
        task = Task { [self] in
            do {
                let bytes = try await ImportedFileReader.read(url)
                guard isPageActive, transferTask == task, model.accounts.snapshots == access else { return }
                let plan = try await model.services.accountTransfers.prepareAccountImport(bytes)
                guard isPageActive, transferTask == task, model.accounts.snapshots == access else { return }
                importPlan = plan
                if plan.conflicts.isEmpty { commitImport(.overwrite) }
                else { confirmImport(plan) }
            } catch { transferFailed(error) }
        }
        transferTask = task
    }
    func commitImport(_ policy: MusicAccountConflictResolution) {
        guard isPageActive, let plan = importPlan, !committingImport else { return }
        committingImport = true
        transferTask = Task { [self] in
            defer { committingImport = false }
            do {
                let receipt = try await model.services.accountTransfers.executeAccountImport(plan, resolution: policy)
                var summary = MusicAccountImportSummary()
                summary.imported = receipt.imported
                summary.skipped = receipt.skipped
                summary.failed = receipt.failed
                selectionCancelled()
                accounts.reload()
                let warnings = receipt.publishWarnings.map(\.title).joined(separator: "、")
                showTransferResult(summary.message + (warnings.isEmpty ? "" : "\n会话发布失败：" + warnings))
            } catch { transferFailed(error) }
        }
    }
    func exportFile() {
        guard beginSelection() else { return }
        transferRow = .exporting
        render()
        let access = model.accounts.snapshots
        var task: Task<Void, Never>?
        task = Task { [self] in
            do {
                let payload = try await model.services.accountTransfers.exportAccountDocument()
                guard isPageActive, transferTask == task, model.accounts.snapshots == access else { return }
                transferRow = .exporting
                render()
                presentExportDocumentPicker(fileName: "meowfilm-music-accounts.json", data: payload, tempRootURL: tempRoot,
                    onComplete: { [weak self] in self?.selectionCancelled(); self?.enqueueNotice(title: "已导出平台账号") },
                    onCancel: { [weak self] in self?.selectionCancelled() })
            } catch { transferFailed(error) }
        }
        transferTask = task
    }
    private func transferFailed(_ error: Error) {
        selectionCancelled()
        enqueueError(error.localizedDescription)
    }
}

@MainActor
final class MusicAccountConflictDialog: ManagementDialog {
    let plan: MusicAccountImportPlan
    var resolve: ((MusicAccountConflictResolution) -> Void)?
    init(plan: MusicAccountImportPlan, themeProvider: any PageThemeProviding) {
        self.plan = plan
        super.init(title: "已有平台账号", action: "覆盖", themeProvider: themeProvider)
        let preview = ManagementImportView(items: plan.conflicts.map {
            .init(title: $0.title, detail: "", status: "已存在")
        })
        addBodyView(preview)
        registerThemeable(preview)
        accepted = { [weak self] in self?.resolve?(.overwrite) }
    }
    override func debugDialogActions() -> [DebugDialogActionDescriptor] {
        super.debugDialogActions() + [.init(index: 2, label: "跳过", kind: "default", enabled: true)]
    }
    override func performDebugDialogAction(_ action: DebugDialogActionDescriptor) throws {
        if action.index == 2 { skip() }
        else { try super.performDebugDialogAction(action) }
    }
    private func skip() {
        let resolve = resolve
        cancelled = nil
        dismissSelf(animated: true) { resolve?(.skip) }
    }
    override func viewDidLoad() {
        super.viewDidLoad()
        let skip = UIButton(type: .system)
        skip.setTitle("跳过", for: .normal)
        skip.titleLabel?.font = .systemFont(ofSize: 14, weight: .regular)
        skip.addAction(UIAction { [weak self] _ in
            self?.skip()
        }, for: .touchUpInside)
        footerStack.insertArrangedSubview(skip, at: 0)
    }
}
#endif
