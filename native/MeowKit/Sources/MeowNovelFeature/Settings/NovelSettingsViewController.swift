#if os(iOS)
import UIKit
import PhotosUI
import MeowUI

@MainActor
public final class NovelSettingsViewController: SettingsListViewController {
    public let feature: NovelFeature
    let tempRoot: URL
    public init(feature: NovelFeature, tempRoot: URL, themeProvider: any PageThemeProviding) { self.feature = feature; self.tempRoot = tempRoot; super.init(themeProvider: themeProvider); pageTitle = "小说设置" }
    public override func viewDidLoad() {
        super.viewDidLoad(); view.accessibilityIdentifier = "novel.settings"
        let rows = ["书源管理", "替换净化", "搜索净化"].enumerated().map { index, title in
            SettingsListRow(id: ["sources", "rules", "clean"][index], title: title, accessory: .disclosure) { [weak self] in
                guard let self else { return }
                let page: UIViewController
                switch index {
                case 0: page = NovelSourcesViewController(feature: feature, tempRoot: tempRoot, themeProvider: themeProvider)
                case 1: page = NovelRulesViewController(feature: feature, tempRoot: tempRoot, themeProvider: themeProvider)
                default: page = NovelSearchPurifyViewController(feature: feature, tempRoot: tempRoot, themeProvider: themeProvider)
                }
                navigationController?.pushViewController(page, animated: true)
            }
        }
        applySections([SettingsListSection(id: "main", rows: rows)])
    }
}
#endif
