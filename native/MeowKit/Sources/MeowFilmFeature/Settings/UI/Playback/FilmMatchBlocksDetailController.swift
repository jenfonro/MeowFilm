#if os(iOS)
import UIKit
import MeowUI

@MainActor
final class FilmMatchBlocksDetailController: SettingsListViewController {
    private let owner: FilmPlaybackSettingsModel
    private let targetID: String
    private let images: ArtworkImages?
    private var header: FilmTargetHeaderView!
    private var hadItems = false

    init(owner: FilmPlaybackSettingsModel, targetID: String, images: ArtworkImages?, themeProvider: any PageThemeProviding) {
        self.owner = owner; self.targetID = targetID; self.images = images
        super.init(themeProvider: themeProvider)
        pageTitle = "匹配禁用明细"
    }
    override func viewDidLoad() { super.viewDidLoad(); header = FilmTargetHeaderView(images: images); observe(owner.$library.dropFirst().map { _ in () }.eraseToAnyPublisher(), whenVisible: true) { [weak self] in self?.render() }; render() }
    override func pageDidBecomeVisible() {
        super.pageDidBecomeVisible(); header?.visible(true)
        runPageTask(key: "film.blocks.detail.refresh") { [weak self, owner] in try await owner.loadLibrary(area: .blocks, force: true); self?.render() }
    }
    override func pageDidBecomeInactive() { super.pageDidBecomeInactive(); header?.visible(false) }

    private var items: [FilmPlaybackBlock] { owner.library?.blocks.filter { $0.targetID == targetID } ?? [] }
    var debugItems: [(id: String, title: String, detail: String)] {
        items.enumerated().map { index, item in (String(index), owner.displaySourceName(for: item.sourceKey), "\(owner.displayBlockLine(item.lineID)) · \(item.detailID.display)") }
    }
    var debugTarget: String { owner.displayTarget(for: targetID) }
    private func render() {
        if hadItems && items.isEmpty { navigationController?.popViewController(animated: true); return }
        hadItems = hadItems || !items.isEmpty
        let rows = items.enumerated().map { index, item in
            SettingsListRow(id: "block.\(index)", title: owner.displaySourceName(for: item.sourceKey),
                detail: "\(owner.displayBlockLine(item.lineID)) · \(item.detailID.display)",
                accessory: .action(title: "解除", enabled: !owner.busy) { [weak self] in self?.remove(item) })
        }
        let meta = owner.libraryMeta.targets[targetID]
        let targetTitle = owner.displayTarget(for: targetID)
        let subline = [meta?.year.map(String.init), meta?.kind.map { $0 == "tv" ? "剧集" : "电影" }, "已禁用 \(items.count) 条"].compactMap { $0 }.joined(separator: " · ")
        header.configure(title: targetTitle, detail: subline, poster: meta.flatMap { FilmPlaybackPresentation.artwork(.string($0.poster)) })
        header.applyTheme(theme)
        applySections([
            SettingsListSection(id: "header", rows: [SettingsListRow(id: "target", embeddedContent: header, enabled: false)]),
            SettingsListSection(id: "blocks", rows: rows.isEmpty ? [SettingsListRow(id: "empty", title: "暂无禁用记录", enabled: false)] : rows),
            SettingsListSection(id: "actions", rows: rows.isEmpty ? [] : [SettingsListRow(id: "remove-all", title: "解除该影片全部禁用", destructive: true, enabled: !owner.busy, action: { [weak self] in self?.removeAll() })]),
        ])
    }
    private func remove(_ block: FilmPlaybackBlock) {
        presentPageConfirmation(title: "解除片源禁用", confirmTitle: "解除", destructive: true) { [weak self] in
            guard let self else { return }
            runPageTask(key: "film.block.remove") { [weak self, owner] in try await owner.removeBlock(block); self?.render() }
        }
    }
    private func removeAll() {
        presentPageConfirmation(title: "解除该影片全部禁用", confirmTitle: "解除", destructive: true) { [weak self] in
            guard let self else { return }
            runPageTask(key: "film.block.remove-all") { [weak self, owner, targetID] in
                try await owner.removeBlocks(targetID: targetID)
                self?.navigationController?.popViewController(animated: true)
            }
        }
    }
}
#endif
