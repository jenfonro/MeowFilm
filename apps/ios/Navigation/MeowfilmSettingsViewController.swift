#if os(iOS)
import UIKit
import MeowDebug
import MeowUI

/// App-level categories and general subpages are independent of either
/// business module's availability or page lifetime.
@MainActor
final class MeowfilmSettingsViewController: SettingsListViewController {
    override var pageChromePolicy: PageChromePolicy {
        PageChromePolicy(hidesDock: true, hidesMiniPlayer: true, isSettingsBranchRoot: true)
    }

    var openMusic: (() -> Void)?
    var openFilm: (() -> Void)?
    var openNovel: (() -> Void)?
    var openGeneral: (() -> Void)?

    override init(themeProvider: any PageThemeProviding) {
        super.init(themeProvider: themeProvider)
        pageTitle = "设置"
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        renderSections()
    }

    private func renderSections() {
        let sections: [SettingsListSection] = [
            SettingsListSection(id: "categories", rows: [
                SettingsListRow(id: "general", title: "通用",
                                accessory: .disclosure, action: { [weak self] in self?.openGeneral?() }),
                SettingsListRow(id: "music", title: "音乐",
                                accessory: .disclosure, action: { [weak self] in self?.openMusic?() }),
                SettingsListRow(id: "film", title: "影视",
                                accessory: .disclosure, action: { [weak self] in self?.openFilm?() }),
                SettingsListRow(id: "novel", title: "小说",
                                accessory: .disclosure, action: { [weak self] in self?.openNovel?() }),
            ]),
        ]
        applySections(sections)
    }
}

extension MeowfilmSettingsViewController: DebugSettingsListConfigurable {
    var debugSettingsSpec: DebugSettingsPageSpec { .init(target: "settings", moduleId: "settings", route: "settings", fallbackTitle: pageTitle ?? "设置", domain: nil, section: nil) }
    func debugSettingsPayload(maxItems: Int) -> [String: DebugJSONValue] {
        [
                "domain": .string("settings"),
                "section": .string("root"),
                "sections": .array(["general", "music", "film", "novel"].map(DebugJSONValue.string)),
            ]
    }
    func debugHandleExtraAction(_ request: DebugActionRequest) async throws -> DebugJSONValue? {
        switch request.action {
        case "list.item.invoke":
            let id = request.params["id"]?.stringValue
            let idx = request.params["index"]?.intValue
            switch (id, idx) {
            case ("general", _), (nil, 0): openGeneral?(); return .object(["opened": .string("settings.general")])
            case ("music", _), (nil, 1): openMusic?(); return .object(["opened": .string("settings.music")])
            case ("film", _), (nil, 2): openFilm?(); return .object(["opened": .string("settings.film")])
            case ("novel", _), (nil, 3): openNovel?(); return .object(["opened": .string("settings.novel")])
            default: throw DebugAPIError.invalidArgument("Unknown settings item")
            }
        default:
            throw DebugAPIError.invalidArgument("Unsupported action '\(request.action)' on MeowfilmSettingsViewController")
        }
    }
}
#endif
