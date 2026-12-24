#if os(iOS)
import UIKit
import MeowDebug
import MeowUI

@MainActor
final class MeowfilmLibraryViewController: PageViewController,
    PrimaryPageHeaderConfiguring
{
    enum Tab: Int, CaseIterable {
        case music = 0
        case film = 1
        case novel = 2

        var id: String {
            switch self {
            case .music: return "music"
            case .film: return "film"
            case .novel: return "novel"
            }
        }

        var title: String {
            switch self {
            case .music: return "音乐"
            case .film: return "影视"
            case .novel: return "小说"
            }
        }

        init?(identifier: String) {
            switch identifier.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "music", "音乐": self = .music
            case "film", "影视": self = .film
            case "novel", "小说": self = .novel
            default: return nil
            }
        }
    }

    private let trailingButtonsProvider: (@MainActor (Tab, UIViewController, PageViewController) -> [UIView])?
    private lazy var pages = RetainedPagesController(
        pageFactories: wrappedFactories,
        selectedIndex: selectedTab.rawValue,
        allowsHorizontalPaging: true
    )
    private let wrappedFactories: [@MainActor () -> UIViewController]
    private lazy var tabsView = PageUnderlineTabsView(fontSize: 17, indicatorTone: .ink, indicatorBottomInset: 4) { [weak self] index in
        guard let tab = Tab(rawValue: index) else { return }
        self?.selectTab(tab, animated: true)
    }
    private let onOpenSettings: (@MainActor () -> Void)?
    private lazy var settingsButton: PageHeaderButton = {
        let button = PageHeaderButton(image: PageIcon.image(.settings, size: 20), accessibilityLabel: "设置") { [weak self] in self?.onOpenSettings?() }
        button.accessibilityIdentifier = "app.settings"
        return button
    }()
    private weak var headerRef: PageHeaderView?
    private weak var headerHost: PageViewController?
    private var trailingButtonsByTab: [Tab: [UIView]] = [:]

    private(set) var selectedTab: Tab = .music

    var activeChildController: UIViewController? {
        pages.page(at: pages.selectedIndex)
    }

    init(
        pageFactories: [@MainActor () -> UIViewController],
        trailingButtonsProvider: (@MainActor (Tab, UIViewController, PageViewController) -> [UIView])? = nil,
        onOpenSettings: (@MainActor () -> Void)? = nil,
        themeProvider: any PageThemeProviding
    ) {
        precondition(pageFactories.count == Tab.allCases.count)
        self.trailingButtonsProvider = trailingButtonsProvider
        self.onOpenSettings = onOpenSettings
        final class WeakOwnerBox { weak var value: MeowfilmLibraryViewController? }
        let ownerBox = WeakOwnerBox()
        self.wrappedFactories = pageFactories.map { factory in
            { [ownerBox] in
                let child = factory()
                if let page = child as? PageViewController {
                    page.lifetimeOwner = ownerBox.value
                    page.noticeHost = ownerBox.value?.noticeHost
                    page.embedsInParentHeader = true
                }
                return child
            }
        }
        super.init(themeProvider: themeProvider)
        ownerBox.value = self
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.accessibilityIdentifier = "app.library.pager"
        tabsView.titles = Tab.allCases.map(\.title)
        tabsView.itemAccessibilityIdentifiers = Tab.allCases.map { "app.library.tab.\($0.id)" }
        tabsView.accessibilityIdentifier = "app.library.tabs"
        tabsView.applyTheme(theme)
        tabsView.setPosition(CGFloat(selectedTab.rawValue))

        pages.noticeHost = noticeHost
        pages.onScrollProgress = { [weak self] progress in
            self?.tabsView.setPosition(progress)
        }
        pages.willSelect = { [weak self] index, _ in
            guard let self, let tab = Tab(rawValue: index) else { return }
            self.selectedTab = tab

            self.updateHeaderTrailing()
        }
        pages.didSelect = { [weak self] index in
            guard let self, let tab = Tab(rawValue: index) else { return }
            self.selectedTab = tab
            self.tabsView.setPosition(CGFloat(tab.rawValue))
            self.updateHeaderTrailing()
        }
        addChild(pages)
        view.addSubview(pages.view)
        pages.view.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            pages.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            pages.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            pages.view.topAnchor.constraint(equalTo: contentTopAnchor),
            pages.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        pages.didMove(toParent: self)
        updateHeaderTrailing()
    }

    override func applyTheme() {
        super.applyTheme()
        guard isViewLoaded else { return }
        tabsView.applyTheme(theme)
    }

    override func pageDidBecomeInactive() {
        for tab in Tab.allCases {
            if let page = pages.page(at: tab.rawValue) {
                PageViewController.invalidatePages(in: page)
            }
        }
        super.pageDidBecomeInactive()
    }

    override func pageDidBecomeHidden() {
        tabsView.setPosition(CGFloat(selectedTab.rawValue))
        super.pageDidBecomeHidden()
    }

    func configurePrimaryHeader(
        _ header: PageHeaderView,
        title: String,
        host: PageViewController,
        openSearch: @escaping @MainActor () -> Void
    ) -> ((PageTheme) -> Void)? {
        headerRef = header
        headerHost = host
        header.setLeading(nil)
        header.setTitleView(tabsView)
        updateHeaderTrailing()
        return { [weak self] theme in
            self?.tabsView.applyTheme(theme)
        }
    }

    func selectTab(_ tab: Tab, animated: Bool = true) {
        selectedTab = tab

        updateHeaderTrailing()
        guard isViewLoaded else {
            tabsView.setPosition(CGFloat(tab.rawValue))
            return
        }
        pages.select(tab.rawValue, animated: animated)
    }

    private func updateHeaderTrailing() {
        guard let headerRef else { return }
        if let cached = trailingButtonsByTab[selectedTab] {
            headerRef.setTrailing(cached + (cached.contains(where: { $0 === settingsButton }) ? [] : [settingsButton]))
            return
        }
        if let provider = trailingButtonsProvider,
           let host = headerHost,
           let child = pages.page(at: selectedTab.rawValue) {
            let buttons = provider(selectedTab, child, host) + [settingsButton]
            trailingButtonsByTab[selectedTab] = buttons
            headerRef.setTrailing(buttons)
            return
        }
        headerRef.setTrailing([settingsButton])
    }

    nonisolated deinit {
        MainActor.assumeIsolated {
            for tab in Tab.allCases {
                if let page = pages.page(at: tab.rawValue) {
                    PageViewController.invalidatePages(in: page)
                }
            }
        }
    }
}

// MARK: - Debug Support

extension MeowfilmLibraryViewController: DebugPageInspectable, DebugPageActionable, DebugPageRefreshable {
    var debugPageStatus: DebugPageStatus {
        let childStatus = (activeChildController as? any DebugPageInspectable)?.debugPageStatus
        return DebugPageStatus(
            target: selectedTab == .music ? "music.library" : "library.\(selectedTab.id)",
            moduleId: selectedTab.id,
            route: "library/\(selectedTab.id)",
            title: "我的 · \(selectedTab.title)",
            isBusy: childStatus?.isBusy ?? false,
            statusText: childStatus?.statusText,
            isError: childStatus?.isError ?? false,
            errorText: childStatus?.errorText
        )
    }

    func debugContent(maxItems: Int, includeRaw: Bool) -> DebugContentSnapshot {
        let tabs = Tab.allCases.map { tab in
            DebugTabItem(
                group: "domain",
                index: tab.rawValue,
                id: tab.id,
                title: tab.title,
                selected: tab == selectedTab,
                enabled: true
            )
        }
        guard let inspectable = activeChildController as? any DebugPageInspectable else {
            return DebugContentSnapshot(target: debugPageStatus.target, kind: "empty", tabs: tabs)
        }
        let inner = inspectable.debugContent(maxItems: maxItems, includeRaw: includeRaw)
        return DebugContentSnapshot(
            target: debugPageStatus.target,
            kind: inner.kind,
            loading: inner.loading,
            error: inner.error,
            tabs: tabs,
            filters: inner.filters,
            sections: inner.sections,
            rows: inner.rows,
            hasMore: inner.hasMore,
            detail: inner.detail,
            player: inner.player,
            reader: inner.reader,
            settings: inner.settings,
            extra: ["selectedTab": .string(selectedTab.id)]
        )
    }

    func debugPerformAction(_ request: DebugActionRequest) async throws -> DebugJSONValue {
        if request.action == "tab.select" {
            let picked = try DebugLookup.item(request.params, in: Tab.allCases, label: "Library tab") { $0.id == $1 }
            selectTab(picked, animated: false)
            return .object(["group": .string("domain"), "selected": .string(picked.id)])
        }
        guard let actionable = activeChildController as? any DebugPageActionable else {
            throw DebugAPIError.invalidState("Active library tab does not support '\(request.action)'")
        }
        return try await actionable.debugPerformAction(request)
    }

    func debugRefresh() {
        (activeChildController as? any DebugPageRefreshable)?.debugRefresh()
    }
}
#endif
