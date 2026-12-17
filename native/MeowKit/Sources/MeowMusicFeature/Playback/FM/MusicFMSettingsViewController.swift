#if os(iOS)
import MeowContracts
import MeowMusicNativeService
import MeowMusicPlatform
import UIKit
import MeowUI

@MainActor
public final class MusicFMSettingsViewController: PageViewController {
    let queue: MusicQueueController
    let accounts: MusicAccountAccessStore
    var pendingChoice: String?
    var selection: MusicHomeAction?
    private var work: Task<Void, Never>?
    var lastFailure: String?
    private let account: [MusicAccountPlatform: MusicAccountSnapshot]
    private let closeOnFMDeactivation: Bool
    private let transition = VerticalPageTransition(edge: .top)
    private var closeQueued = false
    private let scrollView = UIScrollView()
    private let contentStack = UIStackView()
    private let sceneHeader = UILabel()
    private var choiceButtons: [String: MusicFMChoiceButton] = [:]
    var onSelected: @MainActor () -> Void

    public init(
        queue: MusicQueueController,
        accounts: MusicAccountAccessStore,
        themeProvider: any PageThemeProviding,
        onSelected: @escaping @MainActor () -> Void = {}
    ) {
        self.queue = queue
        self.accounts = accounts
        account = accounts.snapshots
        closeOnFMDeactivation = queue.isFMActive
        selection = queue.activeHomeFM
        self.onSelected = onSelected
        super.init(themeProvider: themeProvider)
        pageTitle = MusicFMModeChoice.title(for: queue.activeHomeFM)
        modalPresentationStyle = .custom
        transitioningDelegate = transition
        transition.onTransitionEnded = { [weak self] presenting, completed in
            if presenting || !completed { self?.drainClose() }
        }
    }

    public override func loadView() {
        view = MusicPlayerBackgroundView(style: .full, palette: themeProvider.pagePalette, dark: traitCollection.userInterfaceStyle == .dark)
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (controller: MusicFMSettingsViewController, _: UITraitCollection) in controller.applyTheme() }
        view.accessibilityIdentifier = "music.fm.settings"
        pageHeader.titleFont = .systemFont(ofSize: 15)
        pageHeader.background.isHidden = true
        transition.installEdgeDismissal(on: self)
        pageHeader.setLeading(PageHeaderButton(
            image: PageIcon.image(.close, size: 18), accessibilityLabel: "关闭"
        ) { [weak self] in self?.close() })

        scrollView.backgroundColor = .clear
        scrollView.alwaysBounceVertical = true
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(scrollView)
        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: contentTopAnchor),
            scrollView.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        scrollView.panGestureRecognizer.require(toFail: transition.edgeGesture)

        contentStack.axis = .vertical
        contentStack.spacing = 10
        contentStack.isLayoutMarginsRelativeArrangement = true
        contentStack.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 14, leading: 14, bottom: 24, trailing: 14)
        contentStack.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(contentStack)
        NSLayoutConstraint.activate([
            contentStack.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor),
            contentStack.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor),
            contentStack.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor),
            contentStack.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor),
            contentStack.widthAnchor.constraint(equalTo: scrollView.frameLayoutGuide.widthAnchor),
        ])

        for choice in MusicFMModeChoice.main {
            let button = MusicFMChoiceButton(choice: choice, scene: false, icon: nil) { [weak self] in
                self?.select(choice)
            }
            choiceButtons[choice.id] = button
            contentStack.addArrangedSubview(button)
        }

        sceneHeader.text = "场景模式"
        sceneHeader.font = .preferredFont(forTextStyle: .subheadline)
        sceneHeader.adjustsFontForContentSizeCategory = true
        contentStack.addArrangedSubview(sceneHeader)
        contentStack.setCustomSpacing(10, after: sceneHeader)
        if let lastMain = contentStack.arrangedSubviews.dropLast().last {
            contentStack.setCustomSpacing(20, after: lastMain)
        }

        let scenes = MusicFMModeChoice.scenes
        let columns = 4
        var index = 0
        while index < scenes.count {
            let row = UIStackView()
            row.axis = .horizontal
            row.distribution = .fillEqually
            row.spacing = 4
            for col in 0..<columns {
                if index + col < scenes.count {
                    let choice = scenes[index + col]
                    let button = MusicFMChoiceButton(choice: choice, scene: true, icon: MusicPlaybackModeIcon.sceneImage(code: choice.submode, size: 32)) { [weak self] in
                        self?.select(choice)
                    }
                    choiceButtons[choice.id] = button
                    row.addArrangedSubview(button)
                } else {
                    let spacer = UIView()
                    spacer.isUserInteractionEnabled = false
                    row.addArrangedSubview(spacer)
                }
            }
            contentStack.addArrangedSubview(row)
            contentStack.setCustomSpacing(4, after: row)
            index += columns
        }

        observeDistinct(accounts.$snapshots.eraseToAnyPublisher()) { [weak self] _ in self?.syncAccess() }
        observeDistinct(queue.$fmPlayback.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }
        render()
    }

    public override func pageDidBecomeActive() { syncAccess() }
    public override func pageDidBecomeVisible() { render() }
    public override func pageDidFinishAppearing() {
        drainClose()
    }
    public override func pageDidBecomeInactive() { work?.cancel() }

    public override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        transition.cancelInteractiveDismissal()
        super.viewWillTransition(to: size, with: coordinator)
    }

    public override func applyTheme() {
        super.applyTheme()
        (viewIfLoaded as? MusicPlayerBackgroundView)?.apply(
            palette: themeProvider.pagePalette, dark: traitCollection.userInterfaceStyle == .dark, animated: themeProvider.animatesPageColorway
        )
        guard isViewLoaded else { return }
        sceneHeader.textColor = UIColor(theme.muted)
        for button in choiceButtons.values { button.applyTheme(theme) }
    }

    private var hasAccess: Bool { isPageActive && account == accounts.snapshots }

    private func syncAccess() {
        guard hasAccess else { close(); return }
        guard work == nil, selection == nil else { render(); return }
        work = Task { [weak self] in
            guard let self else { return }
            defer { self.work = nil }
            do {
                let value = try await self.queue.rememberedFM()
                guard self.hasAccess, !Task.isCancelled else { return }
                self.selection = value
                self.render()
            } catch {
                if self.hasAccess, MusicServiceError.sanitized(error) != .cancelled { self.enqueueError(MusicServiceError.sanitized(error).localizedDescription) }
            }
        }
    }

    func select(_ choice: MusicFMModeChoice) {
        guard hasAccess, work == nil, !closeOnFMDeactivation || queue.isFMActive,
              !queue.isFMActive || !choice.matches(selection) || lastFailure != nil else { return }
        pendingChoice = choice.id
        lastFailure = nil
        render()
        work = Task { [weak self] in
            guard let self else { return }
            defer {
                self.pendingChoice = nil
                self.work = nil
                self.render()
            }
            do {
                try await self.queue.playHomeAction(choice.action, title: choice.title, forceReload: true)
                guard self.hasAccess, !Task.isCancelled else { return }
                guard MusicServiceError.sanitized(error) != .cancelled else { return }
                guard choice.matches(self.queue.activeHomeFM), self.queue.isFMActive else {
                    throw MusicServiceError.staleResult
                }
                self.selection = self.queue.activeHomeFM
                self.onSelected()
                self.close()
            } catch {
                guard self.hasAccess, !Task.isCancelled else { return }
                self.lastFailure = MusicServiceError.sanitized(error).localizedDescription
                self.enqueueError(self.lastFailure)
            }
        }
    }

    private func render() {
        guard isViewLoaded else { return }
        if account != accounts.snapshots || (closeOnFMDeactivation && !queue.isFMActive) {
            close()
            return
        }
        pageTitle = MusicFMModeChoice.title(for: selection)
        for choice in MusicFMModeChoice.main + MusicFMModeChoice.scenes {
            choiceButtons[choice.id]?.update(
                selected: choice.matches(selection), pending: pendingChoice == choice.id,
                enabled: hasAccess && pendingChoice == nil, theme: theme
            )
        }
    }

    private func close() {
        if isBeingPresented || transition.isTransitioning {
            closeQueued = true
            transition.cancelInteractiveDismissal()
            return
        }
        guard !isBeingDismissed, presentingViewController != nil else { return }
        if let child = presentedViewController {
            dismissPageModal(child, animated: false) { [weak self] in self?.close() }
            return
        }
        dismissSelf(animated: !UIAccessibility.isReduceMotionEnabled)
    }

    private func drainClose() {
        guard closeQueued, !isBeingPresented, !transition.isTransitioning else { return }
        closeQueued = false
        close()
    }
}

@MainActor
private final class MusicFMChoiceButton: UIButton, PageThemeable {
    private let iconView = UIImageView()
    private let label = UILabel()
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let checkmark = UIImageView(image: UIImage(
        systemName: "checkmark.circle.fill",
        withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .regular)
    ))
    private lazy var feedback = PressFeedback(view: self)
    private var isChoiceSelected = false

    override var isHighlighted: Bool {
        didSet { feedback.setPressed(isHighlighted) }
    }

    init(choice: MusicFMModeChoice, scene: Bool, icon: UIImage?, action: @escaping @MainActor () -> Void) {
        super.init(frame: .zero)
        layer.cornerRadius = 12
        layer.cornerCurve = .continuous
        clipsToBounds = true
        accessibilityLabel = choice.title
        accessibilityIdentifier = "music.fm.choice." + choice.id

        let stack = UIStackView()
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 8
        stack.isUserInteractionEnabled = false
        stack.translatesAutoresizingMaskIntoConstraints = false

        if scene, let icon {
            iconView.image = icon.withRenderingMode(.alwaysTemplate)
            iconView.contentMode = .scaleAspectFit
            iconView.isAccessibilityElement = false
            iconView.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                iconView.widthAnchor.constraint(equalToConstant: 25),
                iconView.heightAnchor.constraint(equalToConstant: 25),
            ])
            stack.addArrangedSubview(iconView)
        }

        label.text = choice.title
        label.font = .systemFont(ofSize: scene ? 12 : 16)
        label.numberOfLines = 0
        label.textAlignment = .center
        label.isUserInteractionEnabled = false
        stack.addArrangedSubview(label)

        spinner.hidesWhenStopped = true
        spinner.accessibilityLabel = "正在切换"
        stack.addArrangedSubview(spinner)

        addSubview(stack)
        checkmark.isAccessibilityElement = false
        checkmark.isUserInteractionEnabled = false
        checkmark.translatesAutoresizingMaskIntoConstraints = false
        addSubview(checkmark)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(greaterThanOrEqualToConstant: scene ? 84 : 64),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            stack.topAnchor.constraint(greaterThanOrEqualTo: topAnchor, constant: 8),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -8),
            checkmark.topAnchor.constraint(equalTo: topAnchor, constant: 7),
            checkmark.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -7),
        ])
        addAction(UIAction { _ in action() }, for: .touchUpInside)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func update(selected: Bool, pending: Bool, enabled: Bool, theme: PageTheme) {
        isChoiceSelected = selected
        isEnabled = enabled
        applyTheme(theme)
        checkmark.isHidden = !selected
        if pending { spinner.startAnimating() } else { spinner.stopAnimating() }
        accessibilityValue = pending ? "正在切换" : ""
        accessibilityTraits = selected ? [.button, .selected] : .button
        if !enabled { accessibilityTraits.insert(.notEnabled) }
    }

    func applyTheme(_ theme: PageTheme) {
        backgroundColor = isChoiceSelected
            ? UIColor(theme.accent).withAlphaComponent(0.16)
            : UIColor(theme.buttonSurface)
        layer.borderColor = UIColor(isChoiceSelected ? theme.accent : theme.border).cgColor
        layer.borderWidth = isChoiceSelected ? 1.5 : 1
        iconView.tintColor = UIColor(theme.ink)
        label.textColor = UIColor(theme.ink)
        checkmark.tintColor = UIColor(theme.accent)
        spinner.color = UIColor(theme.muted)
    }
}
#endif
