#if os(iOS)
import Combine
import MeowUI
import UIKit

@MainActor
public final class MusicAppearanceSettingsViewController: SettingsListViewController {
    let appearance: MusicAppearancePreferencesStore

    public init(store: MusicAppearancePreferencesStore, themeProvider: any PageThemeProviding) {
        appearance = store
        super.init(themeProvider: themeProvider)
        pageTitle = "偏好设置"
    }
    public override func viewDidLoad() {
        super.viewDidLoad()
        observeDistinct(appearance.$preferences.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }
        render()
    }
    func render() {
        let value = appearance.preferences
        applySections([SettingsListSection(id: "main", rows: [
            SettingsListRow(id: "settings.colors", title: "配色设置",
                accessory: .value(value.colorMode == .fixed ? value.colorPalette.title : value.colorMode.title, disclosure: true),
                action: { [weak self] in self?.showColors() })
        ])])
    }
    func showColors() {
        navigationController?.pushViewController(MusicColorSettingsViewController(store: appearance, themeProvider: themeProvider), animated: true)
    }
}

@MainActor
final class MusicColorSettingsViewController: SettingsListViewController {
    let store: MusicAppearancePreferencesStore
    init(store: MusicAppearancePreferencesStore, themeProvider: any PageThemeProviding) {
        self.store = store
        super.init(themeProvider: themeProvider)
        pageTitle = "配色设置"
    }
    override func viewDidLoad() {
        super.viewDidLoad()
        observeDistinct(store.$preferences.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }
        observeDistinct(store.$persistenceError.eraseToAnyPublisher(), whenVisible: true) { [weak self] message in
            self?.syncErrorSource("appearance", message: message)
        }
        render()
    }
    func render() {
        let value = store.preferences
        let menu = UIMenu(options: .singleSelection, children: MusicColorMode.allCases.map { mode in
            UIAction(title: mode.title, state: value.colorMode == mode ? .on : .off) { [weak self, weak store] _ in
                Task { [weak self, weak store] in guard let store else { return }; if await !store.set(\.colorMode, mode) { self?.render() } }
            }
        })
        var sections = [SettingsListSection(id: "mode", rows: [
            SettingsListRow(id: "settings.colors.mode", title: "主题模式", accessory: .menu(title: value.colorMode.title, menu: menu))
        ])]
        if value.colorMode == .fixed {
            var rows = PageColorway.allCases.map { palette in
                SettingsListRow(id: "music.settings.palette." + palette.rawValue, title: palette.title,
                    accessory: value.colorPalette == .preset(palette) ? .checkmark : .none,
                    action: { [weak self, weak store] in Task { [weak self, weak store] in guard let store else { return }; if await !store.selectFixedPalette(.preset(palette)) { self?.render() } } })
            }
            let custom = if case .custom = value.colorPalette { true } else { false }
            rows.append(SettingsListRow(id: "settings.colors.custom", title: "自定义颜色", accessory: custom ? .checkmark : .none,
                action: { [weak self] in self?.showCustomColor() }))
            sections.append(SettingsListSection(id: "palettes", title: "固定配色", rows: rows))
        }
        applySections(sections)
    }
    func showCustomColor() {
        let navigation = UINavigationController(rootViewController: MusicCustomColorPickerController(store: store))
        let appearance = UINavigationBarAppearance()
        appearance.configureWithDefaultBackground()
        let regular: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 17, weight: .regular)]
        appearance.titleTextAttributes = regular
        let button = UIBarButtonItemAppearance(style: .plain)
        for state in [button.normal, button.highlighted, button.disabled] { state.titleTextAttributes = regular }
        appearance.buttonAppearance = button
        appearance.doneButtonAppearance = button
        navigation.navigationBar.standardAppearance = appearance
        navigation.navigationBar.scrollEdgeAppearance = appearance
        navigation.navigationBar.compactAppearance = appearance
        navigation.modalPresentationStyle = .pageSheet
        presentPageModal(navigation)
    }
}

@MainActor
final class MusicCustomColorPickerController: UIColorPickerViewController, UIColorPickerViewControllerDelegate {
    let store: MusicAppearancePreferencesStore
    private var finished = false
    private var committing = false
    init(store: MusicAppearancePreferencesStore) {
        self.store = store
        super.init()
        selectedColor = UIColor(store.preferences.colorPalette.baseColor)
        supportsAlpha = false
        delegate = self
        title = "自定义颜色"
        navigationItem.leftBarButtonItem = UIBarButtonItem(title: "取消", style: .plain, target: self, action: #selector(cancel))
        navigationItem.rightBarButtonItem = UIBarButtonItem(title: "完成", style: .plain, target: self, action: #selector(commit))
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        preview()
    }
    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if !finished { store.endColorPreview() }
    }
    func colorPickerViewController(_ viewController: UIColorPickerViewController, didSelect color: UIColor, continuously: Bool) { preview() }
    func colorPickerViewControllerDidFinish(_ viewController: UIColorPickerViewController) { cancel() }
    private var rgb: UInt32 {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        selectedColor.getRed(&r, green: &g, blue: &b, alpha: &a)
        func byte(_ value: CGFloat) -> UInt32 { UInt32((min(1, max(0, value)) * 255).rounded()) }
        return byte(r) << 16 | byte(g) << 8 | byte(b)
    }
    private func preview() { store.previewFixedColor(rgb) }
    @objc func cancel() {
        finished = true
        store.endColorPreview()
        (navigationController ?? self).dismissSelf(animated: true)
    }
    @objc func commit() {
        guard !committing else { return }
        committing = true
        let selected = rgb
        Task { [self] in
            defer { committing = false }
            guard await store.selectFixedPalette(.custom(selected)) else {
                store.endColorPreview()
                _ = presentPageAlert(title: "音乐偏好保存失败", message: store.persistenceError ?? "音乐偏好保存失败", actions: [PageAlertAction(title: "知道了", style: .cancel)])
                return
            }
            cancel()
        }
    }
}
#endif
