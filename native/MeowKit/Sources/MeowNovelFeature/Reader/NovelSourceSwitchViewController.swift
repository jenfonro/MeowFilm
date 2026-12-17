#if os(iOS)
import UIKit
import Combine
import MeowUI

@MainActor
final class NovelSourceSwitchViewController: PageViewController {
    private let session: NovelReadingSession
    private let content: NovelSearchResultsContent
    init(session: NovelReadingSession, themeProvider: any PageThemeProviding) {
        self.session = session
        content = NovelSearchResultsContent(feature: session.feature, themeProvider: themeProvider, matchingBook: session.book)
        super.init(themeProvider: themeProvider); pageTitle = "换源"
    }
    override func viewDidLoad() {
        super.viewDidLoad()
        addChild(content); view.addSubview(content.view); content.view.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([content.view.topAnchor.constraint(equalTo: contentTopAnchor), content.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            content.view.leadingAnchor.constraint(equalTo: view.leadingAnchor), content.view.trailingAnchor.constraint(equalTo: view.trailingAnchor)])
        content.didMove(toParent: self)
        content.onSelect = { [weak self] book in
            guard let self else { return }; session.switchSource(book); navigationController?.popViewController(animated: true)
        }
        content.applyTheme(theme)
    }
    override func applyTheme() {
        super.applyTheme()
        content.applyTheme(theme)
    }
    override func pageDidBecomeActive() {
        content.submit(session.book.name)
    }
    override func pageDidBecomeHidden() { guard !isCoveredByOwnedNovelWeb(session.feature) else { return }; content.cancel() }
    override func pageDidBecomeInactive() { content.close() }
}
#endif
