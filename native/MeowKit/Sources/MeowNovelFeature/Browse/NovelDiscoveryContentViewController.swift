#if os(iOS)
import UIKit
import MeowUI

@MainActor
final class NovelDiscoveryContentViewController: PosterHomeViewController {
    private unowned let owner: NovelHomeViewController
    override var usesPageHeader: Bool { false }
    init(owner: NovelHomeViewController, themeProvider: any PageThemeProviding) {
        self.owner = owner
        super.init(configuration: PosterHomeConfiguration(pageAccessibilityID: "novel.home.content", collectionAccessibilityID: "novel.home.sections", moreIdentifierPrefix: "novel.home.more"), themeProvider: themeProvider)
    }
    override func didRequestRefresh() { owner.didRequestRefresh() }
    override func didDisplaySection(sectionID: String) { owner.didDisplaySection(sectionID: sectionID) }
    override func didTapSectionMore(sectionID: String) { owner.didTapSectionMore(sectionID: sectionID) }
    override func didSelectCard(inSection sectionID: String, cardID: String, index: Int) { owner.didSelectCard(inSection: sectionID, cardID: cardID, index: index) }
}
#endif
