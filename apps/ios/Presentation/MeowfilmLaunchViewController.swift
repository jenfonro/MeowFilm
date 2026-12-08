#if os(iOS)
import UIKit
import Combine
import MeowUI

/// The cold-launch fence and post-SQLite settlement share one loading surface.
@MainActor
final class MeowfilmLaunchViewController: PageViewController {
    private var phase: MeowfilmLaunchController.Phase? = nil
    private var retry: () -> Void = {}
    private let activity = UIActivityIndicatorView(style: .medium)
    var openSettings: (() -> Void)?
    var isLoading = true { didSet { if isViewLoaded { updateLoading() } } }
    override var usesPageHeader: Bool { phase == nil }

    override init(themeProvider: any PageThemeProviding) { super.init(themeProvider: themeProvider) }

    convenience init(phase: MeowfilmLaunchController.Phase, retry: @escaping () -> Void) {
        self.init(themeProvider: LaunchTheme())
        apply(phase: phase, retry: retry)
    }

    func apply(phase: MeowfilmLaunchController.Phase, retry: @escaping () -> Void) {
        self.phase = phase; self.retry = retry; isLoading = phase == .loading
        if isViewLoaded { showStatus() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    override func viewDidLoad() {
        super.viewDidLoad()
        if phase == nil {
            let settings = PageHeaderTextButton(title: "设置") { [weak self] in self?.openSettings?() }
            settings.accessibilityIdentifier = "startup.settings"
            pageHeader.setTrailing([settings])
            pageHeader.applyTheme(theme)
        }
        activity.accessibilityIdentifier = phase == nil ? "startup.loading" : "app.launch.loading"
        activity.accessibilityLabel = "加载中"
        activity.isAccessibilityElement = true
        activity.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(activity)
        NSLayoutConstraint.activate([
            activity.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            activity.centerXAnchor.constraint(equalTo: view.centerXAnchor),
        ])
        updateLoading()
    }

    override func applyTheme() {
        super.applyTheme()
        activity.color = UIColor(theme.muted)
    }

    private func updateLoading() {
        if isLoading { activity.startAnimating() }
        else { activity.stopAnimating() }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        showStatus()
    }

    func showStatus() {
        guard viewIfLoaded?.window != nil, presentedViewController == nil else { return }
        switch phase {
        case .failed(let error):
            presentPageAlert(
                title: "清除未完成",
                message: error.localizedDescription,
                actions: [
                    PageAlertAction(title: "重试", style: .default) { [retry] in retry() },
                    PageAlertAction(title: "稍后", style: .cancel),
                ]
            )
        case .loading, .ready, nil: return
        }
    }

    /// Phase A must not construct any persistent preference owner.
    private final class LaunchTheme: PageThemeProviding {
        let pagePalette: PagePalette = .preset(.lilac)
        let animatesPageColorway = false
        var pageThemeChanges: AnyPublisher<Void, Never> { Empty().eraseToAnyPublisher() }
    }
}
#endif
