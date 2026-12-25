#if os(iOS)
import UIKit

public struct PageNoticeItem {
    public let key: String
    public let text: String
    public let persistent: Bool
    public let priority: Int
    public let onTap: (@MainActor () -> Void)?
    public let acknowledged: (@MainActor () -> Void)?

    public init(
        key: String,
        text: String,
        persistent: Bool = false,
        priority: Int = 0,
        onTap: (@MainActor () -> Void)? = nil,
        acknowledged: (@MainActor () -> Void)? = nil
    ) {
        self.key = key
        self.text = text
        self.persistent = persistent
        self.priority = priority
        self.onTap = onTap
        self.acknowledged = acknowledged
    }
}

@MainActor
public protocol PageNoticeHost: AnyObject {
    func enqueueNotice(_ item: PageNoticeItem)
    func clearNotice(key: String)
}

/// Persistent error-source deduplicator and notice dispatcher for `PageViewController`.
@MainActor
final class PageFeedbackQueue {
    private var presentedErrorSources: [String: AnyHashable] = [:]

    func enqueueError(
        _ message: String?,
        key: String? = nil,
        acknowledged: (@MainActor () -> Void)? = nil,
        presenter: PageViewController
    ) {
        guard let text = message?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty,
              let host = presenter.noticeHost else { return }
        host.enqueueNotice(PageNoticeItem(key: key ?? "e:\(text)", text: text, acknowledged: acknowledged))
    }

    func enqueueNotice(
        title: String,
        message: String? = nil,
        key: String? = nil,
        acknowledged: (@MainActor () -> Void)? = nil,
        presenter: PageViewController
    ) {
        guard let host = presenter.noticeHost else { return }
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let m = message?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let text = (m.isEmpty || m == t) ? t : ((t.isEmpty || t == "错误") ? m : "\(t)：\(m)")
        guard !text.isEmpty else { return }
        host.enqueueNotice(PageNoticeItem(key: key ?? "n:\(text)", text: text, acknowledged: acknowledged))
    }

    func clearNotice(key: String, presenter: PageViewController) {
        presenter.noticeHost?.clearNotice(key: key)
    }

    func syncErrorSource(
        _ sourceKey: String,
        message: String?,
        token: AnyHashable?,
        acknowledged: (@MainActor () -> Void)?,
        presenter: PageViewController
    ) {
        guard let message, !message.isEmpty else {
            presentedErrorSources.removeValue(forKey: sourceKey)
            clearNotice(key: "source:\(sourceKey)", presenter: presenter)
            return
        }
        let resolvedToken = token ?? AnyHashable(message)
        guard presentedErrorSources[sourceKey] != resolvedToken else { return }
        presentedErrorSources[sourceKey] = resolvedToken
        enqueueError(message, key: "source:\(sourceKey)", acknowledged: acknowledged, presenter: presenter)
    }

    func clearErrorSource(_ sourceKey: String) { presentedErrorSources.removeValue(forKey: sourceKey) }
    func clear() { presentedErrorSources.removeAll() }
}

/// Permanent top-center non-blocking slide-down notice overlay slot owned by the root container.
@MainActor
public final class PageNoticeBannerView: UIView, PageThemeable {
    private static let maxBannerWidth: CGFloat = 420
    private static let outerHorizontalInset: CGFloat = 16
    private static let innerHorizontalInset: CGFloat = 14
    private static let rowSpacing: CGFloat = 10
    private static let closeButtonSize: CGFloat = 20

    public var onPreparePresentationLayout: (() -> Void)?
    public var currentNotice: PageNoticeItem? { (isHidden || alpha < 0.01) ? nil : current }

    private let label = UILabel()
    private let closeButton = UIButton(type: .system)
    private var queue: [PageNoticeItem] = []
    private var current: PageNoticeItem?
    private var dismissTask: Task<Void, Never>?
    private var currentTheme: PageTheme?
    private var availableContainerWidth: CGFloat = 0

    public override init(frame: CGRect) {
        super.init(frame: frame)
        accessibilityIdentifier = "page.notice.banner"
        isHidden = true
        alpha = 0
        transform = CGAffineTransform(translationX: 0, y: -20)
        layer.cornerRadius = 12
        layer.cornerCurve = .continuous
        layer.borderWidth = 1
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.10
        layer.shadowRadius = 10
        layer.shadowOffset = CGSize(width: 0, height: 4)

        label.font = .systemFont(ofSize: 14)
        label.numberOfLines = 0
        label.lineBreakMode = .byTruncatingTail
        label.lineBreakStrategy = []
        label.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        label.setContentHuggingPriority(.defaultLow, for: .horizontal)
        label.setContentCompressionResistancePriority(.required, for: .vertical)
        label.setContentHuggingPriority(.required, for: .vertical)

        closeButton.setImage(PageIcon.image(.close, size: 12), for: .normal)
        closeButton.accessibilityLabel = "关闭"
        closeButton.accessibilityIdentifier = "page.notice.close"
        closeButton.translatesAutoresizingMaskIntoConstraints = false
        closeButton.setContentHuggingPriority(.required, for: .horizontal)
        closeButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        closeButton.addAction(UIAction { [weak self] _ in self?.settle() }, for: .touchUpInside)

        let row = UIStackView(arrangedSubviews: [label, closeButton])
        row.alignment = .center
        row.spacing = Self.rowSpacing
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            closeButton.widthAnchor.constraint(equalToConstant: Self.closeButtonSize),
            closeButton.heightAnchor.constraint(equalToConstant: Self.closeButtonSize),
            row.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.innerHorizontalInset),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Self.innerHorizontalInset),
        ])
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(dismissTapped)))
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (banner: PageNoticeBannerView, _) in
            guard let base = banner.currentTheme else { return }
            let isDark = banner.traitCollection.userInterfaceStyle == .dark
            if base.dark != isDark {
                banner.applyTheme(PageTheme(colors: base.palette, dark: isDark))
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    public override func didMoveToSuperview() {
        super.didMoveToSuperview()
        updatePreferredMaxLayoutWidth()
    }

    public override func didMoveToWindow() {
        super.didMoveToWindow()
        updatePreferredMaxLayoutWidth()
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        updatePreferredMaxLayoutWidth()
    }

    public func updatePreferredMaxLayoutWidth(availableContainerWidth width: CGFloat? = nil) {
        if let width, width > 0 {
            availableContainerWidth = width
        }
        let hostWidth: CGFloat
        if availableContainerWidth > 0 {
            hostWidth = availableContainerWidth
        } else if let host = superview {
            hostWidth = host.bounds.width - host.safeAreaInsets.left - host.safeAreaInsets.right
        } else if let window {
            hostWidth = window.bounds.width - window.safeAreaInsets.left - window.safeAreaInsets.right
        } else {
            return
        }
        guard hostWidth > 0 else { return }
        let bannerMaxWidth = min(Self.maxBannerWidth, max(0, hostWidth - Self.outerHorizontalInset * 2))
        let chromeWidth = Self.innerHorizontalInset * 2 + Self.rowSpacing + Self.closeButtonSize
        let nextMaxLabelWidth = max(0, bannerMaxWidth - chromeWidth)
        if abs(label.preferredMaxLayoutWidth - nextMaxLabelWidth) > 0.5 {
            label.preferredMaxLayoutWidth = nextMaxLabelWidth
            label.invalidateIntrinsicContentSize()
            invalidateIntrinsicContentSize()
        }
    }

    public override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard !isHidden, alpha > 0.01, bounds.contains(point) else { return nil }
        if closeButton.bounds.insetBy(dx: -8, dy: -8).contains(convert(point, to: closeButton)) { return closeButton }
        return self
    }

    public func applyTheme(_ theme: PageTheme) {
        currentTheme = theme
        let s = theme.settings
        backgroundColor = UIColor(s.surface)
        layer.borderColor = UIColor(s.border).cgColor
        label.textColor = UIColor(s.ink)
        closeButton.tintColor = UIColor(s.muted)
    }

    public func enqueue(_ item: PageNoticeItem) {
        if current?.key == item.key {
            present(item)
            return
        }
        if let index = queue.firstIndex(where: { $0.key == item.key }) {
            let previous = queue[index]
            if Self.sortRank(of: previous) == Self.sortRank(of: item) {
                queue[index] = item
                return
            }
            queue.remove(at: index)
        }
        if let current, Self.shouldPreempt(item, over: current) {
            if current.persistent, !queue.contains(where: { $0.key == current.key }) {
                insertByPriority(current)
            }
            present(item)
            return
        }
        insertByPriority(item)
        if current == nil { presentNext() }
    }

    private static func sortRank(of item: PageNoticeItem) -> (Int, Int) {
        (item.priority, item.persistent ? 1 : 0)
    }

    private static func shouldPreempt(_ item: PageNoticeItem, over current: PageNoticeItem) -> Bool {
        if item.priority != current.priority {
            return item.priority > current.priority
        }
        return item.persistent != current.persistent
    }

    private func insertByPriority(_ item: PageNoticeItem) {
        let rank = Self.sortRank(of: item)
        if let index = queue.firstIndex(where: { Self.sortRank(of: $0) < rank }) {
            queue.insert(item, at: index)
        } else {
            queue.append(item)
        }
    }

    public func clearNotice(key: String) {
        queue.removeAll { $0.key == key }
        if current?.key == key {
            settle()
        }
    }

    @objc private func dismissTapped() {
        guard let item = current else { return }
        if let action = item.onTap {
            action()
            if !item.persistent, current?.key == item.key {
                settle()
            }
            return
        }
        settle()
    }

    private func presentNext() {
        guard current == nil, !queue.isEmpty, superview != nil else {
            if current == nil, queue.isEmpty { isHidden = true }
            return
        }
        let item = queue.removeFirst()
        present(item)
    }

    private func present(_ item: PageNoticeItem) {
        dismissTask?.cancel()
        dismissTask = nil
        let wasHidden = isHidden || alpha < 0.01
        current = item
        UIView.performWithoutAnimation {
            updatePreferredMaxLayoutWidth()
            label.text = item.text
            label.invalidateIntrinsicContentSize()
            invalidateIntrinsicContentSize()
            accessibilityLabel = item.text
            isHidden = false
            superview?.bringSubviewToFront(self)
            if wasHidden {
                alpha = 0
                transform = CGAffineTransform(translationX: 0, y: -20)
            }
            onPreparePresentationLayout?()
        }
        UIView.animate(withDuration: UIAccessibility.isReduceMotionEnabled ? 0 : 0.22,
                       delay: 0, options: [.curveEaseOut, .allowUserInteraction, .beginFromCurrentState]) {
            self.alpha = 1
            self.transform = .identity
        }
        if !item.persistent {
            dismissTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(2.4))
                guard !Task.isCancelled else { return }
                self?.settle()
            }
        }
    }

    private func settle() {
        guard let item = current else { return }
        dismissTask?.cancel()
        dismissTask = nil
        current = nil
        let callback = item.acknowledged
        if !queue.isEmpty {
            callback?()
            presentNext()
            return
        }
        UIView.animate(withDuration: UIAccessibility.isReduceMotionEnabled ? 0 : 0.18,
                       delay: 0, options: [.curveEaseIn, .beginFromCurrentState]) {
            self.alpha = 0
            self.transform = CGAffineTransform(translationX: 0, y: -20)
        } completion: { _ in
            if self.current == nil, self.queue.isEmpty { self.isHidden = true }
            callback?()
            self.presentNext()
        }
    }

    deinit { dismissTask?.cancel() }
}
#endif
