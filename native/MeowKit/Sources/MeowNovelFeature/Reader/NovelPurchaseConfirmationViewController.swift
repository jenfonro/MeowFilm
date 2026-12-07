#if os(iOS)
import UIKit
import Combine
import MeowUI

@MainActor
final class NovelPurchaseConfirmationViewController: ManagementDialog {
    private let book: String, source: String, chapter: String

    init(book: String, source: String, chapter: String, themeProvider: any PageThemeProviding, confirm: @escaping () -> Void) {
        self.book = book; self.source = source; self.chapter = chapter
        super.init(title: "购买本章", action: "确认购买", themeProvider: themeProvider)
        accepted = confirm
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.accessibilityIdentifier = "novel.purchase"
        cardView.accessibilityIdentifier = "novel.purchase.panel"
        cancelButton.accessibilityIdentifier = "novel.purchase.cancel"
        acceptButton.accessibilityIdentifier = "novel.purchase.confirm"
        for text in [book, source, chapter] {
            let label = UILabel()
            label.text = text
            label.numberOfLines = 0
            label.font = .preferredFont(forTextStyle: .body)
            label.adjustsFontForContentSizeCategory = true
            addBodyView(label)
            registerPrimaryLabel(label)
        }
    }

    override var debugDialogMessage: String? { "\(book) · \(source) · \(chapter)" }
}
#endif
