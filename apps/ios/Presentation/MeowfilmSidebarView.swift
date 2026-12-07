import UIKit
import Combine
import MeowUI

@MainActor
enum MeowfilmSidebarContent {
    case music(selectedPage: MeowfilmPrimaryPage)
    case novel
    case film
}

/// One layout for all domains. Business choices stay in their existing owners.
@MainActor
final class MeowfilmSidebarView: UIView, UIGestureRecognizerDelegate {
    var onDismiss: (() -> Void)?
    var onSettings: (() -> Void)?
    var onClosed: (() -> Void)?
    var onSelectPage: ((MeowfilmPrimaryPage) -> Void)?
    private let content: MeowfilmSidebarContent
    private let shade = UIButton(type: .custom)
    private let panel: WindowGradientView
    private let scroll = UIScrollView()
    private let card = UIView()
    private let upper = UIStackView()
    private let settings = UIButton(type: .system)
    private var buttons: [UIButton] = []
    private var observations: Set<AnyCancellable> = []
    private var observing = false
    private var animator: UIViewPropertyAnimator?
    private var closing = false
    private let dismissPan = UIPanGestureRecognizer()

    init(content: MeowfilmSidebarContent, themeProvider: any PageThemeProviding) {
        self.content = content
        panel = WindowGradientView(themeProvider: themeProvider)
        super.init(frame: .zero)
        accessibilityIdentifier = "app.sidebar"
        accessibilityViewIsModal = true
        shade.backgroundColor = UIColor.black.withAlphaComponent(0.24)
        shade.accessibilityLabel = "关闭侧边栏"
        shade.addAction(UIAction { [weak self] _ in self?.onDismiss?() }, for: .touchUpInside)
        addSubview(shade)
        shade.pinEdges(to: self)
        addSubview(panel)
        panel.translatesAutoresizingMaskIntoConstraints = false
        panel.layer.cornerRadius = 24
        panel.layer.maskedCorners = [.layerMaxXMinYCorner, .layerMaxXMaxYCorner]
        NSLayoutConstraint.activate([
            panel.leadingAnchor.constraint(equalTo: leadingAnchor),
            panel.topAnchor.constraint(equalTo: topAnchor),
            panel.bottomAnchor.constraint(equalTo: bottomAnchor),
            panel.widthAnchor.constraint(equalTo: widthAnchor, multiplier: 0.8),
        ])
        configureLayout()
        configureContent()
        applyTheme()
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) {
            (view: MeowfilmSidebarView, _: UITraitCollection) in view.applyTheme()
        }
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) {
            (view: MeowfilmSidebarView, _: UITraitCollection) in
            for button in view.buttons { button.setNeedsUpdateConfiguration() }
        }
        dismissPan.addTarget(self, action: #selector(dragged))
        dismissPan.delegate = self
        panel.addGestureRecognizer(dismissPan)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func configureLayout() {
        scroll.accessibilityIdentifier = "app.sidebar.scroll"
        scroll.showsVerticalScrollIndicator = false
        scroll.contentInsetAdjustmentBehavior = .never
        panel.addSubview(scroll)
        scroll.translatesAutoresizingMaskIntoConstraints = false
        configureButton(settings, title: "设置", symbol: "gearshape")
        settings.contentHorizontalAlignment = .center
        settings.accessibilityIdentifier = "app.sidebar.settings"
        settings.addAction(UIAction { [weak self] _ in self?.onSettings?() }, for: .touchUpInside)
        panel.addSubview(settings)
        settings.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: panel.safeAreaLayoutGuide.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: settings.topAnchor, constant: -16),
            scroll.leadingAnchor.constraint(equalTo: panel.safeAreaLayoutGuide.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: panel.safeAreaLayoutGuide.trailingAnchor),
            settings.leadingAnchor.constraint(equalTo: panel.safeAreaLayoutGuide.leadingAnchor, constant: 16),
            settings.trailingAnchor.constraint(equalTo: panel.safeAreaLayoutGuide.trailingAnchor, constant: -16),
            settings.bottomAnchor.constraint(equalTo: panel.safeAreaLayoutGuide.bottomAnchor, constant: -16),
        ])
        let column = UIView()
        scroll.addSubview(column)
        column.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            column.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
            column.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
            column.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
            column.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
        ])
        column.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor).isActive = true

        let icon = UIImageView(image: UIImage(named: "SidebarAppIcon"))
        icon.contentMode = .scaleAspectFit
        icon.layer.cornerRadius = 36
        icon.clipsToBounds = true
        icon.isAccessibilityElement = true
        icon.accessibilityLabel = "meowfilm"
        icon.accessibilityIdentifier = "app.sidebar.icon"
        card.accessibilityIdentifier = "app.sidebar.card"
        upper.axis = .vertical
        upper.spacing = 4
        card.layer.cornerRadius = 22
        card.layer.borderWidth = 1
        upper.isLayoutMarginsRelativeArrangement = true
        upper.directionalLayoutMargins = .init(top: 8, leading: 8, bottom: 8, trailing: 8)
        upper.accessibilityIdentifier = "app.sidebar.upper"
        card.addSubview(upper)
        upper.pinEdges(to: card)
        for item in [icon, card] {
            column.addSubview(item)
            item.translatesAutoresizingMaskIntoConstraints = false
        }
        NSLayoutConstraint.activate([
            icon.centerXAnchor.constraint(equalTo: column.centerXAnchor),
            icon.topAnchor.constraint(equalTo: column.topAnchor, constant: 20),
            icon.widthAnchor.constraint(equalToConstant: 72),
            icon.heightAnchor.constraint(equalTo: icon.widthAnchor),
            card.topAnchor.constraint(equalTo: icon.bottomAnchor, constant: 24),
            card.leadingAnchor.constraint(equalTo: column.leadingAnchor, constant: 16),
            card.trailingAnchor.constraint(equalTo: column.trailingAnchor, constant: -16),
            card.bottomAnchor.constraint(equalTo: column.bottomAnchor, constant: -16),
        ])
    }

    private func configureContent() {
        switch content {
        case .music(let selected):
            upper.addArrangedSubview(navigationButton(title: "首页", symbol: "house", page: .recommend,
                                                       selected: selected == .recommend))
            upper.addArrangedSubview(navigationButton(title: "频道", symbol: "square.grid.2x2", page: .channels,
                                                       selected: selected == .channels))
        case .novel:
            upper.addArrangedSubview(navigationButton(title: "首页", symbol: "house", page: .novel, selected: true))
        case .film:
            upper.addArrangedSubview(navigationButton(title: "首页", symbol: "house", page: .film, selected: true))
        }
    }

    private func configureButton(_ button: UIButton, title: String, symbol: String) {
        var configuration = UIButton.Configuration.plain()
        configuration.title = title
        configuration.image = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 20, weight: .regular))
        configuration.imagePlacement = .leading
        configuration.imagePadding = 12
        configuration.titleAlignment = .leading
        configuration.titleLineBreakMode = .byWordWrapping
        configuration.background = .clear()
        configuration.background.cornerRadius = 28
        configuration.cornerStyle = .fixed
        configuration.contentInsets = .init(top: 14, leading: 14, bottom: 14, trailing: 14)
        configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { [weak button] attributes in
            var value = attributes
            value.font = UIFontMetrics(forTextStyle: .body).scaledFont(
                for: .systemFont(ofSize: 17, weight: .regular), compatibleWith: button?.traitCollection)
            return value
        }
        button.configuration = configuration
        button.contentHorizontalAlignment = .leading
        button.titleLabel?.numberOfLines = 0
        button.titleLabel?.adjustsFontForContentSizeCategory = true
        button.heightAnchor.constraint(greaterThanOrEqualToConstant: 56).isActive = true
        button.setContentHuggingPriority(.defaultHigh, for: .vertical)
        button.setContentCompressionResistancePriority(.required, for: .vertical)
        buttons.append(button)
    }

    private func navigationButton(title: String, symbol: String, page: MeowfilmPrimaryPage, selected: Bool) -> UIButton {
        let button = UIButton(type: .system)
        configureButton(button, title: title, symbol: symbol)
        button.accessibilityIdentifier = page == .channels ? "app.sidebar.channels" : "app.sidebar.home"
        button.isSelected = selected
        button.addAction(UIAction { [weak self] _ in self?.onSelectPage?(page) }, for: .touchUpInside)
        return button
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            stopObserving()
            stopAnimator()
        } else if !closing {
            startObserving()
            applyTheme()
        }
    }

    private func stopAnimator() {
        guard let value = animator else { return }
        animator = nil
        value.stopAnimation(true)
    }

    nonisolated deinit {
        MainActor.assumeIsolated {
            animator?.stopAnimation(true)
        }
    }

    private func startObserving() {
        guard !observing else { return }
        observing = true
        panel.themeProvider.pageThemeChanges.receive(on: RunLoop.main)
            .sink { [weak self] in self?.applyTheme() }.store(in: &observations)
    }

    private func stopObserving() {
        observing = false
        observations.removeAll()
    }

    private func applyTheme(to button: UIButton, theme: PageTheme) {
        button.configuration?.baseForegroundColor = UIColor(button.isSelected ? theme.accent : theme.ink)
        button.tintColor = UIColor(button.isSelected ? theme.accent : theme.ink)
        button.configuration?.background.backgroundColor = button.isSelected ? UIColor(theme.buttonSelected) : .clear
    }

    private func applyTheme() {
        let theme = panel.theme
        for button in buttons { applyTheme(to: button, theme: theme) }
        settings.configuration?.background.backgroundColor = UIColor(theme.surface)
        card.backgroundColor = UIColor(theme.surface)
        card.layer.borderColor = UIColor(theme.border).cgColor
    }

    func show(completion: (() -> Void)? = nil) {
        panel.transform = CGAffineTransform(translationX: -panel.bounds.width, y: 0)
        shade.alpha = 0
        let value = UIViewPropertyAnimator(duration: UIAccessibility.isReduceMotionEnabled ? 0 : 0.28,
                                           curve: .easeOut) { [weak self] in
            guard let self else { return }
            self.panel.transform = .identity
            self.shade.alpha = 1
        }
        animator = value
        value.addCompletion { [weak self, weak value] _ in
            if self?.animator === value { self?.animator = nil }
            completion?()
        }
        value.startAnimation()
    }

    func hide(completion: @escaping () -> Void) {
        guard !closing else { return }
        closing = true
        stopObserving()
        isUserInteractionEnabled = false
        if let value = animator {
            animator = nil
            value.stopAnimation(false)
            value.finishAnimation(at: .current)
        }
        let value = closingAnimator()
        animator = value
        value.addCompletion { [weak self] _ in self?.animator = nil; completion() }
        value.startAnimation()
    }

    private func closingAnimator(interactive: Bool = false) -> UIViewPropertyAnimator {
        UIViewPropertyAnimator(duration: !interactive && UIAccessibility.isReduceMotionEnabled ? 0 : 0.25,
                               curve: interactive ? .linear : .easeInOut) { [weak self] in
            guard let self else { return }
            self.panel.transform = CGAffineTransform(translationX: -self.panel.bounds.width, y: 0)
            self.shade.alpha = 0
        }
    }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === dismissPan else {
            return super.gestureRecognizerShouldBegin(gestureRecognizer)
        }
        guard animator == nil, !closing, panel.bounds.width > 0 else { return false }
        let velocity = dismissPan.velocity(in: self)
        return velocity.x < -abs(velocity.y)
    }

    @objc private func dragged(_ pan: UIPanGestureRecognizer) {
        switch pan.state {
        case .began:
            guard animator == nil, !closing, panel.bounds.width > 0 else { return }
            let value = closingAnimator(interactive: true)
            animator = value
            value.addCompletion { [weak self] position in
                guard let self else { return }
                self.animator = nil
                if position == .end { self.onClosed?() }
            }
            value.startAnimation()
            value.pauseAnimation()
        case .changed:
            animator?.fractionComplete = min(1, max(0, -pan.translation(in: self).x /
                                                     max(1, panel.bounds.width)))
        case .ended, .cancelled, .failed:
            guard let animator else { return }
            let commit = pan.state == .ended &&
                (animator.fractionComplete > 0.35 || pan.velocity(in: self).x < -600)
            closing = commit
            if commit { stopObserving(); isUserInteractionEnabled = false }
            if UIAccessibility.isReduceMotionEnabled {
                animator.stopAnimation(false)
                animator.finishAnimation(at: commit ? .end : .start)
            } else {
                animator.isReversed = !commit
                animator.continueAnimation(withTimingParameters: nil, durationFactor: 1)
            }
        default:
            break
        }
    }
}
