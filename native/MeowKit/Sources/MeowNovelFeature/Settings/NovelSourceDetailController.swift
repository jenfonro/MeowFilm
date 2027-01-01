#if os(iOS)
import UIKit
import Combine
import MeowUI
import MeowRuntime
import MeowDebug

@MainActor
final class NovelSourceDetailController: SettingsListViewController {
    private let feature: NovelFeature
    private let tempRoot: URL
    private let sourceID: String
    private var webOwner = UUID()
    private(set) var detecting = false
    private var probeTask: Task<Void, Never>?
    init(feature: NovelFeature, source: NovelSource, tempRoot: URL, themeProvider: any PageThemeProviding) {
        self.feature = feature; self.tempRoot = tempRoot; sourceID = source.id
        super.init(themeProvider: themeProvider)
        pageTitle = source.name
    }
    override func viewDidLoad() {
        super.viewDidLoad()
        observeDistinct(feature.$sources.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }
        observeDistinct(feature.$local.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }
    }
    override func pageDidBecomeVisible() {
        super.pageDidBecomeVisible()
        feature.web.setActive(true, owner: webOwner, installationIDs: Set(feature.sources.map(\.id)))
    }
    override func pageDidBecomeHidden() {
        super.pageDidBecomeHidden()
        stopProbe()
        guard !isCoveredByOwnedNovelWeb(feature) else { return }
        feature.web.setActive(false, owner: webOwner); webOwner = UUID()
    }
    private func perform(_ operation: @escaping @MainActor () async throws -> Void) {
        guard !hasActivePageTask(key: "action"), isPageActive else { return }
        let owner = webOwner
        runPageTask(key: "action", onFinally: { [weak self] in self?.render() }) {
            try await NovelWebBroker.$currentOwner.withValue(owner, operation: operation)
        }
    }
    private func render() {
        guard isViewLoaded else { return }
        guard let source = feature.sources.first(where: { $0.id == sourceID }) else {
            applySections([SettingsListSection(id: "state", rows: [SettingsListRow(id: "novel.source.missing", title: "书源不存在")])])
            return
        }
        pageTitle = source.name
        let enabled = source.enabled && source.errorCode != "CORRUPT_STORAGE"
        let busy = hasActivePageTask(key: "action")
        applySections([
            SettingsListSection(id: "options", title: "选项", rows: [
                SettingsListRow(id: "novel.source.enabled", title: "启用", accessory: .toggle(isOn: source.enabled, enabled: !busy && source.errorCode != "CORRUPT_STORAGE", onChange: { [weak self] value in self?.update(source, ["enabled": .bool(value)]) })),
                SettingsListRow(id: "novel.source.explore", title: "发现启用", accessory: .toggle(isOn: source.enabledExplore, enabled: !busy && enabled && source.hasExplore == true, onChange: { [weak self] value in self?.update(source, ["enabledExplore": .bool(value)]) })),
                SettingsListRow(id: "novel.source.search", title: "搜索启用", accessory: .toggle(isOn: source.enabledSearch, enabled: !busy && enabled && source.hasSearch == true, onChange: { [weak self] value in self?.update(source, ["enabledSearch": .bool(value)]) }))
            ]),
            SettingsListSection(id: "actions", title: "操作", rows: [
                SettingsListRow(id: "novel.source.edit", title: "编辑规则", accessory: .disclosure, enabled: !busy && source.errorCode != "CORRUPT_STORAGE", action: { [weak self] in self?.edit(source) }),
                SettingsListRow(id: "novel.source.detect", title: detecting ? "取消检测" : "检测", accessory: detecting ? .loading(accessibilityLabel: "检测中") : .none, enabled: source.errorCode != "CORRUPT_STORAGE", action: { [weak self] in self?.probe(source) }),
                SettingsListRow(id: "novel.source.login", title: "登录", accessory: .disclosure, enabled: source.enabled && source.actions.contains("login"), action: { [weak self] in self?.perform { [weak self] in guard let self else { return }; _ = try await self.feature.sourcesClient.invoke(source, action: "login") } })
            ]),
            SettingsListSection(id: "detection", title: "检测结果", rows: detectionRows(source.detection))
        ])
    }
    private func detectionRows(_ detection: NovelSourceDetection?) -> [SettingsListRow] {
        guard let detection else { return [SettingsListRow(id: "novel.source.detection.none", title: "未检测")] }
        let title: String
        switch detection.result { case "valid": title = "通过"; case "explore_error": title = "发现异常"; case "search_error": title = "搜索异常"; case "invalid": title = "失效"; default: title = detection.result }
        let formatter = DateFormatter(); formatter.dateFormat = "yyyy-MM-dd HH:mm"
        var rows = [SettingsListRow(id: "novel.source.detection.result", title: title, detail: formatter.string(from: Date(timeIntervalSince1970: Double(detection.checkedAt) / 1000)))]
        rows += detection.steps.enumerated().map { index, step in
            let operation: String
            switch step.operation { case "exploreKinds": operation = "发现分类"; case "explore": operation = "发现列表"; case "search": operation = "搜索"; case "bookInfo": operation = "书籍详情"; case "toc": operation = "目录"; case "content": operation = "正文"; default: operation = step.operation }
            let state: String
            switch step.state { case "success": state = "成功"; case "empty": state = "空结果"; case "unsupported": state = "不支持"; case "failed": state = "失败"; default: state = step.state }
            let error = step.error.map { raw in
                switch raw {
                case "UNSUPPORTED_RULE": return "不支持该规则"
                case "WEB_INTERACTION_REQUIRED": return "需要网页交互"
                case "SCRIPT_EXCEPTION": return "脚本执行异常"
                case "TIMEOUT": return "请求超时"
                case "NETWORK_ERROR": return "网络请求失败"
                case "CAPABILITY_UNAVAILABLE": return "能力不可用"
                case "INVALID_RULE": return "规则格式异常"
                case "PARSE_ERROR": return "解析失败"
                case "EMPTY_RESULT": return "空结果"
                case "SOURCE_DISABLED": return "书源已停用"
                case "CANCELLED": return "已取消"
                case "INVALID_ARGUMENT": return "请求参数无效"
                case "UNSUPPORTED_PROTOCOL": return "不支持的书源协议"
                case "UNSUPPORTED_ACTION": return "不支持的操作"
                case "UNSUPPORTED_SCRIPT_ASYNC": return "脚本无法转换为异步能力调用"
                case "UNSUPPORTED_OPTION": return "不支持的选项"
                case "UNSUPPORTED_CRYPTO": return "不支持的加密方式"
                case "UNSUPPORTED_DEPENDENCY": return "脚本依赖不受支持"
                case "PERMISSION_DENIED": return "能力调用被拒绝"
                case "RESOURCE_LIMIT": return "资源超出限制"
                case "HTTP_ERROR": return "HTTP 请求失败"
                case "INVALID_RESPONSE": return "返回数据无效"
                case "SCRIPT_PROTOCOL_ERROR": return "脚本协议无效"
                case "STALE_SESSION", "STALE_SOURCE": return "书源状态已变化，请重新检测"
                case "STORAGE_ERROR": return "存储操作失败"
                case "SOURCE_NOT_FOUND": return "书源不存在"
                case "HOST_CLOSED", "CLOSED": return "运行器已关闭"
                default: return raw
                }
            }
            return SettingsListRow(id: "novel.source.detection.step.\(index)", title: "\(operation) · \(state)", detail: error)
        }
        return rows
    }
    private func update(_ source: NovelSource, _ patch: RuntimeObject) {
        perform { [feature] in try await feature.sourcesConfig.update(source, patch: patch); try await feature.refreshSources() }
    }
    private func edit(_ source: NovelSource) {
        perform { [weak self, feature] in
            guard let self, let family = NovelSourceProtocol(rawValue: source.protocol) else { return }
            let current = try await feature.sourcesConfig.definition(source)
            let page = try NovelSourceEditor(source: current.source, protocol: family, definition: current.definition, feature: feature, tempRoot: tempRoot, themeProvider: themeProvider)
            navigationController?.pushViewController(page, animated: true)
        }
    }
    private func probe(_ source: NovelSource) {
        if detecting { probeTask?.cancel(); return }
        detecting = true; render()
        probeTask = Task { @MainActor [weak self, feature] in
            guard let self else { return }
            defer { self.probeTask = nil; self.detecting = false; self.render() }
            let probeOwnerID = UUID()
            feature.web.setActive(true, owner: probeOwnerID, installationIDs: [source.id], allowInteractive: false)
            defer { feature.web.setActive(false, owner: probeOwnerID) }
            do {
                try Task.checkCancellation()
                _ = try await NovelWebBroker.$currentOwner.withValue(probeOwnerID) { try await feature.probeSource(source) }
            } catch is CancellationError {
            } catch {
                if !Task.isCancelled { self.enqueueError(error.localizedDescription) }
            }
        }
    }
    private func stopProbe() { probeTask?.cancel() }
    override func pageDidBecomeInactive() { super.pageDidBecomeInactive(); stopProbe() }

}
#endif
