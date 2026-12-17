import UIKit
import MeowUI

@MainActor
final class MeowfilmRootContainerViewController: PageViewController, PageNoticeHost {
    /// The window root hosts the navigation stack and fixed page chrome; the visible header
    /// belongs to the top page inside it.
    override var usesPageHeader: Bool { false }
    /// Pages inside the stack decide the status bar style.
    override var childForStatusBarStyle: UIViewController? { navigation }

    let navigation: PageNavigationController
    private let noticeBanner = PageNoticeBannerView()
    private(set) var dock: MeowfilmDockView?
    var onSelectPage: ((MeowfilmPrimaryPage) -> Void)?
    private var sidebar: MeowfilmSidebarView?
    var isSidebarVisible: Bool { sidebar != nil }
    private var keyboardHeight: CGFloat = 0
    private var keyboardObservers: [NSObjectProtocol] = []
    private var dockHidden = false
    private var miniPlayerHidden = false
    private var rootVisible = true
    private var selectedPage = MeowfilmPrimaryPage.recommend
    private let bottomBackdrop = UIView()
    private let opaqueBackdrop: WindowGradientView
    private let fadedBackdrop: WindowGradientView
    private let fadeMask = CAGradientLayer()
    private var backdropHeight: NSLayoutConstraint?
    private static let bottomFadeHeight: CGFloat = 58
    var onOpenSettings: (() -> Void)?

    init(navigation: PageNavigationController, themeProvider: any PageThemeProviding) {
        self.navigation = navigation
        opaqueBackdrop = WindowGradientView(themeProvider: themeProvider)
        fadedBackdrop = WindowGradientView(themeProvider: themeProvider)
        super.init(themeProvider: themeProvider)
        noticeHost = self
        navigation.noticeHost = self
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        addChild(navigation)
        view.addSubview(navigation.view)
        navigation.view.pinEdges(to: view)
        navigation.didMove(toParent: self)
        let center = NotificationCenter.default
        keyboardObservers.append(center.addObserver(
            forName: UIResponder.keyboardWillChangeFrameNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let endFrame = (notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect) ?? .zero
            MainActor.assumeIsolated {
                self?.handleKeyboardFrameChange(endFrame)
            }
        })
        keyboardObservers.append(center.addObserver(
            forName: UIResponder.keyboardWillHideNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.keyboardHeight = 0
                self?.updateNavigationBottomInset()
            }
        })
        bottomBackdrop.accessibilityIdentifier = "app.bottomBackdrop"
        bottomBackdrop.isUserInteractionEnabled = false
        bottomBackdrop.isOpaque = false
        bottomBackdrop.clipsToBounds = true
        view.addSubview(bottomBackdrop)
        bottomBackdrop.translatesAutoresizingMaskIntoConstraints = false
        backdropHeight = bottomBackdrop.heightAnchor.constraint(equalToConstant: fixedBackdropHeight)
        NSLayoutConstraint.activate([
            bottomBackdrop.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            bottomBackdrop.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            bottomBackdrop.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            backdropHeight!,
        ])
        for backdrop in [opaqueBackdrop, fadedBackdrop] as [UIView] {
            bottomBackdrop.addSubview(backdrop)
            backdrop.pinEdges(to: bottomBackdrop)
        }
        fadeMask.colors = [UIColor.clear.cgColor, UIColor.black.cgColor]
        fadedBackdrop.layer.mask = fadeMask
        updateBottomBackdrop()
    }

    func install(surface: any PageDockPlayerHosting) {
        loadViewIfNeeded()
        let dock = MeowfilmDockView(surface: surface)
        dock.onSelectPage = { [weak self] page in self?.onSelectPage?(page) }
        dock.onPrepareDockLayout = { [weak self] in
            guard let self, self.isViewLoaded, self.view.window != nil else { return }
            self.view.layoutIfNeeded()
        }
        dock.onDockHeightChanged = { [weak self] in
            guard let self, self.isViewLoaded else { return }
            self.updateNavigationBottomInset()
            self.view.setNeedsLayout()
            if self.view.window != nil { self.view.layoutIfNeeded() }
        }
        dock.accessibilityIdentifier = "app.dock"
        view.addSubview(dock)
        dock.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            dock.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            dock.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            dock.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        self.dock = dock
        dock.applyTheme(theme)
        dock.setNavigationVisible(rootVisible)
        dock.setPlayerSurfaceVisible(!miniPlayerHidden)
        dock.setDockVisible(!dockHidden)
        updateBottomBackdrop()
        updateNavigationBottomInset()
        view.setNeedsLayout()
    }

    func removeNoticeBanner() {
        noticeBanner.removeFromSuperview()
    }

    func installNoticeBanner(in window: UIWindow) {
        guard noticeBanner.window !== window else { return }
        noticeBanner.translatesAutoresizingMaskIntoConstraints = false
        noticeBanner.onPreparePresentationLayout = { [weak window] in
            window?.layoutIfNeeded()
        }
        window.addSubview(noticeBanner)
        NSLayoutConstraint.activate([
            noticeBanner.topAnchor.constraint(equalTo: window.safeAreaLayoutGuide.topAnchor, constant: 8),
            noticeBanner.centerXAnchor.constraint(equalTo: window.centerXAnchor),
            noticeBanner.leadingAnchor.constraint(greaterThanOrEqualTo: window.safeAreaLayoutGuide.leadingAnchor, constant: 16),
            noticeBanner.trailingAnchor.constraint(lessThanOrEqualTo: window.safeAreaLayoutGuide.trailingAnchor, constant: -16),
            noticeBanner.widthAnchor.constraint(lessThanOrEqualToConstant: 420),
        ])
        let availableWidth = window.bounds.width - window.safeAreaInsets.left - window.safeAreaInsets.right
        noticeBanner.updatePreferredMaxLayoutWidth(availableContainerWidth: availableWidth)
        noticeBanner.applyTheme(theme)
    }

    func enqueueNotice(_ item: PageNoticeItem) {
        noticeBanner.enqueue(item)
    }

    override func clearNotice(key: String) {
        noticeBanner.clearNotice(key: key)
    }

    override func applyTheme() {
        super.applyTheme()
        dock?.applyTheme(theme)
        noticeBanner.applyTheme(theme)
    }

    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        backdropHeight?.constant = fixedBackdropHeight
        updateNavigationBottomInset()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let height = max(bottomBackdrop.bounds.height, 1)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fadeMask.frame = bottomBackdrop.bounds
        fadeMask.locations = [
            NSNumber(value: Double(PageLayoutMetrics.dockTop / height)),
            NSNumber(value: Double((PageLayoutMetrics.dockTop + Self.bottomFadeHeight) / height)),
        ]
        CATransaction.commit()
        if let sidebar { view.bringSubviewToFront(sidebar) }
        if let window = view.window {
            let availableWidth = window.bounds.width - window.safeAreaInsets.left - window.safeAreaInsets.right
            noticeBanner.updatePreferredMaxLayoutWidth(availableContainerWidth: availableWidth)
        }
    }

    private func handleKeyboardFrameChange(_ screenEndFrame: CGRect) {
        guard isViewLoaded, let window = view.window else {
            keyboardHeight = 0
            updateNavigationBottomInset()
            return
        }
        let converted = view.convert(screenEndFrame, from: window.coordinateSpace)
        let overlap = max(0, view.bounds.maxY - converted.minY)
        keyboardHeight = overlap > view.safeAreaInsets.bottom ? overlap - view.safeAreaInsets.bottom : 0
        updateNavigationBottomInset()
    }

    private func updateNavigationBottomInset() {
        guard isViewLoaded else { return }
        let docked = (dockHidden || dock == nil) ? 0 : (dock?.occupiedHeight ?? 0)
        let occupied = max(docked, keyboardHeight)
        if abs(navigation.additionalSafeAreaInsets.bottom - occupied) > 0.5 {
            navigation.additionalSafeAreaInsets.bottom = occupied
        }
    }

    func setRootVisible(_ visible: Bool, animated: Bool) {
        rootVisible = visible
        dock?.setNavigationVisible(visible)
        updateNavigationBottomInset()
        if animated, let transition = navigation.transitionCoordinator {
            transition.animate(alongsideTransition: { [weak self] _ in
                self?.updateBottomBackdrop()
                self?.view.setNeedsLayout()
                self?.view.layoutIfNeeded()
            })
        } else {
            updateBottomBackdrop()
            view.setNeedsLayout()
        }
    }

    func setMiniPlayerHidden(_ hidden: Bool) {
        miniPlayerHidden = hidden
        dock?.setPlayerSurfaceVisible(!hidden)
        updateBottomBackdrop()
        updateNavigationBottomInset()
        view.setNeedsLayout()
    }

    func setDockHidden(_ hidden: Bool) {
        dockHidden = hidden
        dock?.setDockVisible(!hidden)
        updateBottomBackdrop()
        updateNavigationBottomInset()
        view.setNeedsLayout()
    }

    func select(_ page: MeowfilmPrimaryPage, duration: TimeInterval = 0) {
        selectedPage = page
        dock?.select(page)
        if duration > 0 && view.window != nil {
            UIView.animate(withDuration: duration) { self.updateBottomBackdrop() }
        } else {
            updateBottomBackdrop()
        }
    }

    /// Page chrome has a fixed compact baseline; the player animates independently above it.
    private var fixedBackdropHeight: CGFloat {
        PageLayoutMetrics.dockTop + Self.bottomFadeHeight +
            (rootVisible ? PageLayoutMetrics.navigation : 0) + view.safeAreaInsets.bottom
    }

    private func updateBottomBackdrop() {
        backdropHeight?.constant = fixedBackdropHeight
        bottomBackdrop.isHidden = dock == nil || dockHidden || (!rootVisible && miniPlayerHidden)
        opaqueBackdrop.alpha = rootVisible && selectedPage == .recommend ? 0 : 1
    }

    func showSidebar(content: MeowfilmSidebarContent, completion: (() -> Void)? = nil) {
        guard sidebar == nil else { completion?(); return }
        let sidebar = MeowfilmSidebarView(content: content, themeProvider: themeProvider)
        sidebar.onDismiss = { [weak self] in self?.dismissSidebar() }
        sidebar.onSettings = { [weak self] in
            self?.dismissSidebar { [weak self] in self?.onOpenSettings?() }
        }
        sidebar.onSelectPage = { [weak self] page in
            self?.dismissSidebar { [weak self] in self?.onSelectPage?(page) }
        }
        sidebar.onClosed = { [weak self, weak sidebar] in
            guard let self, self.sidebar === sidebar else { return }
            sidebar?.removeFromSuperview()
            self.sidebar = nil
        }
        view.addSubview(sidebar)
        sidebar.pinEdges(to: view)
        self.sidebar = sidebar
        view.layoutIfNeeded()
        sidebar.show(completion: completion)
    }

    func closeSidebar(completion: (() -> Void)? = nil) {
        guard sidebar != nil else { completion?(); return }
        dismissSidebar(completion: completion)
    }

    override func pageDidBecomeHidden() {
        dismissSidebarImmediately()
    }

    override func pageDidBecomeInactive() {
        dismissSidebarImmediately()
    }

    private func dismissSidebar(completion: (() -> Void)? = nil) {
        guard let sidebar else { return }
        sidebar.hide { [weak self, weak sidebar] in
            guard let self, self.sidebar === sidebar else { return }
            sidebar?.removeFromSuperview()
            self.sidebar = nil
            if self.isPageActive { completion?() }
        }
    }

    func dismissSidebarImmediately() {
        guard let sidebar else { return }
        sidebar.removeFromSuperview()
        self.sidebar = nil
    }

    nonisolated deinit {
        MainActor.assumeIsolated {
            for observer in keyboardObservers {
                NotificationCenter.default.removeObserver(observer)
            }
        }
    }
}
