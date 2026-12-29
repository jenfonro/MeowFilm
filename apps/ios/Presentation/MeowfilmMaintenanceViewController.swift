#if os(iOS)
import UIKit
import Darwin
import MeowDebug
import MeowStorage
import MeowUI

@MainActor
final class MeowfilmMaintenanceViewController: SettingsListViewController, DebugPageInspectable, DebugPageActionable {
    private enum Stage: String {
        case idle, previewing, applying, resetting, error
        case previewReady = "preview_ready"

        var busy: Bool { self == .previewing || self == .applying || self == .resetting }
    }

    private enum Action: String, CaseIterable {
        case preview = "maintenance.repair.preview"
        case confirm = "maintenance.repair.confirm"
        case cancel = "maintenance.repair.cancel"
        case retry = "maintenance.retry"
        case reset = "maintenance.reset_all"
        case quit = "app.quit"

        var title: String {
            switch self {
            case .preview: return "主动修复数据"
            case .confirm: return "确认启用"
            case .cancel: return "取消修复"
            case .retry: return "重试启动"
            case .reset: return "清空全部数据"
            case .quit: return "退出应用"
            }
        }
    }

    static let debugActions = Action.allCases.map(\.rawValue) + ["dialog.action"]
    let diagnosis: StorageStartupDiagnosis
    private let launch: MeowfilmLaunchController
    private let service = SQLiteStorageRepairService()
    private var operation: Task<Void, Error>?
    private var preview: SQLiteStorageRepairPreview?
    private var stage: Stage = .idle
    private var lastError: String?

    init(diagnosis: StorageStartupDiagnosis, launch: MeowfilmLaunchController) {
        self.diagnosis = diagnosis
        self.launch = launch
        super.init(themeProvider: LaunchTheme())
        pageTitle = "数据库维护"
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        table.accessibilityIdentifier = "app.maintenance"
        render()
    }

    private var faults: [SettingsListRow] {
        func row(_ id: String, _ title: String, _ code: String?, _ detail: String?) -> SettingsListRow {
            SettingsListRow(id: id, title: title + "：" + (code ?? "正常"), detail: detail, detailDestructive: code != nil)
        }
        return [
            row("data", "永久库", diagnosis.dataErrorCode, diagnosis.dataErrorDetail),
            row("cache", "缓存库", diagnosis.cacheErrorCode, diagnosis.cacheErrorDetail)
        ]
    }

    private var availableActions: [Action] {
        if preview != nil {
            return stage == .previewReady ? [.confirm, .cancel, .quit] : [.cancel, .quit]
        }
        return [.preview, .reset, .retry, .quit]
    }

    private func render() {
        var sections = [SettingsListSection(id: "faults", rows: faults)]
        if let preview {
            let dataTitle: String
            switch preview.dataAction {
            case "keep_healthy": dataTitle = "保留原库"
            case "restore_schema_known": dataTitle = "恢复可识别数据"
            case "fresh_empty": dataTitle = "新建空库"
            default: dataTitle = preview.dataAction
            }
            sections.append(SettingsListSection(id: "preview", title: "修复预览", rows: [
                SettingsListRow(id: "dataAction", title: "永久库：" + dataTitle, detail: preview.archiveHint),
                SettingsListRow(id: "cacheAction", title: "缓存库：全部丢弃重建")
            ]))
            func summary(_ id: String, _ title: String, _ entries: [SQLiteStorageRepairEntry]) -> SettingsListSection {
                let rows = entries.enumerated().map { index, entry in
                    SettingsListRow(id: "\(id).\(index)", title: "\(entry.domain) · \(entry.table)",
                                    detail: "\(entry.reason) · \(entry.rows) 行")
                }
                return SettingsListSection(id: id, title: "\(title)（\(entries.count) 项）",
                    rows: rows.isEmpty ? [SettingsListRow(id: id + ".empty", title: "无")] : rows)
            }
            sections.append(summary("restored", "恢复", preview.restored))
            sections.append(summary("skipped", "跳过", preview.skipped))
            sections.append(summary("undetermined", "无法判定", preview.undetermined))
        }
        let rows = availableActions.map { action in
            SettingsListRow(id: action.rawValue, title: action.title,
                destructive: action == .reset, enabled: !stage.busy,
                action: { [weak self, id = preview?.repairID] in self?.select(action, repairID: id) })
        }
        sections.append(SettingsListSection(id: "actions", title: busyTitle, rows: rows))
        applySections(sections)
    }

    private var busyTitle: String? {
        switch stage {
        case .previewing: return "正在生成预览"
        case .applying: return "正在处理修复"
        case .resetting: return "正在清空数据"
        default: return nil
        }
    }

    private func select(_ action: Action, repairID: UUID?) {
        if action == .reset {
            presentPageConfirmation(title: "清空全部数据？", message: "将永久删除本机数据、缓存与设置。",
                confirmTitle: "清空", destructive: true, onConfirm: { [weak self] in
                    self?.run(.reset, repairID: nil)
                })
        } else {
            run(action, repairID: repairID)
        }
    }

    private func run(_ action: Action, repairID: UUID?) {
        Task {
            do { try await perform(action, repairID: repairID) }
            catch let error as DebugAPIError { showError(error.message) }
            catch { showError(lastError ?? error.localizedDescription) }
        }
    }

    private func showError(_ message: String) {
        guard viewIfLoaded?.window != nil, launch.phase.isIsolated else { return }
        presentPageAlert(title: "维护失败", message: message, actions: [PageAlertAction(title: "确定", style: .default)])
    }

    private func perform(_ action: Action, repairID: UUID?) async throws {
        guard launch.phase == .isolated(diagnosis), operation == nil, !stage.busy,
              availableActions.contains(action) else {
            throw DebugAPIError.invalidState("Maintenance operation unavailable")
        }
        if action == .confirm {
            guard stage == .previewReady, let repairID, preview?.repairID == repairID else {
                throw DebugAPIError.invalidState("Repair preview is not ready or repairId does not match")
            }
        }
        lastError = nil
        switch action {
        case .preview: stage = .previewing
        case .reset: stage = .resetting
        case .retry: break
        case .confirm, .cancel, .quit: stage = .applying
        }
        render()
        let task = Task {
            defer { self.operation = nil }
            do {
                switch action {
                case .preview:
                    preview = try await Task.detached(priority: .userInitiated) { [service, diagnosis] in
                        try service.preparePreview(dataRoot: diagnosis.dataRoot, diagnosis: diagnosis)
                    }.value
                    stage = .previewReady
                case .confirm:
                    guard let preview else { throw DebugAPIError.invalidState("Missing repair preview") }
                    _ = try await Task.detached(priority: .userInitiated) { [service, diagnosis] in
                        try await service.commitPreparedRepair(dataRoot: diagnosis.dataRoot, diagnosis: diagnosis, preview: preview)
                    }.value
                    self.preview = nil
                    launch.start()
                case .cancel:
                    try await discardPreview()
                    stage = .idle
                case .retry:
                    launch.start()
                case .reset:
                    try await launch.requestReset()
                case .quit:
                    try await discardPreview()
                    (UIApplication.shared.delegate as? MeowfilmAppDelegate)?.debugHost?.shutdown()
                    Darwin.exit(0)
                }
                if launch.phase.isIsolated { render() }
            } catch {
                stage = .error
                lastError = (error as? SQLiteStorageError)?.code ?? error.localizedDescription
                if action == .confirm {
                    do { try await discardPreview() }
                    catch { lastError = [lastError, error.localizedDescription].compactMap { $0 }.joined(separator: " · ") }
                }
                render()
                throw error
            }
        }
        operation = task
        try await task.value
    }

    private func discardPreview() async throws {
        guard let preview else { return }
        try await Task.detached { [service, diagnosis] in
            try service.cancelPreview(dataRoot: diagnosis.dataRoot, repairID: preview.repairID)
        }.value
        self.preview = nil
    }

    func cancelActivePreviewIfNeeded() async throws {
        _ = await operation?.result
        if preview != nil { try await perform(.cancel, repairID: nil) }
    }

    var debugPageStatus: DebugPageStatus {
        let errors = faults.map(\.title) + [lastError].compactMap { $0 }
        return DebugPageStatus(target: "app.maintenance", moduleId: "maintenance", route: "maintenance",
            title: "数据库维护", isBusy: stage.busy, statusText: busyTitle,
            isError: true, errorText: errors.joined(separator: " · "))
    }

    private func previewJSON(_ preview: SQLiteStorageRepairPreview) -> DebugJSONValue {
        func entries(_ values: [SQLiteStorageRepairEntry]) -> DebugJSONValue {
            .array(values.map { entry in
                .object(["domain": .string(entry.domain), "table": .string(entry.table),
                         "reason": .string(entry.reason), "rows": .int(entry.rows)])
            })
        }
        return .object([
            "repairId": .string(preview.repairID.uuidString), "dataAction": .string(preview.dataAction),
            "cacheAction": .string(preview.cacheAction), "archiveHint": .optional(preview.archiveHint),
            "restored": entries(preview.restored), "skipped": entries(preview.skipped),
            "undetermined": entries(preview.undetermined)
        ])
    }

    func debugContent(maxItems: Int, includeRaw: Bool) -> DebugContentSnapshot {
        let sections = currentSections.enumerated().map { index, section in
            let items = section.rows.prefix(maxItems).enumerated().map { offset, row in
                DebugContentItem(index: offset, id: row.id, kind: row.action == nil ? "detail" : "action",
                    title: row.title, subtitle: row.detail, actions: row.action != nil && row.enabled ? [row.id] : [])
            }
            return DebugContentSection(index: index, id: section.id, title: section.title ?? "",
                kind: "list", layout: "list", hasMore: items.count < section.rows.count,
                itemCount: section.rows.count, items: items)
        }
        return DebugContentSnapshot(target: "app.maintenance", kind: "detail", loading: stage.busy,
            error: debugPageStatus.errorText, sections: sections, detail: .object([
                "mode": .string("isolated"), "stage": .string(stage.rawValue),
                "dataError": .optional(diagnosis.dataErrorCode), "cacheError": .optional(diagnosis.cacheErrorCode),
                "dataDetail": .optional(diagnosis.dataErrorDetail), "cacheDetail": .optional(diagnosis.cacheErrorDetail),
                "lastError": .optional(lastError), "preview": preview.map(previewJSON) ?? .null
            ]))
    }

    func debugPerformAction(_ request: DebugActionRequest) async throws -> DebugJSONValue {
        guard let action = Action(rawValue: request.action), action != .quit, presentedViewController == nil else {
            throw DebugAPIError.invalidState("Maintenance action unavailable")
        }
        if action == .reset {
            guard request.params["confirm"]?.stringValue == "RESET_ALL_USER_DATA" else {
                throw DebugAPIError.invalidState("maintenance.reset_all requires confirm == RESET_ALL_USER_DATA")
            }
        }
        let id = request.params["repairId"]?.stringValue.flatMap { UUID(uuidString: $0) }
        try await perform(action, repairID: id)
        return .object(["executed": .bool(true), "preview": preview.map(previewJSON) ?? .null])
    }
}
#endif
