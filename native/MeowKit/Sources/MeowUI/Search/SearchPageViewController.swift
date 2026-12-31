#if os(iOS)
import UIKit

public struct SearchTargetOption: Equatable {
    public let id: String
    public let title: String
    public let placeholder: String
    public init(id: String, title: String, placeholder: String) {
        self.id = id; self.title = title; self.placeholder = placeholder
    }
}

/// Application composition supplies domain content; shared chrome and the
/// hosting business do not import the additional domain.
@MainActor
public protocol SearchResultContent: AnyObject {
    var controller: UIViewController { get }
    var trailingAccessoryView: UIView? { get }
    func submit(_ query: String)
    func applyTheme(_ theme: PageTheme)
    func cancel()
    func setPresentationVisible(_ visible: Bool)
    func close()
}

@MainActor
public extension SearchResultContent {
    var trailingAccessoryView: UIView? { nil }
    func setPresentationVisible(_ visible: Bool) {}
}

@MainActor
public struct SearchResultCategory {
    public let target: SearchTargetOption
    public let makeContent: () -> any SearchResultContent
    public init(target: SearchTargetOption, makeContent: @escaping () -> any SearchResultContent) {
        self.target = target; self.makeContent = makeContent
    }
}

/// Search chrome contains no domain model. The caller supplies content and
/// query submission; UINavigationController owns every ordinary return.
@MainActor
open class SearchPageViewController: PageViewController {
    private let input = SearchInputView()
    private let searchFieldTapDelegate = SearchFieldTapDelegate()
    public var searchField: UITextField { input.field }
    public var query: String {
        get { searchField.text ?? "" }
        set { searchField.text = newValue; updateSubmission() }
    }
    public var onSubmit: ((String) -> Void)?
    public var searchTargets: [SearchTargetOption] = [] {
        didSet { updateSearchTargets() }
    }
    public var searchTargetID = "" {
        didSet {
            updateSearchTargets()
            if oldValue != searchTargetID {
                searchTargetDidChange(from: oldValue)
            }
        }
    }
    open func searchTargetDidChange(from previousTargetID: String) {}
    private let initialFocus: Bool
    private var focusedInitially = false

    public init(themeProvider: any PageThemeProviding, query: String,
                initialFocus: Bool = false) {
        self.initialFocus = initialFocus
        super.init(themeProvider: themeProvider)
        self.query = query
    }

    open override func viewDidLoad() {
        super.viewDidLoad()
        registerInteractiveBackExclusion(searchField)
        searchField.addTarget(self, action: #selector(updateSubmission), for: .editingChanged)
        searchField.addTarget(self, action: #selector(submitQuery), for: .editingDidEndOnExit)
        searchField.addTarget(self, action: #selector(handleEditingDidBegin), for: .editingDidBegin)
        searchField.addTarget(self, action: #selector(handleEditingDidEnd), for: .editingDidEnd)
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleSearchFieldTap))
        tap.cancelsTouchesInView = false
        tap.delegate = searchFieldTapDelegate
        searchField.addGestureRecognizer(tap)
        input.submit.addTarget(self, action: #selector(submitQuery), for: .touchUpInside)
        pageHeader.setTitleView(input)
        updateSubmission()
    }

    open override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if initialFocus, !focusedInitially {
            focusedInitially = true
            searchField.becomeFirstResponder()
        }
    }

    open override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        searchField.resignFirstResponder()
        searchPresentationWillDisappear()
    }

    open func searchFieldDidBeginEditing() {}
    open func searchFieldDidEndEditing() {}
    open func searchFieldDidTapWhileEditing() {}
    open func searchTargetMenuWillOpen() {}
    open func searchPresentationWillDisappear() {}

    @objc private func handleEditingDidBegin() { searchFieldDidBeginEditing() }
    @objc private func handleEditingDidEnd() { searchFieldDidEndEditing() }
    @objc private func handleSearchFieldTap() {
        if searchField.isFirstResponder { searchFieldDidTapWhileEditing() }
    }

    open override func applyTheme() {
        super.applyTheme()
        input.backgroundColor = UIColor(theme.control)
        input.layer.borderColor = UIColor(theme.border).cgColor
        input.icon.tintColor = UIColor(theme.muted)
        input.chevronView.tintColor = UIColor(theme.muted)
        for divider in input.dividers { divider.backgroundColor = UIColor(theme.border) }
        searchField.tintColor = UIColor(theme.accent)
        searchField.textColor = UIColor(theme.ink)
        input.submit.tintColor = UIColor(theme.ink)
        input.submit.setTitleColor(UIColor(theme.ink), for: .normal)
        input.submit.setTitleColor(UIColor(theme.muted), for: .disabled)
        input.titleLabel.textColor = UIColor(theme.ink)
    }

    private func updateSearchTargets() {
        defer {
            input.targetTrigger.invalidateIntrinsicContentSize()
            input.setNeedsLayout()
        }
        input.titleLabel.isHidden = searchTargets.count < 2
        input.chevronView.isHidden = searchTargets.count < 2
        input.dividers[0].isHidden = searchTargets.count < 2
        input.targetTrigger.isEnabled = searchTargets.count >= 2
        guard searchTargets.count >= 2 else {
            input.targetTrigger.setPageMenu(nil)
            if let selected = searchTargets.first {
                input.titleLabel.text = selected.title
                searchField.placeholder = selected.placeholder
            }
            return
        }
        guard let selected = searchTargets.first(where: { $0.id == searchTargetID }) ?? searchTargets.first else { return }
        input.titleLabel.text = selected.title
        searchField.placeholder = selected.placeholder
        input.targetTrigger.setPageMenu(PageMenu(items: searchTargets.map { option in
            PageMenuItem(title: option.title, isSelected: option.id == selected.id) { [weak self] in
                self?.searchTargetID = option.id
            }
        }), options: { [weak self] in
            PagePopupMenu.PresentationOptions(minWidth: 96, maxWidth: 180, preferredAnchorEdge: .below,
                style: .centeredPill, matchAnchorWidth: true, alignToAnchorLeading: true,
                onWillOpen: { [weak self] in self?.searchTargetMenuWillOpen() })
        })
    }

    @objc private func submitQuery() {
        let keyword = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty else { return }
        searchField.resignFirstResponder()
        onSubmit?(keyword)
    }

    public func debugSubmit(query text: String, targetID: String? = nil) {
        if let targetID, !targetID.isEmpty, searchTargets.contains(where: { $0.id == targetID }) {
            searchTargetID = targetID
        }
        query = text
        submitQuery()
    }

    @objc private func updateSubmission() {
        input.submit.isEnabled = !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

@MainActor
private final class SearchFieldTapDelegate: NSObject, UIGestureRecognizerDelegate {
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        true
    }
}

@MainActor
private final class SearchTargetButton: UIButton {
    let triggerStack: UIStackView

    init(icon: UIImageView, titleLabel: UILabel, chevronView: UIImageView) {
        triggerStack = UIStackView(arrangedSubviews: [icon, titleLabel, chevronView])
        super.init(frame: .zero)
        triggerStack.axis = .horizontal
        triggerStack.alignment = .center
        triggerStack.spacing = 5
        triggerStack.isUserInteractionEnabled = false
        triggerStack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(triggerStack)
        NSLayoutConstraint.activate([
            triggerStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            triggerStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            triggerStack.topAnchor.constraint(equalTo: topAnchor),
            triggerStack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    override var intrinsicContentSize: CGSize {
        let width = triggerStack.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize).width + 18
        return CGSize(width: ceil(width), height: PageLayoutMetrics.searchControl)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

@MainActor
private final class SearchInputView: UIView {
    let field = UITextField()
    let submit = UIButton(type: .custom)
    lazy var targetTrigger = SearchTargetButton(icon: icon, titleLabel: titleLabel, chevronView: chevronView)
    let icon = UIImageView(image: PageIcon.image(.search, size: PageIconMetrics.Size.list))
    let titleLabel = UILabel()
    let chevronView = UIImageView(image: PageIcon.image(.down, size: 11))
    let dividers = [UIView(), UIView()]

    override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.layoutFittingExpandedSize.width, height: PageLayoutMetrics.searchControl)
    }

    init() {
        super.init(frame: .zero)
        layer.cornerRadius = PageLayoutMetrics.searchControl / 2
        titleLabel.isHidden = true
        chevronView.isHidden = true
        dividers[0].isHidden = true
        targetTrigger.isEnabled = false
        layer.borderWidth = 0.5
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        field.font = .systemFont(ofSize: 15, weight: .regular)
        field.returnKeyType = .search
        field.enablesReturnKeyAutomatically = true
        field.autocorrectionType = .no
        field.spellCheckingType = .no
        field.clearButtonMode = .whileEditing
        field.accessibilityIdentifier = "search.field"
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        targetTrigger.accessibilityIdentifier = "search.target"
        targetTrigger.heightAnchor.constraint(equalToConstant: PageLayoutMetrics.searchControl).isActive = true
        targetTrigger.setContentHuggingPriority(.required, for: .horizontal)
        targetTrigger.setContentCompressionResistancePriority(.required, for: .horizontal)

        titleLabel.font = .systemFont(ofSize: 14, weight: .regular)
        titleLabel.lineBreakMode = .byClipping
        for view in [icon, titleLabel, chevronView] {
            view.setContentHuggingPriority(.required, for: .horizontal)
            view.setContentCompressionResistancePriority(.required, for: .horizontal)
        }

        submit.setTitle("搜索", for: .normal)
        submit.titleLabel?.font = .systemFont(ofSize: 15, weight: .regular)
        submit.accessibilityIdentifier = "search.submit"
        submit.setContentHuggingPriority(.required, for: .horizontal)
        submit.setContentCompressionResistancePriority(.required, for: .horizontal)

        let stack = UIStackView(arrangedSubviews: [targetTrigger, dividers[0], field, dividers[1], submit])
        stack.axis = .horizontal
        stack.alignment = .center
        stack.spacing = 8
        stack.isLayoutMarginsRelativeArrangement = true
        stack.layoutMargins = UIEdgeInsets(top: 0, left: 0, bottom: 0, right: 4)
        addSubview(stack)
        stack.pinEdges(to: self)

        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: 18),
            icon.heightAnchor.constraint(equalToConstant: 18),
            field.heightAnchor.constraint(equalToConstant: PageLayoutMetrics.searchControl),
            submit.widthAnchor.constraint(equalToConstant: 60),
            submit.heightAnchor.constraint(equalToConstant: PageLayoutMetrics.searchControl),
        ] + dividers.flatMap {
            [$0.widthAnchor.constraint(equalToConstant: 0.5), $0.heightAnchor.constraint(equalToConstant: 16)]
        })
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}
#endif
