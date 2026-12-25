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
    weak var platformPage: MusicSearchPlatformsViewController?
    private var steppers: [String: MusicSearchSettingsStepper] = [:]

    init(themeProvider: any PageThemeProviding, store: MusicSearchPreferencesStore) {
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
        let controller = MusicSearchPlatformsViewController(store: store, kind: kind, themeProvider: themeProvider)
        platformPage = controller
        navigationController?.pushViewController(controller, animated: true)
    }
}

@MainActor
final class MusicSearchPlatformsViewController: SettingsListViewController {
    let store: MusicSearchPreferencesStore
    let kind: MusicSearchSettingsKind
    var order: [MusicPlatformID]
    private var mutationTask: Task<Void, Never>?
    private var observations: Set<AnyCancellable> = []

    init(store: MusicSearchPreferencesStore, kind: MusicSearchSettingsKind, themeProvider: any PageThemeProviding) {
        self.store = store
        self.kind = kind
        self.order = (kind == .songs ? store.preferences.songs : store.preferences.playlists).order
        super.init(themeProvider: themeProvider)
        pageTitle = kind.platformTitle
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.accessibilityIdentifier = "music.search.\(kind.rawValue).platformsWindow"
        table.accessibilityIdentifier = "music.search.\(kind.rawValue).platformTable"

        store.$preferences.dropFirst().removeDuplicates().receive(on: RunLoop.main).sink { [weak self] _ in
            self?.render()
        }.store(in: &observations)
        store.$persistenceError.dropFirst().removeDuplicates().receive(on: RunLoop.main).sink { [weak self] message in
            self?.syncErrorSource("search.platforms", message: message)
        }.store(in: &observations)
        syncErrorSource("search.platforms", message: store.persistenceError)
        render()
    }
    override func pageDidBecomeInactive() { observations.removeAll(); super.pageDidBecomeInactive() }

    private func syncOrderAndRender() {
        order = settings.order
        render()
    }

    private func render() {
        guard isViewLoaded else { return }
        let rows = order.map { platform in
            SettingsListRow(id: "music.search.\(kind.rawValue).platform.\(platform.rawValue)", title: platform.title,
                leadingIcon: .asset(platform.settingsLogoName), accessory: .toggle(isOn: settings.platforms.contains(platform), enabled: mutationTask == nil) { [weak self] in
                    self?.setEnabled(platform, enabled: $0)
                }, canMove: true)
        }
        applySections([SettingsListSection(id: "platforms", rows: rows)])
        table.setEditing(true, animated: false)
    }


    var settings: MusicSearchPreferences.Kind {
        kind == .songs ? store.preferences.songs : store.preferences.playlists
    }
    private func savePlatforms(_ platforms: [MusicPlatformID]) -> Task<Void, Never> {
        let task = Task { [self] in
            var value = store.preferences
            if kind == .songs { value.songs.platforms = platforms; value.songs.order = self.order }
            else { value.playlists.platforms = platforms; value.playlists.order = self.order }
            let saved = await store.update(value)
            mutationTask = nil
            if !saved { syncErrorSource("search.platforms", message: store.persistenceError) }
            if isPageActive { syncOrderAndRender() }
        }
        mutationTask = task
        return task
    }

    @discardableResult
    func movePlatform(from source: Int, to destination: Int) -> Task<Void, Never>? {
        guard mutationTask == nil, isPageActive,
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
        guard isPageActive, mutationTask == nil else { return nil }
        let updated = order.filter { $0 == platform ? enabled : settings.platforms.contains($0) }
        return savePlatforms(updated)
    }

    override var allowsRowReordering: Bool { true }
    override func didMoveRow(from sourceIndexPath: IndexPath, to destinationIndexPath: IndexPath) {
        guard order.indices.contains(sourceIndexPath.row), destinationIndexPath.row <= order.count else { return }
        let value = order.remove(at: sourceIndexPath.row)
        order.insert(value, at: min(destinationIndexPath.row, order.count))
        _ = savePlatforms(settings.platforms)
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
