#if os(iOS)
import UIKit
import MeowUI

func filmSourceState(_ raw: String) -> String {
    switch raw {
    case "ready": return "就绪"
    case "starting": return "启动中"
    case "stopped": return "已停止"
    case "disabled": return "已停用"
    case "failed", "error": return "失败"
    case "success", "ok": return "成功"
    case "valid": return "通过"
    case "search_error": return "搜索异常"
    case "category_error": return "分类异常"
    case "invalid": return "失效"
    case "skipped": return "跳过"
    case "loading": return "加载中…"
    case "pending": return "等待中"
    case "updated": return "已更新"
    case "unchanged", "current": return "已是最新"
    case "checking": return "检查中"
    case "updating": return "更新中"
    case "idle", "none", "never": return "未更新"
    case "stopping": return "停止中"
    default: return "未知状态"
    }
}

func filmSourceStatusBadge(_ raw: String) -> (status: SettingsStatusBadge.Status, text: String) {
    switch raw {
    case "ready", "success", "ok", "valid": return (.success, filmSourceState(raw))
    case "starting", "pending", "checking", "updating", "stopping", "loading": return (.info, filmSourceState(raw))
    case "updated", "unchanged", "current": return (.success, filmSourceState(raw))
    case "failed", "error", "invalid": return (.danger, filmSourceState(raw))
    case "search_error", "category_error": return (.warning, filmSourceState(raw))
    case "disabled": return (.warning, filmSourceState(raw))
    case "skipped": return (.neutral, filmSourceState(raw))
    default: return (.neutral, filmSourceState(raw))
    }
}

func filmSourceOperationTitle(_ op: String) -> String {
    FilmSourceProbeStep.localizedOperationTitle(op)
}

func filmSourceDate(_ milliseconds: Int64?) -> String {
    guard let milliseconds else { return "—" }
    let formatter = DateFormatter()
    formatter.dateFormat = "yyyy-MM-dd HH:mm"
    return formatter.string(from: Date(timeIntervalSince1970: TimeInterval(milliseconds) / 1000))
}

@MainActor
final class FilmSourcePageState {
    let service: FilmSourceService
    private weak var host: PageViewController?
    private let onRender: @MainActor () -> Void
    private(set) var snapshot: FilmSourceSnapshot?
    private(set) var busy = false
    private(set) var busyRowID: String?
    private(set) var stopBatchRequested = false
    private var snapshotNeedsRender = false

    init(service: FilmSourceService, initialSnapshot: FilmSourceSnapshot?, host: PageViewController, onRender: @escaping @MainActor () -> Void) {
        self.service = service
        snapshot = initialSnapshot
        self.host = host
        self.onRender = onRender
    }

    func observeSnapshots() {
        host?.runObservationTask(key: "snapshots") { [weak self, service] in
            do {
                if self?.snapshot == nil { try await service.initialize() }
            } catch {
                guard !Task.isCancelled, let self, let host = self.host, host.isPageActive else { return }
                if !PageViewController.isCancellationError(error) { host.enqueueError(error.localizedDescription) }
                return
            }
            for await snapshot in await service.snapshots() {
                guard !Task.isCancelled, let self, let host = self.host else { return }
                guard self.snapshot != snapshot else { continue }
                self.snapshot = snapshot
                if host.isPageVisible {
                    self.snapshotNeedsRender = false
                    self.onRender()
                } else {
                    self.snapshotNeedsRender = true
                }
            }
        }
    }

    func didBecomeVisible() {
        if snapshotNeedsRender {
            snapshotNeedsRender = false
            onRender()
        }
    }

    func markTraitDirty() {
        if host?.isPageVisible == true { onRender() } else { snapshotNeedsRender = true }
    }

    func cancelBatch() {
        stopBatchRequested = true
    }

    func perform(_ operation: @escaping @MainActor () async throws -> Void,
                 success: String? = nil,
                 busyRowID: String? = nil,
                 onBegin: (@MainActor () -> Void)? = nil) {
        guard !busy else { return }
        busy = true; self.busyRowID = busyRowID
        (onBegin ?? onRender)()
        Task { [weak self] in
            guard let self else { return }
            do {
                try await operation()
                snapshot = await service.snapshot
                busy = false; self.busyRowID = nil; onRender()
                if let success { host?.enqueueNotice(title: success) }
            } catch {
                snapshot = await service.snapshot
                busy = false; self.busyRowID = nil; onRender()
                if !PageViewController.isCancellationError(error) { host?.enqueueError(error.localizedDescription) }
            }
        }
    }

    func runBatch(
        completed: (@MainActor () -> Void)? = nil,
        _ operation: @escaping @MainActor () async throws -> Void
    ) {
        guard !busy, let host, host.isPageActive, host.isPageVisible else { return }
        busy = true; busyRowID = nil; stopBatchRequested = false; onRender()
        host.runPageTask(key: "batch") { [weak self, service] in
            guard let self else { return }
            do {
                try await operation()
                let stopped = self.stopBatchRequested
                self.snapshot = await service.snapshot
                self.busy = false
                self.busyRowID = nil
                self.stopBatchRequested = false
                self.onRender()
                if !stopped, self.host?.isPageActive == true, self.host?.isPageVisible == true {
                    completed?()
                }
            } catch is CancellationError {
                self.snapshot = await service.snapshot
                self.busy = false
                self.busyRowID = nil
                self.stopBatchRequested = false
                self.onRender()
            } catch {
                self.snapshot = await service.snapshot
                self.busy = false
                self.busyRowID = nil
                self.stopBatchRequested = false
                self.onRender()
                if self.host?.isPageActive == true {
                    if !PageViewController.isCancellationError(error) { self.host?.enqueueError(error.localizedDescription) }
                }
            }
        }
    }

    func deleteBatch<Item>(_ items: [Item],
                           isPresent: @escaping @MainActor (Item, FilmSourceSnapshot) -> Bool,
                           operation: @escaping @MainActor (Item) async throws -> Void) {
        var index = 0
        runBatch { [weak self, service] in
            while index < items.count {
                guard self?.stopBatchRequested != true, self?.host?.isPageActive == true, self?.host?.isPageVisible == true else { return }
                let item = items[index]
                let current = await service.snapshot
                guard self?.stopBatchRequested != true else { return }
                if isPresent(item, current) {
                    try await Task { @MainActor in try await operation(item) }.value
                }
                index += 1
            }
        }
    }
}

@MainActor
class FilmSourcePageController: SettingsListViewController {
    override var avoidsKeyboard: Bool { false }
    let service: FilmSourceService
    private var state: FilmSourcePageState!
    var snapshot: FilmSourceSnapshot? { state.snapshot }
    var busy: Bool { state.busy }
    var busyRowID: String? { state.busyRowID }

    init(service: FilmSourceService, initialSnapshot: FilmSourceSnapshot?, themeProvider: any PageThemeProviding) {
        self.service = service
        super.init(themeProvider: themeProvider)
        state = FilmSourcePageState(service: service, initialSnapshot: initialSnapshot, host: self) { [weak self] in
            self?.render()
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) {
            (page: FilmSourcePageController, _: UITraitCollection) in page.state.markTraitDirty()
        }
        render()
    }

    func render() {}
    override func pageDidBecomeActive() { state.observeSnapshots() }
    override func pageDidBecomeVisible() { super.pageDidBecomeVisible(); state.didBecomeVisible() }

    func perform(_ operation: @escaping @MainActor () async throws -> Void,
                 success: String? = nil,
                 busyRowID: String? = nil) {
        state.perform(operation, success: success, busyRowID: busyRowID)
    }

    func sourceStateRows(empty: Bool) -> [SettingsListRow] {
        if snapshot == nil { return [SettingsListRow(id: "film.sources.busy", accessory: .loading(accessibilityLabel: "加载中"), enabled: false)] }
        if empty { return [SettingsListRow(id: "film.sources.empty", title: "无来源", enabled: false)] }
        return []
    }
}

@MainActor
class FilmSourceManagementController: ManagementPageViewController {
    let service: FilmSourceService
    private var state: FilmSourcePageState!
    var snapshot: FilmSourceSnapshot? { state.snapshot }
    var busy: Bool { state.busy }
    var busyRowID: String? { state.busyRowID }

    init(service: FilmSourceService, initialSnapshot: FilmSourceSnapshot?, themeProvider: any PageThemeProviding) {
        self.service = service
        super.init(themeProvider: themeProvider)
        state = FilmSourcePageState(service: service, initialSnapshot: initialSnapshot, host: self) { [weak self] in
            self?.render()
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) {
            (page: FilmSourceManagementController, _: UITraitCollection) in page.state.markTraitDirty()
        }
        render()
    }

    func render() {}
    override func pageDidBecomeActive() { state.observeSnapshots() }
    override func pageDidBecomeVisible() { super.pageDidBecomeVisible(); state.didBecomeVisible() }
    override func pageDidBecomeHidden() { state.cancelBatch() }
    override func pageDidBecomeInactive() { state.cancelBatch() }

    func perform(_ operation: @escaping @MainActor () async throws -> Void,
                 success: String? = nil,
                 busyRowID: String? = nil) {
        state.perform(operation, success: success, busyRowID: busyRowID)
    }

    func performMove(_ operation: @escaping @MainActor () async throws -> Void) {
        // ManagementListView already moved the row. Don't project the old snapshot while saving.
        state.perform(operation, onBegin: { [manager] in manager.setEditing(false, animated: false) })
    }

    func runBatch(
        completed: (@MainActor () -> Void)? = nil,
        _ operation: @escaping @MainActor () async throws -> Void
    ) {
        state.runBatch(completed: completed, operation)
    }

    func deleteBatch<Item>(_ items: [Item],
                           isPresent: @escaping @MainActor (Item, FilmSourceSnapshot) -> Bool,
                           operation: @escaping @MainActor (Item) async throws -> Void) {
        state.deleteBatch(items, isPresent: isPresent, operation: operation)
    }
}
#endif
