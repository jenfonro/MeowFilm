using System.Globalization;
using System.IO;
using System.Text;
using System.Text.Json;
using MeowFilm.Core.Debug;
using MeowFilm.Desktop;
using Microsoft.UI.Xaml;
using Microsoft.Web.WebView2.Core;

namespace MeowFilm.Capabilities;

internal sealed record NovelWebCookie(string Name, string Value, string Domain, bool HostOnly, string Path,
    bool Secure, bool HttpOnly, string? SameSite, double? Expires);
internal sealed record NovelWebCookieChange(string Url, string SetCookie);
internal sealed record NovelWebRequest(string Mode, string Url, string Html, string Script, string SourceRegex,
    string OverrideRegex, int Delay, string Method, string Body, IReadOnlyDictionary<string, string> Headers,
    NovelWebCookie[] Cookies)
{
    private static readonly HashSet<string> SupportedModes = new(StringComparer.Ordinal)
    {
        "request", "login", "browser", "openurl", "verificationcode", "webview", "rule",
        "webviewajax", "webviewgetsource", "webviewgetoverrideurl", "startbrowser",
        "startbrowserwithshouldoverrideurlloading", "startbrowserdp", "startbrowserdpwithhtml",
        "startbrowserdpwithshouldoverrideurlloading", "getverificationcode"
    };

    internal bool Automatic => Mode is "request" or "rule" or "webview" or "webviewajax" or "webviewgetsource" or "webviewgetoverrideurl";
    internal bool Verification => Mode is "verificationcode" or "getverificationcode";

    internal static NovelWebRequest Parse(JsonElement pending)
    {
        string mode = NovelJson.Text(pending, "mode").ToLowerInvariant();
        if (!SupportedModes.Contains(mode)) throw new InvalidDataException("WEB_REQUEST_UNSUPPORTED");
        var input = pending.GetProperty("request");
        string Field(string name) => NovelJson.Text(input, name);
        var args = input.TryGetProperty("arguments", out var a) && a.ValueKind == JsonValueKind.Array ? a.EnumerateArray().ToArray() : [];
        string Arg(int index) => index < args.Length && args[index].ValueKind == JsonValueKind.String ? args[index].GetString()! : "";
        int? ArgInt(int index) => index < args.Length && args[index].ValueKind == JsonValueKind.Number &&
            args[index].TryGetDouble(out double value) && double.IsFinite(value) ? (int)Math.Min(int.MaxValue, Math.Max(0, value)) : null;
        string url = Field("url"), html = Field("html"), script = Field("script"), source = Field("sourceRegex"), over = Field("overrideUrlRegex");
        double explicitDelay = 0;
        bool hasExplicitDelay = input.TryGetProperty("delayTime", out var d) && d.ValueKind == JsonValueKind.Number &&
            d.TryGetDouble(out explicitDelay) && double.IsFinite(explicitDelay);
        int delay = hasExplicitDelay ? (int)Math.Min(int.MaxValue, Math.Max(0, explicitDelay)) : 0;
        if (args.Length > 0)
        {
            bool htmlFirst = mode.StartsWith("webview", StringComparison.Ordinal) &&
                args[0].ValueKind == JsonValueKind.String && !Allowed(Arg(0));
            if (url.Length == 0) url = Arg(htmlFirst ? 1 : 0);
            if (htmlFirst)
            {
                if (html.Length == 0) html = Arg(0);
                if (script.Length == 0) script = Arg(2);
                if (mode == "webviewgetsource" && source.Length == 0) source = Arg(3);
                else if (mode == "webviewgetoverrideurl" && over.Length == 0) over = Arg(3);
                if (!hasExplicitDelay && ArgInt(mode == "webview" ? 3 : 4) is { } argumentDelay)
                    delay = argumentDelay;
            }
        }
        if (url.Length == 0 && html.Length > 0) throw new InvalidDataException("WEB_BASE_URL_REQUIRED");
        if (url.Length > 0 && !Allowed(url)) throw new InvalidDataException("WEB_URL_UNSUPPORTED");
        string method = Field("method");
        method = method.Length == 0 ? "GET" : method;
        if (!IsHttpToken(method)) throw new InvalidDataException("WEB_METHOD_INVALID");
        var headers = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        if (input.TryGetProperty("headers", out var h) && h.ValueKind == JsonValueKind.Object)
            foreach (var header in h.EnumerateObject())
                if (!header.Name.Equals("Cookie", StringComparison.OrdinalIgnoreCase))
                {
                    string value = header.Value.ToString();
                    if (HasControl(header.Name) || HasControl(value)) throw new InvalidDataException("WEB_HEADER_INVALID");
                    headers[header.Name] = value;
                }
        var cookies = input.TryGetProperty("cookies", out var c) ? NovelJson.Decode<NovelWebCookie[]>(c) : [];
        string body = input.TryGetProperty("body", out var b) && b.ValueKind is not (JsonValueKind.Null or JsonValueKind.Undefined)
            ? b.ValueKind == JsonValueKind.String ? b.GetString()! : b.GetRawText()
            : "";
        return new(mode, url, html, script, source, over, delay, method, body, headers, cookies);
    }
    internal static bool HasControl(string value) => value.Any(c => c is '\r' or '\n' or '\0' || char.IsControl(c));
    private static bool IsHttpToken(string value) => value.Length > 0 && value.All(c => char.IsAsciiLetterOrDigit(c) || "!#$%&'*+-.^_`|~".Contains(c));
    internal static bool Allowed(string url) => Uri.TryCreate(url, UriKind.Absolute, out var target) &&
        target.Scheme is "http" or "https" && !target.IsLoopback && !target.Host.Equals("localhost", StringComparison.OrdinalIgnoreCase);
    internal static bool SameOrigin(string left, string right) =>
        Uri.TryCreate(left, UriKind.Absolute, out var a) && Uri.TryCreate(right, UriKind.Absolute, out var b) &&
        a.Scheme.Equals(b.Scheme, StringComparison.OrdinalIgnoreCase) && a.Host.Equals(b.Host, StringComparison.OrdinalIgnoreCase) && a.Port == b.Port;
    internal static bool SameUri(string left, string right)
    {
        if (string.Equals(left, right, StringComparison.Ordinal)) return true;
        if (!Uri.TryCreate(left, UriKind.Absolute, out var a) || !Uri.TryCreate(right, UriKind.Absolute, out var b))
            return false;
        return string.Equals(a.Scheme, b.Scheme, StringComparison.OrdinalIgnoreCase) &&
            string.Equals(a.Host, b.Host, StringComparison.OrdinalIgnoreCase) &&
            a.Port == b.Port &&
            string.Equals(a.PathAndQuery, b.PathAndQuery, StringComparison.Ordinal);
    }
    internal static object Result(object? value, string url, NovelWebCookieChange[] changes)
    {
        if (!Allowed(url)) throw new InvalidDataException("WEB_URL_UNSUPPORTED");
        return new { value, url, headers = new Dictionary<string, string[]> { ["set-cookie"] = [] },
            cookieChanges = changes.Select(c => new { url = c.Url, setCookie = c.SetCookie }).ToArray() };
    }
}

/// <summary>One ephemeral browser profile per pending source interaction, physically retired before returning.</summary>
internal static class NovelWebInteraction
{
    private static readonly SemaphoreSlim AutomaticSlots = new(4, 4);
    internal static async Task<object?> ShowAsync(FrameworkElement owner, NovelRuleProgram rules, JsonElement pending,
        CancellationToken token, string? tempRoot = null)
    {
        var input = NovelWebRequest.Parse(pending);
        if (input.Verification && input.Url.Length == 0)
        {
            NovelWebInteractionView? codeDialog = null;
            codeDialog = new NovelWebInteractionView(
                title: "验证码",
                submitLabel: "确认",
                showWeb: false,
                showCode: true,
                onSubmit: (_, _) => Task.FromResult(codeDialog!.CodeText.Length > 0),
                token: token);
            if (!await codeDialog.PresentAsync(owner, token)) throw new OperationCanceledException(token);
            return codeDialog.CodeText;
        }
        if (input.Url.Length == 0) throw new InvalidDataException("WEB_REQUEST_UNSUPPORTED");

        var navigationGate = new object();
        var navigation = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        bool navigationSucceeded = false;
        bool navigationFailed = false;
        var selectedUrl = new TaskCompletionSource<string>(TaskCreationOptions.RunContinuationsAsynchronously);
        ArgumentException.ThrowIfNullOrWhiteSpace(tempRoot);
        string profile = Path.Combine(tempRoot, "novel-web", Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(profile);
        using var retired = CancellationTokenSource.CreateLinkedTokenSource(token);
        CoreWebView2Environment? environment = null;
        var browserExited = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        bool browserCreated = false;
        var requests = new HashSet<Task>();
        var knownNoneSameSite = new HashSet<(string Name, string Domain, string Path)>();
        foreach (var seed in input.Cookies)
        {
            if (string.Equals(seed.SameSite, "None", StringComparison.OrdinalIgnoreCase))
                knownNoneSameSite.Add((seed.Name, (seed.HostOnly ? "" : ".") + seed.Domain, seed.Path));
        }
        BrowserCookie[] baseline = [];
        object? output = null;
        int statusCode = 200;

        bool isCodeMode = input.Verification;
        NovelWebInteractionView? dialog = null;
        CoreWebView2 core = null!;
        Task initialization = null!;
        dialog = new NovelWebInteractionView(
            title: input.Mode == "login" ? "书源登录" : "书源验证",
            submitLabel: "完成",
            showWeb: true,
            showCode: isCodeMode,
            onSubmit: async (explicitSubmit, ct) =>
            {
                await initialization.WaitAsync(ct);
                if (!selectedUrl.Task.IsCompletedSuccessfully)
                {
                    Task waitNav;
                    lock (navigationGate)
                    {
                        if (!navigationSucceeded && navigationFailed)
                            throw new InvalidDataException("WEB_NAVIGATION_FAILED");
                        waitNav = navigation.Task;
                    }
                    await waitNav.WaitAsync(ct);
                }
                if (!explicitSubmit && !selectedUrl.Task.IsCompletedSuccessfully && input.Delay > 0)
                    await Task.Delay(input.Delay, ct);
                object? value;
                if (isCodeMode)
                {
                    string codeText = dialog?.CodeText ?? "";
                    if (codeText.Length == 0) return false;
                    value = codeText;
                }
                else if (input.Mode is "login" or "openurl")
                {
                    value = true;
                }
                else
                {
                    JsonElement? scripted = null;
                    if (!selectedUrl.Task.IsCompletedSuccessfully && input.Script.Length > 0)
                        scripted = await ExecuteScriptAsync(core, input.Script, ct);
                    bool matchedUrl = selectedUrl.Task.IsCompletedSuccessfully;
                    if (input.SourceRegex.Length > 0 || input.OverrideRegex.Length > 0)
                    {
                        if (matchedUrl) value = selectedUrl.Task.Result;
                        else if (selectedUrl.Task.IsFaulted) value = await selectedUrl.Task;
                        else if (!explicitSubmit) value = await selectedUrl.Task.WaitAsync(ct);
                        else if (scripted is { } fallbackScalar) value = fallbackScalar;
                        else value = JsonSerializer.Deserialize<string>(await core.ExecuteScriptAsync("document.documentElement.outerHTML").AsTask(ct)) ?? "";
                    }
                    else if (scripted is { } scalar) value = scalar;
                    else value = JsonSerializer.Deserialize<string>(await core.ExecuteScriptAsync("document.documentElement.outerHTML").AsTask(ct)) ?? "";
                    // Legado's browser helper builds StrResponse from this response value.
                    // QYSG scalar modes keep their existing result and positional arguments.
                    if (input.Mode is "request" or "browser" && !matchedUrl)
                        value = new { url = core.Source, statusCode, data = value };
                }
                string finalUrl = selectedUrl.Task.IsCompletedSuccessfully && input.OverrideRegex.Length > 0
                    ? selectedUrl.Task.Result
                    : core.Source;
                var baselineNone = baseline.Where(c => c.SameSite == "None").Select(c => c.Identity).ToHashSet();
                var final = (await core.CookieManager.GetCookiesAsync(null).AsTask(ct))
                    .Select(c => BrowserCookie.From(c, baselineNone)).ToArray();
                ct.ThrowIfCancellationRequested();
                output = NovelWebRequest.Result(value, finalUrl, CookieChanges(baseline, final));
                return true;
            },
            token: token);

        bool automatic = input.Automatic;
        CoreWebView2Controller? controller = null;
        if (automatic) await AutomaticSlots.WaitAsync(retired.Token);
        var web = dialog.WebView;
        initialization = Initialize();
        try
        {
            bool accepted;
            if (automatic)
            {
                await initialization;
                await navigation.Task.WaitAsync(token);
                await WaitForStableDocumentAsync(core, () => statusCode, token);
                accepted = await dialog.CompleteAutomaticallyAsync(token);
            }
            else accepted = await dialog.PresentAsync(owner, token);
            if (!accepted) throw new OperationCanceledException(token);
            token.ThrowIfCancellationRequested();
            return output;
        }
        finally
        {
            retired.Cancel();
            lock (navigationGate) { if (navigation.Task.IsFaulted) _ = navigation.Task.Exception; }
            if (selectedUrl.Task.IsFaulted) _ = selectedUrl.Task.Exception;
            try
            {
                try { await initialization; }
                catch (OperationCanceledException) { }
                catch (Exception error)
                {
                    DebugLog.Warn(DebugCategories.Novel, "web.ui", "init.shutdown_error", new { mode = input.Mode }, error: error);
                }
                await Task.WhenAll(requests.ToArray());
            }
            finally
            {
                try
                {
                    bool waitForBrowser;
                    try { waitForBrowser = browserCreated || environment is not null && environment.GetProcessInfos().Count > 0; }
                    finally { if (automatic) controller?.Close(); else web.Close(); }
                    // The SDK event acknowledges the whole process group and release
                    // of the user data folder, not merely the main browser PID.
                    if (waitForBrowser) await browserExited.Task;
                }
                finally
                {
                    if (environment is not null) environment.BrowserProcessExited -= BrowserExited;
                }
                try
                {
                    if (Directory.Exists(profile)) Directory.Delete(profile, recursive: true);
                }
                catch (Exception error) when (error is IOException or UnauthorizedAccessException)
                {
                    DebugLog.Warn(DebugCategories.Novel, "web.ui", "profile.delete_failed", new { profile }, error: error);
                }
                if (automatic) AutomaticSlots.Release();
            }
        }
        void BrowserExited(object? sender, CoreWebView2BrowserProcessExitedEventArgs e) => browserExited.TrySetResult();
        async Task Initialize()
        {
            environment = await CoreWebView2Environment.CreateWithOptionsAsync("", profile, new CoreWebView2EnvironmentOptions());
            environment.BrowserProcessExited += BrowserExited;
            if (automatic)
            {
                var window = DesktopWindow.GetWindow(owner) ?? throw new InvalidOperationException("WEB_WINDOW_REQUIRED");
                controller = await environment.CreateCoreWebView2ControllerAsync(
                    CoreWebView2ControllerWindowReference.CreateFromWindowHandle((ulong)window.Handle));
                controller.IsVisible = false;
                controller.Bounds = new Windows.Foundation.Rect(0, 0, 1, 1);
                core = controller.CoreWebView2;
            }
            else
            {
                await web.EnsureCoreWebView2Async(environment);
                core = web.CoreWebView2;
            }
            browserCreated = true;
            retired.Token.ThrowIfCancellationRequested();
            if (DebugLog.IsEnabled) core.IsMuted = true;
            core.Settings.AreDevToolsEnabled = false; core.Settings.AreDefaultContextMenusEnabled = false;
            core.Settings.IsStatusBarEnabled = false;
            core.Settings.AreHostObjectsAllowed = false;
            core.Settings.AreBrowserAcceleratorKeysEnabled = false;
            core.Settings.IsGeneralAutofillEnabled = false;
            core.Settings.IsPasswordAutosaveEnabled = false;
            core.NewWindowRequested += (_, e) => { e.Handled = true; if (NovelWebRequest.Allowed(e.Uri)) core.Navigate(e.Uri); };
            core.NavigationStarting += (sender, e) =>
            {
                if (!NovelWebRequest.Allowed(e.Uri)) { e.Cancel = true; return; }
                lock (navigationGate)
                {
                    if (!navigationSucceeded && navigationFailed)
                    {
                        navigationFailed = false;
                        if (navigation.Task.IsFaulted) _ = navigation.Task.Exception;
                        navigation = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
                    }
                }
            };
            core.PermissionRequested += (_, e) => e.State = CoreWebView2PermissionState.Deny;
            core.DownloadStarting += (_, e) => e.Cancel = true;
            core.NavigationCompleted += (sender, e) =>
            {
                int navigationStatus = e.HttpStatusCode > 0 ? e.HttpStatusCode : statusCode;
                if (e.HttpStatusCode > 0) statusCode = e.HttpStatusCode;
                lock (navigationGate)
                {
                    if (e.IsSuccess)
                    {
                        navigationSucceeded = true;
                        navigationFailed = false;
                        if (navigation.Task.IsFaulted)
                        {
                            _ = navigation.Task.Exception;
                            navigation = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
                        }
                        navigation.TrySetResult();
                    }
                    else if (!navigationSucceeded)
                    {
                        bool challenge = navigationStatus is 202 or 403 or 503;
                        navigationFailed = !challenge;
                        if (input.Automatic)
                        {
                            if (challenge) navigation.TrySetResult();
                            else navigation.TrySetException(new InvalidDataException("WEB_NAVIGATION_FAILED"));
                        }
                    }
                }
            };
            bool supplied = false;
            core.AddWebResourceRequestedFilter("*", CoreWebView2WebResourceContext.All);
            core.WebResourceRequested += (_, e) =>
            {
                if (retired.IsCancellationRequested) return;
                var deferral = e.GetDeferral();
                Task operation = null!;
                operation = Handle();
                if (!operation.IsCompleted) requests.Add(operation);
                async Task Handle()
                {
                    try
                    {
                        if (!NovelWebRequest.Allowed(e.Request.Uri))
                        {
                            e.Response = core.Environment.CreateWebResourceResponse(new MemoryStream().AsRandomAccessStream(), 403, "Forbidden", "Content-Length: 0");
                            return;
                        }
                        if (!supplied && input.Html.Length > 0 && NovelWebRequest.SameUri(e.Request.Uri, input.Url))
                        {
                            supplied = true;
                            e.Response = core.Environment.CreateWebResourceResponse(new MemoryStream(Encoding.UTF8.GetBytes(input.Html)).AsRandomAccessStream(), 200, "OK", "Content-Type: text/html; charset=utf-8");
                            return;
                        }
                        if (input.OverrideRegex.Length > 0 && e.ResourceContext == CoreWebView2WebResourceContext.Document && await Match(input.OverrideRegex, e.Request.Uri))
                        {
                            selectedUrl.TrySetResult(e.Request.Uri);
                            e.Response = core.Environment.CreateWebResourceResponse(new MemoryStream().AsRandomAccessStream(), 200, "OK", "Content-Type: text/html");
                            if (!input.Automatic) dialog!.RequestAutoSubmit();
                            return;
                        }
                        if (input.SourceRegex.Length > 0 && await Match(input.SourceRegex, e.Request.Uri)) selectedUrl.TrySetResult(e.Request.Uri);
                    }
                    catch (OperationCanceledException) { }
                    catch (Exception error)
                    {
                        DebugLog.Warn(DebugCategories.Novel, "web.ui", "filter.error", new { mode = input.Mode, uri = e.Request.Uri }, error: error);
                        selectedUrl.TrySetException(new InvalidDataException("WEB_FILTER_FAILED", error));
                    }
                    finally
                    {
                        deferral.Complete();
                        if (operation is not null) requests.Remove(operation);
                    }
                }
            };
            foreach (var seed in input.Cookies)
            {
                // Only domain cookies have a leading dot. Never reconstruct the scope
                // from a Cookie header or the current navigation URL.
                var cookie = core.CookieManager.CreateCookie(seed.Name, seed.Value,
                    (seed.HostOnly ? "" : ".") + seed.Domain, seed.Path);
                cookie.IsSecure = seed.Secure; cookie.IsHttpOnly = seed.HttpOnly;
                if (seed.SameSite is { } sameSite && Enum.TryParse<CoreWebView2CookieSameSiteKind>(sameSite, ignoreCase: true, out var parsedSameSite))
                    cookie.SameSite = parsedSameSite;
                if (seed.Expires is { } expiry) cookie.Expires = expiry / 1000d;
                core.CookieManager.AddOrUpdateCookie(cookie);
            }
            baseline = (await core.CookieManager.GetCookiesAsync(null)).Select(c => BrowserCookie.From(c, knownNoneSameSite)).ToArray();
            retired.Token.ThrowIfCancellationRequested();
            string headers = string.Join("\r\n", input.Headers.Select(h => h.Key + ": " + h.Value));
            var content = input.Body.Length == 0 ? null : new MemoryStream(Encoding.UTF8.GetBytes(input.Body)).AsRandomAccessStream();
            core.NavigateWithWebResourceRequest(core.Environment.CreateWebResourceRequest(input.Url, input.Method, content, headers));
        }
        async Task<bool> Match(string pattern, string url)
        {
            bool matches = await rules.MatchUrlAsync(pattern, url, retired.Token);
            retired.Token.ThrowIfCancellationRequested();
            return matches;
        }
    }
    private static async Task WaitForStableDocumentAsync(CoreWebView2 core, Func<int> status, CancellationToken token)
    {
        string? lastUrl = null;
        DateTime stableSince = DateTime.UtcNow;
        DateTime deadline = DateTime.UtcNow.AddSeconds(8);
        while (true)
        {
            token.ThrowIfCancellationRequested();
            string url = core.Source;
            if (!string.Equals(url, lastUrl, StringComparison.Ordinal))
            {
                lastUrl = url;
                stableSince = DateTime.UtcNow;
            }
            string html = JsonSerializer.Deserialize<string>(await core.ExecuteScriptAsync("document.documentElement?.outerHTML ?? ''").AsTask(token)) ?? "";
            bool challenge = status() is 202 or 403 or 503 || html.Contains("http-equiv=\"refresh\"", StringComparison.OrdinalIgnoreCase) ||
                html.Contains("http-equiv='refresh'", StringComparison.OrdinalIgnoreCase) ||
                html.Contains("challenge-platform", StringComparison.OrdinalIgnoreCase);
            if (!challenge && DateTime.UtcNow - stableSince >= TimeSpan.FromMilliseconds(600)) return;
            if (DateTime.UtcNow >= deadline) return;
            await Task.Delay(150, token);
        }
    }
    private static async Task<JsonElement> ExecuteScriptAsync(CoreWebView2 core, string script, CancellationToken token)
    {
        string id = Guid.NewGuid().ToString("N");
        var completion = new TaskCompletionSource<JsonElement>(TaskCreationOptions.RunContinuationsAsynchronously);
        core.WebMessageReceived += Message;
        try
        {
            // WebView2's JSON result does not await a JavaScript Promise. A request-scoped
            // message completes only after the supplied dynamic script has resolved.
            await core.ExecuteScriptAsync($$"""
                (async () => {
                  try {
                    const value = await (0, eval)({{JsonSerializer.Serialize(script)}});
                    window.chrome.webview.postMessage({id:{{JsonSerializer.Serialize(id)}},ok:true,value:value === undefined ? null : value});
                  } catch (_) {
                    window.chrome.webview.postMessage({id:{{JsonSerializer.Serialize(id)}},ok:false});
                  }
                })();
                """).AsTask(token);
            return await completion.Task.WaitAsync(token);
        }
        finally { core.WebMessageReceived -= Message; }
        void Message(object? sender, CoreWebView2WebMessageReceivedEventArgs args)
        {
            JsonDocument message;
            try { message = JsonDocument.Parse(args.WebMessageAsJson); }
            catch (JsonException) { return; }
            using var owned = message;
            var value = message.RootElement;
            if (value.ValueKind != JsonValueKind.Object) return;
            if (NovelJson.Text(value, "id") != id || !NovelWebRequest.SameOrigin(args.Source, core.Source)) return;
            if (value.TryGetProperty("ok", out var ok) && ok.ValueKind == JsonValueKind.True && value.TryGetProperty("value", out var result))
                completion.TrySetResult(result.Clone());
            else completion.TrySetException(new InvalidDataException("WEB_SCRIPT_FAILED"));
        }
    }
    private sealed record BrowserCookie(string Name, string Value, string Domain, string Path, bool Secure,
        bool HttpOnly, string? SameSite, DateTime? Expires)
    {
        internal (string, string, string) Identity => (Name, Domain, Path);
        internal static BrowserCookie From(CoreWebView2Cookie cookie, IReadOnlySet<(string, string, string)> knownNone)
        {
            var identity = (cookie.Name, cookie.Domain, cookie.Path);
            string? sameSite = cookie.SameSite switch
            {
                CoreWebView2CookieSameSiteKind.Lax => "Lax",
                CoreWebView2CookieSameSiteKind.Strict => "Strict",
                CoreWebView2CookieSameSiteKind.None => knownNone.Contains(identity) ? "None" : null,
                _ => null
            };
            return new(cookie.Name, cookie.Value, cookie.Domain, cookie.Path, cookie.IsSecure, cookie.IsHttpOnly, sameSite,
                cookie.IsSession ? null : DateTimeOffset.FromUnixTimeMilliseconds((long)Math.Round(cookie.Expires * 1000d)).UtcDateTime);
        }
        internal NovelWebCookieChange Change(bool deleted = false)
        {
            if (NovelWebRequest.HasControl(Name) || NovelWebRequest.HasControl(Value) || NovelWebRequest.HasControl(Domain) || NovelWebRequest.HasControl(Path)) throw new InvalidDataException("WEB_COOKIE_INVALID");
            bool domainCookie = Domain.StartsWith('.') && !Name.StartsWith("__Host-", StringComparison.Ordinal);
            string host = Domain.TrimStart('.');
            string url = new UriBuilder(Secure ? "https" : "http", host) { Path = Path }.Uri.AbsoluteUri;
            string value = Name + "=" + (deleted ? "" : Value) + "; Path=" + Path +
                (domainCookie ? "; Domain=" + host : "") + (Secure ? "; Secure" : "") +
                (HttpOnly ? "; HttpOnly" : "") + (SameSite is not null ? "; SameSite=" + SameSite : "") +
                (deleted ? "; Max-Age=0" : Expires is { } expiry ? "; Expires=" + expiry.ToString("R", CultureInfo.InvariantCulture) : "");
            return new(url, value);
        }
    }
    private static NovelWebCookieChange[] CookieChanges(BrowserCookie[] baseline, BrowserCookie[] final)
    {
        var prior = baseline.ToDictionary(cookie => cookie.Identity);
        var current = final.ToDictionary(cookie => cookie.Identity);
        return baseline.Where(cookie => !current.ContainsKey(cookie.Identity)).Select(cookie => cookie.Change(deleted: true))
            .Concat(final.Where(cookie => !prior.TryGetValue(cookie.Identity, out var original) || cookie != original).Select(cookie => cookie.Change())).ToArray();
    }
}
