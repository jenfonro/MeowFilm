#if os(iOS)
import UIKit
import MeowUI

@MainActor
final class FilmManualMatchDetailController: SettingsListViewController {
    private let owner: FilmPlaybackSettingsModel
    private let targetID: String
    private let images: ArtworkImages?
    private var header: FilmTargetHeaderView!
    private var hadItems = false

    init(owner: FilmPlaybackSettingsModel, targetID: String, images: ArtworkImages?, themeProvider: any PageThemeProviding) {
        self.owner = owner; self.targetID = targetID; self.images = images
        super.init(themeProvider: themeProvider)
        pageTitle = "人工匹配明细"
    }

    override func viewDidLoad() { super.viewDidLoad(); header = FilmTargetHeaderView(images: images); observe(owner.$library.dropFirst().map { _ in () }.eraseToAnyPublisher(), whenVisible: true) { [weak self] in self?.render() }; pageHeader.setTrailing([PageHeaderButton(image: PageIcon.image(.plus, size: PageIconMetrics.Size.pageHeader), accessibilityLabel: "添加人工匹配", action: { [weak self] in self?.add() })]); render() }
    override func pageDidBecomeVisible() {
        super.pageDidBecomeVisible(); header?.visible(true)
        runPageTask(key: "film.manual.detail.refresh") { [weak self, owner] in try await owner.loadLibrary(area: .manual, force: true); self?.render() }
    }
    override func pageDidBecomeInactive() { super.pageDidBecomeInactive(); header?.visible(false) }

    private var items: [FilmManualMatch] { owner.library?.manual.filter { $0.targetID == targetID } ?? [] }
    var debugTarget: String { owner.displayTarget(for: targetID) }
    var debugItems: [(id: String, title: String, detail: String, enabled: Bool, failures: Int)] {
        items.map { item in
            let site = item.kind == "site" ? owner.displaySourceName(for: item.value["sourceKey"]?.filmText ?? "") : FilmPanProvider(rawValue: item.value["provider"]?.filmText ?? "")?.title ?? "网盘分享"
            return (item.id, site, "\(item.enabled ? "已启用" : "已停用") · 失败 \(item.failureCount)", item.enabled, item.failureCount)
        }
    }
    private func render() {
        let title = owner.displayTarget(for: targetID)
        if hadItems && items.isEmpty && isPageVisible { navigationController?.popViewController(animated: true); return }
        hadItems = hadItems || !items.isEmpty
        let rows = items.map { item in
            let provider = item.value["provider"]?.filmText.flatMap(FilmPanProvider.init(rawValue:))?.title ?? "网盘分享"
            let shareURL = item.value["share"]?.filmObject?["url"]?.filmText ?? ""
            let shareLabel = FilmShareLinkParser.parse(shareURL)?.label
            let kind = item.kind == "site" ? owner.displaySourceName(for: item.value["sourceKey"]?.filmText ?? "") : provider
            let detail = [item.name, shareLabel, item.value["detailId"]?.filmScalar, item.value["seasonHint"]?.filmScalar.map { "第\($0)季" }, "\(item.enabled ? "已启用" : "已停用")", "失败 \(item.failureCount)"].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
            return SettingsListRow(id: item.id, title: kind, detail: detail,
                accessory: .toggle(isOn: item.enabled, enabled: !owner.busy, onChange: { [weak self] value in self?.setEnabled(item, value) }), enabled: !owner.busy,
                action: { [weak self] in self?.edit(item) })
        }
        let meta = owner.libraryMeta.targets[targetID]
        let subline = [meta?.year.map(String.init), meta?.kind.map { $0 == "tv" ? "剧集" : "电影" }, "已配置 \(items.count) 条"].compactMap { $0 }.joined(separator: " · ")
        header.configure(title: title, detail: subline, poster: meta.flatMap { FilmPlaybackPresentation.artwork(.string($0.poster)) })
        header.applyTheme(theme)
        applySections([
            SettingsListSection(id: "header", rows: [SettingsListRow(id: "target", embeddedContent: header, enabled: false)]),
            SettingsListSection(id: "manual", rows: rows.isEmpty ? [SettingsListRow(id: "empty", title: "暂无人工匹配", enabled: false)] : rows),
            SettingsListSection(id: "actions", rows: rows.isEmpty ? [] : [SettingsListRow(id: "remove-all", title: "删除该影片全部人工匹配", destructive: true, enabled: !owner.busy, action: { [weak self] in self?.removeAll() })]),
        ])
    }

    private func add() {
        let meta = owner.libraryMeta.targets[targetID] ?? FilmTargetMeta(targetID: targetID, title: owner.displayTarget(for: targetID), poster: "", kind: nil, year: nil, tmdbKind: nil, tmdbID: nil)
        navigationController?.pushViewController(FilmManualMatchEditor(owner: owner, item: nil, prefilledTarget: meta, images: images, themeProvider: themeProvider), animated: true)
    }
    private func edit(_ item: FilmManualMatch) { navigationController?.pushViewController(FilmManualMatchEditor(owner: owner, item: item, images: images, themeProvider: themeProvider), animated: true) }
    private func setEnabled(_ item: FilmManualMatch, _ value: Bool) {
        runPageTask(key: "film.manual.enabled") { [weak self, owner] in try await owner.setManualEnabled(item, enabled: value); self?.render() }
    }
    private func removeAll() {
        presentPageConfirmation(title: "删除该影片全部人工匹配", confirmTitle: "删除", destructive: true) { [weak self] in
            guard let self else { return }
            runPageTask(key: "film.manual.remove-all") { [weak self, owner, targetID] in try await owner.removeManuals(targetID: targetID); self?.render() }
        }
    }
}
#endif
