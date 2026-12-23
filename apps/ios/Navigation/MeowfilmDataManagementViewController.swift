#if os(iOS)
import UIKit
import Combine
import UniformTypeIdentifiers
import MeowDebug
import MeowStorage
import MeowUI

@MainActor
final class MeowfilmDataManagementViewController: SettingsListViewController, UIDocumentPickerDelegate {
    private enum ActivePicker {
        case importing
        case exporting(URL)
    }
    private enum TransferActivity {
        case importing
        case exporting
    }

    private let transferProvider: @MainActor () -> MeowfilmSettingsTransfer?
    private let tempDirectory: AppTempDirectory?
    private let resetUserData: (@MainActor () async throws -> Void)?
    private var filePicker: UIDocumentPickerViewController?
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

    @discardableResult
    private func reconcileDismissedPicker() -> Bool {
        guard let picker = filePicker, canPresentPageAlert, picker.presentingViewController == nil else { return false }
        filePicker = nil
        clearActivePicker()
        renderSections()
        return true
    }

    override func pageDidBecomeVisible() {
        super.pageDidBecomeVisible()
        ensureObservingTransfer()
        if !reconcileDismissedPicker() { renderSections() }
    }

    override func pageDidFinishAppearing() {
        super.pageDidFinishAppearing()
        reconcileDismissedPicker()
    }

    override func pageDidBecomeInactive() {
        clearActivePicker()
        activity = nil
        if let picker = filePicker {
            filePicker = nil
            dismissPageModal(picker, animated: false)
        }
        super.pageDidBecomeInactive()
    }

    private func renderSections() {
        guard isViewLoaded else { return }
        let canTransfer = transfer != nil && !isTransferBusy && !requestingReset
        let transferRows: [SettingsListRow] = [
            SettingsListRow(
                id: "import",
                title: "导入全部数据",
                accessory: isImporting ? .loading(accessibilityLabel: "导入全部数据") : .none,
                enabled: canTransfer,
                action: { [weak self] in self?.openImportPicker() }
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
        guard transfer != nil else {
            enqueueError("数据服务暂不可用")
            return
        }
        guard canPresentPageAlert, !isTransferBusy, !requestingReset else { return }
        activePicker = .importing
        renderSections()

        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.json], asCopy: true)
        picker.allowsMultipleSelection = false
        picker.delegate = self
        filePicker = picker
        if !presentPageModal(picker) {
            filePicker = nil
            activePicker = nil
            renderSections()
        }
    }

    func startExport() {
        guard let transfer else {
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
            guard let self, self.isPageActive else { return }
            self.clearActivePicker()
            guard let root = self.tempDirectory?.rootURL else { throw MeowfilmSettingsTransferError.unavailable }
            let exportDirectoryURL = root.appendingPathComponent("settings-export-\(UUID().uuidString)", isDirectory: true)
            let fileURL = exportDirectoryURL.appendingPathComponent("meowfilm-settings.json", isDirectory: false)
            do {
                try FileManager.default.createDirectory(at: exportDirectoryURL, withIntermediateDirectories: true)
                try bytes.write(to: fileURL, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: Int16(0o644))], ofItemAtPath: fileURL.path)
            } catch {
                try? FileManager.default.removeItem(at: exportDirectoryURL)
                throw error
            }
            self.activePicker = .exporting(exportDirectoryURL)
            self.presentExportPicker(fileURL)
        }
        renderSections()
    }

    private func presentExportPicker(_ url: URL) {
        guard isPageActive, canPresentPageAlert else {
            clearActivePicker()
            return
        }
        renderSections()
        let picker = UIDocumentPickerViewController(forExporting: [url], asCopy: true)
        picker.delegate = self
        filePicker = picker
        if !presentPageModal(picker) {
            filePicker = nil
            clearActivePicker()
            renderSections()
        }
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

    private func removeExportDirectory(_ url: URL) {
        do { try FileManager.default.removeItem(at: url) }
        catch { DebugRuntime.logError(.storage, sub: "settings.export", event: "cleanup.failed", error: error) }
    }

    private func clearActivePicker() {
        if case .exporting(let directory) = activePicker {
            removeExportDirectory(directory)
        }
        activePicker = nil
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard controller === filePicker, let mode = activePicker else { return }
        filePicker = nil
        switch mode {
        case .exporting:
            dismissPageModal(controller) { [weak self] in
                guard let self else { return }
                self.clearActivePicker()
                self.renderSections()
                self.enqueueNotice(title: "数据管理", message: "已导出全部设置数据")
            }
        case .importing:
            dismissPageModal(controller) { [weak self] in
                guard let self else { return }
                guard self.isPageActive, let file = urls.first else {
                    self.clearActivePicker()
                    self.renderSections()
                    return
                }
                self.importSelectedFile(file)
            }
        }
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        dismissPageModal(controller) { [weak self] in
            guard let self else { return }
            self.filePicker = nil
            self.clearActivePicker()
            self.renderSections()
        }
    }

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
                "transferAvailable": .bool(transfer != nil),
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
            case ("export", _), (nil, 1):
                startExport()
                return .object(["started": .string("export_settings")])
            case ("clear_user_data", _), (nil, 2):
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
