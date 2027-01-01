#if os(iOS)
import UIKit
import PhotosUI
import Combine
import MeowContracts
import ObjectiveC
import UniformTypeIdentifiers

private final class PageLifecycleCleanup: @unchecked Sendable {
    private let lock = NSLock()
    private var observers: [NSObjectProtocol] = []
    private var subscriptions: [AnyCancellable] = []

    func registerObserver(_ token: NSObjectProtocol) {
        lock.withLock { observers.append(token) }
    }

    func registerSubscription(_ subscription: AnyCancellable) {
        lock.withLock { subscriptions.append(subscription) }
    }

    func drain() {
        let resources = lock.withLock {
            defer {
                observers.removeAll()
                subscriptions.removeAll()
            }
            return (observers, subscriptions)
        }
        for token in resources.0 { NotificationCenter.default.removeObserver(token) }
        for subscription in resources.1 { subscription.cancel() }
    }
}

/// Page resources live until removal. Navigation controls page visibility;
/// application activity also gates rendering and modal presentation.
@MainActor
open class PageViewController: UIViewController {
    private final class ActiveDocumentPickerSession: NSObject, UIDocumentPickerDelegate {
        weak var host: PageViewController?
        private let cleanupURL: URL?
        let onPick: ([URL]) -> Void
        let onCancel: () -> Void
        weak var picker: UIDocumentPickerViewController?
        private var settled = false

        init(host: PageViewController, cleanupURL: URL? = nil, onPick: @escaping ([URL]) -> Void = { _ in }, onCancel: @escaping () -> Void = {}) {
            self.host = host
            self.cleanupURL = cleanupURL
            self.onPick = onPick
            self.onCancel = onCancel
        }

        nonisolated private func cleanup() {
            if let cleanupURL { try? FileManager.default.removeItem(at: cleanupURL) }
        }

        func attach(_ picker: UIDocumentPickerViewController) { self.picker = picker }
        func settle(picked urls: [URL]? = nil) {
            guard !settled else { return }
            settled = true
            if let urls { onPick(urls) } else { onCancel() }
            cleanup()
            if let picker { host?.dismissPageModal(picker) }
            host?.clearDocumentPickerSession(self)
        }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) { settle(picked: urls) }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { settle() }

        deinit { cleanup() }
    }

    private static func usesSystemDelayedPresentation(_ controller: UIViewController) -> Bool {
        controller is UIDocumentPickerViewController || controller is PHPickerViewController
    }

    private static var documentPickerBridgeKey: UInt8 = 0
    private final class ModalPresentationObserver: NSObject, UIAdaptivePresentationControllerDelegate {
        func presentationControllerWillDismiss(_ presentationController: UIPresentationController) {
            PageViewController.reconcileWindowModalCoverage(from: presentationController.presentingViewController)
        }
        func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
            PageViewController.reconcileWindowModalCoverage(from: presentationController.presentingViewController)
        }
        func presentationControllerDidAttemptToDismiss(_ presentationController: UIPresentationController) {
            PageViewController.reconcileWindowModalCoverage(from: presentationController.presentingViewController)
        }
    }
    /// Declarative chrome policy read by the app shell/coordinator.
    open var pageChromePolicy: PageChromePolicy { .standard }
    public let themeProvider: any PageThemeProviding
    /// Visible titles belong to the page header. Leave UIKit's `title` unset
    /// so its native navigation item remains empty, including lazy creation.
    public var pageTitle: String? {
        didSet {
            navigationItem.title = nil
            if hasOwnHeader { pageHeader.title = pageTitle }
        }
    }
    /// The page owns its visible header; the system navigation bar stays hidden.
    public private(set) lazy var pageHeader = PageHeaderView(themeProvider: themeProvider)
    /// Return must be confirmed before the interactive or tapped pop begins.
    open func requestsBackConfirmationForNavigationPop() -> Bool { false }
    /// Subclasses present the confirmation and only then pop.
    open func requestBackConfirmationForNavigationPop() {}
    /// Explicit controls own their full geometry, including private UIKit subviews.
    open func shouldBeginInteractiveBack(at point: CGPoint, in view: UIView) -> Bool {
        if interactiveBackExclusions.allObjects.contains(where: { !$0.isHidden && $0.alpha > 0 && $0.window === view.window && $0.point(inside: $0.convert(point, from: view), with: nil) }) { return false }
        var cursor: UIView? = view
        while let current = cursor {
            if let scroll = current as? UIScrollView, scroll.alwaysBounceHorizontal || scroll.contentSize.width > scroll.bounds.width + 1 {
                return point.x <= 28
            }
            cursor = current.superview
        }
        return true
    }
    private let interactiveBackExclusions = NSHashTable<UIView>.weakObjects()
    public func registerInteractiveBackExclusion(_ view: UIView) { interactiveBackExclusions.add(view) }
    public var embedsInParentHeader: Bool = false
    /// Retained pager content uses its root lifetime, not temporary containment.
    /// The cache must explicitly invalidate content when releasing it.
    public weak var lifetimeOwner: PageViewController?
    public private(set) var isPageActive = false
    public private(set) var isPageVisible = false
    public private(set) var isApplicationActive = false
    public var isPageRendered: Bool { isPageVisible && isApplicationActive }
    private var contentVisible = false
    private var modalCovered = false
    private var isPageInvalidated = false
    private weak var completedAppearanceTransition: (any UIViewControllerTransitionCoordinator)?
    private weak var pendingPageModal: UIViewController?
    private weak var presentedPageModal: UIViewController?
    private weak var departingContainer: UIViewController?
    private var pendingObservations: [Int] = []
    private var visibleObservationHandlers: [Int: @MainActor () -> Void] = [:]
    private var nextObservationID = 0
    private var appliedTheme: PageTheme?
    private var themeNeedsUpdate = false
    private var isMountedInWindow: Bool { isViewLoaded && view.window != nil && !view.isHidden }
    private nonisolated let lifecycleCleanup = PageLifecycleCleanup()
    private var observationFactories: [() -> AnyCancellable] = []
    private var activeDocumentPickerSession: ActiveDocumentPickerSession?
    private let taskScope = KeyedTaskScope()
    private var headerHeight: NSLayoutConstraint?
    private weak var defaultBackButton: PageHeaderButton?
    private var hasOwnHeader = false
    private let feedbackQueue = PageFeedbackQueue()
    private let modalPresentationObserver = ModalPresentationObserver()

    fileprivate func hasTrackedPageModal(_ modal: UIViewController) -> Bool {
        presentedPageModal === modal
    }

    public init(themeProvider: any PageThemeProviding) {
        self.themeProvider = themeProvider
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required public init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    open override func loadView() {
        view = WindowGradientView(themeProvider: themeProvider)
    }

    open override func viewDidLoad() {
        super.viewDidLoad()
        guard !isPageInvalidated else { return }
        navigationItem.title = nil
        if usesPageHeader, !embedsInParentHeader {
            hasOwnHeader = true
            installHeader()
        }
        isApplicationActive = UIApplication.shared.applicationState == .active
        lifecycleCleanup.registerSubscription(themeProvider.pageThemeChanges
            .sink { [weak self] in Task { @MainActor in self?.applyThemeIfNeeded() } })
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) {
            (page: PageViewController, _: UITraitCollection) in page.applyThemeIfNeeded()
        }
        for name in [UIApplication.didBecomeActiveNotification,
                     UIApplication.willResignActiveNotification] {
            lifecycleCleanup.registerObserver(NotificationCenter.default.addObserver(
                forName: name, object: nil, queue: .main
            ) { [weak self] notification in
                MainActor.assumeIsolated {
                    self?.updateApplicationActivity(notification.name == UIApplication.didBecomeActiveNotification)
                }
            })
        }
        applyThemeIfNeeded(force: true)
    }

    open override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        if lifetimeOwner?.isPageInvalidated == true {
            Self.invalidatePages(in: self)
            return
        }
        departingContainer = nil
        completedAppearanceTransition = nil
        contentVisible = true
        if !isPageActive, !isPageInvalidated {
            isPageActive = true
            for factory in observationFactories { lifecycleCleanup.registerSubscription(factory()) }
            observationFactories.removeAll()
            applyThemeIfNeeded(force: true)
            pageDidBecomeActive()
        } else if themeNeedsUpdate || appliedTheme != theme {
            applyThemeIfNeeded(force: true)
        }
        if let transition = transitionCoordinator {
            observeTransitionCompletion(transition)
        }
        updateHeaderGeometry()
        updateVisibility()
    }

    open override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if themeNeedsUpdate || appliedTheme != theme {
            applyThemeIfNeeded(force: true)
        }
        Self.reconcileWindowModalCoverage(from: self)
        finishAppearance()
    }

    open override func present(_ viewControllerToPresent: UIViewController, animated flag: Bool,
                               completion: (() -> Void)? = nil) {
        if let picker = viewControllerToPresent as? UIDocumentPickerViewController, picker.delegate == nil {
            let bridge = ActiveDocumentPickerSession(host: self)
            picker.delegate = bridge
            objc_setAssociatedObject(picker, &Self.documentPickerBridgeKey, bridge, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        }
        if !(viewControllerToPresent is UIAlertController),
           !Self.usesSystemDelayedPresentation(viewControllerToPresent),
           viewControllerToPresent.presentationController?.delegate == nil {
            viewControllerToPresent.presentationController?.delegate = modalPresentationObserver
        }
        pendingPageModal = viewControllerToPresent
        super.present(viewControllerToPresent, animated: flag) { [weak self, weak viewControllerToPresent] in
            guard let target = viewControllerToPresent else {
                completion?()
                return
            }
            guard let self else {
                if let presenter = target.presentingViewController {
                    presenter.dismiss(animated: false, completion: completion)
                } else {
                    completion?()
                }
                return
            }
            let wasExpectedPending = self.pendingPageModal === target
            if wasExpectedPending { self.pendingPageModal = nil }
            let mounted = target.presentingViewController != nil || self.presentedViewController === target
            if !wasExpectedPending || self.isPageInvalidated {
                if mounted {
                    (target.presentingViewController ?? self).dismiss(animated: false, completion: completion)
                } else {
                    completion?()
                }
                return
            }
            if mounted { presentedPageModal = target }
            Self.reconcileWindowModalCoverage(from: self)
            completion?()
        }
        if viewControllerToPresent.presentingViewController == nil,
           presentedViewController !== viewControllerToPresent,
           !Self.usesSystemDelayedPresentation(viewControllerToPresent) {
            pendingPageModal = nil
        }
        if viewControllerToPresent.presentingViewController != nil || presentedViewController === viewControllerToPresent {
            presentedPageModal = viewControllerToPresent
        }
        if let transition = viewControllerToPresent.transitionCoordinator {
            _ = transition.animate(alongsideTransition: nil) { [weak self] _ in
                if let self { Self.reconcileWindowModalCoverage(from: self) }
            }
        } else {
            Self.reconcileWindowModalCoverage(from: self)
        }
    }

    open override func dismiss(animated flag: Bool, completion: (() -> Void)? = nil) {
        let presenter = presentingViewController ?? self
        let windowRoot = viewIfLoaded?.window?.rootViewController ?? presenter
        super.dismiss(animated: flag) { [weak windowRoot] in
            PageViewController.reconcileWindowModalCoverage(from: windowRoot)
            completion?()
        }
        PageViewController.reconcileWindowModalCoverage(from: windowRoot)
        if let transition = transitionCoordinator {
            _ = transition.animate(alongsideTransition: nil) { [weak windowRoot] _ in
                PageViewController.reconcileWindowModalCoverage(from: windowRoot)
            }
        }
    }

    open override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        observeTransitionCompletion(coordinator)
    }

    open override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        departingContainer = nil
        completedAppearanceTransition = nil
        Self.reconcileWindowModalCoverage(from: presentingViewController ?? navigationController?.presentingViewController ?? self)
        if let transition = (navigationController ?? self).transitionCoordinator {
            let host = presentingViewController ?? navigationController?.presentingViewController
            _ = transition.animate(alongsideTransition: nil) { [weak host] _ in
                Self.reconcileWindowModalCoverage(from: host)
            }
        }
        guard let container = leavingContainer() else { return }
        if let coordinator = container.transitionCoordinator,
           coordinator.animate(alongsideTransition: nil, completion: { [weak container] context in
               guard !context.isCancelled, let container else { return }
               Self.invalidatePages(in: container)
           }) {
            return
        }
        departingContainer = container
    }

    open override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        contentVisible = false
        updateVisibility()
        Self.reconcileWindowModalCoverage(from: presentingViewController ?? navigationController?.presentingViewController ?? self)
        if let container = departingContainer {
            departingContainer = nil
            Self.invalidatePages(in: container)
        }
    }

    open override func didMove(toParent parent: UIViewController?) {
        super.didMove(toParent: parent)
        if parent == nil {
            if lifetimeOwner?.isPageInvalidated == false {
                contentVisible = false
                updateVisibility()
            } else {
                Self.invalidatePages(in: self)
            }
        }
    }

    open func pageDidBecomeActive() {}
    open func pageDidBecomeInactive() { reconcileDocumentPickerSession() }
    open func pageDidBecomeVisible() { reconcileDocumentPickerSession() }
    open func pageDidBecomeHidden() {}
    open func pageApplicationWillResignActive() {}
    open func pageApplicationDidBecomeActive() {}
    /// UI presentation only; this does not activate resources or reload content.
    open func pageDidFinishAppearing() { reconcileDocumentPickerSession() }

    public var theme: PageTheme {
        PageTheme(colors: themeProvider.pagePalette,
                  dark: traitCollection.userInterfaceStyle == .dark)
    }

    open func applyTheme() {
        guard isViewLoaded else { return }
        view.tintColor = UIColor(theme.accent)
        if hasOwnHeader { pageHeader.applyTheme(theme) }
    }

    /// The content is laid out below the app-owned header. Pages with their own
    /// full-screen layout (the player) override `usesPageHeader`.
    open var usesPageHeader: Bool { true }
    open var headerContentHeight: CGFloat { PageLayoutMetrics.navigation }

    private func installHeader() {
        view.addSubview(pageHeader)
        pageHeader.accessibilityIdentifier = "page.header"
        pageHeader.translatesAutoresizingMaskIntoConstraints = false
        let initialStatusBar = view.safeAreaInsets.top
        pageHeader.statusBarHeight = initialStatusBar
        let height = pageHeader.heightAnchor.constraint(equalToConstant: initialStatusBar + headerContentHeight)
        headerHeight = height
        NSLayoutConstraint.activate([
            pageHeader.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            pageHeader.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            pageHeader.topAnchor.constraint(equalTo: view.topAnchor),
            height,
        ])
        pageHeader.title = pageTitle
        updateHeaderNavigationState(
            canReturn: navigationController.map { controller in
                controller.viewControllers.contains(where: { $0 === self })
                    && controller.viewControllers.first !== self
            } ?? false
        )
    }

    public func updateHeaderNavigationState(canReturn: Bool) {
        guard hasOwnHeader else { return }
        if canReturn {
            guard defaultBackButton == nil, !pageHeader.hasExplicitLeading else { return }
            let button = PageHeaderButton(
                image: PageIcon.image(.back, size: PageIconMetrics.Size.pageHeader), accessibilityLabel: "返回"
            ) { [weak self] in
                (self?.navigationController as? PageNavigationController)?.requestBack()
            }
            button.accessibilityIdentifier = "page.header.back"
            defaultBackButton = button
            pageHeader.setLeading(button)
        } else if defaultBackButton != nil {
            defaultBackButton = nil
            pageHeader.setLeading(nil)
        }
    }

    /// The first content row below the app-owned header.
    public var contentTopAnchor: NSLayoutYAxisAnchor {
        hasOwnHeader ? pageHeader.bottomAnchor : view.topAnchor
    }
    /// False for a page nested under a page that uses a header; it shares that header.
    public var hasOwnPageHeader: Bool { hasOwnHeader }

    open override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if themeNeedsUpdate || appliedTheme != theme {
            applyThemeIfNeeded(force: true)
        }
        guard hasOwnHeader else { return }
        view.bringSubviewToFront(pageHeader)
        updateHeaderGeometry()
    }

    open override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        updateHeaderGeometry()
    }

    private func updateHeaderGeometry() {
        guard hasOwnHeader else { return }
        let statusBar = view.safeAreaInsets.top
        pageHeader.statusBarHeight = statusBar
        let height = statusBar + headerContentHeight
        if headerHeight?.constant != height { headerHeight?.constant = height }
    }

    public func setNeedsThemeUpdate() {
        guard isViewLoaded, !isPageInvalidated else { return }
        if isPageVisible || isMountedInWindow {
            applyThemeIfNeeded(force: true)
        } else {
            themeNeedsUpdate = true
        }
    }

    private func applyThemeIfNeeded(force: Bool = false) {
        guard isViewLoaded, !isPageInvalidated else { return }
        let current = theme
        guard force || isPageVisible || isMountedInWindow || appliedTheme == nil else {
            if appliedTheme != current { themeNeedsUpdate = true }
            return
        }
        if !force, appliedTheme == current, !themeNeedsUpdate { return }
        themeNeedsUpdate = false
        appliedTheme = current
        applyTheme()
    }

    // MARK: - Observation

    public func observe(
        _ changes: AnyPublisher<Void, Never>,
        whenVisible: Bool = false,
        update: @escaping @MainActor () -> Void
    ) {
        observe(changes, immediateOnMain: false, whenVisible: whenVisible) { _ in update() }
    }

    public func observe<Value>(
        _ changes: AnyPublisher<Value, Never>,
        immediateOnMain: Bool = false,
        whenVisible: Bool = false,
        update: @escaping @MainActor (Value) -> Void
    ) {
        guard !isPageInvalidated else { return }
        let id = nextObservationID
        nextObservationID += 1
        let deliver: @MainActor (Value) -> Void = { [weak self] value in
            guard let self, self.isPageActive else { return }
            if whenVisible, !self.isPageVisible {
                self.visibleObservationHandlers[id] = { update(value) }
                if !self.pendingObservations.contains(id) {
                    self.pendingObservations.append(id)
                }
                return
            }
            update(value)
        }
        let factory = {
            changes.sink { value in
                if immediateOnMain && Thread.isMainThread {
                    MainActor.assumeIsolated { deliver(value) }
                } else {
                    Task { @MainActor in deliver(value) }
                }
            }
        }
        if isPageActive { lifecycleCleanup.registerSubscription(factory()) }
        else { observationFactories.append(factory) }
    }

    public func observeDistinct<Value: Equatable>(
        _ changes: AnyPublisher<Value, Never>,
        immediateOnMain: Bool = false,
        whenVisible: Bool = false,
        update: @escaping @MainActor (Value) -> Void
    ) {
        observe(changes.removeDuplicates().eraseToAnyPublisher(),
                immediateOnMain: immediateOnMain, whenVisible: whenVisible, update: update)
    }

    private func flushPendingVisibleObservations() {
        while !pendingObservations.isEmpty {
            guard isPageActive, isPageVisible else { return }
            let id = pendingObservations.removeFirst()
            if let handler = visibleObservationHandlers.removeValue(forKey: id) {
                handler()
            }
        }
    }

    // MARK: - Page-Owned Tasks

    public enum LifecycleEvent: Sendable {
        case navigationDidShow
        case pageVisibilityChanged
        case applicationActiveChanged
        case modalChanged
        case tasksDidSettle
    }

    private static var lifecycleObservers: [UUID: @MainActor (LifecycleEvent) -> Void] = [:]

    @discardableResult
    public static func addLifecycleObserver(_ handler: @escaping @MainActor (LifecycleEvent) -> Void) -> UUID {
        let token = UUID()
        lifecycleObservers[token] = handler
        return token
    }

    public static func removeLifecycleObserver(_ token: UUID) {
        lifecycleObservers.removeValue(forKey: token)
    }

    static func postLifecycleEvent(_ event: LifecycleEvent) {
        for handler in lifecycleObservers.values {
            handler(event)
        }
    }

    /// Runs a page-scoped non-cancelling short async task.
    /// Replacing a `key` or invalidating the page retires active acceptance without cancelling in-flight short work.
    public func runPageTask(
        key: String? = nil,
        _ operation: @escaping @MainActor () async -> Void
    ) {
        guard isPageActive else { return }
        taskScope.run(key: key) { [weak self] isCurrent in
            guard let self, self.isPageActive, isCurrent() else { return }
            await operation()
            if self.taskScope.isEmpty {
                Self.postLifecycleEvent(.tasksDidSettle)
            }
        }
    }

    /// Runs a throwing page-scoped short async task. Stale or post-invalidation completions skip `onFinally` and error notices.
    public func runPageTask(
        key: String? = nil,
        mapError: (@MainActor (Error) -> String)? = nil,
        onFinally: (@MainActor () -> Void)? = nil,
        _ operation: @escaping @MainActor () async throws -> Void
    ) {
        guard isPageActive else { return }
        taskScope.run(key: key) { [weak self] isCurrent in
            guard let self, self.isPageActive, isCurrent() else { return }
            defer {
                if self.isPageActive, isCurrent() {
                    onFinally?()
                }
                if self.taskScope.isEmpty {
                    Self.postLifecycleEvent(.tasksDidSettle)
                }
            }
            do {
                try await operation()
            } catch is CancellationError {
            } catch {
                if Task.isCancelled || Self.isCancellationError(error) { return }
                guard self.isPageActive, isCurrent() else { return }
                let message = mapError?(error) ?? error.localizedDescription
                self.enqueueError(message)
            }
        }
    }

    /// Invoked when physical-device wireless-data authorization transitions to allowed
    /// after cold start; pages may retry initial empty network-failed loads.
    open func retryIfInitialNetworkFailed() {}

    public static func isCancellationError(_ error: Error) -> Bool {
        error is CancellationError || (error as? URLError)?.code == .cancelled ||
            (error as? any CancellationErrorRepresentable)?.isCancellationError == true
    }

    public func hasActivePageTask(key: String) -> Bool {
        taskScope.hasActiveTask(key: key)
    }

    @discardableResult
    public func runObservationTask(
        key: String? = nil,
        _ operation: @escaping @MainActor () async -> Void
    ) -> Task<Void, Never> {
        taskScope.runCancellable(key: key, operation)
    }

    public func cancelObservationTask(key: String) {
        taskScope.cancelCancellable(key: key)
    }

    public func hasActiveObservationTask(key: String) -> Bool {
        taskScope.hasActiveCancellableTask(key: key)
    }

    // MARK: - Unified Feedback & Error-Source Queue

    public var canPresentPageAlert: Bool {
        guard isPageRendered, view.window != nil,
              presentedViewController == nil, pendingPageModal == nil,
              !isBeingPresented, !isBeingDismissed,
              !isMovingToParent, !isMovingFromParent else { return false }
        if let transition = transitionCoordinator,
           transition !== completedAppearanceTransition { return false }
        return true
    }

    open weak var noticeHost: (any PageNoticeHost)?

    public func enqueueError(_ message: String?, key: String? = nil,
                             acknowledged: (@MainActor () -> Void)? = nil) {
        feedbackQueue.enqueueError(message, key: key, acknowledged: acknowledged, presenter: self)
    }

    public func enqueueNotice(title: String, message: String? = nil, key: String? = nil,
                              acknowledged: (@MainActor () -> Void)? = nil) {
        feedbackQueue.enqueueNotice(title: title, message: message, key: key, acknowledged: acknowledged, presenter: self)
    }

    open func clearNotice(key: String) {
        feedbackQueue.clearNotice(key: key, presenter: self)
    }

    /// Reconciles a persistent state-backed error source without per-VC shadow dedup fields.
    /// Passing `message == nil` resets the source.
    public func syncErrorSource(
        _ sourceKey: String,
        message: String?,
        token: AnyHashable? = nil,
        acknowledged: (@MainActor () -> Void)? = nil
    ) {
        feedbackQueue.syncErrorSource(
            sourceKey,
            message: message,
            token: token,
            acknowledged: acknowledged,
            presenter: self
        )
    }

    public func clearErrorSource(_ sourceKey: String) {
        feedbackQueue.clearErrorSource(sourceKey)
    }

    public func reconcileModalCoverage() { Self.reconcileWindowModalCoverage(from: viewIfLoaded?.window?.rootViewController ?? self) }

    public static func reconcileModalCoverage(from source: UIViewController?) {
        reconcileWindowModalCoverage(from: source)
    }

    fileprivate static func findTrackedModalOwner(
        for modal: UIViewController,
        from source: UIViewController?
    ) -> PageViewController? {
        guard let source else { return nil }
        var visited = Set<ObjectIdentifier>()
        func search(_ vc: UIViewController) -> PageViewController? {
            guard visited.insert(ObjectIdentifier(vc)).inserted else { return nil }
            if let page = vc as? PageViewController,
               page.isPageActive,
               page.hasTrackedPageModal(modal) || page.pendingPageModal === modal {
                return page
            }
            if let nav = vc as? UINavigationController {
                for child in nav.viewControllers.reversed() {
                    if let found = search(child) { return found }
                }
                if let presented = nav.presentedViewController,
                   presented !== modal,
                   !presented.isBeingDismissed,
                   let found = search(presented) {
                    return found
                }
                return nil
            }
            for child in vc.children {
                if let found = search(child) { return found }
            }
            if let presented = vc.presentedViewController,
               presented !== modal,
               !presented.isBeingDismissed,
               let found = search(presented) {
                return found
            }
            return nil
        }
        return search(source)
    }

    private static func obscuresUnderlyingPage(_ modal: UIViewController) -> Bool {
        if modal is UIAlertController || modal is FloatingCardDialogController { return false }
        if modal.modalPresentationStyle == .overFullScreen || modal.modalPresentationStyle == .overCurrentContext {
            return false
        }
        if modal.transitioningDelegate is FixedSheetTransition { return false }
        return true
    }

    private static func hasOpaqueModalCoverage(above page: PageViewController) -> Bool {
        var cursor = page.presentedViewController ?? page.navigationController?.presentedViewController
        var visited = Set<ObjectIdentifier>()
        while let current = cursor {
            guard visited.insert(ObjectIdentifier(current)).inserted else { break }
            if !current.isBeingPresented && !current.isBeingDismissed && obscuresUnderlyingPage(current) {
                return true
            }
            cursor = current.presentedViewController
        }
        return false
    }

    static func reconcileWindowModalCoverage(from source: UIViewController?) {
        guard let source else { return }
        var targets: [PageViewController] = []
        var visited = Set<ObjectIdentifier>()
        func collect(_ vc: UIViewController) {
            guard visited.insert(ObjectIdentifier(vc)).inserted else { return }
            if let page = vc as? PageViewController {
                targets.append(page)
            }
            if let nav = vc as? UINavigationController {
                if let top = nav.topViewController {
                    collect(top)
                }
                if let presented = nav.presentedViewController, !presented.isBeingDismissed { collect(presented) }
                return
            }
            for child in vc.children {
                collect(child)
            }
            if let presented = vc.presentedViewController, !presented.isBeingDismissed { collect(presented) }
        }
        collect(source)
        guard !targets.isEmpty else { return }
        for page in targets {
            if page.presentedPageModal != nil,
               page.presentedPageModal !== page.pendingPageModal,
               page.presentedViewController !== page.presentedPageModal,
               page.presentedPageModal?.presentingViewController == nil {
                page.presentedPageModal = nil
            }
            let covered = hasOpaqueModalCoverage(above: page)
            if page.modalCovered != covered {
                page.modalCovered = covered
                page.updateVisibility()
            }
        }
        postLifecycleEvent(.modalChanged)
    }

    // MARK: - Modals & Lifecycle

    /// Presents a modal only when presentation is currently admitted on this page.
    @discardableResult
    public func presentPageModal(
        _ modal: UIViewController,
        animated: Bool = true,
        completion: (() -> Void)? = nil
    ) -> Bool {
        guard canPresentPageAlert else { return false }
        (modal as? PageNavigationController)?.noticeHost = noticeHost
        (modal as? PageViewController)?.noticeHost = noticeHost
        (modal as? FloatingCardDialogController)?.noticeHost = noticeHost
        presentedPageModal = modal
        present(modal, animated: animated) { [weak self] in
            Self.postLifecycleEvent(.modalChanged)
            self?.finishAppearance(completion: completion)
        }
        return modal.presentingViewController != nil || presentedViewController === modal || pendingPageModal === modal
    }

    @discardableResult
    public func presentImportDocumentPicker(contentTypes: [UTType], allowsMultiple: Bool = false, onPick: @escaping ([URL]) -> Void, onCancel: @escaping () -> Void = {}) -> Bool {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: contentTypes, asCopy: true)
        picker.allowsMultipleSelection = allowsMultiple
        let session = ActiveDocumentPickerSession(host: self, onPick: onPick, onCancel: onCancel)
        session.attach(picker); activeDocumentPickerSession = session; picker.delegate = session
        objc_setAssociatedObject(picker, &Self.documentPickerBridgeKey, session, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        guard presentPageModal(picker) else { session.settle(); return false }
        return true
    }

    @discardableResult
    public func presentExportDocumentPicker(fileName: String, data: Data, tempRootURL: URL, onComplete: @escaping () -> Void = {}, onCancel: @escaping () -> Void = {}) -> Bool {
        let directory = tempRootURL.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let fileURL = directory.appendingPathComponent(fileName)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: fileURL, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: fileURL.path)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            noticeHost?.enqueueNotice(PageNoticeItem(key: "document-export", text: error.localizedDescription))
            return false
        }
        let picker = UIDocumentPickerViewController(forExporting: [fileURL], asCopy: true)
        let session = ActiveDocumentPickerSession(host: self, cleanupURL: directory, onPick: { _ in onComplete() }, onCancel: onCancel)
        session.attach(picker); activeDocumentPickerSession = session; picker.delegate = session
        objc_setAssociatedObject(picker, &Self.documentPickerBridgeKey, session, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        guard presentPageModal(picker) else { session.settle(); return false }
        return true
    }

    @discardableResult
    public func presentExportDocumentPicker(fileURL: URL, cleanupDirectoryURL: URL, animated: Bool = true) -> Bool {
        let picker = UIDocumentPickerViewController(forExporting: [fileURL], asCopy: true)
        let session = ActiveDocumentPickerSession(host: self, cleanupURL: cleanupDirectoryURL)
        session.attach(picker); activeDocumentPickerSession = session; picker.delegate = session
        objc_setAssociatedObject(picker, &Self.documentPickerBridgeKey, session, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        guard presentPageModal(picker, animated: animated) else { session.settle(); return false }
        return true
    }

    private func clearDocumentPickerSession(_ session: ActiveDocumentPickerSession) {
        if activeDocumentPickerSession === session { activeDocumentPickerSession = nil }
    }

    private func reconcileDocumentPickerSession() {
        guard let session = activeDocumentPickerSession, let picker = session.picker else { return }
        if picker.presentingViewController == nil && !picker.isBeingPresented { session.settle() }
    }

    /// Present a page inside the unified navigation sheet container.
    @discardableResult
    public func presentPageSheet(
        _ root: PageViewController,
        detents: [UISheetPresentationController.Detent] = [.medium(), .large()],
        prefersGrabberVisible: Bool = true,
        animated: Bool = true
    ) -> PageNavigationController {
        let navigation = PageNavigationController()
        navigation.noticeHost = noticeHost
        navigation.setViewControllers([root], animated: false)
        navigation.modalPresentationStyle = .pageSheet
        navigation.sheetPresentationController?.detents = detents
        navigation.sheetPresentationController?.prefersGrabberVisible = prefersGrabberVisible
        present(navigation, animated: animated)
        return navigation
    }

    /// Dismiss a modal presented by this page. Guarantees `completion` is called exactly once
    /// across all branches (already dismissed, cancelled transition, or released host).
    public func dismissPageModal(_ modal: UIViewController, animated: Bool = true, completion: (() -> Void)? = nil) {
        let reconcile = { Self.reconcileWindowModalCoverage(from: self.viewIfLoaded?.window?.rootViewController ?? self) }
        var remaining = completion
        let fireOnce: @MainActor () -> Void = {
            guard let cb = remaining else {
                reconcile()
                return
            }
            remaining = nil
            reconcile()
            cb()
        }
        let wasPending = pendingPageModal === modal
        if wasPending { pendingPageModal = nil }
        guard wasPending || presentedViewController === modal || presentedPageModal === modal else {
            fireOnce()
            return
        }
        var transition = modal.transitionCoordinator
        if modal.isBeingPresented, let presentingTransition = transition {
            let observing = presentingTransition.animate(alongsideTransition: nil, completion: { [weak self, weak modal] _ in
                guard let self, let modal else {
                    fireOnce()
                    return
                }
                self.dismissPageModal(modal, animated: animated, completion: fireOnce)
            })
            if !observing { fireOnce(); reconcile() }
            return
        }
        if modal.isBeingDismissed, let transition {
            let observing = transition.animate(alongsideTransition: nil, completion: { [weak self, weak modal, weak transition] context in
                guard let self else {
                    fireOnce()
                    return
                }
                if !context.isCancelled {
                    if self.presentedPageModal === modal { self.presentedPageModal = nil }
                    self.finishAppearance(transition: transition, completion: fireOnce)
                } else {
                    fireOnce()
                }
            })
            if !observing { fireOnce(); reconcile() }
            return
        }
        if presentedPageModal === modal { presentedPageModal = nil }
        if presentedViewController !== modal, modal.presentingViewController == nil {
            finishAppearance(transition: transition, completion: fireOnce)
            return
        }
        if modal.isBeingPresented || modal.isBeingDismissed {
            finishAppearance(transition: transition, completion: fireOnce)
            return
        }
        let target: UIViewController = presentedViewController === modal ? self : modal
        target.dismiss(animated: animated) { [weak self, weak modal] in
            if let self {
                self.finishAppearance(
                    transition: self.transitionCoordinator ?? modal?.transitionCoordinator ?? transition,
                    completion: fireOnce
                )
            } else {
                fireOnce()
            }
        }
        transition = modal.transitionCoordinator ?? transition
        reconcile()
        if modal.presentingViewController == nil, presentedViewController !== modal,
           !modal.isBeingPresented, !modal.isBeingDismissed {
            finishAppearance(transition: transition, completion: fireOnce)
        }
    }

    private func updateApplicationActivity(_ active: Bool) {
        guard isApplicationActive != active else { return }
        isApplicationActive = active
        if active, isPageVisible {
            if themeNeedsUpdate || appliedTheme != theme {
                applyThemeIfNeeded(force: true)
            }
            if canPresentPageAlert {
                reconcileDocumentPickerSession()
            }
        }
        Self.postLifecycleEvent(.applicationActiveChanged)
        guard isPageVisible else { return }
        if active {
            pageApplicationDidBecomeActive()
        } else {
            pageApplicationWillResignActive()
        }
    }

    private func updateVisibility() {
        let visible = contentVisible && isPageActive && !modalCovered
        guard isPageVisible != visible else { return }
        isPageVisible = visible
        Self.postLifecycleEvent(.pageVisibilityChanged)
        if visible {
            if themeNeedsUpdate || appliedTheme != theme {
                applyThemeIfNeeded(force: true)
            }
            flushPendingVisibleObservations()
            reconcileDocumentPickerSession()
            pageDidBecomeVisible()
            finishAppearance()
        } else {
            pageDidBecomeHidden()
        }
    }

    private func finishAppearance(transition: (any UIViewControllerTransitionCoordinator)? = nil,
                                  completion: (() -> Void)? = nil) {
        if let transition { completedAppearanceTransition = transition }
        completion?()
        guard !isPageInvalidated else { return }
        if canPresentPageAlert {
            reconcileDocumentPickerSession()
            pageDidFinishAppearing()
        }
    }

    private func observeTransitionCompletion(_ transition: any UIViewControllerTransitionCoordinator) {
        _ = transition.animate(alongsideTransition: nil, completion: { [weak self, weak transition] _ in
            self?.finishAppearance(transition: transition)
        })
    }

    /// UIKit can retain its coordinator during didShow and completion callbacks.
    /// The actual completion receipt, not a nil reference, settles that transition.
    static func finishAppearance(
        in container: UIViewController, transition: (any UIViewControllerTransitionCoordinator)?
    ) {
        (container as? PageViewController)?.finishAppearance(transition: transition)
        for child in container.children { finishAppearance(in: child, transition: transition) }
    }

    private func leavingContainer() -> UIViewController? {
        if let owner = lifetimeOwner { return owner.isPageInvalidated ? self : nil }
        var container: UIViewController? = self
        var leaving: UIViewController?
        while let current = container {
            if current.isMovingFromParent || current.isBeingDismissed { leaving = current }
            container = current.parent
        }
        return leaving
    }

    /// Explicit release ends the lifetime even if an assigned owner is still alive.
    public static func invalidatePages(in container: UIViewController) {
        for child in container.children { invalidatePages(in: child) }
        (container as? PageViewController)?.invalidatePage()
    }

    nonisolated deinit {
        lifecycleCleanup.drain()
    }

    private func invalidatePage() {
        guard !isPageInvalidated else { return }
        activeDocumentPickerSession?.settle()
        isPageInvalidated = true
        feedbackQueue.clear()
        pendingObservations.removeAll()
        visibleObservationHandlers.removeAll()
        themeNeedsUpdate = false
        completedAppearanceTransition = nil
        pendingPageModal = nil
        presentedPageModal = nil
        let wasActive = isPageActive
        isPageActive = false
        contentVisible = false
        updateVisibility()
        observationFactories.removeAll()
        lifecycleCleanup.drain()
        taskScope.retireAll(); taskScope.cancelAllCancellable()
        if wasActive {
            reconcileDocumentPickerSession()
            pageDidBecomeInactive()
        }
    }

}

@MainActor
public extension UIViewController {
    /// Safely dismisses `self` from its presenter, deferring if entry presentation is
    /// still in flight and routing through `PageViewController.dismissPageModal` when
    /// presented by an active page so `completedAppearanceTransition` and queued feedback settle.
    func dismissSelf(animated: Bool = true, completion: (() -> Void)? = nil) {
        guard let presenter = presentingViewController else {
            completion?()
            return
        }
        if isBeingPresented, let coordinator = transitionCoordinator {
            _ = coordinator.animate(alongsideTransition: nil) { [weak self] _ in
                guard let self else { completion?(); return }
                self.dismissSelf(animated: animated, completion: completion)
            }
            return
        }
        if isBeingDismissed, let coordinator = transitionCoordinator {
            _ = coordinator.animate(alongsideTransition: nil) { _ in
                completion?()
            }
            return
        }
        let windowRoot = presenter.viewIfLoaded?.window?.rootViewController ?? presenter
        if let page = (presenter as? PageViewController).flatMap({
            $0.isPageActive && ($0.presentedViewController === self || $0.hasTrackedPageModal(self)) ? $0 : nil
        }) ?? PageViewController.findTrackedModalOwner(for: self, from: windowRoot) {
            page.dismissPageModal(self, animated: animated, completion: completion)
        } else {
            presenter.dismiss(animated: animated) { [weak windowRoot] in
                PageViewController.reconcileModalCoverage(from: windowRoot)
                completion?()
            }
            PageViewController.reconcileModalCoverage(from: windowRoot)
        }
    }
}
#endif
