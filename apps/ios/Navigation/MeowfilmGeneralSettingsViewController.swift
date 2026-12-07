import UIKit
import MeowDebug
import MeowUI

@MainActor
final class MeowfilmGeneralSettingsViewController: SettingsListViewController {
    var openPreferences: (() -> Void)?
    var openCache: (() -> Void)?
    var openDataManagement: (() -> Void)?

    override init(themeProvider: any PageThemeProviding) {
        super.init(themeProvider: themeProvider)
        pageTitle = "通用"
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        applySections([
            SettingsListSection(id: "general", rows: [
                SettingsListRow(id: "settings.preferences", title: "偏好设置", accessory: .disclosure,
                                action: { [weak self] in self?.openPreferences?() }),
                SettingsListRow(id: "settings.cache", title: "缓存管理", accessory: .disclosure,
                                action: { [weak self] in self?.openCache?() }),
                SettingsListRow(id: "settings.dataManagement", title: "数据管理", accessory: .disclosure,
                                action: { [weak self] in self?.openDataManagement?() }),
            ]),
        ])
    }
}

extension MeowfilmGeneralSettingsViewController: DebugPageInspectable, DebugPageActionable {
    var debugPageStatus: DebugPageStatus {
        DebugPageStatus(target: "settings.general", moduleId: "settings", route: "settings.general",
                        title: pageTitle ?? "通用", isBusy: false, settingsDomain: "general", settingsSection: "root")
    }

    func debugContent(maxItems: Int, includeRaw: Bool) -> DebugContentSnapshot {
        DebugContentSnapshot(target: "settings.general", kind: "settings", loading: false, rows: Array([
            DebugContentRow(index: 0, id: "appearance", title: "偏好设置", actions: ["open"]),
            DebugContentRow(index: 1, id: "cache", title: "缓存管理", actions: ["open"]),
            DebugContentRow(index: 2, id: "data", title: "数据管理", actions: ["open"]),
        ].prefix(maxItems)), settings: .object([
            "domain": .string("general"), "section": .string("root"),
            "sections": .array(["appearance", "cache", "data"].map(DebugJSONValue.string)),
        ]))
    }

    func debugPerformAction(_ request: DebugActionRequest) async throws -> DebugJSONValue {
        guard request.action == "list.item.invoke" else {
            throw DebugAPIError.invalidArgument("Unsupported action '\(request.action)' on general settings")
        }
        switch (request.params["id"]?.stringValue, request.params["index"]?.intValue) {
        case ("appearance", _), (nil, 0):
            openPreferences?()
            return .object(["opened": .string("settings.general.appearance")])
        case ("cache", _), (nil, 1):
            openCache?()
            return .object(["opened": .string("settings.general.cache")])
        case ("data", _), (nil, 2):
            openDataManagement?()
            return .object(["opened": .string("settings.general.data")])
        default: throw DebugAPIError.invalidArgument("Unknown general settings item")
        }
    }
}
