using System.Diagnostics;
using MeowFilm.Core.Debug;
using MeowFilm.Desktop;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;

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
    private FrameworkElement? activeReaderModal;
    private string activeReaderPanelName = "none";
    internal string DebugActiveReaderPanel => automatic ? (automaticPaused ? "auto_paused" : "auto_read") : activeReaderPanelName;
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
        surface.LayoutCompleted += (_, _) => { UpdatePosition(); if (!surface.LastLayoutWasResize) ScheduleSave(); };
        surface.ControlsRequested += (_, _) => { PauseReading(); ReaderControls.Visibility = ReaderControls.Visibility == Visibility.Visible ? Visibility.Collapsed : Visibility.Visible; };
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
            var foreground = new SolidColorBrush(NovelTextStyle.Color(value.Foreground));
            Stage.Background = new SolidColorBrush(NovelTextStyle.BodyColor(value));
            Paper.Background = new SolidColorBrush(NovelTextStyle.Color(value.Background)); Paper.MaxWidth = value.ContentWidth;
            var controlTheme = NovelTextStyle.IsDark(value) ? ElementTheme.Dark : ElementTheme.Light;
            Paper.RequestedTheme = controlTheme;
            ReaderControls.RequestedTheme = controlTheme; AutoReadBar.RequestedTheme = controlTheme;
            var panelBrush = new SolidColorBrush(NovelTextStyle.PanelColor(value));
            Topbar.Background = BottomBar.Background = AutoReadBar.Background = panelBrush;
            foreach (var button in RightBar.Children.OfType<Button>()) button.Background = panelBrush;
            HeaderLeft.Foreground = HeaderCenter.Foreground = HeaderRight.Foreground =
                FooterLeft.Foreground = FooterCenter.Foreground = FooterRight.Foreground = foreground;
            Foreground = foreground; BrightnessMask.Opacity = 1 - value.Brightness;
            HeaderLine.BorderThickness = new(0,0,0,value.HeaderShowDivider ? 1 : 0); FooterLine.BorderThickness = new(0,value.FooterShowDivider ? 1 : 0,0,0);
            BookTitle.Text = session.Book.Name; ChapterTitle.Text = session.IntroStage ? "" : session.ContentTitle;
            SourcePill.Content = module.Sources.Sources.FirstOrDefault(s => s.InstallationId == session.Book.InstallationId)?.Name ?? "换源";
            ShelfAction.Content = session.Entry.OnShelf ? "移出" : "书架"; NightButton.Content = value.Theme >= 6 ? "日间" : "夜间";
            IntroHost.Visibility = session.IntroStage ? Visibility.Visible : Visibility.Collapsed;
            ReaderSurfaceHost.Visibility = session.IntroStage ? Visibility.Collapsed : Visibility.Visible;
            if (session.IntroStage) intro.Present(session);
            else { surface.Present(session, value); surface.ResumeImages(); }
            PurchaseButton.Visibility = session.Chapter is { IsVip: true, IsPay: false } && module.Sources.Sources.Any(s => s.InstallationId == session.Book.InstallationId && s.Enabled && s.Actions.Contains("payAction")) ? Visibility.Visible : Visibility.Collapsed;
            if (changed) ReaderControls.Visibility = Visibility.Visible;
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
    private void Catalog_Click(object sender, RoutedEventArgs e) => module.RunUi(CatalogAsync);
    private void SwitchSource_Click(object sender, RoutedEventArgs e) => module.RunUi(SwitchSourceAsync);
    private void ToggleShelf_Click(object sender, RoutedEventArgs e) => module.RunUi(ct => module.Session!.ShelfAsync(ct));
    private void Appearance_Click(object sender, RoutedEventArgs e) => module.RunUi(AppearanceAsync);
    private void PreviousChapter_Click(object sender, RoutedEventArgs e)
    { if (module.Session?.IntroStage == true) return; module.RunUi(ct => ChangeChapterAsync((module.Session?.Chapter?.Index ?? 0) - 1, token: ct)); }
    private void NextChapter_Click(object sender, RoutedEventArgs e) => module.RunUi(ct => ChangeChapterAsync(module.Session is { IntroStage: true } ? 0 : (module.Session?.Chapter?.Index ?? -1) + 1, token: ct));
    private void Purchase_Click(object sender, RoutedEventArgs e) => module.RunUi(PurchaseAsync);
    private void Progress_Changed(object sender, Microsoft.UI.Xaml.Controls.Primitives.RangeBaseValueChangedEventArgs e)
    { if (!suppressSliderSeek && module.Session?.IntroStage == false) surface.Seek(e.NewValue / 100); }
    private void Refresh_Click(object sender, RoutedEventArgs e) => module.RunUi(async ct =>
    { await SaveAndPauseAsync(); if (module.Session is { } session) { if (session.IntroStage) await session.LoadMetadataAsync(ct); else await session.ReadAsync(session.Chapter!.Index, session.Entry.Anchor, ct); } });
    private void Night_Click(object sender, RoutedEventArgs e) => module.RunUi(async ct =>
    {
        await SaveAndPauseAsync(); var value = module.Library.Appearance; int index = value.Theme >= 6 ? 0 : 6; var theme = NovelAppearance.Themes[index];
        await module.Library.SaveAppearanceAsync(value with { Theme = index, Background = theme.Background, Foreground = theme.Foreground }, ct);
    });
    private void Intro_Click(object sender, RoutedEventArgs e) => module.RunUi(async ct =>
    {
        await SaveAndPauseAsync(); if (module.Session is not { } session) return;
        var content = new Grid { MinWidth = 440, MaxWidth = 660, MaxHeight = 660, Padding = new(20), Background = Paper.Background };
        content.RequestedTheme = NovelTextStyle.IsDark(module.Library.ReadingAppearance) ? ElementTheme.Dark : ElementTheme.Light;
        content.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto }); content.RowDefinitions.Add(new RowDefinition());
        var close = new Button { Content = "\uE711", Style = (Style)Application.Current.Resources["MeowFilm.ModalCloseButton"], HorizontalAlignment = HorizontalAlignment.Right };
        close.Click += (_, _) => DesktopModalHost.CloseFor(this, content); content.Children.Add(close);
        var detail = new NovelReaderIntroView(module) { DismissRequested = () => DesktopModalHost.CloseFor(this, content) }; detail.Present(session); Grid.SetRow(detail, 1); content.Children.Add(detail);
        activeReaderModal = content; activeReaderPanelName = "intro_modal";
        try { await DesktopModalHost.ShowSurfaceAsync(this, content, cancellationToken: ct); }
        finally { if (ReferenceEquals(activeReaderModal, content)) { activeReaderModal = null; activeReaderPanelName = "none"; } }
    });
    private async Task ChangeChapterAsync(int index, bool keepAutomatic = false, CancellationToken token = default, bool fromPage = false)
    {
        if (!keepAutomatic) PauseReading(); if (token == default) token = module.PresentationToken;
        if (module.Session is not { } session || index < -1 || index >= session.Chapters.Count) return;
        await SavePositionAsync();
        if (index == -1) { session.ShowIntro(); return; }
        bool backwards = fromPage && index < (session.Chapter?.Index ?? 0);
        await session.ReadAsync(index, token: token);
        surface.Present(session, module.Library.ReadingAppearance);
        if (backwards) surface.Seek(1);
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
    private void ChangeSpeed(int delta) { double speed = Math.Clamp(module.Library.Appearance.AutoSpeed + delta, 1, 10); module.RunUi(ct => module.Library.SaveAppearanceAsync(module.Library.Appearance with { AutoSpeed = speed }, ct)); SpeedText.Text = speed.ToString("0"); }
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
        var anchor = surface.MaterializeScrollPosition(); session.MaterializeProgress(anchor);
        return saves.Run(async token => { await session.SaveProgressAsync(anchor, token); return true; });
    }
    internal async Task SaveAndPauseAsync() { PauseReading(); await SavePositionAsync(); }
    internal async Task<int?> SelectChapterAsync(IReadOnlyList<NovelChapter> chapters, CancellationToken token)
    { await SaveAndPauseAsync(); var labels = await module.FormatChaptersForDisplayAsync(chapters, token); return await NovelCatalogDialogView.ShowAsync(this, labels, module.Session?.Chapter?.Index ?? 0, token); }
    private async Task CatalogAsync(CancellationToken token)
    {
        activeReaderPanelName = "catalog";
        if (module.Session is not { } session) return;
        if (session.Chapters.Count == 0) await session.LoadMetadataAsync(token);
        int? index = await NovelCatalogDialogView.ShowAsync(this, await module.FormatChaptersForDisplayAsync(session.Chapters, token), session.Chapter?.Index ?? 0, token,
            async ct => { await session.LoadMetadataAsync(ct); return await module.FormatChaptersForDisplayAsync(session.Chapters, ct); });
        if (index is not null) await ChangeChapterAsync(index.Value, token: token);
    }
    private async Task SwitchSourceAsync(CancellationToken token)
    { activeReaderPanelName = "switch_source"; await SaveAndPauseAsync(); try { if (module.Session is { } session) await NovelSwitchSourceDialogView.ShowAsync(this, module, session, token); } finally { if (activeReaderPanelName == "switch_source") activeReaderPanelName = "none"; } }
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

    private async Task AppearanceAsync(CancellationToken token)
    {
        await SaveAndPauseAsync();
        var sheet = new NovelReaderSettingsSheet(module, token); activeReaderModal = sheet; activeReaderPanelName = "settings";
        try { await DesktopModalHost.ShowSurfaceAsync(this, sheet, cancellationToken: token); }
        finally { if (ReferenceEquals(activeReaderModal, sheet)) { activeReaderModal = null; activeReaderPanelName = "none"; } }
        surface.MaterializeScrollPosition();
    }

    private async Task ShowTrackedModalAsync(FrameworkElement content, string panel)
    {
        try { await DesktopModalHost.ShowSurfaceAsync(this, content, dismissOnOutside: true, cancellationToken: module.PresentationToken); }
        catch (OperationCanceledException) { }
        catch (Exception ex) { MeowFilm.Core.Debug.DebugLog.Warn(MeowFilm.Core.Debug.DebugCategories.Novel, "ui.modal", "Reader modal failed", error: ex); }
        finally { if (ReferenceEquals(activeReaderModal, content)) { activeReaderModal = null; activeReaderPanelName = "none"; } }
    }
    internal object DebugSetReaderPanel(string panel)
    {
        void CloseOld() { DesktopModalHost.CloseFor(this, activeReaderModal); activeReaderModal = null; activeReaderPanelName = "none"; }
        switch (panel)
        {
            case "none": CloseOld(); if (automatic) ExitAuto_Click(this, new RoutedEventArgs()); break;
            case "catalog": CloseOld(); activeReaderPanelName = panel; module.RunUi(CatalogAsync); break;
            case "switch_source": CloseOld(); activeReaderPanelName = panel; module.RunUi(SwitchSourceAsync); break;
            case "intro_modal": CloseOld(); activeReaderPanelName = panel; Intro_Click(this, new RoutedEventArgs()); break;
            case "settings": case "settings:font": case "settings:spacing": case "settings:tips": case "settings:click":
                CloseOld(); var sheet = new NovelReaderSettingsSheet(module, module.PresentationToken); if (panel.Contains(':')) sheet.SelectSubPanel(panel[(panel.IndexOf(':') + 1)..]); activeReaderModal = sheet; activeReaderPanelName = panel; _ = ShowTrackedModalAsync(sheet, panel); break;
            case "click_zones":
                CloseOld(); var editor = new NovelClickAreaEditorView(module); activeReaderModal = editor; activeReaderPanelName = panel; _ = ShowTrackedModalAsync(editor, panel); break;
            case "auto_read": ToggleAutomatic_Click(this, new RoutedEventArgs()); break;
            case "auto_pause": AutoPause_Click(this, new RoutedEventArgs()); break;
            default: throw DebugApiException.InvalidArgument("Unknown novel reader panel.");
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
