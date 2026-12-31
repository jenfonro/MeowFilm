#if os(iOS)
import UIKit
import Darwin
import MeowDebug
import MeowStorage
import MeowUI

@MainActor
private final class MaintenanceHeaderView: UIView, PageThemeable {
    static let titleText = "检测到数据库损坏"
    static let subtitleText = "是否进行修复"

    private let iconView = UIImageView()
    private let titleLabel = UILabel()
    private let subtitleLabel = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear

        iconView.contentMode = .scaleAspectFit
        iconView.isAccessibilityElement = false
        iconView.accessibilityElementsHidden = true
        iconView.translatesAutoresizingMaskIntoConstraints = false

        titleLabel.text = Self.titleText
        titleLabel.font = .systemFont(ofSize: 20, weight: .regular)
        titleLabel.textAlignment = .center
        titleLabel.numberOfLines = 0

        subtitleLabel.text = Self.subtitleText
        subtitleLabel.font = .systemFont(ofSize: 15, weight: .regular)
        subtitleLabel.textAlignment = .center
        subtitleLabel.numberOfLines = 0

        let stack = UIStackView(arrangedSubviews: [iconView, titleLabel, subtitleLabel])
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 8
        stack.setCustomSpacing(16, after: iconView)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        let trailing = stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -24)
        trailing.priority = UILayoutPriority(999)
        NSLayoutConstraint.activate([
            iconView.widthAnchor.constraint(equalToConstant: 48),
            iconView.heightAnchor.constraint(equalToConstant: 48),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 28),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 24),
            trailing
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func applyTheme(_ theme: PageTheme) {
        let config = UIImage.SymbolConfiguration(pointSize: 48, weight: .regular)
            .applying(UIImage.SymbolConfiguration(paletteColors: [.white, UIColor(theme.settings.danger)]))
        iconView.image = UIImage(systemName: "info.circle.fill", withConfiguration: config)
        titleLabel.textColor = UIColor(theme.settings.ink)
        subtitleLabel.textColor = UIColor(theme.settings.muted)
    }
}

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
            case .preview: return "开始修复"
            case .confirm: return "确认修复"
            case .cancel: return "取消修复"
            case .retry: return "重试启动"
            case .reset: return "清空全部数据"
            case .quit: return "退出应用"
            }
        }
    }

    static let debugActions: [String] = [
        Action.preview.rawValue,
        Action.confirm.rawValue,
        Action.cancel.rawValue,
        "maintenance.category.toggle",
        Action.retry.rawValue,
        Action.reset.rawValue,
        "dialog.action",
        Action.quit.rawValue
    ]

    let diagnosis: StorageStartupDiagnosis
    private let launch: MeowfilmLaunchController
    private let service = SQLiteStorageRepairService()
    private let headerView = MaintenanceHeaderView()
    private var lastHeaderWidth: CGFloat = 0
    private var operation: Task<Bool, Error>?
    private var preview: SQLiteStorageRepairPreview?
    private var expandedCategories: Set<SQLiteStorageRepairCategory> = []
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
        headerView.applyTheme(theme)
        table.tableHeaderView = headerView
        updateHeaderLayoutIfNeeded()
        render()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        updateHeaderLayoutIfNeeded()
    }

    override func applyTheme() {
        super.applyTheme()
        headerView.applyTheme(theme)
    }

    private func updateHeaderLayoutIfNeeded() {
        let width = table.bounds.width
        guard width > 0, width != lastHeaderWidth else { return }
        lastHeaderWidth = width
        let target = CGSize(width: width, height: UIView.layoutFittingCompressedSize.height)
        let size = headerView.systemLayoutSizeFitting(
            target,
            withHorizontalFittingPriority: .required,
            verticalFittingPriority: .fittingSizeLevel
        )
        let height = ceil(size.height)
        if headerView.frame.size.width != width || abs(headerView.frame.size.height - height) > 0.5 {
            headerView.frame = CGRect(x: 0, y: 0, width: width, height: height)
            table.tableHeaderView = headerView
        }
    }

    private var availableActions: [Action] {
        if preview != nil {
            return stage == .previewReady ? [.confirm, .cancel, .quit] : [.cancel, .quit]
        }
        return [.preview, .reset, .retry, .quit]
    }

    private func render() {
        var sections: [SettingsListSection] = []
        if let preview {
            var rows: [SettingsListRow] = []
            for group in preview.categories {
                let expanded = expandedCategories.contains(group.category)
                rows.append(SettingsListRow(
                    id: "category.\(group.category.rawValue)",
                    title: group.category.displayTitle,
                    accessory: .value("\(group.count) 项 · \(expanded ? "收起" : "展开")", disclosure: false),
                    enabled: !stage.busy,
                    action: { [weak self] in self?.toggleCategory(group.category) }
                ))
                if expanded {
                    for item in group.items {
                        rows.append(SettingsListRow(
                            id: "item.\(item.id)",
                            title: item.target,
                            detail: item.formattedDetail
                        ))
                    }
                }
            }
            sections.append(SettingsListSection(
                id: "unrecognized",
                title: "无法识别的数据（\(preview.unrecognizedCount) 项）",
                rows: rows
            ))
        }

        let actionRows = availableActions.map { action in
            let enabled = !stage.busy && (action != .confirm || stage == .previewReady)
            return SettingsListRow(
                id: action.rawValue,
                title: action.title,
                destructive: action == .reset,
                enabled: enabled,
                action: { [weak self, id = preview?.repairID] in self?.select(action, repairID: id) }
            )
        }
        sections.append(SettingsListSection(id: "actions", title: busyTitle, rows: actionRows))
        applySections(sections)
    }

    private var busyTitle: String? {
        switch stage {
        case .previewing: return "正在扫描数据"
        case .applying: return "正在修复数据"
        case .resetting: return "正在清空数据"
        default: return nil
        }
    }

    private func toggleCategory(_ category: SQLiteStorageRepairCategory) {
        guard stage == .previewReady, !stage.busy, operation == nil,
              preview?.categories.contains(where: { $0.category == category }) == true else {
            return
        }
        if expandedCategories.contains(category) {
            expandedCategories.remove(category)
        } else {
            expandedCategories.insert(category)
        }
        render()
    }

    private func select(_ action: Action, repairID: UUID?) {
        if action == .reset {
            presentPageConfirmation(
                title: "清空全部数据？",
                message: "将永久删除本机数据、缓存与设置。",
                confirmTitle: "清空",
                destructive: true,
                onConfirm: { [weak self] in
                    self?.run(.reset, repairID: nil)
                }
            )
        } else {
            run(action, repairID: repairID)
        }
    }

    private func run(_ action: Action, repairID: UUID?) {
        Task {
            do { _ = try await perform(action, repairID: repairID) }
            catch let error as DebugAPIError { showError(error.message) }
            catch { showError(lastError ?? error.localizedDescription) }
        }
    }

    private func showError(_ message: String) {
        guard viewIfLoaded?.window != nil, launch.phase.isIsolated else { return }
        presentPageAlert(title: "维护失败", message: message, actions: [PageAlertAction(title: "确定", style: .default)])
    }

    /// Returns `true` when `.preview` encountered zero unrecognized items and auto-committed.
    @discardableResult
    private func perform(_ action: Action, repairID: UUID?) async throws -> Bool {
        guard launch.phase == .isolated(diagnosis), operation == nil, !stage.busy,
              availableActions.contains(action) else {
            throw DebugAPIError.invalidState("Maintenance operation unavailable")
        }
        if action == .preview {
            guard stage == .idle || stage == .error, preview == nil else {
                throw DebugAPIError.invalidState("Repair preview can only start from idle or error state")
            }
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
        let task = Task<Bool, Error> {
            defer { self.operation = nil }
            do {
                var autoCommitted = false
                switch action {
                case .preview:
                    let prepared = try await Task.detached(priority: .userInitiated) { [service, diagnosis] in
                        try service.preparePreview(dataRoot: diagnosis.dataRoot, diagnosis: diagnosis)
                    }.value
                    if prepared.unrecognizedCount == 0 {
                        stage = .applying
                        render()
                        do {
                            _ = try await Task.detached(priority: .userInitiated) { [service, diagnosis] in
                                try await service.commitPreparedRepair(
                                    dataRoot: diagnosis.dataRoot,
                                    diagnosis: diagnosis,
                                    preview: prepared
                                )
                            }.value
                        } catch {
                            try? await Task.detached { [service, diagnosis] in
                                try service.cancelPreview(dataRoot: diagnosis.dataRoot, repairID: prepared.repairID)
                            }.value
                            throw error
                        }
                        self.preview = nil
                        self.expandedCategories.removeAll()
                        autoCommitted = true
                        launch.start()
                    } else {
                        self.preview = prepared
                        self.expandedCategories.removeAll()
                        stage = .previewReady
                    }
                case .confirm:
                    guard let preview else { throw DebugAPIError.invalidState("Missing repair preview") }
                    _ = try await Task.detached(priority: .userInitiated) { [service, diagnosis] in
                        try await service.commitPreparedRepair(
                            dataRoot: diagnosis.dataRoot,
                            diagnosis: diagnosis,
                            preview: preview
                        )
                    }.value
                    self.preview = nil
                    self.expandedCategories.removeAll()
                    launch.start()
                case .cancel:
                    try await discardPreview()
                    self.expandedCategories.removeAll()
                    stage = .idle
                case .retry:
                    launch.start()
                case .reset:
                    try await launch.requestReset()
                case .quit:
                    try await discardPreview()
                    self.expandedCategories.removeAll()
                    (UIApplication.shared.delegate as? MeowfilmAppDelegate)?.debugHost?.shutdown()
                    Darwin.exit(0)
                }
                if launch.phase.isIsolated { render() }
                return autoCommitted
            } catch {
                stage = .error
                lastError = (error as? SQLiteStorageError)?.code ?? error.localizedDescription
                if action == .confirm || action == .preview {
                    self.expandedCategories.removeAll()
                    do { try await discardPreview() }
                    catch { lastError = [lastError, error.localizedDescription].compactMap { $0 }.joined(separator: " · ") }
                }
                render()
                throw error
            }
        }
        operation = task
        return try await task.value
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
        if preview != nil {
            try await discardPreview()
            expandedCategories.removeAll()
            stage = .idle
            if launch.phase.isIsolated { render() }
        }
    }

    // MARK: - Debug Inspection & Actions

    var debugPageStatus: DebugPageStatus {
        DebugPageStatus(
            target: "app.maintenance",
            moduleId: "maintenance",
            route: "maintenance",
            title: "数据库维护",
            isBusy: stage.busy,
            statusText: busyTitle,
            isError: true,
            errorText: lastError
        )
    }

    private func previewJSON(_ preview: SQLiteStorageRepairPreview) -> DebugJSONValue {
        let categories: [DebugJSONValue] = preview.categories.map { group in
            let expanded = expandedCategories.contains(group.category)
            let items: [DebugJSONValue] = group.items.map { item in
                .object([
                    "id": .string(item.id),
                    "kind": .string(item.kind.rawValue),
                    "scope": .string(item.scope),
                    "target": .string(item.target),
                    "affectedCount": .optional(item.affectedCount)
                ])
            }
            return .object([
                "category": .string(group.category.rawValue),
                "title": .string(group.category.displayTitle),
                "count": .int(group.count),
                "expanded": .bool(expanded),
                "items": .array(items)
            ])
        }
        return .object([
            "repairId": .string(preview.repairID.uuidString),
            "dataAction": .string(preview.dataAction),
            "cacheAction": .string(preview.cacheAction),
            "archiveHint": .optional(preview.archiveHint),
            "unrecognizedCount": .int(preview.unrecognizedCount),
            "categories": .array(categories)
        ])
    }

    func debugContent(maxItems: Int, includeRaw: Bool) -> DebugContentSnapshot {
        let sections = currentSections.enumerated().map { index, section in
            let items = section.rows.prefix(maxItems).enumerated().map { offset, row in
                let isCategory = row.id.hasPrefix("category.")
                let kind = isCategory ? "category" : (row.action == nil ? "detail" : "action")
                let actions: [String]
                if row.action != nil && row.enabled {
                    actions = isCategory ? ["maintenance.category.toggle"] : [row.id]
                } else {
                    actions = []
                }
                let subtitle: String?
                if let detail = row.detail {
                    subtitle = detail
                } else if case .value(let text, _) = row.accessory {
                    subtitle = text
                } else {
                    subtitle = nil
                }
                return DebugContentItem(
                    index: offset,
                    id: row.id,
                    kind: kind,
                    title: row.title,
                    subtitle: subtitle,
                    actions: actions
                )
            }
            return DebugContentSection(
                index: index,
                id: section.id,
                title: section.title ?? "",
                kind: "list",
                layout: "list",
                hasMore: items.count < section.rows.count,
                itemCount: section.rows.count,
                items: items
            )
        }
        let orderedExpanded = SQLiteStorageRepairCategory.allCases
            .filter { expandedCategories.contains($0) }
            .map { DebugJSONValue.string($0.rawValue) }
        return DebugContentSnapshot(
            target: "app.maintenance",
            kind: "detail",
            loading: stage.busy,
            error: lastError,
            sections: sections,
            detail: .object([
                "mode": .string("isolated"),
                "stage": .string(stage.rawValue),
                "header": .object([
                    "title": .string(MaintenanceHeaderView.titleText),
                    "subtitle": .string(MaintenanceHeaderView.subtitleText)
                ]),
                "dataError": .optional(diagnosis.dataErrorCode),
                "cacheError": .optional(diagnosis.cacheErrorCode),
                "lastError": .optional(lastError),
                "expandedCategories": .array(orderedExpanded),
                "preview": preview.map(previewJSON) ?? .null
            ])
        )
    }

    func debugPerformAction(_ request: DebugActionRequest) async throws -> DebugJSONValue {
        guard presentedViewController == nil else {
            throw DebugAPIError.invalidState("Maintenance action unavailable while a dialog is presented")
        }

        if request.action == "maintenance.category.toggle" {
            guard launch.phase == .isolated(diagnosis),
                  stage == .previewReady,
                  operation == nil,
                  let preview else {
                throw DebugAPIError.invalidState("Repair preview is not ready")
            }
            guard let rawCategory = request.params["category"]?.stringValue,
                  let category = SQLiteStorageRepairCategory(rawValue: rawCategory) else {
                throw DebugAPIError.invalidArgument("maintenance.category.toggle requires valid 'category' (music|film|novel|common|unknown)")
            }
            guard let group = preview.categories.first(where: { $0.category == category }) else {
                throw DebugAPIError.notFound("Category '\(category.rawValue)' has no unrecognized items in current preview")
            }
            let targetExpanded: Bool
            if let explicit = request.params["expanded"] {
                guard let boolValue = explicit.boolValue else {
                    throw DebugAPIError.invalidArgument("'expanded' must be a boolean")
                }
                targetExpanded = boolValue
            } else {
                targetExpanded = !expandedCategories.contains(category)
            }
            if targetExpanded {
                expandedCategories.insert(category)
            } else {
                expandedCategories.remove(category)
            }
            render()
            return .object([
                "category": .string(category.rawValue),
                "expanded": .bool(targetExpanded),
                "itemCount": .int(group.count)
            ])
        }

        guard let action = Action(rawValue: request.action), action != .quit else {
            throw DebugAPIError.invalidState("Maintenance action unavailable")
        }
        if action == .reset {
            guard request.params["confirm"]?.stringValue == "RESET_ALL_USER_DATA" else {
                throw DebugAPIError.invalidState("maintenance.reset_all requires confirm == RESET_ALL_USER_DATA")
            }
        }
        let id = request.params["repairId"]?.stringValue.flatMap { UUID(uuidString: $0) }
        let autoCommitted = try await perform(action, repairID: id)
        if action == .preview {
            return .object([
                "executed": .bool(true),
                "autoCommitted": .bool(autoCommitted),
                "stage": .string(autoCommitted ? "restarting" : stage.rawValue),
                "preview": autoCommitted ? .null : (preview.map(previewJSON) ?? .null)
            ])
        }
        return .object([
            "executed": .bool(true),
            "stage": .string(launch.phase.isIsolated ? stage.rawValue : "restarting"),
            "preview": preview.map(previewJSON) ?? .null
        ])
    }
}
#endif
