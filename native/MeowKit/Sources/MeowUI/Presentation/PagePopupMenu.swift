#if os(iOS)
import UIKit
import MeowDebug

/// Anchored, content-adaptive pure UIKit popup menu mounted directly in the anchor's window.
/// Never uses `UIViewController.present`, so it never triggers `modalCovered`, `pageDidBecomeHidden`,
/// or system menu dismissal races.
@MainActor
public final class PagePopupMenu: UIView, PageThemeable, DebugPopupMenuControllable, UIGestureRecognizerDelegate {
    private static weak var current: PagePopupMenu?

    public struct PresentationOptions {
        public var maxWidth: CGFloat
        public var minWidth: CGFloat
        public var maxHeight: CGFloat
        public var preferredAnchorEdge: AnchorEdge
        public var style: Style
        public var matchAnchorWidth: Bool
        public var alignToAnchorLeading: Bool
        public var themeOverride: PageTheme?
        public var onWillOpen: (@MainActor () -> Void)?
        public var onDidClose: (@MainActor () -> Void)?

        public enum Style { case standard, centeredPill }

        public enum AnchorEdge {
            case automatic
            case below
            case above
        }

        public init(
            minWidth: CGFloat = 112,
            maxWidth: CGFloat = 320,
            maxHeight: CGFloat = 380,
            preferredAnchorEdge: AnchorEdge = .automatic,
            style: Style = .standard,
            matchAnchorWidth: Bool = false,
            alignToAnchorLeading: Bool = false,
            themeOverride: PageTheme? = nil,
            onWillOpen: (@MainActor () -> Void)? = nil,
            onDidClose: (@MainActor () -> Void)? = nil
        ) {
            self.minWidth = minWidth
            self.maxWidth = maxWidth
            self.maxHeight = maxHeight
            self.preferredAnchorEdge = preferredAnchorEdge
            self.style = style
            self.matchAnchorWidth = matchAnchorWidth
            self.alignToAnchorLeading = alignToAnchorLeading
            self.themeOverride = themeOverride
            self.onWillOpen = onWillOpen
            self.onDidClose = onDidClose
        }
    }

    private enum Mode {
        case standard(stack: [PageMenu])
        case reorderable(
            title: String?,
            items: [PageReorderableMenuItem],
            onSelect: @MainActor (String) -> Void,
            onReorder: @MainActor ([String]) -> Void
        )
    }

    private static let horizontalInset: CGFloat = 12
    private static let rowHorizontalPadding: CGFloat = 14
    private static let rowHeightSingle: CGFloat = 44
    private static let rowHeightSubtitle: CGFloat = 54
    private static let sectionTitleHeight: CGFloat = 28
    private static let headerHeight: CGFloat = 42
    private static let cardCornerRadius: CGFloat = 14
    private static let anchorGap: CGFloat = 6

    private weak var anchorView: UIView?
    private let anchorRectInWindow: CGRect?
    private let options: PresentationOptions
    private var mode: Mode
    private var currentTheme: PageTheme

    private let backdrop = UIControl()
    private let card = UIView()
    private let cardShadow = UIView()
    private let scrollView = UIScrollView()
    private let stackView = UIStackView()

    // Reorderable collection components (only instantiated for reorderable mode)
    private var reorderHeader: UILabel?
    private var reorderDivider: UIView?
    private var reorderCollection: UICollectionView?
    private var reorderDataSource: UICollectionViewDiffableDataSource<Int, String>?
    private var reorderItems: [PageReorderableMenuItem] = []
    private var reorderItemMap: [String: PageReorderableMenuItem] = [:]
    private var reorderOnSelect: (@MainActor (String) -> Void)?
    private var reorderOnReorder: (@MainActor ([String]) -> Void)?
    private var reorderHandleGesture: UILongPressGestureRecognizer?
    private var reorderRowGesture: UILongPressGestureRecognizer?
    private weak var activeReorderGesture: UILongPressGestureRecognizer?
    private var reorderGrabOffset = CGPoint.zero
    private var isReordering = false
    private var closed = false

    @discardableResult
    public static func show(
        _ menu: PageMenu,
        from anchor: UIView,
        theme: PageTheme? = nil,
        options: PresentationOptions = .init()
    ) -> PagePopupMenu? {
        guard !menu.isEmpty, let window = anchor.window else { return nil }
        dismissActive(animated: false)
        let resolved = options.themeOverride ?? theme ?? resolveTheme(from: anchor)
        let popup = PagePopupMenu(
            mode: .standard(stack: [menu]),
            anchorView: anchor,
            anchorRectInWindow: nil,
            theme: resolved,
            options: options
        )
        popup.mount(in: window)
        return popup
    }

    @discardableResult
    public static func show(
        _ menu: PageMenu,
        at pointInWindow: CGPoint,
        in window: UIWindow,
        theme: PageTheme,
        options: PresentationOptions = .init()
    ) -> PagePopupMenu? {
        guard !menu.isEmpty else { return nil }
        dismissActive(animated: false)
        let rect = CGRect(x: pointInWindow.x - 1, y: pointInWindow.y - 1, width: 2, height: 2)
        let resolved = options.themeOverride ?? theme
        let popup = PagePopupMenu(
            mode: .standard(stack: [menu]),
            anchorView: nil,
            anchorRectInWindow: rect,
            theme: resolved,
            options: options
        )
        popup.mount(in: window)
        return popup
    }

    @discardableResult
    public static func showReorderable(
        title: String? = nil,
        items: [PageReorderableMenuItem],
        from anchor: UIView,
        theme: PageTheme? = nil,
        maxHeight: CGFloat = 360,
        minWidth: CGFloat = 160,
        maxWidth: CGFloat = 280,
        onSelect: @escaping @MainActor (String) -> Void,
        onReorder: @escaping @MainActor ([String]) -> Void,
        onWillOpen: (@MainActor () -> Void)? = nil,
        onDidClose: (@MainActor () -> Void)? = nil
    ) -> PagePopupMenu? {
        guard !items.isEmpty, let window = anchor.window else { return nil }
        dismissActive(animated: false)
        let resolved = theme ?? resolveTheme(from: anchor)
        let opts = PresentationOptions(
            minWidth: minWidth,
            maxWidth: maxWidth,
            maxHeight: maxHeight,
            preferredAnchorEdge: .below,
            onWillOpen: onWillOpen,
            onDidClose: onDidClose
        )
        let popup = PagePopupMenu(
            mode: .reorderable(title: title, items: items, onSelect: onSelect, onReorder: onReorder),
            anchorView: anchor,
            anchorRectInWindow: nil,
            theme: resolved,
            options: opts
        )
        popup.mount(in: window)
        return popup
    }

    public static func dismissActive(animated: Bool = false) {
        current?.dismiss(animated: animated)
    }

    public static var isPresented: Bool { current != nil }

    public static func resolveTheme(from view: UIView) -> PageTheme {
        var responder: UIResponder? = view
        while let next = responder {
            if let page = next as? PageViewController {
                return page.theme
            }
            if let gradient = next as? WindowGradientView {
                return gradient.theme
            }
            responder = next.next
        }
        return PageTheme(dark: view.traitCollection.userInterfaceStyle == .dark)
    }

    private init(
        mode: Mode,
        anchorView: UIView?,
        anchorRectInWindow: CGRect?,
        theme: PageTheme,
        options: PresentationOptions
    ) {
        self.mode = mode
        self.anchorView = anchorView
        self.anchorRectInWindow = anchorRectInWindow
        self.currentTheme = theme
        self.options = options
        super.init(frame: .zero)
        accessibilityIdentifier = "page.popup.menu"
        accessibilityViewIsModal = true

        backdrop.backgroundColor = .clear
        backdrop.accessibilityIdentifier = "page.popup.menu.backdrop"
        backdrop.accessibilityLabel = "关闭菜单"
        backdrop.addAction(UIAction { [weak self] _ in self?.dismiss(animated: true) }, for: .touchUpInside)
        addSubview(backdrop)

        cardShadow.backgroundColor = .clear
        cardShadow.layer.shadowColor = UIColor.black.cgColor
        cardShadow.layer.shadowOpacity = theme.dark ? 0.45 : 0.16
        cardShadow.layer.shadowRadius = 18
        cardShadow.layer.shadowOffset = CGSize(width: 0, height: 8)
        addSubview(cardShadow)

        card.accessibilityIdentifier = "page.popup.menu.card"
        card.clipsToBounds = true
        card.layer.cornerRadius = options.style == .centeredPill ? 14 : Self.cardCornerRadius
        card.layer.cornerCurve = .continuous
        card.layer.borderWidth = 0.5
        cardShadow.addSubview(card)

        switch mode {
        case .standard:
            scrollView.showsVerticalScrollIndicator = true
            scrollView.showsHorizontalScrollIndicator = false
            scrollView.alwaysBounceVertical = false
            card.addSubview(scrollView)
            stackView.axis = .vertical
            stackView.alignment = .fill
            stackView.spacing = 0
            if options.style == .centeredPill {
                stackView.isLayoutMarginsRelativeArrangement = true
                stackView.layoutMargins = UIEdgeInsets(top: 6, left: 6, bottom: 6, right: 6)
            }
            scrollView.addSubview(stackView)
            rebuildStandardContent()
        case .reorderable(let title, let items, let onSelect, let onReorder):
            setupReorderableContent(title: title, items: items, onSelect: onSelect, onReorder: onReorder)
        }
        applyTheme(theme)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func mount(in window: UIWindow) {
        Self.current = self
        DebugPopupMenuRegistry.shared.active = self
        options.onWillOpen?()
        frame = window.bounds
        autoresizingMask = [.flexibleWidth, .flexibleHeight]
        window.addSubview(self)
        layoutPopup(in: window)

        if !UIAccessibility.isReduceMotionEnabled {
            cardShadow.alpha = 0
            cardShadow.transform = CGAffineTransform(scaleX: 0.96, y: 0.96)
            UIView.animate(withDuration: 0.16, delay: 0, options: [.curveEaseOut, .allowUserInteraction]) {
                self.cardShadow.alpha = 1
                self.cardShadow.transform = .identity
            }
        }
    }

    public func dismiss(animated: Bool = true, completion: (@MainActor () -> Void)? = nil) {
        guard !closed else {
            completion?()
            return
        }
        closed = true
        if Self.current === self { Self.current = nil }
        if DebugPopupMenuRegistry.shared.active === self { DebugPopupMenuRegistry.shared.active = nil }
        let finish: @MainActor () -> Void = { [weak self] in
            self?.removeFromSuperview()
            self?.options.onDidClose?()
            completion?()
        }
        if !animated || UIAccessibility.isReduceMotionEnabled {
            finish()
        } else {
            UIView.animate(withDuration: 0.12, delay: 0, options: [.curveEaseIn]) {
                self.cardShadow.alpha = 0
            } completion: { _ in
                MainActor.assumeIsolated { finish() }
            }
        }
    }

    public func applyTheme(_ theme: PageTheme) {
        currentTheme = theme
        card.backgroundColor = UIColor(theme.surface)
        card.layer.borderColor = UIColor(theme.border).cgColor
        cardShadow.layer.shadowOpacity = theme.dark ? 0.45 : 0.16
        reorderHeader?.textColor = UIColor(theme.muted)
        reorderDivider?.backgroundColor = UIColor(theme.border)
        if let collection = reorderCollection {
            for cell in collection.visibleCells {
                (cell as? PageReorderableMenuCell)?.applyTheme(theme)
            }
        }
        if case .standard = mode {
            rebuildStandardContent()
        }
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        backdrop.frame = bounds
        if let window {
            layoutPopup(in: window)
        }
    }

    // MARK: - Standard Menu Content

    private var activeStandardMenu: PageMenu? {
        guard case .standard(let stack) = mode else { return nil }
        return stack.last
    }

    private func rebuildStandardContent() {
        guard case .standard(let stack) = mode, let menu = stack.last else { return }
        for subview in stackView.arrangedSubviews {
            stackView.removeArrangedSubview(subview)
            subview.removeFromSuperview()
        }
        if stack.count > 1 {
            stackView.addArrangedSubview(makeBackHeader(title: menu.title ?? "返回"))
            stackView.addArrangedSubview(makeDivider(fullWidth: true))
        } else if let title = menu.title, !title.isEmpty {
            stackView.addArrangedSubview(makeTitleHeader(title: title))
            stackView.addArrangedSubview(makeDivider(fullWidth: true))
        }
        for (sectionIndex, section) in menu.sections.enumerated() {
            if sectionIndex > 0 && options.style != .centeredPill {
                stackView.addArrangedSubview(makeSectionGap())
            }
            if let sectionTitle = section.title, !sectionTitle.isEmpty {
                stackView.addArrangedSubview(makeTitleHeader(title: sectionTitle))
            }
            for (itemIndex, item) in section.items.enumerated() {
                if itemIndex > 0 && options.style != .centeredPill {
                    stackView.addArrangedSubview(makeDivider(fullWidth: false))
                }
                stackView.addArrangedSubview(makeItemRow(item))
            }
        }
        if let window {
            layoutPopup(in: window)
        }
    }

    private func makeBackHeader(title: String) -> UIView {
        let button = PagePopupMenuRowButton()
        button.accessibilityIdentifier = "page.popup.menu.back"
        button.accessibilityLabel = "返回上一级"
        button.configureBackHeader(title: title, theme: currentTheme)
        button.heightAnchor.constraint(equalToConstant: Self.headerHeight).isActive = true
        button.addAction(UIAction { [weak self] _ in
            guard let self, case .standard(var stack) = self.mode, stack.count > 1 else { return }
            stack.removeLast()
            self.mode = .standard(stack: stack)
            self.rebuildStandardContent()
        }, for: .touchUpInside)
        return button
    }

    private func makeTitleHeader(title: String) -> UIView {
        let container = UIView()
        let label = UILabel()
        label.text = title
        label.font = .systemFont(ofSize: 12, weight: .regular)
        label.textColor = UIColor(currentTheme.muted)
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(label)
        NSLayoutConstraint.activate([
            container.heightAnchor.constraint(equalToConstant: Self.sectionTitleHeight),
            label.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: Self.rowHorizontalPadding),
            label.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -Self.rowHorizontalPadding),
            label.centerYAnchor.constraint(equalTo: container.centerYAnchor),
        ])
        return container
    }

    private func makeDivider(fullWidth: Bool) -> UIView {
        let container = UIView()
        let line = UIView()
        line.backgroundColor = UIColor(currentTheme.border)
        line.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(line)
        let inset: CGFloat = fullWidth ? 0 : Self.rowHorizontalPadding
        NSLayoutConstraint.activate([
            container.heightAnchor.constraint(equalToConstant: 0.5),
            line.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: inset),
            line.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -inset),
            line.topAnchor.constraint(equalTo: container.topAnchor),
            line.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        return container
    }

    private func makeSectionGap() -> UIView {
        let view = UIView()
        view.backgroundColor = UIColor(currentTheme.border).withAlphaComponent(0.35)
        view.heightAnchor.constraint(equalToConstant: 5).isActive = true
        return view
    }

    private func makeItemRow(_ item: PageMenuItem) -> UIView {
        let row = PagePopupMenuRowButton()
        let height: CGFloat = (item.subtitle?.isEmpty == false) ? Self.rowHeightSubtitle : Self.rowHeightSingle
        row.heightAnchor.constraint(equalToConstant: height).isActive = true
        row.configure(item: item, theme: currentTheme, centeredPill: options.style == .centeredPill)
        row.addAction(UIAction { [weak self] _ in
            guard let self, item.isEnabled else { return }
            if let submenu = item.submenu, !submenu.isEmpty {
                if case .standard(var stack) = self.mode {
                    stack.append(submenu)
                    self.mode = .standard(stack: stack)
                    self.rebuildStandardContent()
                }
                return
            }
            let action = item.action
            self.dismiss(animated: false) {
                action?()
            }
        }, for: .touchUpInside)
        return row
    }

    // MARK: - Reorderable Source Menu Content

    private func setupReorderableContent(
        title: String?,
        items: [PageReorderableMenuItem],
        onSelect: @escaping @MainActor (String) -> Void,
        onReorder: @escaping @MainActor ([String]) -> Void
    ) {
        reorderItems = items
        reorderItemMap = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        reorderOnSelect = onSelect
        reorderOnReorder = onReorder

        if let title, !title.isEmpty {
            let label = UILabel()
            label.text = title
            label.font = .systemFont(ofSize: 12, weight: .regular)
            label.textColor = UIColor(currentTheme.muted)
            card.addSubview(label)
            reorderHeader = label
            let divider = UIView()
            divider.backgroundColor = UIColor(currentTheme.border)
            card.addSubview(divider)
            reorderDivider = divider
        }

        let layout = UICollectionViewFlowLayout()
        layout.scrollDirection = .vertical
        layout.minimumLineSpacing = 0
        layout.minimumInteritemSpacing = 0
        let collection = UICollectionView(frame: .zero, collectionViewLayout: layout)
        collection.backgroundColor = .clear
        collection.showsVerticalScrollIndicator = true
        collection.alwaysBounceVertical = false
        collection.accessibilityIdentifier = "page.popup.menu.reorderable"
        collection.delegate = self
        collection.register(PageReorderableMenuCell.self, forCellWithReuseIdentifier: PageReorderableMenuCell.reuseIdentifier)
        card.addSubview(collection)
        reorderCollection = collection

        let ds = UICollectionViewDiffableDataSource<Int, String>(collectionView: collection) { [weak self] cv, indexPath, id in
            let cell = cv.dequeueReusableCell(withReuseIdentifier: PageReorderableMenuCell.reuseIdentifier, for: indexPath) as! PageReorderableMenuCell
            if let self, let item = self.reorderItemMap[id] {
                let isLast = indexPath.item == self.reorderItems.count - 1
                cell.configure(item: item, isLast: isLast, theme: self.currentTheme)
            }
            return cell
        }
        ds.reorderingHandlers.canReorderItem = { [weak self] id in
            self?.reorderItemMap[id]?.isReorderable == true
        }
        ds.reorderingHandlers.didReorder = { [weak self] transaction in
            guard let self else { return }
            let orderedIDs = transaction.finalSnapshot.itemIdentifiers
            let ordered = orderedIDs.compactMap { self.reorderItemMap[$0] }
            self.reorderItems = ordered
            self.refreshVisibleReorderDividers()
            let reorderableIDs = ordered.filter(\.isReorderable).map(\.id)
            self.reorderOnReorder?(reorderableIDs)
        }
        reorderDataSource = ds

        var snapshot = NSDiffableDataSourceSnapshot<Int, String>()
        snapshot.appendSections([0])
        snapshot.appendItems(items.map(\.id), toSection: 0)
        ds.apply(snapshot, animatingDifferences: false)

        let handle = UILongPressGestureRecognizer(target: self, action: #selector(handleReorderGesture(_:)))
        handle.minimumPressDuration = 0
        handle.delegate = self
        collection.addGestureRecognizer(handle)
        collection.panGestureRecognizer.require(toFail: handle)
        reorderHandleGesture = handle

        let row = UILongPressGestureRecognizer(target: self, action: #selector(handleReorderGesture(_:)))
        row.minimumPressDuration = 0.38
        row.allowableMovement = 9
        row.delegate = self
        collection.addGestureRecognizer(row)
        reorderRowGesture = row
    }

    private func refreshVisibleReorderDividers() {
        guard let collection = reorderCollection, let ds = reorderDataSource else { return }
        let total = ds.snapshot().itemIdentifiers.count
        for indexPath in collection.indexPathsForVisibleItems {
            if let cell = collection.cellForItem(at: indexPath) as? PageReorderableMenuCell {
                cell.setDividerHidden(indexPath.item >= total - 1)
            }
        }
    }

    public func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard !isReordering, let collection = reorderCollection,
              gestureRecognizer === reorderHandleGesture || gestureRecognizer === reorderRowGesture,
              let indexPath = collection.indexPathForItem(at: touch.location(in: collection)),
              let id = reorderDataSource?.itemIdentifier(for: indexPath),
              let item = reorderItemMap[id], item.isReorderable,
              let cell = collection.cellForItem(at: indexPath) as? PageReorderableMenuCell else {
            return false
        }
        let inHandle = cell.isReorderHandle(at: touch.location(in: cell))
        return gestureRecognizer === reorderHandleGesture ? inHandle : !inHandle
    }

    @objc private func handleReorderGesture(_ gesture: UILongPressGestureRecognizer) {
        guard let collection = reorderCollection else { return }
        let point = gesture.location(in: collection)
        switch gesture.state {
        case .began:
            guard !isReordering,
                  let indexPath = collection.indexPathForItem(at: point),
                  let id = reorderDataSource?.itemIdentifier(for: indexPath),
                  let item = reorderItemMap[id], item.isReorderable,
                  let attrs = collection.layoutAttributesForItem(at: indexPath),
                  collection.beginInteractiveMovementForItem(at: indexPath) else { return }
            isReordering = true
            activeReorderGesture = gesture
            reorderGrabOffset = CGPoint(x: point.x - attrs.center.x, y: point.y - attrs.center.y)
            (collection.cellForItem(at: indexPath) as? PageReorderableMenuCell)?.setLifted(true)
        case .changed:
            guard isReordering, gesture === activeReorderGesture else { return }
            let targetY = point.y - reorderGrabOffset.y
            let minY = minimumReorderableCenterY(in: collection)
            let clamped = CGPoint(x: collection.bounds.midX, y: max(minY, targetY))
            collection.updateInteractiveMovementTargetPosition(clamped)
        case .ended:
            guard isReordering, gesture === activeReorderGesture else { return }
            isReordering = false
            activeReorderGesture = nil
            clearLiftedCells(in: collection)
            collection.endInteractiveMovement()
        case .cancelled, .failed:
            guard isReordering, gesture === activeReorderGesture else { return }
            isReordering = false
            activeReorderGesture = nil
            clearLiftedCells(in: collection)
            collection.cancelInteractiveMovement()
        default:
            break
        }
    }

    private func minimumReorderableCenterY(in collection: UICollectionView) -> CGFloat {
        guard let firstMovable = reorderItems.firstIndex(where: \.isReorderable) else { return 0 }
        let path = IndexPath(item: firstMovable, section: 0)
        return collection.layoutAttributesForItem(at: path)?.center.y ?? 0
    }

    private func clearLiftedCells(in collection: UICollectionView) {
        for cell in collection.visibleCells {
            (cell as? PageReorderableMenuCell)?.setLifted(false)
        }
    }

    // MARK: - Measurement & Layout

    private func measureContentSize(maxWidth: CGFloat) -> CGSize {
        let titleFont = UIFont.systemFont(ofSize: 15, weight: .regular)
        let subtitleFont = UIFont.systemFont(ofSize: 12, weight: .regular)
        let headerFont = UIFont.systemFont(ofSize: 12, weight: .regular)

        func textWidth(_ text: String, font: UIFont) -> CGFloat {
            ceil((text as NSString).size(withAttributes: [.font: font]).width)
        }

        switch mode {
        case .standard(let stack):
            guard let menu = stack.last else { return .zero }
            var neededWidth: CGFloat = options.minWidth
            var totalHeight: CGFloat = 0

            if stack.count > 1 {
                let title = menu.title ?? "返回"
                neededWidth = max(neededWidth, Self.rowHorizontalPadding * 2 + 24 + textWidth(title, font: titleFont))
                totalHeight += Self.headerHeight + 0.5
            } else if let title = menu.title, !title.isEmpty {
                neededWidth = max(neededWidth, Self.rowHorizontalPadding * 2 + textWidth(title, font: headerFont))
                totalHeight += Self.sectionTitleHeight + 0.5
            }

            for (sectionIndex, section) in menu.sections.enumerated() {
                if sectionIndex > 0 { totalHeight += 5 }
                if let sectionTitle = section.title, !sectionTitle.isEmpty {
                    neededWidth = max(neededWidth, Self.rowHorizontalPadding * 2 + textWidth(sectionTitle, font: headerFont))
                    totalHeight += Self.sectionTitleHeight
                }
                for (itemIndex, item) in section.items.enumerated() {
                    if itemIndex > 0 { totalHeight += 0.5 }
                    totalHeight += (item.subtitle?.isEmpty == false) ? Self.rowHeightSubtitle : Self.rowHeightSingle
                    var rowW = Self.rowHorizontalPadding * 2
                    if item.icon != nil { rowW += 26 }
                    let labelW = max(
                        textWidth(item.title, font: titleFont),
                        item.subtitle.map { textWidth($0, font: subtitleFont) } ?? 0
                    )
                    rowW += labelW
                    if item.isSelected || item.submenu != nil { rowW += 26 }
                    neededWidth = max(neededWidth, rowW)
                }
            }
            if options.style == .centeredPill {
                neededWidth += 12
                totalHeight += 12
            }
            return CGSize(width: min(maxWidth, max(options.minWidth, neededWidth)), height: totalHeight)

        case .reorderable(let title, _, _, _):
            var neededWidth: CGFloat = options.minWidth
            var totalHeight: CGFloat = 0
            if let title, !title.isEmpty {
                neededWidth = max(neededWidth, Self.rowHorizontalPadding * 2 + textWidth(title, font: headerFont))
                totalHeight += Self.sectionTitleHeight + 0.5
            }
            for item in reorderItems {
                totalHeight += (item.subtitle?.isEmpty == false) ? Self.rowHeightSubtitle : Self.rowHeightSingle
                var rowW = Self.rowHorizontalPadding * 2 + 26 // check slot + padding
                let labelW = max(
                    textWidth(item.title, font: titleFont),
                    item.subtitle.map { textWidth($0, font: subtitleFont) } ?? 0
                )
                rowW += labelW
                if item.isReorderable { rowW += 36 }
                neededWidth = max(neededWidth, rowW)
            }
            return CGSize(width: min(maxWidth, max(options.minWidth, neededWidth)), height: totalHeight)
        }
    }

    private func layoutPopup(in window: UIWindow) {
        backdrop.frame = bounds
        let safe = window.safeAreaInsets
        let safeBounds = CGRect(
            x: safe.left + Self.horizontalInset,
            y: safe.top + 8,
            width: max(120, window.bounds.width - safe.left - safe.right - Self.horizontalInset * 2),
            height: max(120, window.bounds.height - safe.top - safe.bottom - 16)
        )
        let anchorRect: CGRect
        if let anchorView, anchorView.window != nil {
            anchorRect = anchorView.convert(anchorView.bounds, to: self)
        } else if let anchorRectInWindow {
            anchorRect = anchorRectInWindow
        } else {
            anchorRect = CGRect(x: safeBounds.midX, y: safeBounds.minY + 44, width: 1, height: 1)
        }

        let maxAllowedWidth = min(options.maxWidth, safeBounds.width)
        let contentSize = measureContentSize(maxWidth: maxAllowedWidth)

        let spaceBelow = max(0, safeBounds.maxY - (anchorRect.maxY + Self.anchorGap))
        let spaceAbove = max(0, (anchorRect.minY - Self.anchorGap) - safeBounds.minY)

        let placeAbove: Bool
        switch options.preferredAnchorEdge {
        case .above:
            placeAbove = spaceAbove >= min(contentSize.height, 140) || spaceAbove > spaceBelow
        case .below:
            placeAbove = spaceBelow < min(contentSize.height, 140) && spaceAbove > spaceBelow
        case .automatic:
            placeAbove = spaceBelow < min(contentSize.height, options.maxHeight) && spaceAbove > spaceBelow
        }

        let availableVertical = placeAbove ? spaceAbove : spaceBelow
        let cardHeight = min(contentSize.height, min(options.maxHeight, max(Self.rowHeightSingle, availableVertical)))
        let cardWidth = options.matchAnchorWidth ? min(maxAllowedWidth, max(options.minWidth, anchorRect.width)) : contentSize.width

        // Align left edge with anchor when on left half, right edge when on right half.
        let preferTrailingAlign = anchorRect.midX > safeBounds.midX
        var originX = options.alignToAnchorLeading ? anchorRect.minX : (preferTrailingAlign ? (anchorRect.maxX - cardWidth) : anchorRect.minX)
        originX = min(safeBounds.maxX - cardWidth, max(safeBounds.minX, originX))

        var originY: CGFloat
        if placeAbove {
            originY = anchorRect.minY - Self.anchorGap - cardHeight
            originY = max(safeBounds.minY, originY)
        } else {
            originY = anchorRect.maxY + Self.anchorGap
            originY = min(safeBounds.maxY - cardHeight, originY)
        }

        let targetFrame = CGRect(x: round(originX), y: round(originY), width: round(cardWidth), height: round(cardHeight))
        let savedTransform = cardShadow.transform
        cardShadow.transform = .identity
        cardShadow.frame = targetFrame
        cardShadow.layer.shadowPath = UIBezierPath(roundedRect: cardShadow.bounds, cornerRadius: Self.cardCornerRadius).cgPath
        card.frame = cardShadow.bounds
        cardShadow.transform = savedTransform

        switch mode {
        case .standard:
            scrollView.frame = card.bounds
            stackView.frame = CGRect(x: 0, y: 0, width: card.bounds.width, height: contentSize.height)
            scrollView.contentSize = CGSize(width: card.bounds.width, height: contentSize.height)
            scrollView.isScrollEnabled = contentSize.height > card.bounds.height + 0.5
        case .reorderable:
            var topY: CGFloat = 0
            if let reorderHeader {
                reorderHeader.frame = CGRect(
                    x: Self.rowHorizontalPadding,
                    y: 0,
                    width: max(0, card.bounds.width - Self.rowHorizontalPadding * 2),
                    height: Self.sectionTitleHeight
                )
                topY = Self.sectionTitleHeight
                reorderDivider?.frame = CGRect(x: 0, y: topY, width: card.bounds.width, height: 0.5)
                topY += 0.5
            }
            if let collection = reorderCollection {
                let nextFrame = CGRect(x: 0, y: topY, width: card.bounds.width, height: max(0, card.bounds.height - topY))
                let widthChanged = abs(collection.frame.width - nextFrame.width) > 0.5
                collection.frame = nextFrame
                if widthChanged {
                    collection.collectionViewLayout.invalidateLayout()
                }
                collection.isScrollEnabled = contentSize.height > card.bounds.height + 0.5
            }
        }
    }

    // MARK: - DebugPopupMenuControllable

    public func debugMenuSnapshot() -> DebugJSONValue {
        switch mode {
        case .standard(let stack):
            let menu = stack.last
            let items = (menu?.allItems ?? []).enumerated().map { idx, item -> DebugJSONValue in
                .object([
                    "index": .int(idx),
                    "id": .string(item.id),
                    "title": .string(item.title),
                    "subtitle": .optional(item.subtitle),
                    "selected": .bool(item.isSelected),
                    "enabled": .bool(item.isEnabled),
                    "destructive": .bool(item.isDestructive),
                    "hasSubmenu": .bool(item.submenu != nil),
                ])
            }
            return .object([
                "kind": .string("standard"),
                "title": .optional(menu?.title),
                "depth": .int(stack.count),
                "bounds": .object([
                    "x": .number(Double(cardShadow.frame.minX)),
                    "y": .number(Double(cardShadow.frame.minY)),
                    "w": .number(Double(cardShadow.frame.width)),
                    "h": .number(Double(cardShadow.frame.height)),
                ]),
                "items": .array(items),
            ])
        case .reorderable(let title, _, _, _):
            let items = reorderItems.enumerated().map { idx, item -> DebugJSONValue in
                .object([
                    "index": .int(idx),
                    "id": .string(item.id),
                    "title": .string(item.title),
                    "subtitle": .optional(item.subtitle),
                    "selected": .bool(item.isSelected),
                    "reorderable": .bool(item.isReorderable),
                ])
            }
            return .object([
                "kind": .string("reorderable"),
                "title": .optional(title),
                "bounds": .object([
                    "x": .number(Double(cardShadow.frame.minX)),
                    "y": .number(Double(cardShadow.frame.minY)),
                    "w": .number(Double(cardShadow.frame.width)),
                    "h": .number(Double(cardShadow.frame.height)),
                ]),
                "items": .array(items),
            ])
        }
    }

    public func debugInvokeMenuItem(id: String?, title: String?, index: Int?) throws -> DebugJSONValue {
        switch mode {
        case .standard(var stack):
            guard let menu = stack.last else { throw DebugAPIError.invalidState("Menu is empty") }
            let items = menu.allItems
            let target: PageMenuItem
            if let id, let found = items.first(where: { $0.id == id || $0.accessibilityIdentifier == id }) {
                target = found
            } else if let title, let found = items.first(where: { $0.title == title }) {
                target = found
            } else if let index, items.indices.contains(index) {
                target = items[index]
            } else {
                throw DebugAPIError.notFound("Menu item not found")
            }
            guard target.isEnabled else {
                throw DebugAPIError.invalidState("Menu item '\(target.title)' is disabled")
            }
            if let submenu = target.submenu, !submenu.isEmpty {
                stack.append(submenu)
                mode = .standard(stack: stack)
                rebuildStandardContent()
                return .object(["enteredSubmenu": .string(target.title)])
            }
            let action = target.action
            dismiss(animated: false) {
                action?()
            }
            return .object(["invoked": .string(target.id), "title": .string(target.title)])

        case .reorderable:
            let target: PageReorderableMenuItem
            if let id, let found = reorderItems.first(where: { $0.id == id }) {
                target = found
            } else if let title, let found = reorderItems.first(where: { $0.title == title }) {
                target = found
            } else if let index, reorderItems.indices.contains(index) {
                target = reorderItems[index]
            } else {
                throw DebugAPIError.notFound("Reorderable menu item not found")
            }
            let select = reorderOnSelect
            dismiss(animated: false) {
                select?(target.id)
            }
            return .object(["selected": .string(target.id), "title": .string(target.title)])
        }
    }

    public func debugReorderMenu(orderedIDs: [String]) throws -> DebugJSONValue {
        guard case .reorderable = mode else {
            throw DebugAPIError.invalidState("Active menu is not reorderable")
        }
        let pinned = reorderItems.filter { !$0.isReorderable }
        let movable = reorderItems.filter(\.isReorderable)
        let byID = Dictionary(uniqueKeysWithValues: movable.map { ($0.id, $0) })
        var reordered: [PageReorderableMenuItem] = []
        var seen = Set<String>()
        for id in orderedIDs {
            guard let item = byID[id], seen.insert(id).inserted else { continue }
            reordered.append(item)
        }
        for item in movable where seen.insert(item.id).inserted {
            reordered.append(item)
        }
        reorderItems = pinned + reordered
        if let ds = reorderDataSource {
            var snapshot = NSDiffableDataSourceSnapshot<Int, String>()
            snapshot.appendSections([0])
            snapshot.appendItems(reorderItems.map(\.id), toSection: 0)
            ds.apply(snapshot, animatingDifferences: false)
        }
        let ids = reordered.map(\.id)
        reorderOnReorder?(ids)
        return .object(["orderedIds": .array(ids.map(DebugJSONValue.string))])
    }

    public func debugDismissMenu() {
        dismiss(animated: false)
    }
}

extension PagePopupMenu: UICollectionViewDelegate, UICollectionViewDelegateFlowLayout {
    public func collectionView(
        _ collectionView: UICollectionView,
        layout collectionViewLayout: UICollectionViewLayout,
        sizeForItemAt indexPath: IndexPath
    ) -> CGSize {
        let hasSubtitle = reorderItems.indices.contains(indexPath.item) && reorderItems[indexPath.item].subtitle?.isEmpty == false
        return CGSize(width: collectionView.bounds.width, height: hasSubtitle ? Self.rowHeightSubtitle : Self.rowHeightSingle)
    }

    public func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        collectionView.deselectItem(at: indexPath, animated: false)
        guard let id = reorderDataSource?.itemIdentifier(for: indexPath) else { return }
        let onSelect = reorderOnSelect
        dismiss(animated: false) {
            onSelect?(id)
        }
    }

    public func collectionView(
        _ collectionView: UICollectionView,
        targetIndexPathForMoveFromItemAt originalIndexPath: IndexPath,
        toProposedIndexPath proposedIndexPath: IndexPath
    ) -> IndexPath {
        guard let firstMovable = reorderItems.firstIndex(where: \.isReorderable) else { return originalIndexPath }
        if proposedIndexPath.item < firstMovable {
            return IndexPath(item: firstMovable, section: proposedIndexPath.section)
        }
        return proposedIndexPath
    }
}

// MARK: - Internal Row Views

@MainActor
private extension PageTheme {
    /// Dark popup menus need a visibly stronger row highlight than the faint page chip tint.
    var popupRowHighlight: UIColor { dark ? UIColor(white: 1, alpha: 0.2) : UIColor(chip) }
    var popupRowSelected: UIColor { dark ? UIColor(white: 1, alpha: 0.16) : UIColor(chip) }
}

@MainActor
private final class PagePopupMenuRowButton: UIControl {
    private let iconView = UIImageView()
    private let titleLabel = UILabel()
    private let subtitleLabel = UILabel()
    private let textStack = UIStackView()
    private let trailingView = UIImageView()
    private let rowStack = UIStackView()
    private var highlightColor: UIColor = .clear
    private var baseBackgroundColor: UIColor = .clear

    override var isHighlighted: Bool {
        didSet {
            backgroundColor = (isHighlighted && isEnabled) ? highlightColor : baseBackgroundColor
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        iconView.contentMode = .scaleAspectFit
        iconView.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 15, weight: .regular)
        iconView.setContentHuggingPriority(.required, for: .horizontal)
        iconView.setContentCompressionResistancePriority(.required, for: .horizontal)
        NSLayoutConstraint.activate([
            iconView.widthAnchor.constraint(equalToConstant: 16),
            iconView.heightAnchor.constraint(equalToConstant: 16),
        ])

        titleLabel.font = .systemFont(ofSize: 15, weight: .regular)
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.numberOfLines = 1

        subtitleLabel.font = .systemFont(ofSize: 12, weight: .regular)
        subtitleLabel.lineBreakMode = .byTruncatingTail
        subtitleLabel.numberOfLines = 1
        subtitleLabel.isHidden = true

        textStack.axis = .vertical
        textStack.spacing = 2
        textStack.isUserInteractionEnabled = false
        textStack.addArrangedSubview(titleLabel)
        textStack.addArrangedSubview(subtitleLabel)

        trailingView.contentMode = .scaleAspectFit
        trailingView.setContentHuggingPriority(.required, for: .horizontal)
        trailingView.setContentCompressionResistancePriority(.required, for: .horizontal)
        NSLayoutConstraint.activate([
            trailingView.widthAnchor.constraint(equalToConstant: 16),
            trailingView.heightAnchor.constraint(equalToConstant: 16),
        ])

        rowStack.axis = .horizontal
        rowStack.alignment = .center
        rowStack.spacing = 8
        rowStack.isUserInteractionEnabled = false
        rowStack.translatesAutoresizingMaskIntoConstraints = false
        for view in [iconView, textStack, trailingView] as [UIView] {
            rowStack.addArrangedSubview(view)
        }
        addSubview(rowStack)
        NSLayoutConstraint.activate([
            rowStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            rowStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            rowStack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(item: PageMenuItem, theme: PageTheme, centeredPill: Bool = false) {
        isEnabled = item.isEnabled
        accessibilityIdentifier = item.accessibilityIdentifier ?? "page.popup.menu.item.\(item.id)"
        accessibilityLabel = item.subtitle.map { "\(item.title)，\($0)" } ?? item.title
        var traits: UIAccessibilityTraits = .button
        if item.isSelected { traits.insert(.selected) }
        if !item.isEnabled { traits.insert(.notEnabled) }
        accessibilityTraits = traits
        highlightColor = centeredPill && !theme.dark
            ? theme.popupRowHighlight.withAlphaComponent(0.65)
            : theme.popupRowHighlight
        layer.cornerRadius = centeredPill ? 10 : 0
        layer.cornerCurve = .continuous
        clipsToBounds = centeredPill
        baseBackgroundColor = centeredPill && item.isSelected ? theme.popupRowSelected : .clear
        backgroundColor = baseBackgroundColor

        let inkColor: UIColor = !item.isEnabled
            ? UIColor(theme.muted)
            : item.isDestructive
                ? UIColor(theme.settings.danger)
                : item.isSelected ? UIColor(theme.accent) : UIColor(theme.ink)

        titleLabel.text = item.title
        titleLabel.textAlignment = centeredPill ? .center : .natural
        titleLabel.font = centeredPill
            ? UIFontMetrics(forTextStyle: .subheadline).scaledFont(for: .systemFont(ofSize: 14, weight: .regular))
            : .systemFont(ofSize: 15, weight: .regular)
        titleLabel.textColor = centeredPill ? UIColor(theme.ink) : inkColor

        if centeredPill {
            subtitleLabel.text = nil
            subtitleLabel.isHidden = true
        } else if let subtitle = item.subtitle, !subtitle.isEmpty {
            subtitleLabel.text = subtitle
            subtitleLabel.textColor = UIColor(theme.muted)
            subtitleLabel.isHidden = false
        } else {
            subtitleLabel.text = nil
            subtitleLabel.isHidden = true
        }

        if centeredPill {
            iconView.image = nil
            iconView.isHidden = true
        } else if let icon = item.icon {
            iconView.image = icon.withRenderingMode(.alwaysTemplate)
            iconView.tintColor = inkColor
            iconView.isHidden = false
        } else {
            iconView.image = nil
            iconView.isHidden = true
        }

        if centeredPill {
            trailingView.image = nil
            trailingView.isHidden = true
        } else if item.submenu != nil {
            trailingView.image = UIImage(
                systemName: "chevron.forward",
                withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .regular)
            )
            trailingView.tintColor = UIColor(theme.muted)
            trailingView.isHidden = false
        } else if item.isSelected {
            trailingView.image = UIImage(
                systemName: "checkmark",
                withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .regular)
            )
            trailingView.tintColor = UIColor(theme.accent)
            trailingView.isHidden = false
        } else {
            trailingView.image = nil
            trailingView.isHidden = true
        }
    }

    func configureBackHeader(title: String, theme: PageTheme) {
        isEnabled = true
        highlightColor = theme.popupRowHighlight
        baseBackgroundColor = .clear
        backgroundColor = baseBackgroundColor
        iconView.image = PageIcon.image(.back, size: 16)
        iconView.tintColor = UIColor(theme.accent)
        iconView.isHidden = false
        titleLabel.text = title
        titleLabel.textColor = UIColor(theme.ink)
        subtitleLabel.text = nil
        subtitleLabel.isHidden = true
        trailingView.image = nil
        trailingView.isHidden = true
    }
}

@MainActor
private final class PageReorderableMenuCell: UICollectionViewCell, PageThemeable {
    static let reuseIdentifier = "PageReorderableMenuCell"

    private let checkView = UIImageView()
    private let titleLabel = UILabel()
    private let subtitleLabel = UILabel()
    private let textStack = UIStackView()
    private let handleView = UIImageView()
    private let divider = UIView()
    private var currentTheme = PageTheme()
    private var isSelectedItem = false
    private var isReorderableItem = true

    override var isHighlighted: Bool {
        didSet {
            contentView.backgroundColor = isHighlighted ? currentTheme.popupRowHighlight : .clear
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        contentView.backgroundColor = .clear

        checkView.contentMode = .scaleAspectFit
        checkView.image = UIImage(
            systemName: "checkmark",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .regular)
        )
        titleLabel.font = .systemFont(ofSize: 15, weight: .regular)
        titleLabel.lineBreakMode = .byTruncatingTail
        subtitleLabel.font = .systemFont(ofSize: 12, weight: .regular)
        subtitleLabel.lineBreakMode = .byTruncatingTail
        subtitleLabel.isHidden = true
        textStack.axis = .vertical
        textStack.spacing = 2
        textStack.addArrangedSubview(titleLabel)
        textStack.addArrangedSubview(subtitleLabel)

        handleView.image = PageIcon.image(.reorder, size: 18)
        handleView.contentMode = .center
        handleView.accessibilityLabel = "拖动排序"

        for view in [checkView, textStack, handleView, divider] as [UIView] {
            contentView.addSubview(view)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(item: PageReorderableMenuItem, isLast: Bool, theme: PageTheme) {
        isSelectedItem = item.isSelected
        isReorderableItem = item.isReorderable
        accessibilityIdentifier = item.accessibilityIdentifier ?? "page.popup.menu.item.\(item.id)"
        accessibilityLabel = item.subtitle.map { "\(item.title)，\($0)" } ?? item.title
        accessibilityTraits = item.isSelected ? [.button, .selected] : .button
        titleLabel.text = item.title
        if let subtitle = item.subtitle, !subtitle.isEmpty {
            subtitleLabel.text = subtitle
            subtitleLabel.isHidden = false
        } else {
            subtitleLabel.text = nil
            subtitleLabel.isHidden = true
        }
        checkView.isHidden = !item.isSelected
        handleView.isHidden = !item.isReorderable
        divider.isHidden = isLast
        applyTheme(theme)
        setNeedsLayout()
    }

    func setDividerHidden(_ hidden: Bool) {
        divider.isHidden = hidden
    }

    func setLifted(_ lifted: Bool) {
        contentView.backgroundColor = lifted ? currentTheme.popupRowHighlight : .clear
        layer.shadowOpacity = lifted ? 0.16 : 0
        layer.shadowRadius = lifted ? 10 : 0
        layer.shadowOffset = lifted ? CGSize(width: 0, height: 4) : .zero
    }

    func isReorderHandle(at point: CGPoint) -> Bool {
        guard isReorderableItem, !handleView.isHidden else { return false }
        return point.x >= bounds.width - 44
    }

    func applyTheme(_ theme: PageTheme) {
        currentTheme = theme
        checkView.tintColor = UIColor(theme.accent)
        titleLabel.textColor = UIColor(isSelectedItem ? theme.accent : theme.ink)
        subtitleLabel.textColor = UIColor(theme.muted)
        handleView.tintColor = UIColor(theme.muted)
        divider.backgroundColor = UIColor(theme.border)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let width = contentView.bounds.width
        let height = contentView.bounds.height
        checkView.frame = CGRect(x: 12, y: (height - 16) / 2, width: 16, height: 16)
        let trailingSpace: CGFloat = isReorderableItem ? 44 : 14
        let textX: CGFloat = 34
        let textWidth = max(0, width - textX - trailingSpace)
        let textHeight: CGFloat = subtitleLabel.isHidden ? 20 : 36
        textStack.frame = CGRect(x: textX, y: (height - textHeight) / 2, width: textWidth, height: textHeight)
        handleView.frame = CGRect(x: width - 44, y: 0, width: 44, height: height)
        divider.frame = CGRect(x: 14, y: height - 0.5, width: max(0, width - 28), height: 0.5)
    }
}

// MARK: - Button & Long-Press Helpers

@MainActor private var pageMenuActionKey: UInt8 = 0
@MainActor private var pageLongPressKey: UInt8 = 0

@MainActor
private final class PageButtonMenuBinding: NSObject {
    var provider: @MainActor () -> PageMenu?
    var optionsProvider: (@MainActor () -> PagePopupMenu.PresentationOptions)?
    weak var button: UIButton?

    init(
        button: UIButton,
        provider: @escaping @MainActor () -> PageMenu?,
        optionsProvider: (@MainActor () -> PagePopupMenu.PresentationOptions)?
    ) {
        self.button = button
        self.provider = provider
        self.optionsProvider = optionsProvider
        super.init()
    }

    @objc func tapped() {
        guard let button, let menu = provider(), !menu.isEmpty else { return }
        let opts = optionsProvider?() ?? PagePopupMenu.PresentationOptions()
        PagePopupMenu.show(menu, from: button, options: opts)
    }
}

@MainActor
public extension UIButton {
    /// Binds this button's primary tap to show a custom `PagePopupMenu` anchored to the button.
    func setPageMenu(
        options: (@MainActor () -> PagePopupMenu.PresentationOptions)? = nil,
        _ provider: @escaping @MainActor () -> PageMenu?
    ) {
        if let existing = objc_getAssociatedObject(self, &pageMenuActionKey) as? PageButtonMenuBinding {
            existing.provider = provider
            existing.optionsProvider = options
            return
        }
        let binding = PageButtonMenuBinding(button: self, provider: provider, optionsProvider: options)
        addTarget(binding, action: #selector(PageButtonMenuBinding.tapped), for: .touchUpInside)
        objc_setAssociatedObject(self, &pageMenuActionKey, binding, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }

    private func clearPageMenu() {
        guard let existing = objc_getAssociatedObject(self, &pageMenuActionKey) as? PageButtonMenuBinding else { return }
        removeTarget(existing, action: #selector(PageButtonMenuBinding.tapped), for: .touchUpInside)
        objc_setAssociatedObject(self, &pageMenuActionKey, nil, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }

    func setPageMenu(
        _ menu: PageMenu?,
        options: (@MainActor () -> PagePopupMenu.PresentationOptions)? = nil
    ) {
        if let menu, !menu.isEmpty {
            setPageMenu(options: options) { menu }
        } else {
            clearPageMenu()
        }
    }
}

@MainActor
private final class PageLongPressMenuBinding: NSObject {
    weak var view: UIView?
    let gesture: UILongPressGestureRecognizer
    var provider: @MainActor (CGPoint) -> PageMenu?

    init(view: UIView, provider: @escaping @MainActor (CGPoint) -> PageMenu?) {
        self.view = view
        self.provider = provider
        gesture = UILongPressGestureRecognizer()
        super.init()
        gesture.minimumPressDuration = 0.45
        gesture.addTarget(self, action: #selector(recognized(_:)))
        view.addGestureRecognizer(gesture)
    }

    @objc func recognized(_ recognizer: UILongPressGestureRecognizer) {
        guard recognizer.state == .began, let view, let window = view.window else { return }
        let local = recognizer.location(in: view)
        guard let menu = provider(local), !menu.isEmpty else { return }
        let point = recognizer.location(in: window)
        PagePopupMenu.show(menu, at: point, in: window, theme: PagePopupMenu.resolveTheme(from: view))
    }

    func detach() {
        view?.removeGestureRecognizer(gesture)
    }
}

@MainActor
public extension UIView {
    /// Attaches a long-press gesture that opens a custom `PagePopupMenu` at the touch point.
    func setPageLongPressMenu(_ provider: (@MainActor (CGPoint) -> PageMenu?)?) {
        if let existing = objc_getAssociatedObject(self, &pageLongPressKey) as? PageLongPressMenuBinding {
            if let provider {
                existing.provider = provider
                return
            }
            existing.detach()
            objc_setAssociatedObject(self, &pageLongPressKey, nil, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
            return
        }
        guard let provider else { return }
        let binding = PageLongPressMenuBinding(view: self, provider: provider)
        objc_setAssociatedObject(self, &pageLongPressKey, binding, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }
}
#endif
