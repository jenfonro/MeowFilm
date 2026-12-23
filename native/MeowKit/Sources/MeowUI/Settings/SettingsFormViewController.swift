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
    open var mergesHeaderIntoFormCard: Bool { false }
    private let cardContainer = UIView()
    private let headerDivider = SettingsDividerView()
    private let headerHost = UIView()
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
        if mergesHeaderIntoFormCard, let header = formHeader, formFooter == nil {
            cardContainer.translatesAutoresizingMaskIntoConstraints = false
            cardContainer.layer.cornerRadius = 12; cardContainer.layer.cornerCurve = .continuous
            cardContainer.clipsToBounds = true; cardContainer.layer.borderWidth = SettingsVisualMetrics.cardBorderWidth
            form.configureEmbeddedInCard()
            view.addSubview(cardContainer)
            header.translatesAutoresizingMaskIntoConstraints = false; headerDivider.translatesAutoresizingMaskIntoConstraints = false
            cardContainer.addSubview(header); cardContainer.addSubview(headerDivider); cardContainer.addSubview(form)
            NSLayoutConstraint.activate([
                cardContainer.topAnchor.constraint(equalTo: contentTopAnchor, constant: 12),
                cardContainer.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 16),
                cardContainer.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -16),
                cardContainer.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor, constant: -12),
                header.topAnchor.constraint(equalTo: cardContainer.topAnchor), header.leadingAnchor.constraint(equalTo: cardContainer.leadingAnchor), header.trailingAnchor.constraint(equalTo: cardContainer.trailingAnchor),
                headerDivider.topAnchor.constraint(equalTo: header.bottomAnchor), headerDivider.leadingAnchor.constraint(equalTo: cardContainer.leadingAnchor), headerDivider.trailingAnchor.constraint(equalTo: cardContainer.trailingAnchor),
                form.topAnchor.constraint(equalTo: headerDivider.bottomAnchor), form.leadingAnchor.constraint(equalTo: cardContainer.leadingAnchor), form.trailingAnchor.constraint(equalTo: cardContainer.trailingAnchor), form.bottomAnchor.constraint(equalTo: cardContainer.bottomAnchor)
            ])
        } else {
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
        }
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
        if mergesHeaderIntoFormCard {
            cardContainer.backgroundColor = UIColor(theme.settings.surface)
            cardContainer.layer.borderColor = UIColor(theme.settings.border).cgColor
            headerDivider.applyTheme(theme)
        }
        if mergesHeaderIntoFormCard {
            form.fields.layer.borderWidth = 0
        } else if !usesFormCardSurface {
            form.fields.backgroundColor = .clear
            form.fields.clipsToBounds = false
            form.fields.layer.borderWidth = 0
        } else if !mergesHeaderIntoFormCard {
            form.fields.layer.borderWidth = SettingsVisualMetrics.cardBorderWidth
        }
        formThemeables.apply(theme)
        mutedLabels.applyColor(UIColor(theme.settings.muted))
    }

    public func revealFocusedField(_ field: UIView, inset: CGFloat = 8) {
        form.scrollRectToVisible(field.convert(field.bounds, to: form).insetBy(dx: 0, dy: -inset), animated: false)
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
