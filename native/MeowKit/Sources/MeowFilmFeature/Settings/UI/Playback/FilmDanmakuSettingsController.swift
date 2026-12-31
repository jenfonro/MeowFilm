#if os(iOS)
import UIKit
import Combine
import MeowUI

@MainActor
extension FilmDanmakuPreferencesStore {
    typealias Flag = WritableKeyPath<FilmDanmakuPreferences, Bool>
    typealias Choice = WritableKeyPath<FilmDanmakuPreferences, Int>
    static let flags: [(String, String, Flag)] = [
        ("enabled", "开启弹幕", \.enabled), ("fixed", "屏蔽固定", \.blockFixed),
        ("scroll", "屏蔽滚动", \.blockScroll), ("color", "屏蔽彩色", \.blockColor),
        ("advanced", "屏蔽高级", \.blockAdvanced), ("repeat", "屏蔽计数", \.blockRepeatCount)
    ]
    static let choices: [(String, String, Choice, [Int])] = [
        ("area", "显示区域", \.displayArea, [25, 50, 75, 100]),
        ("opacity", "不透明度", \.opacity, Array(stride(from: 10, through: 100, by: 10))),
        ("size", "字号", \.fontScale, [75, 85, 100, 115, 130])
    ]
}

@MainActor
final class FilmDanmakuSettingsController: SettingsListViewController {
    private let owner: FilmDanmakuPreferencesStore
    init(owner: FilmDanmakuPreferencesStore, themeProvider: any PageThemeProviding) {
        self.owner = owner
        super.init(themeProvider: themeProvider)
        pageTitle = "弹幕设置"
    }
    override func viewDidLoad() {
        super.viewDidLoad()
        observeDistinct(owner.$preferences.eraseToAnyPublisher(), immediateOnMain: false, whenVisible: true) { [weak self] _ in self?.render() }
        observeDistinct(owner.$personMask.eraseToAnyPublisher(), immediateOnMain: false, whenVisible: true) { [weak self] _ in self?.render() }
        observeDistinct(owner.$failure.eraseToAnyPublisher(), whenVisible: true) { [weak self] message in
            self?.syncErrorSource("film.danmaku", message: message)
        }
        render()
    }
    private func render() {
        let owner = self.owner
        var rows = FilmDanmakuPreferencesStore.flags.map { id, title, path in
            SettingsListRow(id: "film.danmaku." + id, title: title,
                accessory: .toggle(isOn: owner.preferences[keyPath: path], enabled: true) { value in
                    owner.change { $0[keyPath: path] = value }
                })
        }
        rows.insert(SettingsListRow(id: "film.danmaku.personMask", title: "智能防挡人像",
            accessory: .toggle(isOn: owner.personMask, enabled: true) { owner.setPersonMask($0) }), at: 1)
        for (id, title, path, options) in FilmDanmakuPreferencesStore.choices {
            let value = owner.preferences[keyPath: path]
            let menu = PageMenu(items: options.map { option in
                let key = "film.danmaku.\(id).\(option)"
                return PageMenuItem(title: "\(option)%", id: key, isSelected: option == value,
                    isEnabled: true, accessibilityIdentifier: key) {
                    owner.change { $0[keyPath: path] = option }
                }
            })
            rows.append(SettingsListRow(id: "film.danmaku." + id, title: title,
                accessory: .menu(title: "\(value)%", menu: menu, enabled: true)))
        }
        applySections([SettingsListSection(id: "film.danmaku", rows: rows)])
    }
}
#endif
