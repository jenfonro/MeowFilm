#if os(iOS)
import UIKit
import Combine
import UniformTypeIdentifiers
import MeowDebug
import MeowStorage
import MeowUI

@MainActor
final class MeowfilmDataManagementViewController: SettingsListViewController {
    private enum ActivePicker { case importing, exporting }
    private enum TransferActivity {
        case importing
        case exporting
    }

    private let transferProvider: @MainActor () -> MeowfilmSettingsTransfer?
    private let tempDirectory: AppTempDirectory?
    private let resetUserData: (@MainActor () async throws -> Void)?
    private var activePicker: ActivePicker?
    private var activity: TransferActivity?
    private var requestingReset = false
    private var observedTransfer: ObjectIdentifier?

    init(
        themeProvider: any PageThemeProviding,
        transferProvider: @escaping @MainActor () -> MeowfilmSettingsTransfer?,
        tempDirectory: AppTempDirectory?,
        resetUserData: (@MainActor () async throws -> Void)? = nil
    ) {
        self.transferProvider = transferProvider
        self.tempDirectory = tempDirectory
        self.resetUserData = resetUserData
        super.init(themeProvider: themeProvider)
        pageTitle = "数据管理"
    }

    private var transfer: MeowfilmSettingsTransfer? { transferProvider() }
    private var isTransferBusy: Bool { activePicker != nil || activity != nil || (transfer?.isBusy ?? false) }
    private var isImporting: Bool {
        if case .importing = activePicker { return true }
        return activity == .importing
    }
    private var isExporting: Bool {
        if case .exporting = activePicker { return true }
        return activity == .exporting
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        table.accessibilityIdentifier = "settings.data.list"
        ensureObservingTransfer()
        renderSections()
    }

    private func ensureObservingTransfer() {
        guard let transfer, observedTransfer != ObjectIdentifier(transfer) else { return }
        observedTransfer = ObjectIdentifier(transfer)
        observe(transfer.$isBusy.removeDuplicates().dropFirst().map { _ in () }.eraseToAnyPublisher(), whenVisible: true) { [weak self] in self?.renderSections() }
    }

    override func pageDidBecomeVisible() {
        super.pageDidBecomeVisible()
        ensureObservingTransfer()
        renderSections()
    }

    private func renderSections() {
        guard isViewLoaded else { return }
        let canTransfer = transfer != nil && transfer?.assembly?.dataStorageError == nil && !isTransferBusy && !requestingReset
        let transferRows: [SettingsListRow] = [
            SettingsListRow(
                id: "import",
                title: "导入全部数据",
                accessory: isImporting ? .loading(accessibilityLabel: "导入全部数据") : .none,
                enabled: canTransfer,
                action: { [weak self] in self?.openImportPicker() }
            ),
            SettingsListRow(
                id: "import_url",
                title: "网络导入全部数据",
                accessory: isImporting ? .loading(accessibilityLabel: "网络导入全部数据") : .none,
                enabled: canTransfer,
                action: { [weak self] in self?.openNetworkImport() }
            ),
            SettingsListRow(
                id: "export",
                title: "导出全部数据",
                accessory: isExporting ? .loading(accessibilityLabel: "导出全部数据") : .none,
                enabled: canTransfer,
                action: { [weak self] in self?.startExport() }
            ),
        ]

        var sections: [SettingsListSection] = [
            SettingsListSection(id: "transfer", rows: transferRows),
        ]

        if resetUserData != nil {
            sections.append(SettingsListSection(id: "danger", rows: [
                SettingsListRow(
                    id: "clear_user_data",
                    title: "清除本机数据",
                    accessory: requestingReset ? .loading(accessibilityLabel: "清除本机数据") : .none,
                    destructive: true,
                    enabled: !requestingReset && !isTransferBusy,
                    action: { [weak self] in _ = self?.confirmUserDataReset() }
                ),
            ]))
        }
        applySections(sections)
    }

    func openImportPicker() {
        guard let transfer, transfer.assembly?.dataStorageError == nil else {
            enqueueError("数据服务暂不可用")
            return
        }
        guard canPresentPageAlert, !isTransferBusy, !requestingReset else { return }
        activePicker = .importing
        renderSections()
        let presented = presentImportDocumentPicker(contentTypes: [.json], allowsMultiple: false, onPick: { [weak self] urls in
            guard let self else { return }
            self.clearActivePicker()
            guard self.isPageActive, let file = urls.first else { self.renderSections(); return }
            self.importSelectedFile(file)
        }, onCancel: { [weak self] in
            self?.clearActivePicker()
            self?.renderSections()
        })
        if !presented { clearActivePicker(); renderSections() }
    }

    private func openNetworkImport() {
        guard let transfer, transfer.assembly?.dataStorageError == nil else { enqueueError("数据服务暂不可用"); return }
        guard canPresentPageAlert, !isTransferBusy, !requestingReset else { return }
        let dialog = ManagementDialog.makeAddressImport(themeProvider: themeProvider) { [weak self] address in
            guard let self else { return false }
            self.activity = .importing
            self.renderSections()
            do {
                try await transfer.runManagedURLImport(address).value
                self.activity = nil
                self.renderSections()
                self.enqueueNotice(title: "数据管理", message: "已导入全部设置数据")
                return true
            } catch {
                self.activity = nil
                self.renderSections()
                throw error
            }
        }
        dialog.accepted = { [weak self] in self?.renderSections() }
        _ = presentPageModal(dialog)
    }

    func startExport() {
        guard let transfer, transfer.assembly?.dataStorageError == nil else {
            enqueueError("数据服务暂不可用")
            return
        }
        guard isPageActive, !isTransferBusy, !requestingReset else { return }
        activity = .exporting
        renderSections()
        runPageTask(key: "data.export", onFinally: { [weak self] in
            self?.activity = nil
            self?.renderSections()
        }) { [weak self] in
            let bytes = try await transfer.exportData()
            guard let self, self.isPageActive, let root = self.tempDirectory?.rootURL else { return }
            self.clearActivePicker()
            self.activity = .exporting
            self.activePicker = .exporting
            self.renderSections()
            guard self.presentExportDocumentPicker(fileName: "meowfilm-settings.json", data: bytes, tempRootURL: root,
                onComplete: { [weak self] in self?.clearActivePicker(); self?.activity = nil; self?.renderSections(); self?.enqueueNotice(title: "数据管理", message: "已导出全部数据") },
                onCancel: { [weak self] in self?.clearActivePicker(); self?.activity = nil; self?.renderSections() }) else {
                self.clearActivePicker()
                self.activity = nil
                throw MeowfilmSettingsTransferError.unavailable
            }
        }
        renderSections()
    }

    private func importSelectedFile(_ url: URL) {
        guard let transfer else {
            activePicker = nil
            renderSections()
            enqueueError("数据服务暂不可用")
            return
        }
        activePicker = nil
        activity = .importing
        renderSections()
        let host = noticeHost
        Task { @MainActor [weak self, host] in
            defer {
                self?.activity = nil
                self?.renderSections()
            }
            do {
                try await transfer.runManagedImport(url).value
                if let self, self.isPageActive { self.enqueueNotice(title: "数据管理", message: "已导入全部设置数据") }
                else { host?.enqueueNotice(PageNoticeItem(key: "settings.import.done", text: "已导入全部设置数据")) }
            } catch {
                if let self, self.isPageActive { self.enqueueError(error.localizedDescription) }
                else { host?.enqueueNotice(PageNoticeItem(key: "settings.import.error", text: error.localizedDescription, persistent: true)) }
            }
        }
        renderSections()
    }

    private func clearActivePicker() { activePicker = nil }

    @discardableResult
    func confirmUserDataReset() -> Bool {
        guard resetUserData != nil, !requestingReset, !isTransferBusy, canPresentPageAlert else { return false }
        return presentPageConfirmation(
            title: "清除本机数据？",
            message: "将清除本地书架、歌单、观看记录、缓存与设置，并返回首页。",
            confirmTitle: "清除",
            cancelTitle: "取消",
            destructive: true,
            onConfirm: { [weak self] in self?.requestUserDataReset() }
        ) != nil
    }

    func requestUserDataReset() {
        runPageTask(key: "data.reset") { [weak self] in
            try await self?.performUserDataReset()
        }
    }

    private func performUserDataReset() async throws {
        guard let resetUserData else { throw MeowfilmUserDataReset.Failure.request }
        guard !requestingReset else { throw MeowfilmSettingsTransferError.busy }
        requestingReset = true
        renderSections()
        do { try await resetUserData() }
        catch {
            requestingReset = false
            renderSections()
            throw error
        }
    }
}

extension MeowfilmDataManagementViewController: DebugSettingsListConfigurable {
    var debugSettingsSpec: DebugSettingsPageSpec { .init(target: "settings.general", moduleId: "settings", route: "settings.general.data", fallbackTitle: pageTitle ?? "数据管理", domain: "general", section: "data") }
    var debugIsBusy: Bool { isTransferBusy || requestingReset }
    func debugSettingsPayload(maxItems: Int) -> [String: DebugJSONValue] {
        [
                "domain": .string("general"),
                "section": .string("data"),
                "transferAvailable": .bool(transfer != nil && transfer?.assembly?.dataStorageError == nil),
                "transferBusy": .bool(isTransferBusy),
                "requestingReset": .bool(requestingReset),
                "resetAvailable": .bool(resetUserData != nil),
            ]
    }
    func debugHandleExtraAction(_ request: DebugActionRequest) async throws -> DebugJSONValue? {
        switch request.action {
        case "list.item.invoke":
            let id = request.params["id"]?.stringValue
            let idx = request.params["index"]?.intValue
            switch (id, idx) {
            case ("import", _), (nil, 0):
                openImportPicker()
                return .object(["opened": .string("picker.import_settings")])
            case ("import_url", _), (nil, 1):
                openNetworkImport()
                return .object(["opened": .string("dialog.import_url")])
            case ("export", _), (nil, 2):
                startExport()
                return .object(["started": .string("export_settings")])
            case ("clear_user_data", _), (nil, 3):
                guard confirmUserDataReset() else {
                    throw DebugAPIError.invalidState(
                        "Unable to present reset confirmation alert (canPresentPageAlert=\(canPresentPageAlert), isPageVisible=\(isPageVisible), hasWindow=\(view.window != nil), presented=\(presentedViewController != nil))"
                    )
                }
                return .object(["opened": .string("dialog.reset_confirm")])
            default:
                throw DebugAPIError.invalidArgument("Unknown data management item")
            }

        case "setting.action":
            let cmd = request.params["command"]?.stringValue ?? ""
            switch cmd {
            case "export_settings":
                guard let transfer else { throw DebugAPIError.invalidState("Settings transfer unavailable") }
                guard let path = request.params["path"]?.stringValue ??
                    tempDirectory?.rootURL.appendingPathComponent("meowfilm-settings.json").path else {
                    throw MeowfilmSettingsTransferError.unavailable
                }
                let saved = try await transfer.exportToFile(path: path)
                renderSections()
                return .object(["executed": .bool(true), "command": .string(cmd), "path": .string(saved.path)])
            case "import_settings":
                guard let transfer else { throw DebugAPIError.invalidState("Settings transfer unavailable") }
                guard let path = request.params["path"]?.stringValue, !path.isEmpty else {
                    throw DebugAPIError.invalidArgument("import_settings requires 'path'")
                }
                try await transfer.importFromFile(path: path)
                renderSections()
                return .object(["executed": .bool(true), "command": .string(cmd)])
            case "reset_user_data":
                guard request.params["confirm"]?.stringValue == "RESET_ALL_USER_DATA" else {
                    throw DebugAPIError.invalidState("reset_user_data requires confirm == 'RESET_ALL_USER_DATA'")
                }
                try await performUserDataReset()
                return .object(["requested": .bool(true)])
            default:
                throw DebugAPIError.invalidArgument("Unsupported setting.action command: \(cmd)")
            }

        default:
            throw DebugAPIError.invalidArgument("Unsupported action '\(request.action)' on MeowfilmDataManagementViewController")
        }
    }
}
#endif
