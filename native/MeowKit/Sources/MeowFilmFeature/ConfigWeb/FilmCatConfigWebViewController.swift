#if os(iOS)
import UIKit
import WebKit
import MeowUI
import MeowDebug

@MainActor
public final class FilmCatConfigWebViewController: PageViewController,
    WKNavigationDelegate, WKUIDelegate, UIAdaptivePresentationControllerDelegate
{
    private static let sheetDetentID = UISheetPresentationController.Detent.Identifier("film.cat.config")

    public let installationId: String
    private let managementURL: URL
    private weak var hostPage: PageViewController?
    private weak var sheetNavigation: PageNavigationController?
    private var webView: WKWebView?
    private var progressObservation: NSKeyValueObservation?
    private var pendingJSDialogCancel: (() -> Void)?
    private let progress = UIProgressView(progressViewStyle: .default)
    public private(set) var isLoadingPage = false
    public private(set) var lastErrorMessage: String?

    @discardableResult
    public static func present(
        from host: PageViewController,
        cat: FilmCatSource?,
        title: String? = nil,
        themeProvider: any PageThemeProviding
    ) -> Bool {
        guard let cat, cat.enabled, cat.state == "ready", cat.generation > 0 else {
            host.enqueueError("该猫源尚未就绪，暂无法打开配置页")
            return false
        }
        guard let url = cat.validatedManagementURL else {
            host.enqueueError("该猫源未提供配置页")
            return false
        }

        let page = FilmCatConfigWebViewController(
            installationId: cat.installationId,
            title: title ?? cat.name,
            managementURL: url,
            themeProvider: themeProvider
        )
        let navigation = PageNavigationController()
        navigation.setViewControllers([page], animated: false)
        navigation.modalPresentationStyle = .pageSheet
        if let sheet = navigation.sheetPresentationController {
            sheet.detents = [
                .custom(identifier: Self.sheetDetentID) { $0.maximumDetentValue * 0.85 },
                .large(),
            ]
            sheet.selectedDetentIdentifier = Self.sheetDetentID
            sheet.prefersGrabberVisible = true
            sheet.prefersScrollingExpandsWhenScrolledToEdge = false
        }
        navigation.presentationController?.delegate = page
        page.hostPage = host
        page.sheetNavigation = navigation
        return host.presentPageModal(navigation, animated: true)
    }

    private init(
        installationId: String,
        title: String,
        managementURL: URL,
        themeProvider: any PageThemeProviding
    ) {
        self.installationId = installationId
        self.managementURL = managementURL
        super.init(themeProvider: themeProvider)
        pageTitle = title
        pageHeader.setLeading(PageHeaderButton(
            image: PageIcon.image(.close, size: 18),
            accessibilityLabel: "关闭",
            action: { [weak self] in self?.closeSheet() }
        ))
        pageHeader.setTrailing([PageHeaderButton(
            image: PageIcon.image(.refresh, size: 18),
            accessibilityLabel: "刷新",
            action: { [weak self] in self?.reloadPage() }
        )])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.allowsInlineMediaPlayback = true
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true

        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.translatesAutoresizingMaskIntoConstraints = false
        self.webView = webView
        progress.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(progress)
        view.addSubview(webView)
        NSLayoutConstraint.activate([
            progress.topAnchor.constraint(equalTo: pageHeader.bottomAnchor),
            progress.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            progress.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            progress.heightAnchor.constraint(equalToConstant: 2),
            webView.topAnchor.constraint(equalTo: progress.bottomAnchor),
            webView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            webView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        progressObservation = webView.observe(\.estimatedProgress, options: [.new]) { [weak self] webView, _ in
            DispatchQueue.main.async {
                self?.progress.progress = Float(webView.estimatedProgress)
                self?.progress.isHidden = webView.estimatedProgress >= 1
            }
        }
        webView.load(URLRequest(url: managementURL, cachePolicy: .reloadIgnoringLocalCacheData))
    }

    public override func applyTheme() {
        super.applyTheme()
        let theme = self.theme
        view.backgroundColor = UIColor(theme.surface)
        progress.progressTintColor = UIColor(theme.accent)
        progress.trackTintColor = UIColor(theme.border)
    }

    private func reloadPage() {
        webView?.reload()
    }

    private func closeSheet() {
        teardownWebView()
        if let sheetNavigation, let hostPage {
            hostPage.dismissPageModal(sheetNavigation, animated: true)
        } else {
            dismiss(animated: true)
        }
    }

    private func teardownWebView() {
        pendingJSDialogCancel?()
        pendingJSDialogCancel = nil
        progressObservation?.invalidate()
        progressObservation = nil
        webView?.stopLoading()
        webView?.navigationDelegate = nil
        webView?.uiDelegate = nil
        webView?.removeFromSuperview()
        webView = nil
        isLoadingPage = false
    }

    deinit {
        pendingJSDialogCancel?()
    }

    public override func pageDidBecomeInactive() {
        teardownWebView()
        super.pageDidBecomeInactive()
    }

    public override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed || navigationController?.isBeingDismissed == true {
            teardownWebView()
        }
    }

    public func presentationControllerWillDismiss(_ presentationController: UIPresentationController) {
        PageViewController.reconcileModalCoverage(from: presentationController.presentingViewController)
    }

    public func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        PageViewController.reconcileModalCoverage(from: presentationController.presentingViewController)
        teardownWebView()
    }

    public func presentationControllerDidAttemptToDismiss(_ presentationController: UIPresentationController) {
        PageViewController.reconcileModalCoverage(from: presentationController.presentingViewController)
    }

    public func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        let scheme = navigationAction.request.url?.scheme?.lowercased() ?? ""
        decisionHandler(["http", "https", "about", "blob", "data"].contains(scheme) ? .allow : .cancel)
    }

    public func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        let scheme = navigationAction.request.url?.scheme?.lowercased()
        if scheme == "http" || scheme == "https" {
            webView.load(navigationAction.request)
        }
        return nil
    }

    public func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        isLoadingPage = true
        lastErrorMessage = nil
        progress.isHidden = false
    }

    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        isLoadingPage = false
        progress.progress = 1
        progress.isHidden = true
    }

    public func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        handleNavigationFailure(error)
    }

    public func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: Error
    ) {
        handleNavigationFailure(error)
    }

    private func handleNavigationFailure(_ error: Error) {
        isLoadingPage = false
        guard (error as NSError).code != NSURLErrorCancelled else { return }
        lastErrorMessage = error.localizedDescription
        enqueueError(error.localizedDescription)
    }

    public func webView(
        _ webView: WKWebView,
        runJavaScriptAlertPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping () -> Void
    ) {
        pendingJSDialogCancel = completionHandler
        let presented = PageAlertPresenter.present(
            on: self,
            title: pageTitle,
            message: message,
            actions: [PageAlertAction(title: "确定") { [weak self] in
                let completion = self?.pendingJSDialogCancel
                self?.pendingJSDialogCancel = nil
                completion?()
            }]
        )
        if presented == nil {
            pendingJSDialogCancel?()
            pendingJSDialogCancel = nil
        }
    }

    public func webView(
        _ webView: WKWebView,
        runJavaScriptConfirmPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping (Bool) -> Void
    ) {
        pendingJSDialogCancel = { completionHandler(false) }
        let presented = PageAlertPresenter.present(
            on: self,
            title: pageTitle,
            message: message,
            actions: [
                PageAlertAction(title: "取消", style: .cancel) { [weak self] in
                    let completion = self?.pendingJSDialogCancel
                    self?.pendingJSDialogCancel = nil
                    completion?()
                },
                PageAlertAction(title: "确定") { [weak self] in
                    guard let self, self.pendingJSDialogCancel != nil else { return }
                    self.pendingJSDialogCancel = nil
                    completionHandler(true)
                },
            ]
        )
        if presented == nil {
            pendingJSDialogCancel?()
            pendingJSDialogCancel = nil
        }
    }

    public func webView(
        _ webView: WKWebView,
        runJavaScriptTextInputPanelWithPrompt prompt: String,
        defaultText: String?,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping (String?) -> Void
    ) {
        pendingJSDialogCancel = { completionHandler(nil) }
        let presented = PageAlertPresenter.present(
            on: self,
            title: pageTitle,
            message: prompt,
            textFields: [PageAlertTextField(text: defaultText)],
            actions: [PageAlertAction(title: "取消", style: .cancel) { [weak self] in
                let completion = self?.pendingJSDialogCancel
                self?.pendingJSDialogCancel = nil
                completion?()
            }],
            inputSubmit: { [weak self] values in
                guard let self, self.pendingJSDialogCancel != nil else { return }
                self.pendingJSDialogCancel = nil
                completionHandler(values.first)
            },
            inputSubmitTitle: "确定"
        )
        if presented == nil {
            pendingJSDialogCancel?()
            pendingJSDialogCancel = nil
        }
    }
}

extension FilmCatConfigWebViewController: DebugPageInspectable, DebugPageRefreshable, DebugPageActionable {
    public var debugPageStatus: DebugPageStatus {
        DebugPageStatus(
            target: "film.cat.config",
            moduleId: "film",
            route: "film/cat/config/\(installationId)",
            title: pageTitle ?? "配置",
            isBusy: isLoadingPage,
            isError: lastErrorMessage != nil,
            errorText: lastErrorMessage
        )
    }

    public func debugContent(maxItems: Int, includeRaw: Bool) -> DebugContentSnapshot {
        DebugContentSnapshot(
            target: "film.cat.config",
            kind: "web",
            loading: isLoadingPage,
            error: lastErrorMessage,
            extra: [
                "installationId": .string(installationId),
                "managementUrl": .string(managementURL.absoluteString),
                "currentUrl": .optional(webView?.url?.absoluteString),
                "documentTitle": .optional(webView?.title),
                "isLoading": .bool(isLoadingPage),
                "canGoBack": .bool(webView?.canGoBack ?? false),
                "lastError": .optional(lastErrorMessage),
            ]
        )
    }

    public func debugRefresh() {
        reloadPage()
    }

    public func debugPerformAction(_ request: DebugActionRequest) async throws -> DebugJSONValue {
        switch request.action {
        case "refresh":
            reloadPage()
            return .object(["refreshed": .bool(true)])
        case "close":
            closeSheet()
            return .object(["closed": .bool(true)])
        case "web.eval":
            guard let script = request.params["script"]?.stringValue else {
                throw DebugAPIError.invalidArgument("web.eval requires a script")
            }
            guard let webView else {
                throw DebugAPIError.invalidState("Configuration web view is unavailable")
            }
            let result = try await webView.callAsyncJavaScript(
                script,
                arguments: [:],
                in: nil,
                contentWorld: .page
            )
            return result.map(DebugJSONValue.fromFoundationObject) ?? .null
        default:
            throw DebugAPIError.invalidArgument("Unsupported action '\(request.action)' on FilmCatConfigWebViewController")
        }
    }
}
#endif
