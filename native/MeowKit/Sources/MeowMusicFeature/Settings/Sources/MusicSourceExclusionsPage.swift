#if os(iOS)
import MeowMusicPlatform
import MeowMusicNativeService
import MeowContracts
import UIKit
import Combine
import MeowUI

@MainActor
final class MusicSourceExclusionsState: ObservableObject {
    public struct ContentState: Equatable {
        public var rows: [MusicSourceExclusion] = []
        public var scripts: [MusicScriptSourceItem] = []
        public static func == (lhs: Self, rhs: Self) -> Bool {
            (lhs.rows == rhs.rows) &&
            (lhs.scripts == rhs.scripts)
        }
    }
    @Published private(set) var contentState = ContentState()
    public struct SelectionState: Equatable {
        public var song: String = ""
        public var provider: String = "official:"
        public var platform: String = "wy"
        public static func == (lhs: Self, rhs: Self) -> Bool {
            (lhs.song == rhs.song) &&
            (lhs.provider == rhs.provider) &&
            (lhs.platform == rhs.platform)
        }
    }
    @Published private(set) var selectionState = SelectionState()
    public struct ActivityState: Equatable {
        public var busy: Bool = false
        public static func == (lhs: Self, rhs: Self) -> Bool {
            (lhs.busy == rhs.busy)
        }
    }
    @Published private(set) var activityState = ActivityState()

    var rows: [MusicSourceExclusion] {
        get { contentState.rows }
        set { contentState.rows = newValue }
    }
    var scripts: [MusicScriptSourceItem] {
        get { contentState.scripts }
        set { contentState.scripts = newValue }
    }
    var song: String {
        get { selectionState.song }
        set { selectionState.song = newValue }
    }
    var provider: String {
        get { selectionState.provider }
        set { selectionState.provider = newValue }
    }
    var platform: String {
        get { selectionState.platform }
        set { selectionState.platform = newValue }
    }
    var busy: Bool {
        get { activityState.busy }
        set { activityState.busy = newValue }
    }
    weak var noticeHost: (any PageNoticeHost)?
    var visible = false
    let model: MusicViewModel
    init(model: MusicViewModel) { self.model = model }
    var service: MusicSourceResolutionService? { model.sourceResolutionService }
    func reload() async throws {
        guard let service else { throw MusicServiceError.unsupported }
        let rows = try await service.sourceExclusions()
        let scripts = (try? await model.scriptSources?.scriptSources()) ?? []
        try Task.checkCancellation()
        guard !model.isClosed else { throw MusicServiceError.staleAccess }
        self.rows = rows; self.scripts = scripts
        if !model.queue.contains(where: { $0.id == song }) { song = model.current?.id ?? model.queue.first?.id ?? "" }
        if provider != "official:", !scripts.contains(where: { $0.id == provider }) { provider = "official:" }
    }
}

@MainActor
final class MusicSourceExclusionsViewController: SettingsListViewController {
    private let state: MusicSourceExclusionsState

    init(model: MusicViewModel, appearance: MusicAppearancePreferencesStore, themeProvider: any PageThemeProviding) {
        state = MusicSourceExclusionsState(model: model)
        super.init(themeProvider: themeProvider)
        pageTitle = "错源管理"
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        observeDistinct(state.$contentState.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }
        observeDistinct(state.$selectionState.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }
        observeDistinct(state.$activityState.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }

        render()
    }

    override func pageDidBecomeVisible() {
        super.pageDidBecomeVisible()
        state.noticeHost = noticeHost; state.visible = true
        let state = self.state
        perform { try await state.reload() }
    }

    private func perform(_ work: @escaping @MainActor () async throws -> Void) {
        guard !state.busy, !state.model.isClosed else { return }
        state.busy = true
        Task { [self, state] in
            defer { state.busy = false }
            do {
                try await work()
                state.noticeHost?.clearNotice(key: "music.settings.exclusions")
            } catch {
                let message = MusicServiceError.sanitized(error).localizedDescription
                if state.visible { enqueueError(message) }
                else { state.noticeHost?.enqueueNotice(.init(key: "music.settings.exclusions", text: message, persistent: true)) }
            }
        }
    }

    override func pageDidBecomeHidden() { super.pageDidBecomeHidden(); state.visible = false }

    private func add() {
        let state = self.state
        guard let track = state.model.queue.first(where: { $0.id == state.song })?.track,
              let service = state.service else { return }
        let provider = state.provider, platform = state.platform
        perform {
            try await service.excludeSource(for: track.ref, provider: provider, platform: platform)
            try await state.reload()
        }
    }

    private func restore(_ id: String) {
        guard let service = state.service else { return }
        let state = self.state
        perform {
            try await service.restoreSourceExclusion(id: id)
            try await state.reload()
        }
    }

    private func render() {
        guard isViewLoaded else { return }
        let interactive = !state.busy && !state.model.isClosed

        let selectedSongTitle = state.model.queue
            .first { $0.id == state.song }
            .map { $0.track.title + " — " + $0.track.artist } ?? "无"
        let songMenu = UIMenu(options: .singleSelection, children: state.model.queue.map { entry in
            UIAction(
                title: entry.track.title + " — " + entry.track.artist,
                state: state.song == entry.id ? .on : .off
            ) { [weak state] _ in state?.song = entry.id }
        })

        let selectedProviderTitle = state.provider == "official:"
            ? "官方音源"
            : state.scripts.first { $0.id == state.provider }?.name ?? ""
        var providerActions: [UIMenuElement] = [
            UIAction(title: "官方音源", state: state.provider == "official:" ? .on : .off) { [weak state] _ in
                state?.provider = "official:"
            }
        ]
        providerActions += state.scripts.map { item in
            UIAction(title: item.name, state: state.provider == item.id ? .on : .off) { [weak state] _ in
                state?.provider = item.id
            }
        }
        let providerMenu = UIMenu(options: .singleSelection, children: providerActions)

        let selectedPlatformTitle = MusicPublicBrowsePlatform.allCases
            .first { $0.rawValue == state.platform }?.title ?? ""
        let platformMenu = UIMenu(options: .singleSelection, children: MusicPublicBrowsePlatform.allCases.map { p in
            UIAction(title: p.title, state: state.platform == p.rawValue ? .on : .off) { [weak state] _ in
                state?.platform = p.rawValue
            }
        })

        let addRows: [SettingsListRow] = [
            SettingsListRow(
                id: "music.exclusions.song",
                title: "歌曲",
                accessory: .menu(title: selectedSongTitle, menu: songMenu, enabled: interactive && !state.model.queue.isEmpty),
                enabled: interactive && !state.model.queue.isEmpty
            ),
            SettingsListRow(
                id: "music.exclusions.provider",
                title: "音源",
                accessory: .menu(title: selectedProviderTitle, menu: providerMenu, enabled: interactive),
                enabled: interactive
            ),
            SettingsListRow(
                id: "music.exclusions.platform",
                title: "平台",
                accessory: .menu(title: selectedPlatformTitle, menu: platformMenu, enabled: interactive),
                enabled: interactive
            ),
            SettingsListRow(
                id: "music.exclusions.add",
                title: "添加",
                enabled: interactive && !state.song.isEmpty,
                action: { [weak self] in self?.add() }
            ),
        ]

        let exclusionRows: [SettingsListRow]
        if state.rows.isEmpty {
            exclusionRows = [
                SettingsListRow(id: "music.exclusions.empty", title: "暂无错源", enabled: false)
            ]
        } else {
            exclusionRows = state.rows.map { row in
                SettingsListRow(
                    id: "music.exclusions.row.\(row.id)",
                    title: row.title + " — " + row.artist,
                    detail: exclusionLabel(row),
                    accessory: .action(title: "恢复", enabled: interactive) { [weak self] in
                        self?.restore(row.id)
                    },
                    enabled: interactive
                )
            }
        }

        applySections([
            SettingsListSection(id: "add", title: "添加错源", rows: addRows),
            SettingsListSection(id: "existing", title: "已排除", rows: exclusionRows),
        ])
    }

    private func exclusionLabel(_ row: MusicSourceExclusion) -> String {
        let platform = MusicPublicBrowsePlatform(rawValue: row.platform)?.title ?? row.platform
        switch row.scope {
        case .providerPlatform: return providerName(row) + " · " + platform + " · 全部录音"
        case .recording:
            let name = row.provider.isEmpty ? platform : providerName(row) + " · " + platform
            return name + " · 单录音"
        }
    }

    private func providerName(_ row: MusicSourceExclusion) -> String {
        row.provider.hasPrefix("official:") ? "官方音源" : state.scripts.first { $0.id == row.provider }?.name ?? row.provider
    }
}
#endif
