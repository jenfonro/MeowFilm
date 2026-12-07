#if os(iOS)
import UIKit
import PhotosUI
import MeowUI

@MainActor
final class NovelChoiceList: SettingsListViewController {
    init(title: String, choices: [String], themeProvider: any PageThemeProviding, choose: @escaping (Int) -> Void) {
        super.init(themeProvider: themeProvider); pageTitle = title
        let rows = choices.enumerated().map { index, value in
            SettingsListRow(id: "novel.choice.\(index)", title: value, accessory: .disclosure) { [weak self] in
                choose(index); self?.navigationController?.popViewController(animated: true)
            }
        }
        applySections([SettingsListSection(id: "main", rows: rows)])
    }
}
#endif
