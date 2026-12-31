#if os(iOS)
import Foundation
import UIKit
import WebKit
import MeowRuntime

/// Runs automatic source WebKit requests without presenting or constructing an
/// interactive controller. Three isolated WKWebViews may run concurrently.
@MainActor
final class NovelSilentWebRunner {
    private weak var window: UIWindow?
    private let rules: NovelRuleProcessor
    private var jobs: [UUID: SilentNovelWebJob] = [:]
    private var waiting: [(UUID, NovelWebRequest, CheckedContinuation<RuntimeValue, Error>)] = []
    private var closed = false
    private var cancelled = Set<UUID>()
    private let capacity = 3

    init(window: UIWindow, rules: NovelRuleProcessor) { self.window = window; self.rules = rules }

    func run(_ request: NovelWebRequest) async throws -> RuntimeValue {
        try Task.checkCancellation()
        let id = UUID()
        defer { cancelled.remove(id) }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if cancelled.remove(id) != nil { continuation.resume(throwing: CancellationError()); return }
                waiting.append((id, request, continuation)); pump()
            }
        } onCancel: { Task { @MainActor [weak self] in self?.cancel(id: id) } }
    }

    private func pump() {
        guard !closed, let window, let host = window.rootViewController else { return }
        while jobs.count < capacity, !waiting.isEmpty {
            let (id, request, continuation) = waiting.removeFirst()
            let job = SilentNovelWebJob(request: request, rules: rules, host: host) { [weak self] result in
                self?.jobs[id] = nil
                continuation.resume(with: result)
                self?.pump()
            }
            jobs[id] = job
            job.start()
        }
    }

    private func cancel(id: UUID) {
        cancelled.insert(id)
        if let index = waiting.firstIndex(where: { $0.0 == id }) {
            let (_, _, continuation) = waiting.remove(at: index); continuation.resume(throwing: CancellationError())
        } else if let job = jobs[id] { job.cancel(); jobs[id] = nil }
        pump()
    }

    func close() async {
        guard !closed else { return }; closed = true
        let queued = waiting; waiting.removeAll()
        for (_, _, continuation) in queued { continuation.resume(throwing: CancellationError()) }
        let active = Array(jobs.values); jobs.removeAll()
        for job in active { job.cancel() }
        for job in active { await job.waitUntilFinished() }
        window = nil; cancelled.removeAll()
    }
}

@MainActor
private final class SilentNovelWebJob: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
    private let input: NovelWebRequest
    private let rules: NovelRuleProcessor
    private weak var host: UIViewController?
    private let completion: (Result<RuntimeValue, Error>) -> Void
    private var webView: WKWebView?
    private var baseline: [NovelWebCookie] = []
    private var url: URL?
    private var script = ""
    private var html = ""
    private var delay: TimeInterval = 0
    private var sourceRegex = ""
    private var overrideRegex = ""
    private var resourceURL: String?
    private var statusCode = 200
    private var responseHeaders = RuntimeObject()
    private var finished = false
    private var deadline: Task<Void, Never>?
    private var stableTask: Task<Void, Never>?
    private var challengeTask: Task<Void, Never>?
    private var completionWaiters: [CheckedContinuation<Void, Never>] = []
    private var finalResult: Result<RuntimeValue, Error>?
    private var challengeActive = false
    private var challengeDeadlineReached = false
    private var collecting = false

    init(request: NovelWebRequest, rules: NovelRuleProcessor, host: UIViewController,
         completion: @escaping (Result<RuntimeValue, Error>) -> Void) {
        input = request; self.rules = rules; self.host = host; self.completion = completion
    }

    func start() {
        guard let host, host.viewIfLoaded?.window != nil else { finish(.failure(CancellationError())); return }
        deadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(15)) } catch { return }
            self?.finish(.failure(RuntimeHTTPError.timeout))
        }
        let request = input.request, args = request["arguments"].array ?? []
        func arg(_ index: Int) -> RuntimeValue { args.indices.contains(index) ? args[index] : .null }
        let mode = input.mode.lowercased()
        guard ["request", "rule", "webview", "webviewajax", "webviewgetsource", "webviewgetoverrideurl"].contains(mode) else {
            finish(.failure(NovelError.invalidResponse)); return
        }
        let first = mode.hasPrefix("webview") && arg(0).string.map { Self.httpURL($0) == nil } == true
        let address = request["url"].string ?? arg(first ? 1 : 0).string ?? ""
        let explicitHTML = request["html"].string ?? ""
        html = explicitHTML.isEmpty && first ? arg(0).string ?? "" : explicitHTML
        guard let target = Self.httpURL(address) else { finish(.failure(NovelError.invalidResponse)); return }
        url = target
        script = request["script"].string ?? (first ? arg(2).string : nil) ?? ""
        sourceRegex = request["sourceRegex"].string ?? (first && mode == "webviewgetsource" ? arg(3).string : nil) ?? ""
        overrideRegex = request["overrideUrlRegex"].string ?? (first && mode == "webviewgetoverrideurl" ? arg(3).string : nil) ?? ""
        let positionalDelay = first ? arg(mode == "webview" ? 3 : 4).number : nil
        delay = max(0, request["delayTime"].number ?? positionalDelay ?? 0) / 1000
        let config = WKWebViewConfiguration(); config.websiteDataStore = .nonPersistent()
        config.userContentController.add(self, name: "novelResource")
        config.userContentController.addUserScript(WKUserScript(source: "new PerformanceObserver(l=>l.getEntries().forEach(e=>window.webkit.messageHandlers.novelResource.postMessage(e.name))).observe({entryTypes:['resource']})", injectionTime: .atDocumentStart, forMainFrameOnly: false))
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 1, height: 1), configuration: config)
        webView = view; view.alpha = 0.01; view.isUserInteractionEnabled = false; view.isAccessibilityElement = false
        view.navigationDelegate = self; view.uiDelegate = self; host.view.addSubview(view)
        Task { @MainActor in
            do {
                try await injectCookies(); try Task.checkCancellation()
                var req = URLRequest(url: target); req.httpMethod = request["method"].string ?? "GET"
                if case .object(let fields) = request["headers"] { for (name, value) in fields where name.lowercased() != "cookie" { if let value = value.string { req.setValue(value, forHTTPHeaderField: name) } } }
                let body = request["body"]
                if let value = body.string { req.httpBody = Data(value.utf8) } else if body != .null { req.httpBody = try RuntimeJSON.encode(body) }
                if html.isEmpty { view.load(req) } else { view.loadHTMLString(html, baseURL: target) }
            } catch { finish(.failure(error)) }
        }
    }

    private static func httpURL(_ text: String) -> URL? {
        guard let value = URL(string: text), ["http", "https"].contains(value.scheme?.lowercased() ?? ""), value.host != nil else { return nil }
        return value
    }
    private func injectCookies() async throws {
        guard let store = webView?.configuration.websiteDataStore.httpCookieStore else { throw CancellationError() }
        let seeds = (input.request["cookies"].array ?? []).compactMap { try? NovelWebCookie(seed: $0) }
        for seed in seeds {
            let cookie = try seed.nativeCookie()
            await withCheckedContinuation { continuation in store.setCookie(cookie) { continuation.resume() } }
            try Task.checkCancellation()
        }
        let cookies: [HTTPCookie] = await withCheckedContinuation { continuation in store.getAllCookies { continuation.resume(returning: $0) } }
        baseline = NovelWebCookie.snapshot(cookies, preserving: seeds)
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if [202, 403, 503].contains(statusCode) { startChallengeWait(); return }
        challengeActive = false; challengeDeadlineReached = false; challengeTask?.cancel(); challengeTask = nil
        stableTask?.cancel()
        stableTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(max(0.6, delay)))
            guard !Task.isCancelled, !finished, !challengeActive else { return }
            await collect()
        }
    }
    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse, decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        if navigationResponse.isForMainFrame, let response = navigationResponse.response as? HTTPURLResponse {
            statusCode = response.statusCode
            responseHeaders = RuntimeObject(uniqueKeysWithValues: response.allHeaderFields.map { (String(describing: $0.key), .string(String(describing: $0.value))) })
            if [202, 403, 503].contains(response.statusCode) { startChallengeWait() }
            else { challengeActive = false; challengeDeadlineReached = false; challengeTask?.cancel(); challengeTask = nil }
        }
        decisionHandler(navigationResponse.canShowMIMEType ? .allow : .cancel)
    }
    private func startChallengeWait() {
        guard challengeTask == nil else { return }
        challengeActive = true
        challengeTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(8))
            guard !Task.isCancelled, !finished else { return }
            challengeDeadlineReached = true; challengeTask = nil
            await collect()
        }
    }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let value = message.body as? String, !sourceRegex.isEmpty, resourceURL == nil else { return }
        Task { @MainActor in
            do {
                if try await rules.matchesURL(value, pattern: sourceRegex), !finished {
                    resourceURL = value
                    await collect()
                }
            } catch { finish(.failure(error)) }
        }
    }
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if !html.isEmpty, navigationAction.request.url?.absoluteString == "about:blank" { decisionHandler(.allow); return }
        guard !navigationAction.shouldPerformDownload else { decisionHandler(.cancel); return }
        guard let target = navigationAction.request.url, Self.httpURL(target.absoluteString) != nil else { decisionHandler(.cancel); return }
        guard !overrideRegex.isEmpty else { decisionHandler(.allow); return }
        Task { @MainActor in do { let matches = try await rules.matchesURL(target.absoluteString, pattern: overrideRegex); decisionHandler(matches ? .cancel : .allow); if matches { resourceURL = target.absoluteString; await collect() } } catch { decisionHandler(.cancel); finish(.failure(error)) } }
    }
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let target = navigationAction.request.url, Self.httpURL(target.absoluteString) != nil { webView.load(navigationAction.request) }
        return nil
    }
    private func collect() async {
        guard !finished, !collecting, let webView, let target = Self.httpURL(webView.url?.absoluteString ?? url?.absoluteString ?? "") else { return }
        collecting = true
        defer { collecting = false }
        do {
            let raw = try await webView.evaluateJavaScript(script.isEmpty ? "document.documentElement.outerHTML" : script)
            try Task.checkCancellation()
            if let html = raw as? String, html.range(of: #"<meta[^>]+http-equiv\s*=\s*['\"]?refresh"#, options: [.caseInsensitive, .regularExpression]) != nil || ((raw as? String)?.range(of: "javascript", options: .caseInsensitive) != nil && ([202, 403, 503].contains(statusCode) || html.trimmingCharacters(in: .whitespacesAndNewlines).count < 4096)) {
                if !challengeDeadlineReached {
                    if !challengeActive { startChallengeWait() }
                    return
                }
            }
            if !overrideRegex.isEmpty || !sourceRegex.isEmpty {
                guard let resourceURL else { return }
                await returnValue(.string(resourceURL), at: target); return
            }
            let value = Self.runtimeValue(raw)
            let result: RuntimeValue = input.mode.lowercased() == "request" ? .object(["url": .string(target.absoluteString), "statusCode": .number(Double(statusCode)), "headers": .object(responseHeaders), "data": value]) : value
            await returnValue(result, at: target)
        } catch { finish(.failure(error)) }
    }
    private static func runtimeValue(_ raw: Any?) -> RuntimeValue {
        guard let raw, !(raw is NSNull) else { return .null }
        if let value = raw as? String { return .string(value) }
        if let number = raw as? NSNumber { return .number(number.doubleValue) }
        if let values = raw as? [Any] { return .array(values.map { runtimeValue($0) }) }
        if let fields = raw as? [String: Any] { return .object(RuntimeObject(uniqueKeysWithValues: fields.map { ($0.key, runtimeValue($0.value)) })) }
        return .null
    }
    private func returnValue(_ value: RuntimeValue, at target: URL) async {
        guard let store = webView?.configuration.websiteDataStore.httpCookieStore else { finish(.failure(CancellationError())); return }
        let cookies: [HTTPCookie] = await withCheckedContinuation { continuation in store.getAllCookies { continuation.resume(returning: $0) } }
        let changes = NovelWebCookie.changes(baseline: baseline, final: NovelWebCookie.snapshot(cookies, preserving: baseline))
        finish(.success(.object(["value": value, "url": .string(target.absoluteString), "headers": .object(["set-cookie": .array([])]), "cookieChanges": .array(changes)])))
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { finish(.failure(error)) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { finish(.failure(error)) }
    func cancel() { finish(.failure(CancellationError())) }
    private func finish(_ result: Result<RuntimeValue, Error>) {
        guard !finished else { return }; finished = true; finalResult = result
        deadline?.cancel(); deadline = nil
        stableTask?.cancel(); challengeTask?.cancel()
        webView?.stopLoading(); webView?.navigationDelegate = nil; webView?.uiDelegate = nil
        webView?.configuration.userContentController.removeScriptMessageHandler(forName: "novelResource")
        webView?.removeFromSuperview(); webView = nil; completion(result)
        let waiters = completionWaiters; completionWaiters.removeAll(); waiters.forEach { $0.resume() }
    }
    func waitUntilFinished() async { if finished { return }; await withCheckedContinuation { completionWaiters.append($0) } }
}
#endif
