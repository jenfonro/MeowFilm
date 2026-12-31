#if os(iOS)
import UIKit
import MeowDebug
import MeowRuntime
import MeowStorage
import MeowUI

@MainActor
final class MeowfilmSyncUsersViewController: SettingsListViewController {
    private let sync: SyncCoordinator
    private let tempRoot: URL?
    private var users: [SyncUserDTO] = []
    private var loading = false
    private var hasLoadedInitial = false
    /// Ephemeral in-memory passwords for users created during this session (never persisted).
    private var recentCreatedPasswords: [String: String] = [:]

    init(sync: SyncCoordinator, tempRoot: URL?, themeProvider: any PageThemeProviding) {
        self.sync = sync
        self.tempRoot = tempRoot
        super.init(themeProvider: themeProvider)
        pageTitle = "用户管理"
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        table.accessibilityIdentifier = "settings.sync.users"
        let addButton = PageHeaderTextButton(title: "新建") { [weak self] in
            self?.openCreateUser()
        }
        addButton.accessibilityIdentifier = "sync.users.add"
        pageHeader.setTrailing([addButton])
        render()
    }

    override func pageDidBecomeActive() {
        super.pageDidBecomeActive()
        guard !hasLoadedInitial else { return }
        hasLoadedInitial = true
        reloadUsers()
    }

    func reloadUsers() {
        guard isPageActive, !loading else { return }
        loading = true
        render()
        runPageTask(key: "sync.users.load", onFinally: { [weak self] in
            self?.loading = false
            self?.render()
        }) { [weak self] in
            guard let self else { return }
            self.users = try await self.sync.listUsers()
            self.render()
        }
    }

    private func render() {
        guard isViewLoaded else { return }
        let rows: [SettingsListRow]
        if loading && users.isEmpty {
            rows = [SettingsListRow(id: "loading", title: "加载用户中", accessory: .loading(accessibilityLabel: "加载用户中"), enabled: false)]
        } else if users.isEmpty {
            rows = [SettingsListRow(id: "empty", title: "暂无用户", enabled: false)]
        } else {
            rows = users.map { user in
                let roleTitle = user.role == "admin" ? "管理员" : "普通用户"
                return SettingsListRow(
                    id: "sync.user.\(user.username)",
                    title: user.username,
                    detail: roleTitle,
                    accessory: .disclosure,
                    action: { [weak self] in self?.presentUserActions(user) }
                )
            }
        }
        applySections([SettingsListSection(id: "users", rows: rows)])
    }

    private func presentUserActions(_ user: SyncUserDTO) {
        var actions: [PageAlertAction] = [
            PageAlertAction(title: "复制连接信息") { [weak self] in self?.openConnectPackage(for: user) },
            PageAlertAction(title: "编辑密码与角色") { [weak self] in self?.openEditUser(user) },
        ]
        if user.username != sync.profile?.effectiveUsername {
            actions.append(PageAlertAction(title: "删除用户", style: .destructive) { [weak self] in
                self?.confirmDeleteUser(user)
            })
        }
        presentPageActionSheet(title: user.username, actions: actions)
    }

    private func openCreateUser() {
        let allowsRole = sync.profile?.providerKind != .openlist
        let dialog = MeowfilmSyncUserEditorDialog(
            editingUser: nil,
            allowsRoleSelection: allowsRole,
            sync: sync,
            themeProvider: themeProvider
        ) { [weak self] username, createdPassword in
            guard let self else { return }
            if let createdPassword { self.recentCreatedPasswords[username] = createdPassword }
            self.enqueueNotice(title: "用户管理", message: "已创建用户 \(username)")
            self.reloadUsers()
        }
        dialog.noticeHost = noticeHost
        _ = presentPageModal(dialog)
    }

    private func openEditUser(_ user: SyncUserDTO) {
        let allowsRole = sync.profile?.providerKind != .openlist
        let dialog = MeowfilmSyncUserEditorDialog(
            editingUser: user,
            allowsRoleSelection: allowsRole,
            sync: sync,
            themeProvider: themeProvider
        ) { [weak self] username, updatedPassword in
            guard let self else { return }
            if let updatedPassword { self.recentCreatedPasswords[username] = updatedPassword }
            self.enqueueNotice(title: "用户管理", message: "已更新用户 \(username)")
            self.reloadUsers()
        }
        dialog.noticeHost = noticeHost
        _ = presentPageModal(dialog)
    }

    private func openConnectPackage(for user: SyncUserDTO) {
        let prefillPassword = recentCreatedPasswords[user.username] ?? ""
        let dialog = MeowfilmSyncConnectPackageDialog(
            username: user.username,
            initialPassword: prefillPassword,
            sync: sync,
            tempRoot: tempRoot,
            themeProvider: themeProvider
        ) { [weak self] fileName, data in
            guard let self, let root = self.tempRoot else { return }
            _ = self.presentExportDocumentPicker(
                fileName: fileName,
                data: data,
                tempRootURL: root,
                onComplete: { [weak self] in
                    self?.enqueueNotice(title: "用户管理", message: "已导出连接配置文件")
                },
                onCancel: {}
            )
        }
        dialog.noticeHost = noticeHost
        _ = presentPageModal(dialog)
    }

    private func confirmDeleteUser(_ user: SyncUserDTO) {
        presentPageConfirmation(
            title: "删除用户 \(user.username)？",
            message: "将移除该用户的服务器同步数据与共享凭据。",
            confirmTitle: "删除",
            cancelTitle: "取消",
            destructive: true,
            onConfirm: { [weak self] in
                guard let self else { return }
                self.runPageTask(key: "sync.users.delete") { [weak self] in
                    guard let self else { return }
                    try await self.sync.deleteUser(username: user.username)
                    self.recentCreatedPasswords.removeValue(forKey: user.username)
                    self.enqueueNotice(title: "用户管理", message: "已删除用户 \(user.username)")
                    self.reloadUsers()
                }
            }
        )
    }
}

extension MeowfilmSyncUsersViewController: DebugSettingsListConfigurable {
    var debugSettingsSpec: DebugSettingsPageSpec {
        .init(
            target: "settings.general",
            moduleId: "settings",
            route: "settings.general.sync.users",
            fallbackTitle: pageTitle ?? "用户管理",
            domain: "general",
            section: "sync.users"
        )
    }

    var debugIsBusy: Bool { loading }

    func debugSettingsPayload(maxItems: Int) -> [String: DebugJSONValue] {
        [
            "domain": .string("general"),
            "section": .string("sync.users"),
            "count": .int(users.count),
            "users": .array(users.prefix(maxItems).map { u in
                .object(["username": .string(u.username), "role": .string(u.role)])
            }),
        ]
    }

    func debugHandleExtraAction(_ request: DebugActionRequest) async throws -> DebugJSONValue? {
        if request.action == "setting.action" {
            let cmd = request.params["command"]?.stringValue ?? ""
            if cmd == "refresh" {
                reloadUsers()
                return .object(["refreshed": .bool(true)])
            }
            if cmd == "open_create" {
                openCreateUser()
                return .object(["opened": .string("dialog.user_create")])
            }
            if cmd == "open_copy_package", let username = request.params["username"]?.stringValue,
               let user = users.first(where: { $0.username == username }) {
                openConnectPackage(for: user)
                return .object(["opened": .string("dialog.package_export"), "username": .string(username)])
            }
        }
        return nil
    }
}
#endif
