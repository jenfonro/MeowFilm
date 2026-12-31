#if os(iOS)
import UIKit
import MeowDebug
import MeowUI

@MainActor
final class MeowfilmGeneralSettingsViewController: SettingsListViewController {
    var openPreferences: (() -> Void)?
    var openCache: (() -> Void)?
    var openDataManagement: (() -> Void)?
    var openSync: (() -> Void)?

    override init(themeProvider: any PageThemeProviding) {
        super.init(themeProvider: themeProvider)
        pageTitle = "通用"
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        applySections([
            SettingsListSection(id: "general", rows: [
                SettingsListRow(id: "appearance", title: "偏好设置", accessory: .disclosure,
                                action: { [weak self] in self?.openPreferences?() }),
                SettingsListRow(id: "cache", title: "缓存管理", accessory: .disclosure,
                                action: { [weak self] in self?.openCache?() }),
                SettingsListRow(id: "data", title: "数据管理", accessory: .disclosure,
                                action: { [weak self] in self?.openDataManagement?() }),
                SettingsListRow(id: "sync", title: "云同步", accessory: .disclosure,
                                action: { [weak self] in self?.openSync?() }),
            ]),
        ])
    }
}

extension MeowfilmGeneralSettingsViewController: DebugSettingsListConfigurable {
    var debugSettingsSpec: DebugSettingsPageSpec { .init(target: "settings.general", moduleId: "settings", route: "settings.general", fallbackTitle: pageTitle ?? "通用", domain: "general", section: "root") }
    func debugSettingsPayload(maxItems: Int) -> [String: DebugJSONValue] {
        [
            "domain": .string("general"), "section": .string("root"),
            "sections": .array(["appearance", "cache", "data", "sync"].map(DebugJSONValue.string)),
        ]
    }
    func debugHandleExtraAction(_ request: DebugActionRequest) async throws -> DebugJSONValue? {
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
        case ("sync", _), (nil, 3):
            openSync?()
            return .object(["opened": .string("settings.general.sync")])
        default: throw DebugAPIError.invalidArgument("Unknown general settings item")
        }
    }
}
#endif
