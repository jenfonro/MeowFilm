import UIKit
import MeowUI

/// Product chrome only; the music content owner survives either player view.
@MainActor
final class MeowfilmDockView: UIView, PageThemeable {
    let surfaceHost = UIView()
    var onSelectPage: ((MeowfilmPrimaryPage) -> Void)?
    var onDockHeightChanged: (() -> Void)?
    private let surface: any PageDockPlayerHosting
    private let navigation = UIStackView()
    private let navigationHost = UIView()
    private var buttons: [MeowfilmPrimaryPage: UIButton] = [:]
    private var selected = MeowfilmPrimaryPage.recommend
    private var navigationVisible = true
    private var surfaceHeight: NSLayoutConstraint!
    private var navigationBottom: NSLayoutConstraint!
    private var dockVisible = true
    private var playerSurfaceVisible = true
    private var currentTheme = PageTheme()
    var occupiesBottom: Bool { navigationVisible || playerSurfaceVisible }
    var onPrepareDockLayout: (() -> Void)? {
        get { surface.onPrepareDockLayoutChange }
        set { surface.onPrepareDockLayoutChange = newValue }
    }
    var occupiedHeight: CGFloat {
        guard dockVisible && occupiesBottom else { return 0 }
        return PageLayoutMetrics.dockTop +
            (playerSurfaceVisible ? surface.compactDockHeight : 0) +
            (navigationVisible ? PageLayoutMetrics.navigation : 0)
    }

    init(surface: any PageDockPlayerHosting) {
        self.surface = surface
        super.init(frame: .zero)
        backgroundColor = .clear
        navigation.axis = .horizontal
        navigation.distribution = .fillEqually
        for page in [MeowfilmPrimaryPage.recommend, .film, .novel, .library] {
            let button = UIButton(type: .system)
            var configuration = UIButton.Configuration.plain()
            configuration.title = page.title
            configuration.imagePlacement = .top
            configuration.imagePadding = 2
            configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer {
                var attributes = $0
                attributes.font = .systemFont(ofSize: 11)
                return attributes
            }
            button.configuration = configuration
            button.accessibilityIdentifier = "app.primary.\(page.rawValue)"
            button.addAction(UIAction { [weak self] _ in self?.onSelectPage?(page) }, for: .touchUpInside)
            buttons[page] = button
            navigation.addArrangedSubview(button)
        }
        navigationHost.clipsToBounds = true
        navigationHost.addSubview(navigation)
        navigation.translatesAutoresizingMaskIntoConstraints = false
        addSubview(navigationHost)
        addSubview(surfaceHost)
        navigationHost.translatesAutoresizingMaskIntoConstraints = false
        surfaceHost.translatesAutoresizingMaskIntoConstraints = false
        navigationBottom = navigationHost.bottomAnchor.constraint(equalTo: bottomAnchor)
        surfaceHeight = surfaceHost.heightAnchor.constraint(equalToConstant: surface.dockHeight)
        NSLayoutConstraint.activate([
            navigationBottom,
            navigationHost.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            navigationHost.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            navigationHost.heightAnchor.constraint(equalToConstant: PageLayoutMetrics.navigation),
            navigation.topAnchor.constraint(equalTo: navigationHost.topAnchor),
            navigation.leadingAnchor.constraint(equalTo: navigationHost.leadingAnchor),
            navigation.trailingAnchor.constraint(equalTo: navigationHost.trailingAnchor),
            navigation.bottomAnchor.constraint(equalTo: navigationHost.bottomAnchor),
            surfaceHost.topAnchor.constraint(equalTo: topAnchor, constant: PageLayoutMetrics.dockTop),
            surfaceHost.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            surfaceHost.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            surfaceHost.bottomAnchor.constraint(equalTo: navigationHost.topAnchor),
            surfaceHeight,
        ])
        let dockView = surface.dockView
        surfaceHost.addSubview(dockView)
        dockView.frame = surfaceHost.bounds
        dockView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        surface.onDockLayoutChange = { [weak self] in
            guard let self else { return }
            self.surfaceHeight.constant = self.surface.dockHeight
            self.invalidateIntrinsicContentSize()
            self.onDockHeightChanged?()
        }
        renderNavigation()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        navigationBottom?.constant = -safeAreaInsets.bottom
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard !isHidden, alpha > 0.01, isUserInteractionEnabled else { return nil }
        if playerSurfaceVisible, !surfaceHost.isHidden, surfaceHost.alpha > 0.01,
           let hit = surfaceHost.hitTest(surfaceHost.convert(point, from: self), with: event) {
            return hit
        }
        if navigationVisible, navigationHost.isUserInteractionEnabled, !navigationHost.isHidden,
           let hit = navigationHost.hitTest(navigationHost.convert(point, from: self), with: event) {
            return hit
        }
        return nil
    }

    func select(_ page: MeowfilmPrimaryPage) {
        selected = page
        renderNavigation()
    }

    func setNavigationVisible(_ visible: Bool) {
        navigationVisible = visible
        navigationHost.isUserInteractionEnabled = visible
        navigationHost.accessibilityElementsHidden = !visible
        isUserInteractionEnabled = occupiesBottom
        applyNavigationTransform(visible: visible)
    }

    /// The tab row keeps its fixed height and only slides vertically, so the
    /// surface stays glued above it with no unfolding and no home-indicator leak.
    func applyNavigationTransform(visible: Bool) {
        let transform = visible ? .identity : CGAffineTransform(translationX: 0, y: PageLayoutMetrics.navigation)
        surfaceHost.transform = transform
        navigation.transform = transform
    }

    func setDockVisible(_ visible: Bool) {
        dockVisible = visible
        isHidden = !visible
        surface.dockView.isHidden = !(dockVisible && playerSurfaceVisible)
    }

    func setPlayerSurfaceVisible(_ visible: Bool) {
        playerSurfaceVisible = visible
        surfaceHost.isHidden = !visible
        isUserInteractionEnabled = occupiesBottom
        surface.dockView.isHidden = !(dockVisible && playerSurfaceVisible)
        setNeedsLayout()
    }

    func applyTheme(_ theme: PageTheme) {
        currentTheme = theme
        renderNavigation()
    }

    private func renderNavigation() {
        let highlighted = selected == .channels ? .recommend : selected
        let selectedColor = UIColor(currentTheme.ink)
        let unselectedColor = UIColor(currentTheme.muted)
        for (page, button) in buttons {
            let kind: PageIcon.Kind
            switch page {
            case .recommend, .channels: kind = .home
            case .film: kind = .film
            case .novel: kind = .novel
            case .library: kind = .person
            }
            let isSelected = highlighted == page
            button.configuration?.image = PageIcon.image(kind, filled: isSelected, size: PageIconMetrics.Size.pageHeader)
            button.configuration?.baseForegroundColor = isSelected ? selectedColor : unselectedColor
            button.accessibilityTraits = isSelected ? [.button, .selected] : .button
        }
    }
}
