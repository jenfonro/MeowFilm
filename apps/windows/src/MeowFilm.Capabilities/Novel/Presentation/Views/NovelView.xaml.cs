using System.Diagnostics;
using MeowFilm.Core.Debug;
using MeowFilm.Desktop;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Automation;
using Windows.UI.ViewManagement;

namespace MeowFilm.Capabilities;

public sealed partial class NovelView : UserControl, IDesktopHeaderSource, IDisposable
{
    private readonly NovelCapability module;
    private readonly NovelSidebarView sidebar;
    private readonly NovelReadingSurface surface;
    private readonly NovelReaderIntroView intro;
    private readonly NovelOperationLifetime saves = new();
    private readonly DispatcherTimer saveTimer = new() { Interval = TimeSpan.FromMilliseconds(220) };
    private readonly Stopwatch clock = new();
    private double lastFrame, autoElapsed, lastAutoSave;
    private CatalogBrowseView? browseView;
    private bool automatic, automaticPaused, disposed, hostVisible, suppressSliderSeek;
    private FrameworkElement? activeIntroModal;
    internal string DebugActiveReaderPanel => automatic ? (automaticPaused ? "auto_pause" : "auto_read") : DesktopModalHost.Find(this)?.ActiveContent switch
    { NovelCatalogDialogView => "catalog", NovelSwitchSourceDialogView => "switch_source", NovelReaderSettingsSheet sheet => sheet.ActiveSubPanelName, NovelClickAreaEditorView => "click_zones", FrameworkElement element when ReferenceEquals(element, activeIntroModal) => "intro_modal", _ => "none" };
    internal bool DebugAutoReading => automatic;
    private Task automaticOperation = Task.CompletedTask;
    private string renderedRoute = "", renderedDataKey = "";
    private NovelBookSession? renderedSession;
    private DesktopWindow? attachedWindow;
    private readonly long visibleToken, hostVisibleToken;
    private readonly Dictionary<string, double> scrollPositions = [];

    public NovelView(NovelCapability module)
    {
        this.module = module; sidebar = new(module);
        surface = new NovelReadingSurface(module.Sources) { ReportError = module.Notify };
        intro = new(module);
        InitializeComponent(); ReaderSurfaceHost.Content = surface; IntroHost.Content = intro;
        surface.PositionChanged += (_, _) => { UpdatePosition(); ScheduleSave(); };
        surface.LayoutCompleted += (_, _) => UpdatePosition();
        surface.ControlsRequested += (_, _) => ToggleReaderControls();
        intro.ControlsRequested = ToggleReaderControls;
        surface.UserInteracted += (_, _) => PauseReading();
        surface.CrossChapterAsync = index => ChangeChapterAsync(index, automatic, fromPage: true);
        surface.RunInteraction = module.RunUi;
        saveTimer.Tick += (_, _) => { saveTimer.Stop(); module.RunUi(_ => SavePositionAsync()); };
        visibleToken = RegisterPropertyChangedCallback(DesktopPresentation.IsVisibleProperty, (_, _) => { if (!DesktopPresentation.GetIsVisible(this)) PauseReading(); });
        hostVisibleToken = RegisterPropertyChangedCallback(DesktopPresentation.IsHostVisibleProperty, (_, _) => SyncHostVisible());
        Loaded += (_, _) => { AttachWindow(); SyncHostVisible(); clock.Restart(); lastFrame = 0; CompositionTarget.Rendering += Rendering; };
        Unloaded += (_, _) => { if (IsLoaded) return; CompositionTarget.Rendering -= Rendering; clock.Stop(); hostVisible = false; PauseReading(); module.CancelPresentation(); module.Session?.Cancel(); DetachWindow(); };
    }
    private void SyncHostVisible()
    {
        bool next = !disposed && IsLoaded && DesktopPresentation.GetIsHostVisible(this);
        if (next == hostVisible) return; hostVisible = next;
        if (next) { Present(); module.Discovery.ResumeDiscoveryIfVisible(); module.RefreshReaderSettings(); }
    }
    internal FrameworkElement SidebarView => sidebar;

    public DesktopHeaderContribution Header => new(
        module.Route switch
        {
            NovelCapability.HomeRoute => "小说",
            NovelCapability.DataRoute => "栏目详情",
            _ => ""
        },
        SearchVisible: module.Route != NovelCapability.ReaderRoute)
    {
        SearchTargetId = "novel",
        SearchContextId = module.Route
    };

    public event EventHandler? HeaderChanged;
    internal void PostNotice(string text) => NoticeOutlet.Post(this, text);

    private string CurrentDataScrollKey =>
        module.Discovery.ExploreSource is { } src && module.Discovery.DataSections.Contains(module.Discovery.ActiveNovelData)
            ? $"{NovelCapability.DataRoute}:{src.InstallationId}:{module.Discovery.ActiveNovelData.Key}"
            : NovelCapability.DataRoute;

    internal void ResetBrowseScroll()
    {
        foreach (var key in scrollPositions.Keys.Where(k =>
            k == NovelCapability.HomeRoute || k == NovelCapability.DataRoute || k.StartsWith(NovelCapability.DataRoute + ":", StringComparison.Ordinal)).ToArray())
        {
            scrollPositions.Remove(key);
        }
        browseView?.ResetHomeScroll();
        browseView?.ResetDataScroll();
    }

    internal void ClearDataScrollMemory()
    {
        scrollPositions.Remove(CurrentDataScrollKey);
        browseView?.ResetDataScroll();
    }

    private void SaveCurrentScrollPosition()
    {
        if (browseView is null) return;
        if (renderedRoute == NovelCapability.HomeRoute) scrollPositions[NovelCapability.HomeRoute] = browseView.HomeScrollHost.VerticalOffset;
        else if (renderedRoute == NovelCapability.DataRoute) scrollPositions[renderedDataKey] = browseView.DataScrollHost.VerticalOffset;
    }
    internal void Present()
    {
        if (disposed) return; sidebar.Present();
        bool reading = module.Route == NovelCapability.ReaderRoute && module.Session is not null;
        bool changed = renderedRoute != module.Route || !ReferenceEquals(renderedSession, module.Session);
        if (changed) SaveCurrentScrollPosition();
        BrowseHost.Visibility = reading ? Visibility.Collapsed : Visibility.Visible;
        ReaderSurface.Visibility = reading ? Visibility.Visible : Visibility.Collapsed;
        if (reading && module.Session is { } session)
        {
            var value = module.Library.ReadingAppearance;
            bool highContrast = DesktopTheme.GetIsHighContrast(this);
            var textColor = highContrast ? SystemAppearance.GetElementColor(UIElementType.WindowText) : NovelTextStyle.Color(value.Foreground);
            var paperColor = highContrast ? SystemAppearance.GetElementColor(UIElementType.Window) : NovelTextStyle.Color(value.Background);
            var foreground = new SolidColorBrush(textColor);
            Stage.Background = new SolidColorBrush(paperColor);
            Paper.Background = new SolidColorBrush(paperColor); Paper.MaxWidth = value.ContentWidth;
            var controlTheme = highContrast ? ElementTheme.Default : NovelTextStyle.IsDark(value) ? ElementTheme.Dark : ElementTheme.Light;
            Paper.RequestedTheme = controlTheme;
            ReaderControls.RequestedTheme = controlTheme; AutoReadBar.RequestedTheme = controlTheme; IntroActions.RequestedTheme = controlTheme;
            ReaderControlRegion.MaxWidth = Topbar.MaxWidth = BottomBar.MaxWidth = AutoReadBar.MaxWidth = IntroActions.MaxWidth = value.ContentWidth;
            var panelColor = highContrast ? SystemAppearance.GetElementColor(UIElementType.Window) : NovelTextStyle.PanelColor(value);
            var toolForeground = new SolidColorBrush(highContrast ? textColor : NovelTextStyle.PanelForeground(value));
            var panelBrush = new SolidColorBrush(panelColor);
            foreach (var button in new Control[] { BackButton, SourcePill, ShelfAction, PurchaseButton, RefreshButton, NightButton, IntroButton,
                         PreviousChapterButton, NextChapterButton, CatalogToolButton, AutoToolButton, SettingsToolButton,
                         AutoPauseButton, SlowerButton, FasterButton, ExitAutoButton, ProgressSlider })
                button.Foreground = toolForeground;
            BookTitle.Foreground = ChapterTitle.Foreground = PageStatusText.Foreground = SpeedText.Foreground = IntroShelfButton.Foreground = toolForeground;
            Topbar.Background = BottomBar.Background = AutoReadBar.Background = IntroActions.Background = panelBrush;

            HeaderLeft.Foreground = HeaderCenter.Foreground = HeaderRight.Foreground =
                FooterLeft.Foreground = FooterCenter.Foreground = FooterRight.Foreground = foreground;
            Foreground = foreground; BrightnessMask.Opacity = highContrast ? 0 : 1 - value.Brightness;
            HeaderLine.BorderThickness = new(0,0,0,value.HeaderShowDivider ? 1 : 0); FooterLine.BorderThickness = new(0,value.FooterShowDivider ? 1 : 0,0,0);
            BookTitle.Text = session.Book.Name; ChapterTitle.Text = session.IntroStage ? "" : session.ContentTitle;
            SourcePill.Content = module.Sources.Sources.FirstOrDefault(s => s.InstallationId == session.Book.InstallationId)?.Name ?? "换源";
            if (ShelfAction.Content is TextBlock shelfIcon) shelfIcon.Text = session.Entry.OnShelf ? "\uE735" : "\uE734";
            AutomationProperties.SetName(ShelfAction, session.Entry.OnShelf ? "移出书架" : "加入书架");
            if (NightButton.Content is TextBlock nightIcon) nightIcon.Text = value.Theme >= 6 ? "\uE706" : "\uE708";
            AutomationProperties.SetName(NightButton, value.Theme >= 6 ? "切换到日间主题" : "切换到夜间主题");
            IntroHost.Visibility = session.IntroStage ? Visibility.Visible : Visibility.Collapsed;
            IntroActions.Visibility = session.IntroStage ? Visibility.Visible : Visibility.Collapsed;
            IntroShelfButton.Content = session.Entry.OnShelf ? "已在书架" : "加入书架";
            IntroShelfButton.IsEnabled = !session.Loading;
            IntroReadButton.IsEnabled = !session.Loading && session.Chapters.Count > 0;
            BottomBar.Visibility = session.IntroStage ? Visibility.Collapsed : Visibility.Visible;
            ReaderSurfaceHost.Visibility = session.IntroStage ? Visibility.Collapsed : Visibility.Visible;
            if (session.IntroStage) intro.Present(session);
            else { surface.Present(session, value); surface.ResumeImages(); }
            PurchaseButton.Visibility = session.Chapter is { IsVip: true, IsPay: false } && module.Sources.Sources.Any(s => s.InstallationId == session.Book.InstallationId && s.Enabled && s.Actions.Contains("payAction")) ? Visibility.Visible : Visibility.Collapsed;
            if (changed) ReaderControls.Visibility = Visibility.Collapsed;
            UpdatePosition();
        }
        else
        {
            PauseReading();
            browseView ??= new CatalogBrowseView(module.Discovery); BrowseHost.Content = browseView;
            string key = module.Route == NovelCapability.DataRoute ? CurrentDataScrollKey : module.Route;
            if (changed || key != renderedDataKey)
            {
                var scroll = module.Route == NovelCapability.DataRoute ? browseView.DataScrollHost : browseView.HomeScrollHost;
                if (scrollPositions.TryGetValue(key, out double offset)) scroll.ChangeView(null, offset, null, true);
            }
        }
        renderedRoute = module.Route; renderedDataKey = CurrentDataScrollKey; renderedSession = module.Session;
        if (changed) HeaderChanged?.Invoke(this, EventArgs.Empty);
    }
    private void UpdatePosition()
    {
        if (module.Session is not { } session) return;
        string status = session.IntroStage ? "导读" : surface.PageStatus;
        if (ReaderControls.Visibility == Visibility.Visible)
        {
            PageStatusText.Text = status; suppressSliderSeek = true;
            try { ProgressSlider.Value = session.IntroStage ? 0 : surface.CaptureAnchor().Ratio * 100; }
            finally { suppressSliderSeek = false; }
        }
        string Tip(string slot) => slot switch { "book" => session.Book.Name, "chapter" => session.IntroStage ? "" : session.ContentTitle, "time" => DateTime.Now.ToString("HH:mm"), "progress" => session.IntroStage ? "" : surface.CaptureAnchor().Ratio.ToString("P0"), "page" => status, _ => "" };
        var a = module.Library.ReadingAppearance;
        HeaderLeft.Text = Tip(a.TipHeaderLeft); HeaderCenter.Text = Tip(a.TipHeaderCenter); HeaderRight.Text = Tip(a.TipHeaderRight);
        FooterLeft.Text = Tip(a.TipFooterLeft); FooterCenter.Text = Tip(a.TipFooterCenter); FooterRight.Text = Tip(a.TipFooterRight);
    }
    private void ScheduleSave()
    {
        if (module.Session?.IntroStage != false) return;
        if (automatic)
        {
            if (clock.Elapsed.TotalMilliseconds - lastAutoSave < 2500) return;
            lastAutoSave = clock.Elapsed.TotalMilliseconds; module.RunUi(_ => SavePositionAsync());
        }
        else { saveTimer.Stop(); saveTimer.Start(); }
    }
    private void Back_Click(object sender, RoutedEventArgs e) { PauseReading(); module.RunUi(async _ => { await SavePositionAsync(); module.RequestBack(); }); }
    private void Catalog_Click(object sender, RoutedEventArgs e) => module.RunUi(ct => CatalogAsync(ct));
    private void SwitchSource_Click(object sender, RoutedEventArgs e) => module.RunUi(ct => SwitchSourceAsync(ct));
    private void ToggleShelf_Click(object sender, RoutedEventArgs e) => module.RunUi(ct => module.Session!.ShelfAsync(ct));
    private void Appearance_Click(object sender, RoutedEventArgs e) => module.RunUi(ct => AppearanceAsync(token: ct));
    private void PreviousChapter_Click(object sender, RoutedEventArgs e)
    { if (module.Session?.IntroStage == true) return; module.RunUi(ct => ChangeChapterAsync((module.Session?.Chapter?.Index ?? 0) - 1, token: ct)); }
    private void NextChapter_Click(object sender, RoutedEventArgs e) => module.RunUi(ct => ChangeChapterAsync(module.Session is { IntroStage: true } ? 0 : (module.Session?.Chapter?.Index ?? -1) + 1, token: ct));
    private void ToggleReaderControls()
    {
        PauseReading();
        ReaderControls.Visibility = ReaderControls.Visibility == Visibility.Visible ? Visibility.Collapsed : Visibility.Visible;
    }
    private void ReaderWheel(object sender, Microsoft.UI.Xaml.Input.PointerRoutedEventArgs e)
    {
        int delta = e.GetCurrentPoint(ReadingContentLayer).Properties.MouseWheelDelta;
        if (delta == 0) return;
        e.Handled = true;
        if (module.Session?.IntroStage == true)
        {
            if (delta < 0) intro.StartReading();
            return;
        }
        surface.HandleWheel(delta);
    }
    private void IntroStart_Click(object sender, RoutedEventArgs e) => intro.StartReading();
    private void Purchase_Click(object sender, RoutedEventArgs e) => module.RunUi(PurchaseAsync);
    private async Task PurchaseAsync(CancellationToken token)
    {
        PauseReading();
        if (module.Session is not { Chapter: { IsVip: true, IsPay: false } chapter } session) return;
        var source = module.Sources.Require(session.Book);
        if (!source.Actions.Contains("payAction")) return;
        string bookIdentity = session.Book.SourceIdentity;
        var request = new DesktopDialogRequest
        {
            Title = "购买本章",
            Message = $"确认通过“{source.Name}”购买《{session.Book.Name}》的“{chapter.Name}”？",
            PrimaryButtonText = "确认购买",
            CloseButtonText = "取消",
            DefaultButton = DesktopDialogDefaultButton.Primary
        };
        if (await DesktopModalHost.ShowDialogAsync(this, request, token) == DesktopDialogResult.Primary &&
            ReferenceEquals(module.Session, session) && session.Book.SourceIdentity == bookIdentity &&
            chapter.ContentEquals(session.Chapter) && module.Sources.IsCurrent(source))
            await session.PurchaseAsync(token);
    }
    private void Progress_Changed(object sender, Microsoft.UI.Xaml.Controls.Primitives.RangeBaseValueChangedEventArgs e)
    { if (!suppressSliderSeek && module.Session?.IntroStage == false) surface.Seek(e.NewValue / 100); }
    private void Refresh_Click(object sender, RoutedEventArgs e) => module.RunUi(async ct =>
    { await SaveAndPauseAsync(); if (module.Session is { } session) { if (session.IntroStage) await session.LoadMetadataAsync(ct); else await session.ReadAsync(session.Chapter!.Index, session.Entry.Anchor, ct); } });
    private void Night_Click(object sender, RoutedEventArgs e) => module.RunUi(async ct =>
    {
        await SaveAndPauseAsync(); var value = module.Library.Appearance; int index = value.Theme >= 6 ? 0 : 6; var theme = NovelAppearance.Themes[index];
        await module.Library.UpdateAppearanceAsync(current => current with { Theme = index, Background = theme.Background, Foreground = theme.Foreground }, ct);
    });
    private void Intro_Click(object sender, RoutedEventArgs e) => module.RunUi(ct => IntroModalAsync(ct));
    private async Task IntroModalAsync(CancellationToken token, Action? onOpened = null)
    { await SaveAndPauseAsync(); if (module.Session is not { } session) return; var content = new Grid { MinWidth = 440, MaxWidth = 660, MaxHeight = 660, Padding = new(20), Background = Paper.Background }; content.RequestedTheme = NovelTextStyle.IsDark(module.Library.ReadingAppearance) ? ElementTheme.Dark : ElementTheme.Light; content.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto }); content.RowDefinitions.Add(new RowDefinition()); var close = new Button { Content = "\uE711", Style = (Style)Application.Current.Resources["MeowFilm.ModalCloseButton"], HorizontalAlignment = HorizontalAlignment.Right }; close.Click += (_, _) => DesktopModalHost.CloseFor(this, content); content.Children.Add(close); var detail = new NovelReaderIntroView(module) { DismissRequested = () => DesktopModalHost.CloseFor(this, content) }; detail.Present(session); Grid.SetRow(detail, 1); content.Children.Add(detail); activeIntroModal = content; try { await DesktopModalHost.ShowSurfaceAsync(this, content, onOpened: onOpened, cancellationToken: token); } finally { if (ReferenceEquals(activeIntroModal, content)) activeIntroModal = null; } }
    private async Task ChangeChapterAsync(int index, bool keepAutomatic = false, CancellationToken token = default, bool fromPage = false)
    {
        if (!keepAutomatic) PauseReading(); if (token == default) token = module.PresentationToken;
        if (module.Session is not { } session || index < -1 || index >= session.Chapters.Count) return;
        await SavePositionAsync();
        if (index == -1) { session.ShowIntro(); return; }
        if (fromPage && session.Chapter is { } current && index == current.Index - 1)
            await session.ReadChapterEndAsync(index, token);
        else
            await session.ReadAsync(index, token: token);
        surface.Present(session, module.Library.ReadingAppearance);
    }
    private void ToggleAutomatic_Click(object sender, RoutedEventArgs e)
    {
        if (module.Session?.IntroStage != false) return;
        automatic = !automatic; automaticPaused = false; autoElapsed = 0;
        AutoReadBar.Visibility = automatic ? Visibility.Visible : Visibility.Collapsed;
        ReaderControls.Visibility = automatic ? Visibility.Collapsed : Visibility.Visible;
        SpeedText.Text = module.Library.Appearance.AutoSpeed.ToString("0"); AutoPauseButton.Content = "暂停";
        if (!automatic) PauseReading();
    }
    private void AutoPause_Click(object sender, RoutedEventArgs e)
    { automaticPaused = !automaticPaused; surface.MaterializeScrollPosition(); module.RunUi(_ => SavePositionAsync()); AutoPauseButton.Content = automaticPaused ? "继续" : "暂停"; }
    private void ExitAuto_Click(object sender, RoutedEventArgs e) { PauseReading(); ReaderControls.Visibility = Visibility.Visible; }
    private void Slower_Click(object sender, RoutedEventArgs e) => ChangeSpeed(-1);
    private void Faster_Click(object sender, RoutedEventArgs e) => ChangeSpeed(1);
    private void ChangeSpeed(int delta) { module.RunUi(ct => module.Library.UpdateAppearanceAsync(current => current with { AutoSpeed = Math.Clamp(current.AutoSpeed + delta, 1, 10) }, ct)); }
    private void Rendering(object? sender, object e)
    {
        double now = clock.Elapsed.TotalSeconds, dt = Math.Clamp(now - lastFrame, 0, .1); lastFrame = now;
        if (!automatic || automaticPaused || !automaticOperation.IsCompleted) return;
        automaticOperation = AdvanceAutomaticAsync(dt);
    }
    private async Task AdvanceAutomaticAsync(double dt)
    {
        if (!DesktopVisual.IsVisible(this) || attachedWindow?.IsActive != true || module.Route != NovelCapability.ReaderRoute) { PauseReading(); return; }
        if (module.Session?.Loading == true) return;
        try
        {
            var settings = module.Library.ReadingAppearance;
            if (settings.Mode == "scroll") { if (!surface.AdvanceScroll((12 + (settings.AutoSpeed - 1) * 123 / 9) * dt) && !await surface.TurnAsync(1)) PauseReading(); }
            else { autoElapsed += dt; if (autoElapsed >= 25 - settings.AutoSpeed * 2) { autoElapsed = 0; if (!await surface.TurnAsync(1)) PauseReading(); } }
        }
        catch (OperationCanceledException) { PauseReading(); }
        catch (Exception) { PauseReading(); module.Notify("自动阅读已暂停"); }
    }
    internal void PauseReading()
    {
        bool wasAutomatic = automatic; automatic = false; automaticPaused = false; autoElapsed = 0;
        surface.MaterializeScrollPosition();
        if (wasAutomatic) { AutoReadBar.Visibility = Visibility.Collapsed; module.RunUi(_ => SavePositionAsync()); }
    }
    private Task SavePositionAsync()
    {
        saveTimer.Stop();
        if (renderedSession is not { HasContent: true, IntroStage: false } session || renderedRoute != NovelCapability.ReaderRoute) return Task.CompletedTask;
        var anchor = surface.MaterializeScrollPosition();
        return saves.Run(async token => { await session.SaveProgressAsync(anchor, token); return true; });
    }
    internal async Task SaveAndPauseAsync() { PauseReading(); await SavePositionAsync(); }
    internal async Task<int?> SelectChapterAsync(IReadOnlyList<NovelChapter> chapters, CancellationToken token)
    { await SaveAndPauseAsync(); var labels = await module.FormatChaptersForDisplayAsync(chapters, token); return await NovelCatalogDialogView.ShowAsync(this, labels, module.Session?.Chapter?.Index ?? 0, token); }
    private async Task CatalogAsync(CancellationToken token, Action? onOpened = null) { await SaveAndPauseAsync(); if (module.Session is not { } session) return; if (session.Chapters.Count == 0) await session.LoadMetadataAsync(token); int? index = await NovelCatalogDialogView.ShowAsync(this, await module.FormatChaptersForDisplayAsync(session.Chapters, token), session.Chapter?.Index ?? 0, token, async ct => { await session.LoadMetadataAsync(ct); return await module.FormatChaptersForDisplayAsync(session.Chapters, ct); }, onOpened); if (index is not null) await ChangeChapterAsync(index.Value, token: token); }
    private async Task SwitchSourceAsync(CancellationToken token, Action? onOpened = null) { await SaveAndPauseAsync(); if (module.Session is { } session) await NovelSwitchSourceDialogView.ShowAsync(this, module, session, token, onOpened); }
    private async Task AppearanceAsync(string? subPanel = null, Action? onOpened = null, CancellationToken token = default) { await SaveAndPauseAsync(); var actualToken = token == default ? module.PresentationToken : token; var sheet = new NovelReaderSettingsSheet(module, actualToken); if (subPanel is not null) sheet.SelectSubPanel(subPanel); await DesktopModalHost.ShowSurfaceAsync(this, sheet, onOpened: onOpened, cancellationToken: actualToken); surface.MaterializeScrollPosition(); }
    private async Task ClickZonesAsync(Action? onOpened = null, CancellationToken token = default) { await SaveAndPauseAsync(); var actualToken = token == default ? module.PresentationToken : token; await DesktopModalHost.ShowSurfaceAsync(this, new NovelClickAreaEditorView(module), dismissOnOutside: true, onOpened: onOpened, cancellationToken: actualToken); }
    internal void CloseActiveReaderModal() { var current = DesktopModalHost.Find(this)?.ActiveContent; if (current is NovelCatalogDialogView or NovelSwitchSourceDialogView or NovelReaderSettingsSheet or NovelClickAreaEditorView || ReferenceEquals(current, activeIntroModal)) DesktopModalHost.CloseFor(this, current); }
    internal async Task<object> DebugSetReaderPanelAsync(string panel, CancellationToken token)
    {
        CloseActiveReaderModal();
        switch (panel)
        {
            case "none":
                if (automatic) ExitAuto_Click(this, new RoutedEventArgs());
                break;
            case "auto_read":
                ToggleAutomatic_Click(this, new RoutedEventArgs());
                break;
            case "auto_pause":
                AutoPause_Click(this, new RoutedEventArgs());
                break;
            case "catalog":
            case "switch_source":
            case "intro_modal":
            case "settings":
            case "settings:font":
            case "settings:spacing":
            case "settings:tips":
            case "settings:click":
            case "click_zones":
            {
                var opened = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
                Action callback = () => opened.TrySetResult();
                module.RunUi(async ct =>
                {
                    try
                    {
                        switch (panel)
                        {
                            case "catalog": await CatalogAsync(ct, callback); break;
                            case "switch_source": await SwitchSourceAsync(ct, callback); break;
                            case "intro_modal": await IntroModalAsync(ct, callback); break;
                            case "click_zones": await ClickZonesAsync(callback, ct); break;
                            default: await AppearanceAsync(panel.Contains(':') ? panel[(panel.IndexOf(':') + 1)..] : null, callback, ct); break;
                        }
                        opened.TrySetResult();
                    }
                    catch (Exception error)
                    {
                        if (!opened.Task.IsCompleted) { opened.TrySetException(error); return; }
                        throw;
                    }
                });
                await opened.Task.WaitAsync(token);
                break;
            }
            default:
                throw DebugApiException.InvalidArgument("Unknown novel reader panel.");
        }
        return new { panel, activePanel = DebugActiveReaderPanel, autoReading = automatic };
    }
    internal async Task<object> DebugSeekReaderRatioAsync(double ratio)
    {
        if (module.Route != NovelCapability.ReaderRoute || module.Session is not { IntroStage: false }) throw DebugApiException.InvalidState("Novel reader is not showing chapter content.");
        surface.Seek(Math.Clamp(ratio, 0, 1)); await SavePositionAsync(); var anchor = surface.CaptureAnchor();
        return new { ratio = anchor.Ratio, blockIndex = anchor.BlockIndex, utf16Offset = anchor.Utf16Offset, sublineRatio = anchor.SublineRatio, inTitleZone = anchor.InTitleZone, pageStatus = surface.PageStatus };
    }

    private void AttachWindow()
    {
        DetachWindow();
        attachedWindow = DesktopWindow.GetWindow(this);
        if (attachedWindow is not null)
        {
            attachedWindow.Deactivated += WindowDeactivated;
            attachedWindow.WindowStateChanged += WindowDeactivated;
            attachedWindow.Closed += WindowClosed;
        }
    }

    private void WindowDeactivated(object? sender, EventArgs e) { PauseReading(); module.RunUi(_ => SavePositionAsync()); }
    private void WindowClosed(object sender, WindowEventArgs e) { PauseReading(); DetachWindow(); }

    private void DetachWindow()
    {
        if (attachedWindow is null) return;
        attachedWindow.Deactivated -= WindowDeactivated;
        attachedWindow.WindowStateChanged -= WindowDeactivated;
        attachedWindow.Closed -= WindowClosed;
        attachedWindow = null;
    }

    internal async Task DrainSavesAsync() { await automaticOperation; await saves.PauseAsync(); }
    internal Task DrainImagesAsync() => surface.DrainImagesAsync();
    internal string DebugReaderPageStatus => surface.PageStatus;
    internal Task<bool> DebugTurnReaderPageAsync(int delta) => surface.TurnAsync(delta);

    public void Dispose()
    {
        if (disposed) return;
        disposed = true;
        PauseReading();
        DetachWindow();
        CompositionTarget.Rendering -= Rendering; saveTimer.Stop(); surface.Dispose();
        UnregisterPropertyChangedCallback(DesktopPresentation.IsVisibleProperty, visibleToken);
        UnregisterPropertyChangedCallback(DesktopPresentation.IsHostVisibleProperty, hostVisibleToken);
    }
}
