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
                SettingsListRow(id: "settings.category.general", title: "通用",
                                accessory: .disclosure, action: { [weak self] in self?.openGeneral?() }),
                SettingsListRow(id: "settings.category.music", title: "音乐",
                                accessory: .disclosure, action: { [weak self] in self?.openMusic?() }),
                SettingsListRow(id: "settings.category.film", title: "影视",
                                accessory: .disclosure, action: { [weak self] in self?.openFilm?() }),
                SettingsListRow(id: "settings.category.novel", title: "小说",
                                accessory: .disclosure, action: { [weak self] in self?.openNovel?() }),
            ]),
        ]
        applySections(sections)
    }
}

extension MeowfilmSettingsViewController: DebugPageInspectable, DebugPageActionable {
    var debugPageStatus: DebugPageStatus {
        DebugPageStatus(
            target: "settings",
            moduleId: "settings",
            route: "settings",
            title: pageTitle ?? "设置",
            isBusy: false,
            settingsDomain: nil,
            settingsSection: nil
        )
    }

    func debugContent(maxItems: Int, includeRaw: Bool) -> DebugContentSnapshot {
        let rows: [DebugContentRow] = [
            .init(index: 0, id: "general", title: "通用", actions: ["open"]),
            .init(index: 1, id: "music", title: "音乐", actions: ["open"]),
            .init(index: 2, id: "film", title: "影视", actions: ["open"]),
            .init(index: 3, id: "novel", title: "小说", actions: ["open"]),
        ]
        return DebugContentSnapshot(
            target: "settings",
            kind: "settings",
            loading: false,
            rows: Array(rows.prefix(maxItems)),
            settings: .object([
                "domain": .string("settings"),
                "section": .string("root"),
                "sections": .array(["general", "music", "film", "novel"].map(DebugJSONValue.string)),
            ])
        )
    }

    func debugPerformAction(_ request: DebugActionRequest) async throws -> DebugJSONValue {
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
