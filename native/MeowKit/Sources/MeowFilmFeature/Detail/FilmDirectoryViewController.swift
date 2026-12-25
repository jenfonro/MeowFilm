#if os(iOS)
import UIKit
import Combine
import MeowUI

@MainActor
final class FilmDirectoryViewController: SettingsListViewController, FilmPlaybackPage {
    override var usesSettingsColors: Bool { false }
    override var avoidsKeyboard: Bool { false }
    var filmPlaybackModel: FilmPlaybackModel? { model }
    let model: FilmPlaybackModel
    private let sourceID: String
    private let lineID: String?
    private let path: [String]
    private let presentationOwner = UUID()
    var displayedEntries: [FilmPlaybackDirectory.Entry]?
    private var displayedState: String?
    private var playbackAvailable = false
    private var updateScheduled = false
    var onPresentPlayback: (() -> Void)?

    init(model: FilmPlaybackModel, sourceID: String, lineID: String?,
         path: [String] = [], themeProvider: any PageThemeProviding) {
        self.model = model
        self.sourceID = sourceID
        self.lineID = lineID
        self.path = path
        super.init(themeProvider: themeProvider)
        pageTitle = path.last.map { $0.isEmpty ? "/" : $0 } ?? "原始目录"
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        table.accessibilityIdentifier = "film.directory.list"
        observeDistinct(model.$snapshot.removeDuplicates(by: { lhs, rhs in
                switch (lhs, rhs) { case (nil, nil): true; case (let lhs?, let rhs?): lhs.hasSameDetailPresentation(as: rhs); default: false }
            }).eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.scheduleUpdate() }
        observeDistinct(model.$presentation.removeDuplicates(by: { lhs, rhs in
                switch (lhs, rhs) { case (nil, nil): true; case (let lhs?, let rhs?): lhs.hasSameDetailPresentation(as: rhs); default: false }
            }).eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.scheduleUpdate() }
        observeDistinct(model.$errorState.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.scheduleUpdate() }
        update()
    }

    override func pageDidBecomeVisible() {
        model.setPresentationVisible(true, owner: presentationOwner)
        model.open()
    }

    override func pageDidBecomeHidden() {
        model.setPresentationVisible(false, owner: presentationOwner)
    }

    private func scheduleUpdate() {
        guard !updateScheduled else { return }
        updateScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.updateScheduled = false
            guard self.isViewLoaded, self.isPageVisible else { return }
            self.update()
        }
    }

    private func update() {
        let selected = model.presentation
        let ownsSelection = selected?.sourceMenu.selectedID == sourceID &&
            (lineID == nil || selected?.lineMenu.selectedID == lineID)
        let failure = ownsSelection ? model.actionError ?? model.observationError ??
            selected?.directory.error.map { FilmPlaybackError(code: $0) } : model.observationError
        syncErrorSource(
            "directory",
            message: failure?.code == "NO_VIDEO_SOURCES" ? nil : failure?.localizedDescription,
            token: failure?.code
        )
        guard let selected, ownsSelection, selected.directory.error == nil, !selected.directory.rawItems.isEmpty else {
            let loading = selected?.directory.loading == true
            let state = loading ? "loading" : selected?.noSources == true ? "暂无可用视频源"
                : selected?.directory.error.map { FilmPlaybackError(code: $0).localizedDescription } ?? "暂无目录内容"
            if displayedEntries != nil || displayedState != state {
                displayedEntries = nil
                displayedState = state
                applySections([SettingsListSection(id: "directory", rows: [
                    loading
                        ? SettingsListRow(id: "film.directory.state", accessory: .loading(accessibilityLabel: "加载中"), enabled: false)
                        : SettingsListRow(id: "film.directory.state", title: state, enabled: false),
                ])])
            }
            return
        }
        displayedState = nil
        let entries = FilmPlaybackDirectory(files: selected.directory.rawItems).children(at: path)
        let available = model.executionStage != nil && !model.restoringRead && !selected.noSources
        if entries == displayedEntries && playbackAvailable == available { return }
        displayedEntries = entries
        playbackAvailable = available
        let rows = entries.enumerated().map { index, entry -> SettingsListRow in
            switch entry {
            case .folder(let name):
                return SettingsListRow(
                    id: "film.directory.folder.\(index)",
                    title: name.isEmpty ? "/" : name,
                    accessory: .disclosure,
                    action: { [weak self] in
                        guard let self else { return }
                        let page = FilmDirectoryViewController(
                            model: model, sourceID: sourceID, lineID: lineID,
                            path: path + [name], themeProvider: themeProvider
                        )
                        page.onPresentPlayback = onPresentPlayback
                        navigationController?.pushViewController(page, animated: true)
                    }
                )
            case .file(let file):
                let displayTitle = file.fileName.isEmpty ? file.title : file.fileName
                return SettingsListRow(
                    id: "film.directory.file.\(file.id)",
                    title: displayTitle,
                    enabled: file.isPlayable && available,
                    action: { [weak self] in
                        guard let self, file.isPlayable else { return }
                        model.selectItem(file.id)
                        onPresentPlayback?()
                    }
                )
            }
        }
        applySections([SettingsListSection(
            id: "directory",
            rows: rows.isEmpty ? [SettingsListRow(id: "film.directory.empty", title: selected.noSources ? "暂无可用视频源" : "暂无目录内容", enabled: false)] : rows
        )])
    }
}
#endif
