#if os(iOS)
import MeowMusicPlatform
import MeowMusicNativeService
import MeowContracts
import UIKit
import Combine
import MeowUI

enum MusicSearchSettingsKind: String, CaseIterable {
    case songs, playlists

    var platformTitle: String { self == .songs ? "歌曲搜索平台设置" : "歌单搜索平台设置" }
    var advancedTitle: String { self == .songs ? "歌曲搜索高级设置" : "歌单搜索高级设置" }
}

@MainActor
final class MusicSearchSettingsViewController: SettingsListViewController {
    let store: MusicSearchPreferencesStore
    private let appearance: MusicAppearancePreferencesStore
    weak var platformWindow: MusicSearchPlatformsViewController?
    private var steppers: [String: MusicSearchSettingsStepper] = [:]

    init(appearance: MusicAppearancePreferencesStore, themeProvider: any PageThemeProviding, store: MusicSearchPreferencesStore) {
        self.appearance = appearance
        self.store = store
        super.init(themeProvider: themeProvider)
        pageTitle = "搜索设置"
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        observeDistinct(store.$preferences.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }
        observeDistinct(store.$persistenceError.eraseToAnyPublisher(), whenVisible: true) { [weak self] in
            self?.syncErrorSource("search.preferences", message: $0)
        }
        render()
    }
    override func pageDidBecomeInactive() {
        if let window = platformWindow { dismissPageModal(window, animated: false) }
        super.pageDidBecomeInactive()
    }

    private func render() {
        guard isViewLoaded else { return }
        var sections = [
            SettingsListSection(id: "general", rows: [
                SettingsListRow(id: "music.search.searchPlaylists", title: "搜索歌曲同时搜索歌单",
                    accessory: .toggle(isOn: store.preferences.searchPlaylists) { [weak self] value in
                        Task { await self?.save { $0.searchPlaylists = value } }
                    })
            ]),
            SettingsListSection(id: "platforms", rows: MusicSearchSettingsKind.allCases.map { kind in
                SettingsListRow(id: "music.search.\(kind.rawValue).platforms", title: kind.platformTitle,
                    accessory: .disclosure, action: { [weak self] in self?.openPlatforms(kind) })
            })
        ]
        for kind in MusicSearchSettingsKind.allCases {
            let rows = [
                stepperRow("单次请求页数", kind: kind, field: \.pages, name: "pages", maximum: Int.max),
                stepperRow("平台并发数", kind: kind, field: \.concurrency, name: "concurrency", maximum: Int.max),
                stepperRow("结果缓存（分钟）", kind: kind, field: \.cacheMinutes, name: "cacheMinutes",
                           maximum: 1440),
            ]
            sections.append(SettingsListSection(id: "music.search.\(kind.rawValue).advanced", title: kind.advancedTitle, rows: rows))
        }
        applySections(sections)
    }

    private func stepperRow(_ title: String, kind: MusicSearchSettingsKind,
                            field: WritableKeyPath<MusicSearchPreferences.Kind, Int>, name: String, maximum: Int) -> SettingsListRow {
        let id = "music.search.\(kind.rawValue).\(name)"
        let control: MusicSearchSettingsStepper
        if let existing = steppers[id] { control = existing }
        else {
            control = MusicSearchSettingsStepper(title: title, maximum: maximum) { [weak self] next in
                guard let self else { return }
                Task {
                    await self.save {
                        if kind == .songs { $0.songs[keyPath: field] = next }
                        else { $0.playlists[keyPath: field] = next }
                    }
                }
            }
            steppers[id] = control
        }
        let value = (kind == .songs ? store.preferences.songs : store.preferences.playlists)[keyPath: field]
        control.configure(value)
        return SettingsListRow(id: id, embeddedContent: control)
    }

    @discardableResult
    func save(_ change: (inout MusicSearchPreferences) -> Void) async -> Bool {
        var value = store.preferences
        change(&value)
        let saved = await store.update(value)
        if !saved {
            render()
            enqueueError(store.persistenceError)
        }
        return saved
    }

    func openPlatforms(_ kind: MusicSearchSettingsKind) {
        let controller = MusicSearchPlatformsViewController(store: store, kind: kind, appearance: appearance, themeProvider: themeProvider)
        platformWindow = controller
        if !presentPageModal(controller) { platformWindow = nil }
    }
}

@MainActor
final class MusicSearchPlatformsViewController: FloatingCardDialogController, UITableViewDelegate {
    private final class DataSource: UITableViewDiffableDataSource<Int, MusicPlatformID> {
        weak var owner: MusicSearchPlatformsViewController?

        override func tableView(_ tableView: UITableView, canEditRowAt indexPath: IndexPath) -> Bool { owner?.isActive == true }
        override func tableView(_ tableView: UITableView, canMoveRowAt indexPath: IndexPath) -> Bool { owner?.isActive == true }

        override func tableView(_ tableView: UITableView, moveRowAt sourceIndexPath: IndexPath,
                                to destinationIndexPath: IndexPath) {
            owner?.movePlatform(from: sourceIndexPath.row, to: destinationIndexPath.row)
        }
    }

    let store: MusicSearchPreferencesStore
    let kind: MusicSearchSettingsKind
    var order: [MusicPlatformID]
    private var mutationTask: Task<Void, Never>?
    private var isActive = true
    private var observations: Set<AnyCancellable> = []
    private let table = UITableView(frame: .zero, style: .plain)
    private var projection = IndexedDiffableProjection<Int, MusicPlatformID, MusicPlatformID>()
    private var dataSource: DataSource!

    init(store: MusicSearchPreferencesStore, kind: MusicSearchSettingsKind,
         appearance: MusicAppearancePreferencesStore, themeProvider: any PageThemeProviding) {
        self.store = store
        self.kind = kind
        let enabled = (kind == .songs ? store.preferences.songs : store.preferences.playlists).platforms
        self.order = enabled + MusicPlatformID.allCases.filter { !enabled.contains($0) }
        super.init(title: kind.platformTitle, themeProvider: themeProvider)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.accessibilityIdentifier = "music.search.\(kind.rawValue).platformsWindow"
        table.backgroundColor = .clear
        table.separatorStyle = .none
        table.isScrollEnabled = false
        table.rowHeight = SettingsVisualMetrics.rowHeight
        table.estimatedRowHeight = SettingsVisualMetrics.rowHeight
        table.contentInsetAdjustmentBehavior = .never
        table.delegate = self
        table.register(SettingsTableCell.self, forCellReuseIdentifier: SettingsTableCell.reuseIdentifier)
        table.accessibilityIdentifier = "music.search.\(kind.rawValue).platformTable"
        table.heightAnchor.constraint(equalToConstant: SettingsVisualMetrics.rowHeight * CGFloat(MusicPlatformID.allCases.count)).isActive = true
        addBodyView(table)

        dataSource = DataSource(tableView: table) { [weak self] tableView, indexPath, platform in
            let cell = tableView.dequeueReusableCell(withIdentifier: SettingsTableCell.reuseIdentifier, for: indexPath) as! SettingsTableCell
            self?.configure(cell: cell, platform: platform, index: indexPath.row)
            return cell
        }
        dataSource.owner = self
        dataSource.defaultRowAnimation = .none
        table.setEditing(true, animated: false)

        store.$preferences.dropFirst().removeDuplicates().receive(on: RunLoop.main).sink { [weak self] _ in
            self?.syncOrderAndRender()
        }.store(in: &observations)
        store.$persistenceError.dropFirst().removeDuplicates().receive(on: RunLoop.main).sink { [weak self] message in
            self?.setErrorMessage(message)
        }.store(in: &observations)
        setErrorMessage(store.persistenceError)
        syncOrderAndRender()
    }

    override func dialogWillClose() {
        super.dialogWillClose()
        isActive = false
        observations.removeAll()
    }

    override func applyTheme() {
        super.applyTheme()
        guard isViewLoaded, dataSource != nil else { return }
        for indexPath in table.indexPathsForVisibleRows ?? [] {
            guard let platform = dataSource.itemIdentifier(for: indexPath),
                  let cell = table.cellForRow(at: indexPath) as? SettingsTableCell else { continue }
            configure(cell: cell, platform: platform, index: indexPath.row)
        }
    }

    private func syncOrderAndRender() {
        guard isViewLoaded, dataSource != nil else { return }
        if mutationTask == nil {
            let enabled = (kind == .songs ? store.preferences.songs : store.preferences.playlists).platforms
            if order.filter({ enabled.contains($0) }) != enabled {
                order = enabled + order.filter { !enabled.contains($0) }
            }
        }
        let update = projection.update(section: 0, items: order, id: { $0 })
        let applied = dataSource.applyIfNeeded(update, animatingDifferences: false)
        if !applied { applyTheme() }
    }

    private func configure(cell: SettingsTableCell, platform: MusicPlatformID, index: Int) {
        let enabled = settings.platforms.contains(platform)
        let row = SettingsListRow(id: "music.search.\(kind.rawValue).platform.\(platform.rawValue)",
            title: platform.title, leadingIcon: .asset(platform.settingsLogoName),
            accessory: .toggle(isOn: enabled, enabled: mutationTask == nil) { [weak self] in
                self?.setEnabled(platform, enabled: $0)
            }, canMove: true)
        cell.configure(row: row, theme: theme, first: index == 0, last: index == order.count - 1)
    }

    var settings: MusicSearchPreferences.Kind {
        kind == .songs ? store.preferences.songs : store.preferences.playlists
    }
    private func savePlatforms(_ platforms: [MusicPlatformID]) -> Task<Void, Never> {
        let task = Task { [self] in
            var value = store.preferences
            if kind == .songs { value.songs.platforms = platforms }
            else { value.playlists.platforms = platforms }
            let saved = await store.update(value)
            mutationTask = nil
            if !saved { setErrorMessage(store.persistenceError) }
            if isActive { syncOrderAndRender() }
        }
        mutationTask = task
        return task
    }

    @discardableResult
    func movePlatform(from source: Int, to destination: Int) -> Task<Void, Never>? {
        guard isActive, mutationTask == nil, table.window != nil,
              order.indices.contains(source), order.indices.contains(destination) else { return nil }
        let platform = order.remove(at: source)
        order.insert(platform, at: destination)
        let updated = order.filter { settings.platforms.contains($0) }
        let task = savePlatforms(updated)
        syncOrderAndRender()
        return task
    }

    @discardableResult
    func setEnabled(_ platform: MusicPlatformID, enabled: Bool) -> Task<Void, Never>? {
        guard isActive, mutationTask == nil, table.window != nil else { return nil }
        let updated = order.filter { $0 == platform ? enabled : settings.platforms.contains($0) }
        return savePlatforms(updated)
    }

    func tableView(_ tableView: UITableView, editingStyleForRowAt indexPath: IndexPath) -> UITableViewCell.EditingStyle {
        .none
    }

    func tableView(_ tableView: UITableView, shouldIndentWhileEditingRowAt indexPath: IndexPath) -> Bool {
        false
    }
}

@MainActor
private final class MusicSearchSettingsStepper: UIView, PageThemeable {
    private let label = UILabel()
    private let stepper = UIStepper()
    private let valueLabel = UILabel()

    init(title: String, maximum: Int, changed: @escaping @MainActor (Int) -> Void) {
        super.init(frame: .zero)
        label.text = title
        label.font = .systemFont(ofSize: 17, weight: .regular)
        label.numberOfLines = 0
        valueLabel.font = .systemFont(ofSize: 14, weight: .regular)
        stepper.minimumValue = 1
        stepper.maximumValue = Double(maximum)
        stepper.accessibilityLabel = title
        stepper.addAction(UIAction { [weak stepper] _ in
            if let stepper { changed(Int(stepper.value)) }
        }, for: .valueChanged)
        let stack = UIStackView(arrangedSubviews: [label, valueLabel, stepper])
        stack.alignment = .center
        stack.spacing = 12
        addSubview(stack)
        stack.pinEdges(to: self)
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(_ value: Int) {
        stepper.value = Double(value)
        valueLabel.text = String(value)
        stepper.accessibilityValue = String(value)
    }
    func applyTheme(_ theme: PageTheme) {
        label.textColor = UIColor(theme.settings.ink)
        valueLabel.textColor = UIColor(theme.settings.muted)
        stepper.tintColor = UIColor(theme.settings.accent)
    }
}
#endif
