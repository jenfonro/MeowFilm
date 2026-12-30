#if os(iOS)
import UIKit

/// Create pages on first selection/swipe and retain their containment and content.
/// Only the selected child receives the container's appearance callbacks.
@MainActor
public final class RetainedPagesController: UIViewController, UIScrollViewDelegate {
    public weak var noticeHost: (any PageNoticeHost)? {
        didSet { if let host = noticeHost { for page in pages.compactMap({ $0 as? PageViewController }) { page.noticeHost = host } } }
    }
    public private(set) var visibleIndices: [Int]
    public private(set) var selectedIndex: Int
    public var didSelect: ((Int) -> Void)?
    /// Called when a selection starts, after its page is loaded and before the
    /// horizontal transition, with that transition's duration (0 when immediate).
    public var willSelect: ((Int, TimeInterval) -> Void)?
    /// Continuous normalized horizontal progress through `visibleIndices`,
    /// emitted when `allowsHorizontalPaging` is enabled.
    public var onScrollProgress: ((CGFloat) -> Void)?

    public let allowsHorizontalPaging: Bool
    private let pageFactories: [@MainActor () -> UIViewController]
    private var pages: [UIViewController?]
    private enum Appearance { case hidden, appearing, visible, disappearing }
    private var appearance = Appearance.hidden
    private var appearingPage: UIViewController?
    private var switchingPages: (previous: UIViewController, next: UIViewController)?
    private var transitioning = false
    private var pendingVisibleIndices: [Int]?
    private var pendingSelection: (index: Int, animated: Bool)?
    private var pagingScrollView: UIScrollView?
    private var lastLaidOutSize: CGSize = .zero

    public init(
        pageFactories: [@MainActor () -> UIViewController],
        selectedIndex: Int = 0,
        allowsHorizontalPaging: Bool = false
    ) {
        precondition(!pageFactories.isEmpty && pageFactories.indices.contains(selectedIndex))
        visibleIndices = Array(pageFactories.indices)
        self.pageFactories = pageFactories
        self.allowsHorizontalPaging = allowsHorizontalPaging
        pages = Array(repeating: nil, count: pageFactories.count)
        self.selectedIndex = selectedIndex
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    public override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        view.clipsToBounds = true
        if allowsHorizontalPaging {
            let scroll = UIScrollView(frame: view.bounds)
            scroll.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            scroll.isPagingEnabled = true
            scroll.showsHorizontalScrollIndicator = false
            scroll.showsVerticalScrollIndicator = false
            scroll.alwaysBounceVertical = false
            scroll.bounces = true
            scroll.contentInsetAdjustmentBehavior = .never
            scroll.delegate = self
            view.addSubview(scroll)
            pagingScrollView = scroll
        }
        let initial = loadPage(at: selectedIndex)
        if !allowsHorizontalPaging {
            initial.view.isHidden = false
        }
    }

    public override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        guard allowsHorizontalPaging, let scroll = pagingScrollView else { return }
        let size = view.bounds.size
        guard size.width > 0, size != lastLaidOutSize else { return }
        lastLaidOutSize = size
        layoutVisiblePages(in: scroll)
    }

    /// Change page admission and ordering without releasing retained children.
    public func setVisibleIndices(_ indices: [Int]) {
        precondition(!indices.isEmpty && Set(indices).count == indices.count && indices.allSatisfy(pageFactories.indices.contains))
        guard indices != visibleIndices else { pendingVisibleIndices = nil; return }
        if transitioning || appearance == .appearing || appearance == .disappearing {
            pendingVisibleIndices = indices
            return
        }
        pendingVisibleIndices = nil
        finishSwitchAppearance()
        transitioning = false
        if let pending = pendingSelection, !indices.contains(pending.index) { pendingSelection = nil }
        visibleIndices = indices
        if !indices.contains(selectedIndex) { select(indices[0], animated: false) }
        if let scroll = pagingScrollView { layoutVisiblePages(in: scroll) }
    }

    private func layoutVisiblePages(in scroll: UIScrollView) {
        let size = view.bounds.size
        scroll.contentSize = CGSize(width: size.width * CGFloat(visibleIndices.count), height: size.height)
        for (index, page) in pages.enumerated() {
            guard let page else { continue }
            let position = visibleIndices.firstIndex(of: index)
            page.view.isHidden = position == nil
            if let position {
                page.view.frame = CGRect(x: CGFloat(position) * size.width, y: 0, width: size.width, height: size.height)
            }
        }
        let position = visibleIndices.firstIndex(of: selectedIndex) ?? 0
        scroll.setContentOffset(CGPoint(x: CGFloat(position) * size.width, y: 0), animated: false)
        onScrollProgress?(CGFloat(position))
    }

    public override var shouldAutomaticallyForwardAppearanceMethods: Bool { false }

    public override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        finishSwitchAppearance()
        finishContainerAppearance()
        appearance = .appearing
        let selected = loadPage(at: selectedIndex)
        appearingPage = selected
        selected.beginAppearanceTransition(true, animated: animated)
    }

    public override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        finishContainerAppearance()
        appearance = .visible
        selectPendingPage()
    }

    public override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        finishSwitchAppearance()
        finishContainerAppearance()
        appearance = .disappearing
        appearingPage = pages[selectedIndex]
        appearingPage?.beginAppearanceTransition(false, animated: animated)
    }

    public override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        finishContainerAppearance()
        appearance = .hidden
        selectPendingPage()
    }

    public override func didMove(toParent parent: UIViewController?) {
        super.didMove(toParent: parent)
        if let host = parent as? PageViewController { noticeHost = host.noticeHost }
        if parent == nil {
            finishSwitchAppearance()
            finishContainerAppearance()
            pendingSelection = nil
            appearance = .hidden
            for page in pages.compactMap({ $0 }) { PageViewController.invalidatePages(in: page) }
        }
    }

    public func page(at index: Int) -> UIViewController? {
        guard pages.indices.contains(index) else { return nil }
        return pages[index]
    }

    public func select(_ index: Int, animated: Bool = true) {
        guard visibleIndices.contains(index) else { return }
        if transitioning || appearance == .appearing || appearance == .disappearing {
            pendingSelection = (index, animated)
            return
        }
        pendingSelection = nil
        guard selectedIndex != index else { return }
        if !isViewLoaded {
            selectedIndex = index
            loadViewIfNeeded()
            willSelect?(index, 0)
            didSelect?(index)
            return
        }
        let previousIndex = selectedIndex
        let previous = (pages[previousIndex] != nil || visibleIndices.contains(previousIndex))
            ? loadPage(at: previousIndex) : nil
        let next = loadPage(at: index)
        let duration = animated && appearance == .visible && view.window != nil &&
            !UIAccessibility.isReduceMotionEnabled ? 0.22 : 0
        transitioning = true
        selectedIndex = index
        if !allowsHorizontalPaging && duration == 0 {
            next.view.isHidden = false
        }
        if appearance == .visible {
            if let previous {
                switchingPages = (previous, next)
                previous.beginAppearanceTransition(false, animated: duration > 0)
            }
            next.beginAppearanceTransition(true, animated: duration > 0)
        }
        willSelect?(index, duration)
        if allowsHorizontalPaging, let scroll = pagingScrollView {
            let position = visibleIndices.firstIndex(of: index) ?? 0
            let target = CGPoint(x: CGFloat(position) * max(1, scroll.bounds.width), y: 0)
            if duration == 0 {
                scroll.setContentOffset(target, animated: false)
                onScrollProgress?(CGFloat(position))
                finishSwitchAppearance()
                transitioning = false
                didSelect?(index)
                selectPendingPage()
            } else {
                UIView.animate(withDuration: duration, delay: 0, options: [.allowAnimatedContent]) {
                    scroll.contentOffset = target
                } completion: { [weak self] _ in
                    guard let self else { return }
                    self.onScrollProgress?(CGFloat(position))
                    self.finishSwitchAppearance()
                    self.transitioning = false
                    let superseded = self.pendingSelection.map { $0.index != index } ?? false
                    if !superseded { self.didSelect?(index) }
                    self.selectPendingPage()
                }
            }
            return
        }
        let complete = { [weak self] in
            guard let self else { return }
            previous?.view.isHidden = true
            previous?.view.transform = .identity
            next.view.transform = .identity
            self.finishSwitchAppearance()
            self.transitioning = false
            let superseded = self.pendingSelection.map { $0.index != index } ?? false
            if !superseded { self.didSelect?(index) }
            self.selectPendingPage()
        }
        if duration == 0 {
            complete()
        } else {
            let offset = view.bounds.width * (index > previousIndex ? 1 : -1)
            next.view.transform = CGAffineTransform(translationX: offset, y: 0)
            next.view.isHidden = false
            UIView.animate(withDuration: duration, delay: 0, options: [.allowAnimatedContent]) {
                previous?.view.transform = CGAffineTransform(translationX: -offset, y: 0)
                next.view.transform = .identity
            } completion: { _ in complete() }
        }
    }

    // MARK: - UIScrollViewDelegate (Horizontal Paging)

    public func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard allowsHorizontalPaging, scrollView === pagingScrollView,
              scrollView.bounds.width > 0 else { return }
        let raw = scrollView.contentOffset.x / scrollView.bounds.width
        let clamped = min(CGFloat(visibleIndices.count - 1), max(0, raw))
        if scrollView.isDragging || scrollView.isDecelerating {
            let lower = Int(floor(clamped))
            let upper = Int(ceil(clamped))
            if visibleIndices.indices.contains(lower) { _ = loadPage(at: visibleIndices[lower]) }
            if visibleIndices.indices.contains(upper) { _ = loadPage(at: visibleIndices[upper]) }
            onScrollProgress?(clamped)
        }
    }

    public func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        guard allowsHorizontalPaging, scrollView === pagingScrollView, !decelerate else { return }
        settlePagedSelection(in: scrollView)
    }

    public func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        guard allowsHorizontalPaging, scrollView === pagingScrollView else { return }
        settlePagedSelection(in: scrollView)
    }

    public func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        guard allowsHorizontalPaging, scrollView === pagingScrollView else { return }
        settlePagedSelection(in: scrollView)
    }

    private func settlePagedSelection(in scrollView: UIScrollView) {
        guard scrollView.bounds.width > 0 else { return }
        let rawIndex = Int((scrollView.contentOffset.x / scrollView.bounds.width).rounded())
        let position = min(visibleIndices.count - 1, max(0, rawIndex))
        let targetIndex = visibleIndices[position]
        onScrollProgress?(CGFloat(position))
        guard targetIndex != selectedIndex else { return }
        let previousIndex = selectedIndex
        let previous = loadPage(at: previousIndex)
        let next = loadPage(at: targetIndex)
        selectedIndex = targetIndex
        willSelect?(targetIndex, 0)
        if appearance == .visible {
            previous.beginAppearanceTransition(false, animated: false)
            next.beginAppearanceTransition(true, animated: false)
            previous.endAppearanceTransition()
            next.endAppearanceTransition()
        }
        didSelect?(targetIndex)
    }

    private func loadPage(at index: Int) -> UIViewController {
        if let page = pages[index] { return page }
        let page = pageFactories[index]()
        if let host = noticeHost { (page as? PageViewController)?.noticeHost = host }
        pages[index] = page
        addChild(page)
        let attach = {
            if self.allowsHorizontalPaging, let scroll = self.pagingScrollView {
                let size = scroll.bounds.size
                let position = self.visibleIndices.firstIndex(of: index)
                page.view.frame = CGRect(x: CGFloat(position ?? 0) * size.width, y: 0, width: size.width, height: size.height)
                page.view.isHidden = position == nil
                scroll.addSubview(page.view)
            } else {
                page.view.frame = self.view.bounds
                page.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                page.view.isHidden = true
                self.view.addSubview(page.view)
            }
            page.view.layoutIfNeeded()
        }
        if view.bounds.width > 0, view.bounds.height > 0 {
            UIView.performWithoutAnimation(attach)
        } else {
            attach()
        }
        page.didMove(toParent: self)
        return page
    }

    private func finishSwitchAppearance() {
        guard let switching = switchingPages else { return }
        switchingPages = nil
        switching.previous.endAppearanceTransition()
        switching.next.endAppearanceTransition()
    }

    private func finishContainerAppearance() {
        let page = appearingPage
        appearingPage = nil
        page?.endAppearanceTransition()
    }

    private func selectPendingPage() {
        guard !transitioning, appearance == .visible || appearance == .hidden else { return }
        if let indices = pendingVisibleIndices { setVisibleIndices(indices) }
        guard let pending = pendingSelection else { return }
        pendingSelection = nil
        select(pending.index, animated: pending.animated)
    }

    // UIKit owners release pages on MainActor, including its autorelease pool.
    // Avoid entering the back-deployed isolated-deinit runtime teardown.
    nonisolated deinit {
        MainActor.assumeIsolated {
            finishSwitchAppearance()
            finishContainerAppearance()
            for page in pages.compactMap({ $0 }) {
                PageViewController.invalidatePages(in: page)
            }
        }
    }
}
#endif
