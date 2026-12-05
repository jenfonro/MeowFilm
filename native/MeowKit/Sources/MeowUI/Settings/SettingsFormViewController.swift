#if os(iOS)
import UIKit

/// Unified pure UIKit form controller backed by `ManagementFormView` with
/// optional sticky header, keyboard-aware focus reveal, and explicit
/// `PageThemeable` dispatch (zero recursive `subviews` theme crawling).
@MainActor
open class SettingsFormViewController: PageViewController {
    public let form = ManagementFormView()
    open var formHeader: UIView? { nil }
    open var formFooter: UIView? { nil }
    open var usesFormCardSurface: Bool { true }
    private let headerHost = UIView()
    private let bottomBarContainer = UIView()
    private let loadingIndicator = UIActivityIndicatorView(style: .medium)
    private weak var activeField: UIView?
    private var formThemeables = ThemeableRegistry()
    private var mutedLabels = WeakLabelRegistry()
    private var focusObservers: [NSObjectProtocol] = []

    deinit {
        for observer in focusObservers { NotificationCenter.default.removeObserver(observer) }
    }

    open override func viewDidLoad() {
        super.viewDidLoad()
        form.interactiveBackOwner = self
        form.translatesAutoresizingMaskIntoConstraints = false
        form.keyboardDismissMode = .interactive
        view.addSubview(form)
        var constraints = [
            form.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            form.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
        ]
        if let footer = formFooter {
            footer.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(footer)
            constraints += [
                form.bottomAnchor.constraint(equalTo: footer.topAnchor),
                footer.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
                footer.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
                footer.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor),
            ]
        } else {
            constraints.append(form.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor))
        }
        if let header = formHeader {
            headerHost.translatesAutoresizingMaskIntoConstraints = false
            header.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(headerHost)
            headerHost.addSubview(header)
            constraints += [
                headerHost.topAnchor.constraint(equalTo: contentTopAnchor),
                headerHost.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
                headerHost.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
                header.topAnchor.constraint(equalTo: headerHost.topAnchor, constant: 12),
                header.bottomAnchor.constraint(equalTo: headerHost.bottomAnchor, constant: -12),
                header.leadingAnchor.constraint(equalTo: headerHost.leadingAnchor, constant: 16),
                header.trailingAnchor.constraint(equalTo: headerHost.trailingAnchor, constant: -16),
                form.topAnchor.constraint(equalTo: headerHost.bottomAnchor),
            ]
        } else {
            constraints.append(form.topAnchor.constraint(equalTo: contentTopAnchor))
        }
        NSLayoutConstraint.activate(constraints)
        let center = NotificationCenter.default
        focusObservers = [
            center.addObserver(forName: UITextView.textDidBeginEditingNotification, object: nil, queue: .main) { [weak self] note in
                MainActor.assumeIsolated {
                    guard let self, let field = note.object as? UIView, field.isDescendant(of: self.form) else { return }
                    self.activeField = field
                    self.revealFocusedField(field)
                }
            },
            center.addObserver(forName: UITextView.textDidEndEditingNotification, object: nil, queue: .main) { [weak self] note in
                MainActor.assumeIsolated {
                    guard let self, let field = note.object as? UIView, self.activeField === field else { return }
                    self.activeField = nil
                }
            },
        ]
        loadingIndicator.hidesWhenStopped = true
        loadingIndicator.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(loadingIndicator)
        NSLayoutConstraint.activate([
            loadingIndicator.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            loadingIndicator.centerYAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerYAnchor),
        ])
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) {
            (page: SettingsFormViewController, _: UITraitCollection) in
            page.setNeedsThemeUpdate()
        }
    }

    public func registerThemeable(_ item: any PageThemeable) {
        if let control = item as? UIControl { registerInteractiveBackExclusion(control) }
        formThemeables.register(item)
        if isViewLoaded { item.applyTheme(theme) }
    }

    public func registerMutedLabel(_ label: UILabel) {
        mutedLabels.register(label)
        if isViewLoaded { label.textColor = UIColor(theme.settings.muted) }
    }

    open override func applyTheme() {
        super.applyTheme()
        guard isViewLoaded else { return }
        form.backgroundColor = .clear
        form.applyTheme(theme)
        if !usesFormCardSurface {
            form.fields.backgroundColor = .clear
            form.fields.layer.cornerRadius = 0
            form.fields.clipsToBounds = false
        }
        formThemeables.apply(theme)
        mutedLabels.applyColor(UIColor(theme.settings.muted))
        loadingIndicator.color = UIColor(theme.settings.muted)
    }

    public func revealFocusedField(_ field: UIView, inset: CGFloat = 8) {
        form.scrollRectToVisible(field.convert(field.bounds, to: form).insetBy(dx: 0, dy: -inset), animated: false)
    }

    public func setBottomBar(_ barView: UIView) {
        for subview in bottomBarContainer.subviews { subview.removeFromSuperview() }
        if bottomBarContainer.superview == nil {
            bottomBarContainer.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(bottomBarContainer)
            NSLayoutConstraint.activate([
                bottomBarContainer.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 16),
                bottomBarContainer.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -16),
                bottomBarContainer.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor, constant: -12),
            ])
        }
        bottomBarContainer.addSubview(barView)
        barView.pinEdges(to: bottomBarContainer)
        if let themeable = barView as? any PageThemeable { registerThemeable(themeable) }
    }

    public func setLoading(_ loading: Bool) {
        form.isHidden = loading
        if loading { loadingIndicator.startAnimating() } else { loadingIndicator.stopAnimating() }
    }

    @discardableResult
    public func addOptionRow(
        title: String,
        value: String? = nil,
        accessibilityID: String? = nil,
        onTap: @escaping @MainActor () -> Void
    ) -> UIButton {
        let button = UIButton(type: .system)
        button.accessibilityIdentifier = accessibilityID
        button.contentHorizontalAlignment = .leading
        var config = UIButton.Configuration.plain()
        config.title = value.map { "\(title)  \($0)" } ?? title
        config.contentInsets = NSDirectionalEdgeInsets(top: 10, leading: 14, bottom: 10, trailing: 14)
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var attrs = incoming
            attrs.font = .systemFont(ofSize: 15, weight: .regular)
            return attrs
        }
        button.configuration = config
        button.heightAnchor.constraint(greaterThanOrEqualToConstant: SettingsVisualMetrics.rowHeight).isActive = true
        button.addAction(UIAction { _ in onTap() }, for: .touchUpInside)
        form.addSection(button)
        return button
    }

    /// Commits an async operation without strongly retaining `self` after leaving the page.
    public func commitAsync(
        noticeKey: String? = nil,
        successMessage: String? = nil,
        _ operation: @escaping @Sendable () async throws -> Void
    ) {
        let host = noticeHost
        Task { @MainActor [weak self] in
            do {
                try await operation()
                if let noticeKey {
                    host?.clearNotice(key: noticeKey)
                }
                if let successMessage {
                    host?.enqueueNotice(PageNoticeItem(key: noticeKey ?? "commit:\(successMessage)", text: successMessage))
                }
            } catch is CancellationError {
            } catch {
                self?.enqueueError(error.localizedDescription, key: noticeKey)
            }
        }
    }

    public func addTextField(
        _ title: String,
        id: String,
        value: String = "",
        in container: UIStackView? = nil,
        changed: @escaping (String) -> Void = { _ in }
    ) -> UITextField {
        let field = form.text(title, value: value, id: id, theme: theme, in: container, changed: changed) as! UITextField
        registerInteractiveBackExclusion(field)
        field.addAction(UIAction { [weak self, weak field] _ in
            guard let self, let field else { return }
            self.activeField = field
            self.revealFocusedField(field)
        }, for: .editingDidBegin)
        field.addAction(UIAction { [weak self, weak field] _ in
            if self?.activeField === field { self?.activeField = nil }
        }, for: .editingDidEnd)
        return field
    }
}
#endif
