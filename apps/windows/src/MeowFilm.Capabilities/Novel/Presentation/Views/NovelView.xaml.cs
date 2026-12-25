using System.Diagnostics;
using MeowFilm.Core.Debug;
using MeowFilm.Desktop;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Windows.Foundation;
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
    private readonly DispatcherTimer autoResumeTimer = new() { Interval = TimeSpan.FromMilliseconds(800) };
    private readonly Stopwatch clock = new();
    private double lastFrame, autoElapsed, lastAutoSave;
    private CatalogBrowseView? browseView;
    private bool automatic, automaticTempPaused, disposed, hostVisible, suppressSliderSeek, suppressAutoSpeedChange;
    private bool lastControlsVisible, lastReaderVisible;
    private Point? stagePressed;
    private FrameworkElement? activeIntroModal;
    private Task automaticOperation = Task.CompletedTask;
    private string renderedRoute = "", renderedDataKey = "";
    private NovelBookSession? renderedSession;
    private DesktopWindow? attachedWindow;
    private NovelReaderWindow? readerWindow;
    private bool dockingReaderWindow;
    private readonly long visibleToken, hostVisibleToken;
    private readonly Dictionary<string, double> scrollPositions = [];

    internal IReadOnlyList<FrameworkElement> CaptionInteractiveRegions =>
        ReaderSurface.Visibility == Visibility.Visible && ReaderControls.Visibility == Visibility.Visible
            ? [BackButton, TopRightActions]
            : [];

    internal string DebugActiveReaderPanel =>
        automatic
            ? (automaticTempPaused ? "auto_pause" : AutoReadPanel.Visibility == Visibility.Visible ? "auto_panel" : "auto_read")
            : DesktopModalHost.Find(this)?.ActiveContent switch
            {
                NovelCatalogDialogView => "catalog",
                NovelSwitchSourceDialogView => "switch_source",
                NovelReaderSettingsSheet sheet => sheet.ActiveSubPanelName,
                NovelClickAreaEditorView => "click_zones",
                FrameworkElement element when ReferenceEquals(element, activeIntroModal) => "intro_modal",
                _ => ReaderControls.Visibility == Visibility.Visible ? "controls" : "none"
            };

    internal bool DebugAutoReading => automatic;

    public NovelView(NovelCapability module)
    {
        this.module = module;
        sidebar = new(module);
        surface = new NovelReadingSurface(module.Sources) { ReportError = module.Notify };
        intro = new(module);
        suppressAutoSpeedChange = true;
        InitializeComponent();
        suppressAutoSpeedChange = false;
        ReaderSurfaceHost.Content = surface;
        IntroHost.Content = intro;
        surface.PositionChanged += (_, _) => { UpdatePosition(); ScheduleSave(); };
        surface.LayoutCompleted += (_, _) => UpdatePosition();
        surface.ControlsRequested += (_, _) => ToggleReaderControls();
        surface.InterceptCanvasTap = InterceptAutoReadPanelTap;
        surface.MapToViewport = pt => (surface.TransformToVisual(Stage).TransformPoint(pt), new Windows.Foundation.Size(Stage.ActualWidth, Stage.ActualHeight));
        surface.TransientMotionInteracted += (_, _) => TemporarilyPauseAutomatic();
        surface.DragStarted += (_, _) => SetControlsVisible(false);
        surface.AttachStageInput();
        intro.ControlsRequested = ToggleReaderControls;
        surface.CrossChapterAsync = index => ChangeChapterAsync(index, automatic, fromPage: true);
        surface.RunInteraction = module.RunUi;
        saveTimer.Tick += (_, _) => { saveTimer.Stop(); module.RunUi(_ => SavePositionAsync()); };
        autoResumeTimer.Tick += (_, _) => { autoResumeTimer.Stop(); automaticTempPaused = false; };
        visibleToken = RegisterPropertyChangedCallback(DesktopPresentation.IsVisibleProperty, (_, _) =>
        {
            if (!DesktopPresentation.GetIsVisible(this)) PauseReading();
        });
        hostVisibleToken = RegisterPropertyChangedCallback(DesktopPresentation.IsHostVisibleProperty, (_, _) => SyncHostVisible());
        Loaded += (_, _) => { AttachWindow(); SyncHostVisible(); clock.Restart(); lastFrame = 0; };
        Unloaded += (_, _) =>
        {
            if (IsLoaded) return;
            CompositionTarget.Rendering -= Rendering;
            clock.Stop();
            hostVisible = false;
            PauseReading();
            module.CancelPresentation();
            module.Session?.Cancel();
            DetachWindow();
        };
    }

    private bool InterceptAutoReadPanelTap()
    {
        if (automatic && AutoReadPanel.Visibility == Visibility.Visible)
        {
            AutoReadPanel.Visibility = Visibility.Collapsed;
            AutoReadFloatPill.Visibility = Visibility.Visible;
            return true;
        }
        return false;
    }

    private void TemporarilyPauseAutomatic()
    {
        if (!automatic) return;
        automaticTempPaused = true;
        autoResumeTimer.Stop();
        autoResumeTimer.Start();
    }

    private void SetControlsVisible(bool visible)
    {
        var next = visible ? Visibility.Visible : Visibility.Collapsed;
        bool changed = ReaderControls.Visibility != next;
        ReaderControls.Visibility = next;
        if (changed) NotifyCaptionRegionsChanged();
    }

    private void NotifyCaptionRegionsChanged()
    {
        bool controlsVis = ReaderControls.Visibility == Visibility.Visible;
        bool readerVis = ReaderSurface.Visibility == Visibility.Visible;
        if (controlsVis == lastControlsVisible && readerVis == lastReaderVisible) return;
        lastControlsVisible = controlsVis;
        lastReaderVisible = readerVis;
        module.RaisePropertyChanged(nameof(IDesktopImmersiveSource.ImmersiveCaptionRegions));
    }

    private void SyncHostVisible()
    {
        bool next = !disposed && IsLoaded && DesktopPresentation.GetIsHostVisible(this);
        if (next == hostVisible) return;
        hostVisible = next;
        if (next)
        {
            Present();
            module.Discovery.ResumeDiscoveryIfVisible();
            module.RefreshReaderSettings();
        }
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

    private void UpdatePaperGeometry(NovelAppearance value)
    {
        double stageWidth = Stage.ActualWidth > 0 ? Stage.ActualWidth : 1280;
        double paperWidth = stageWidth > 460
            ? Math.Clamp(value.ContentWidth, 320, Math.Max(320, stageWidth - 140))
            : Math.Max(320, stageWidth);
        Paper.Width = paperWidth;
        double controlWidth = Math.Min(Math.Clamp(paperWidth, 500, 680), Math.Max(320, stageWidth - 24));
        Topbar.Width = controlWidth;
        BottomBar.Width = controlWidth;

        double sideGutter = Math.Max(0, (stageWidth - paperWidth) / 2);
        double sideOffset = Math.Max(12, sideGutter - 36 - 16);
        LeftSideToolHost.Margin = new Thickness(sideOffset, 0, 0, 132);
        RightSideTools.Margin = new Thickness(0, 0, sideOffset, 132);
        AutoReadPanel.Width = Math.Min(560, Math.Max(280, stageWidth - 24));
    }

    private void Stage_SizeChanged(object sender, SizeChangedEventArgs e)
    {
        if (ReaderSurface.Visibility == Visibility.Visible)
            UpdatePaperGeometry(module.Library.ReadingAppearance);
    }

    internal void Present()
    {
        if (disposed) return;
        sidebar.Present();
        bool reading = module.Route == NovelCapability.ReaderRoute && module.Session is not null;
        bool changed = renderedRoute != module.Route || !ReferenceEquals(renderedSession, module.Session);
        if (changed) SaveCurrentScrollPosition();
        BrowseHost.Visibility = reading ? Visibility.Collapsed : Visibility.Visible;
        ReaderSurface.Visibility = reading ? Visibility.Visible : Visibility.Collapsed;
        if (reading && module.Session is { } session)
        {
            var value = module.Library.ReadingAppearance;
            bool highContrast = DesktopTheme.GetIsHighContrast(this);
            bool dark = !highContrast && NovelTextStyle.IsDark(value);

            var stageColor = highContrast ? SystemAppearance.GetElementColor(UIElementType.Window) : NovelTextStyle.StageColor(value);
            var paperColor = highContrast ? SystemAppearance.GetElementColor(UIElementType.Window) : NovelTextStyle.BodyColor(value);
            var textColor = highContrast ? SystemAppearance.GetElementColor(UIElementType.WindowText) : NovelTextStyle.TextColor(value);
            var paperBorder = highContrast ? textColor : NovelTextStyle.PaperBorderColor(value);
            var panelColor = highContrast ? SystemAppearance.GetElementColor(UIElementType.Window) : NovelTextStyle.PanelColor(value);
            var panelFgColor = highContrast ? textColor : NovelTextStyle.PanelForeground(value);
            var panelMutedColor = highContrast ? textColor : NovelTextStyle.PanelMutedForeground(value);
            var panelCellColor = highContrast ? SystemAppearance.GetElementColor(UIElementType.ButtonFace) : NovelTextStyle.PanelCellColor(value);
            var panelSelectedBg = highContrast ? textColor : NovelTextStyle.PanelSelectedCellColor(value);
            var panelSelectedFg = highContrast ? paperColor : NovelTextStyle.PanelSelectedForeground(value);
            var panelBorderColor = highContrast ? textColor : NovelTextStyle.PanelBorderColor(value);

            var panelBrush = new SolidColorBrush(panelColor);
            var panelFgBrush = new SolidColorBrush(panelFgColor);
            var panelMutedBrush = new SolidColorBrush(panelMutedColor);
            var panelCellBrush = new SolidColorBrush(panelCellColor);
            var panelBorderBrush = new SolidColorBrush(panelBorderColor);
            var textBrush = new SolidColorBrush(textColor);

            var controlTheme = highContrast ? ElementTheme.Default : dark ? ElementTheme.Dark : ElementTheme.Light;
            Paper.RequestedTheme = controlTheme;
            ReaderControls.RequestedTheme = controlTheme;
            AutoReadFloatPill.RequestedTheme = controlTheme;
            AutoReadPanel.RequestedTheme = controlTheme;

            Stage.Background = new SolidColorBrush(stageColor);
            Paper.Background = new SolidColorBrush(paperColor);
            Paper.BorderBrush = new SolidColorBrush(paperBorder);
            Foreground = textBrush;
            BrightnessMask.Opacity = highContrast ? 0 : Math.Clamp(1 - value.Brightness, 0, 0.7);
            UpdatePaperGeometry(value);

            // Top bar buttons
            BackButton.Background = panelBrush;
            BackButton.BorderBrush = panelBorderBrush;
            BackButton.Foreground = panelFgBrush;

            SourcePill.Background = panelBrush;
            SourcePill.BorderBrush = panelBorderBrush;
            SourcePill.Foreground = panelFgBrush;
            SourcePill.Content = "换源";

            MoreButton.Background = panelBrush;
            MoreButton.BorderBrush = panelBorderBrush;
            MoreButton.Foreground = panelFgBrush;

            bool onShelf = session.Entry.OnShelf;
            ShelfAction.Content = onShelf ? "移出书架" : "加入书架";
            AutomationProperties.SetName(ShelfAction, onShelf ? "移出书架" : "加入书架");
            if (onShelf)
            {
                ShelfAction.Background = new SolidColorBrush(NovelTextStyle.DangerSoftColor(value));
                ShelfAction.BorderBrush = new SolidColorBrush(Windows.UI.Color.FromArgb(dark ? (byte)0x55 : (byte)0x40, 255, 59, 48));
                ShelfAction.Foreground = new SolidColorBrush(NovelTextStyle.DangerColor);
            }
            else
            {
                ShelfAction.Background = panelBrush;
                ShelfAction.BorderBrush = panelBorderBrush;
                ShelfAction.Foreground = panelFgBrush;
            }

            // Side buttons
            foreach (var sideBtn in new[] { IntroButton, RefreshButton, NightButton })
            {
                sideBtn.Background = panelBrush;
                sideBtn.BorderBrush = panelBorderBrush;
                sideBtn.Foreground = panelFgBrush;
            }
            NightIcon.Kind = dark ? DesktopIconKind.Sun : DesktopIconKind.Moon;
            AutomationProperties.SetName(NightButton, dark ? "切换到日间主题" : "切换到夜间主题");

            // Bottom bar
            BottomBar.Background = panelBrush;
            BottomBar.BorderBrush = panelBorderBrush;
            foreach (var btn in new Control[] { PreviousChapterButton, NextChapterButton, CatalogToolButton, AutoToolButton, SettingsToolButton })
                btn.Foreground = panelFgBrush;

            var trackValueBrush = new SolidColorBrush(NovelTextStyle.PanelSelectedCellColor(value));
            if (!dark) trackValueBrush = panelFgBrush;
            var thumbBrush = new SolidColorBrush(dark ? Windows.UI.Color.FromArgb(255, 0xE6, 0xE2, 0xD8) : Windows.UI.Color.FromArgb(255, 0xFF, 0xFF, 0xFF));
            foreach (var slider in new[] { ProgressSlider, AutoSpeedSlider })
            {
                slider.Resources["SliderTrackFill"] = panelCellBrush;
                slider.Resources["SliderTrackFillPointerOver"] = panelCellBrush;
                slider.Resources["SliderTrackFillPressed"] = panelCellBrush;
                slider.Resources["SliderTrackValueFill"] = trackValueBrush;
                slider.Resources["SliderTrackValueFillPointerOver"] = trackValueBrush;
                slider.Resources["SliderTrackValueFillPressed"] = trackValueBrush;
                slider.Resources["SliderThumbBackground"] = thumbBrush;
                slider.Resources["SliderThumbBackgroundPointerOver"] = thumbBrush;
                slider.Resources["SliderThumbBackgroundPressed"] = thumbBrush;
            }

            // Auto-read overlays
            AutoReadFloatPill.Background = panelBrush;
            AutoReadFloatPill.BorderBrush = panelBorderBrush;
            AutoReadFloatText.Foreground = panelFgBrush;
            AutoReadFloatChevron.Foreground = panelMutedBrush;

            AutoReadPanel.Background = panelBrush;
            AutoReadPanel.BorderBrush = panelBorderBrush;
            AutoModeTrack.Background = panelCellBrush;
            bool isPaged = value.AutoReadMode == "paged";
            AutoModePagedButton.Background = isPaged ? new SolidColorBrush(panelSelectedBg) : DesktopVisual.TransparentBrush;
            AutoModePagedButton.Foreground = isPaged ? new SolidColorBrush(panelSelectedFg) : panelMutedBrush;
            AutoModeScrollButton.Background = !isPaged ? new SolidColorBrush(panelSelectedBg) : DesktopVisual.TransparentBrush;
            AutoModeScrollButton.Foreground = !isPaged ? new SolidColorBrush(panelSelectedFg) : panelMutedBrush;
            AutoSlowLabel.Foreground = panelMutedBrush;
            AutoFastLabel.Foreground = panelMutedBrush;
            ExitAutoButton.Background = panelCellBrush;
            ExitAutoButton.Foreground = panelFgBrush;

            suppressAutoSpeedChange = true;
            try { AutoSpeedSlider.Value = Math.Clamp(value.AutoSpeed, 1, 10); }
            finally { suppressAutoSpeedChange = false; }

            // Intro vs Reading content
            IntroHost.Visibility = session.IntroStage ? Visibility.Visible : Visibility.Collapsed;
            ReaderSurfaceHost.Visibility = session.IntroStage ? Visibility.Collapsed : Visibility.Visible;
            LeftSideToolHost.Visibility = session.IntroStage ? Visibility.Collapsed : Visibility.Visible;
            if (session.IntroStage) intro.Present(session);
            else { surface.Present(session, value); surface.ResumeImages(); }

            bool canPurchase = !session.IntroStage &&
                session.Chapter is { IsVip: true, IsPay: false } &&
                module.Sources.Sources.Any(s => s.InstallationId == session.Book.InstallationId && s.Enabled && s.Actions.Contains("payAction"));
            MoreButton.Visibility = canPurchase ? Visibility.Visible : Visibility.Collapsed;

            bool canPrev = !session.IntroStage && (session.Chapter?.Index ?? 0) > 0;
            bool canNext = session.IntroStage
                ? session.Chapters.Count > 0
                : (session.Chapter?.Index ?? -1) + 1 < session.Chapters.Count;
            PreviousChapterButton.IsEnabled = canPrev;
            PreviousChapterButton.Opacity = canPrev ? 1 : 0.45;
            NextChapterButton.IsEnabled = canNext;
            NextChapterButton.Opacity = canNext ? 1 : 0.45;

            if (changed) SetControlsVisible(false);
            else NotifyCaptionRegionsChanged();
            UpdatePosition();
        }
        else
        {
            PauseReading();
            NotifyCaptionRegionsChanged();
            browseView ??= new CatalogBrowseView(module.Discovery);
            BrowseHost.Content = browseView;
            string key = module.Route == NovelCapability.DataRoute ? CurrentDataScrollKey : module.Route;
            if (changed || key != renderedDataKey)
            {
                var scroll = module.Route == NovelCapability.DataRoute ? browseView.DataScrollHost : browseView.HomeScrollHost;
                if (scrollPositions.TryGetValue(key, out double offset)) scroll.ChangeView(null, offset, null, true);
            }
        }
        renderedRoute = module.Route;
        renderedDataKey = CurrentDataScrollKey;
        renderedSession = module.Session;
        if (changed) HeaderChanged?.Invoke(this, EventArgs.Empty);
    }

    private void UpdatePosition()
    {
        if (module.Session is not { } session) return;
        if (ReaderControls.Visibility == Visibility.Visible)
        {
            suppressSliderSeek = true;
            try { ProgressSlider.Value = session.IntroStage ? 0 : surface.CaptureAnchor().Ratio * 100; }
            finally { suppressSliderSeek = false; }
        }
    }

    private void ScheduleSave()
    {
        if (module.Session?.IntroStage != false) return;
        if (automatic)
        {
            if (clock.Elapsed.TotalMilliseconds - lastAutoSave < 2500) return;
            lastAutoSave = clock.Elapsed.TotalMilliseconds;
            module.RunUi(_ => SavePositionAsync());
        }
        else { saveTimer.Stop(); saveTimer.Start(); }
    }

    private void Back_Click(object sender, RoutedEventArgs e)
    {
        PauseReading();
        module.RunUi(async _ => { await SavePositionAsync(); module.RequestBack(); });
    }

    private void Catalog_Click(object sender, RoutedEventArgs e) => module.RunUi(ct => CatalogAsync(ct));
    private void SwitchSource_Click(object sender, RoutedEventArgs e) => module.RunUi(ct => SwitchSourceAsync(ct));
    private void ToggleShelf_Click(object sender, RoutedEventArgs e)
    {
        if (module.Session is { } session) module.RunUi(ct => session.ShelfAsync(ct));
    }
    private void Appearance_Click(object sender, RoutedEventArgs e) => module.RunUi(ct => AppearanceAsync(token: ct));
    private void Popout_Click(object sender, RoutedEventArgs e) => PopoutReader();

    internal bool IsReaderPoppedOut => readerWindow is not null;
    internal object? ReaderWindowBounds => readerWindow?.BoundsState;

    internal void PopoutReader()
    {
        if (readerWindow is not null || module.Route != NovelCapability.ReaderRoute) return;
        if (Content is not Grid root) return;
        root.Children.Remove(ReaderSurface);
        ReaderSurface.Visibility = Visibility.Visible;
        readerWindow = new NovelReaderWindow(ReaderSurface, DockReader);
        module.RegisterTrustedWindow?.Invoke(readerWindow);
        readerWindow.Closing += (_, _) => { if (!dockingReaderWindow) DockReader(); };
        readerWindow.Show();
        readerWindow.Activate();
    }

    internal void DockReader()
    {
        var window = readerWindow;
        if (window is null) return;
        readerWindow = null;
        if (Content is Grid root && !root.Children.Contains(ReaderSurface)) root.Children.Add(ReaderSurface);
        ReaderSurface.Visibility = module.Route == NovelCapability.ReaderRoute ? Visibility.Visible : Visibility.Collapsed;
        UpdatePaperGeometry(module.Library.ReadingAppearance);
        if (window.IsVisible)
        {
            dockingReaderWindow = true;
            try { window.Close(); }
            finally { dockingReaderWindow = false; }
        }
    }

    internal Task<byte[]> CaptureReaderWindowPngAsync(CancellationToken token) =>
        readerWindow?.CaptureReaderWindowPngAsync(token) ?? throw new InvalidOperationException("NOVEL_READER_WINDOW_CLOSED");

    private void PreviousChapter_Click(object sender, RoutedEventArgs e)
    {
        if (module.Session?.IntroStage == true) return;
        module.RunUi(ct => ChangeChapterAsync((module.Session?.Chapter?.Index ?? 0) - 1, token: ct));
    }

    private void NextChapter_Click(object sender, RoutedEventArgs e) =>
        module.RunUi(ct => ChangeChapterAsync(module.Session is { IntroStage: true } ? 0 : (module.Session?.Chapter?.Index ?? -1) + 1, token: ct));

    private void MoreButton_Click(object sender, RoutedEventArgs e)
    {
        if (module.Session is not { Chapter: { IsVip: true, IsPay: false } } session) return;
        if (!module.Sources.Sources.Any(s => s.InstallationId == session.Book.InstallationId && s.Enabled && s.Actions.Contains("payAction"))) return;
        var flyout = new MenuFlyout
        {
            Placement = Microsoft.UI.Xaml.Controls.Primitives.FlyoutPlacementMode.BottomEdgeAlignedRight,
            MenuFlyoutPresenterStyle = DesktopVisual.TryAppStyle("MeowFilm.ContextMenu")
        };
        var item = new MenuFlyoutItem
        {
            Text = "购买本章",
            FontWeight = Microsoft.UI.Text.FontWeights.Normal,
            Style = DesktopVisual.TryAppStyle("MeowFilm.MenuItem")
        };
        item.Click += (_, _) => module.RunUi(PurchaseAsync);
        flyout.Items.Add(item);
        flyout.ShowAt(MoreButton);
    }

    private void ToggleReaderControls()
    {
        if (automatic)
        {
            if (AutoReadPanel.Visibility == Visibility.Visible)
            {
                AutoReadPanel.Visibility = Visibility.Collapsed;
                AutoReadFloatPill.Visibility = Visibility.Visible;
                return;
            }
            PauseReading();
            SetControlsVisible(true);
            return;
        }
        SetControlsVisible(ReaderControls.Visibility != Visibility.Visible);
    }

    private void ReaderWheel(object sender, PointerRoutedEventArgs e)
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

    private void Stage_PointerPressed(object sender, PointerRoutedEventArgs e)
    {
        if (module.Session is null) return;
        if (e.OriginalSource is DependencyObject source && (DesktopVisual.Contains(ReaderControls, source) || DesktopVisual.Contains(AutoReadFloatPill, source) || DesktopVisual.Contains(AutoReadPanel, source)))
            return;
        var point = e.GetCurrentPoint(Stage);
        if (!point.Properties.IsLeftButtonPressed) return;
        surface.ForwardStagePointerPressed(e);
        if (!module.Session.IntroStage) return;
        stagePressed = point.Position;
    }

    private void Stage_PointerMoved(object sender, PointerRoutedEventArgs e) => surface.ForwardStagePointerMoved(e);

    private void Stage_PointerReleased(object sender, PointerRoutedEventArgs e)
    {
        if (module.Session is { IntroStage: false })
        {
            surface.ForwardStagePointerReleased(e);
            return;
        }
        if (stagePressed is not { } start) return;
        stagePressed = null;
        if (module.Session is not { } session) return;
        var end = e.GetCurrentPoint(Stage).Position;
        surface.ForwardStagePointerReleased(e);
        if (session.IntroStage && (end.Y - start.Y < -10 || Math.Abs(end.X - start.X) >= 10))
        {
            intro.StartReading();
            return;
        }
        if (Math.Abs(end.X - start.X) < 10 && Math.Abs(end.Y - start.Y) < 10)
        {
            if (InterceptAutoReadPanelTap()) return;
            if (session.IntroStage) ToggleReaderControls();
            else surface.HandleViewportClick(end, new Windows.Foundation.Size(Stage.ActualWidth, Stage.ActualHeight));
        }
    }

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
    {
        if (!suppressSliderSeek && module.Session?.IntroStage == false)
            surface.Seek(e.NewValue / 100);
    }

    private void Refresh_Click(object sender, RoutedEventArgs e) => module.RunUi(async ct =>
    {
        await SaveAndPauseAsync();
        if (module.Session is { } session)
        {
            if (session.IntroStage) await session.LoadMetadataAsync(ct);
            else await session.ReadAsync(session.Chapter!.Index, session.Entry.Anchor, ct);
        }
    });

    private void Night_Click(object sender, RoutedEventArgs e) => module.RunUi(async ct =>
    {
        await SaveAndPauseAsync();
        var value = module.Library.Appearance;
        int index = value.Theme == 6 ? 0 : 6;
        var theme = NovelAppearance.Themes[index];
        await module.Library.UpdateAppearanceAsync(current => current with
        {
            Theme = index,
            StageColor = "",
            Background = theme.Paper,
            PopupColor = "",
            Foreground = theme.Foreground
        }, ct);
    });

    private void Intro_Click(object sender, RoutedEventArgs e) => module.RunUi(ct => IntroModalAsync(ct));

    private async Task IntroModalAsync(CancellationToken token, Action? onOpened = null)
    {
        await SaveAndPauseAsync();
        if (module.Session is not { } session) return;
        var card = new NovelReaderIntroView(module, isModalCard: true);
        card.DismissRequested = () => DesktopModalHost.CloseFor(this, card);
        card.Present(session);
        activeIntroModal = card;
        try
        {
            await DesktopModalHost.ShowSurfaceAsync(
                this,
                card,
                dismissOnOutside: true,
                onOpened: onOpened,
                cancellationToken: token,
                showScrim: false,
                horizontalAlignment: HorizontalAlignment.Center,
                verticalAlignment: VerticalAlignment.Center);
        }
        finally
        {
            if (ReferenceEquals(activeIntroModal, card)) activeIntroModal = null;
        }
    }

    private async Task ChangeChapterAsync(int index, bool keepAutomatic = false, CancellationToken token = default, bool fromPage = false)
    {
        if (!keepAutomatic) PauseReading();
        if (token == default) token = module.PresentationToken;
        if (module.Session is not { } session || index < -1 || index >= session.Chapters.Count) return;
        await SavePositionAsync();
        if (index == -1) { session.ShowIntro(); return; }
        if (fromPage && session.Chapter is { } current && index == current.Index - 1)
            await session.ReadChapterEndAsync(index, token);
        else
            await session.ReadAsync(index, token: token);
        surface.Present(session, module.Library.ReadingAppearance);
    }

    private void EnsureAutoReadModeSynced(string autoReadMode)
    {
        module.RunUi(ct => module.Library.UpdateAppearanceAsync(current =>
        {
            string nextMode = autoReadMode == "scroll"
                ? "scroll"
                : current.Mode == "scroll" ? "slide" : current.Mode;
            return current with { AutoReadMode = autoReadMode, Mode = nextMode };
        }, ct));
    }

    private void ToggleAutomatic_Click(object sender, RoutedEventArgs e)
    {
        if (module.Session?.IntroStage != false) return;
        if (automatic)
        {
            PauseReading();
            SetControlsVisible(true);
            return;
        }
        automatic = true;
        AutoToolLabel.Text = "退出自动";
        CompositionTarget.Rendering -= Rendering;
        CompositionTarget.Rendering += Rendering;
        automaticTempPaused = false;
        autoElapsed = 0;
        autoResumeTimer.Stop();
        SetControlsVisible(false);
        AutoReadPanel.Visibility = Visibility.Collapsed;
        AutoReadFloatPill.Visibility = Visibility.Visible;
        EnsureAutoReadModeSynced(module.Library.Appearance.AutoReadMode);
    }

    private void AutoReadFloat_Click(object sender, RoutedEventArgs e)
    {
        if (!automatic) return;
        AutoReadFloatPill.Visibility = Visibility.Collapsed;
        AutoReadPanel.Visibility = Visibility.Visible;
    }

    private void AutoModePaged_Click(object sender, RoutedEventArgs e) => EnsureAutoReadModeSynced("paged");
    private void AutoModeScroll_Click(object sender, RoutedEventArgs e) => EnsureAutoReadModeSynced("scroll");

    private void AutoSpeedSlider_Changed(object sender, Microsoft.UI.Xaml.Controls.Primitives.RangeBaseValueChangedEventArgs e)
    {
        if (suppressAutoSpeedChange || !IsLoaded) return;
        double speed = Math.Clamp(Math.Round(e.NewValue), 1, 10);
        if (Math.Abs(speed - module.Library.Appearance.AutoSpeed) < 0.01) return;
        module.RunUi(ct => module.Library.UpdateAppearanceAsync(current => current with { AutoSpeed = speed }, ct));
    }

    private void ExitAuto_Click(object sender, RoutedEventArgs e)
    {
        PauseReading();
        SetControlsVisible(true);
    }

    private void Rendering(object? sender, object e)
    {
        double now = clock.Elapsed.TotalSeconds, dt = Math.Clamp(now - lastFrame, 0, .1);
        lastFrame = now;
        if (!automatic || automaticTempPaused || !automaticOperation.IsCompleted) return;
        automaticOperation = AdvanceAutomaticAsync(dt);
    }

    private async Task AdvanceAutomaticAsync(double dt)
    {
        if (!DesktopVisual.IsVisible(this) || !DesktopPresentation.GetIsVisible(this) || !DesktopPresentation.GetIsHostVisible(this) ||
            attachedWindow?.WindowState == DesktopWindowState.Minimized || module.Route != NovelCapability.ReaderRoute)
        {
            PauseReading();
            return;
        }
        if (module.Session?.Loading == true) return;
        try
        {
            var settings = module.Library.ReadingAppearance;
            if (settings.Mode == "scroll")
            {
                if (!surface.AdvanceScroll((12 + (settings.AutoSpeed - 1) * 123 / 9) * dt) && !await surface.TurnAsync(1))
                    PauseReading();
            }
            else
            {
                autoElapsed += dt;
                if (autoElapsed >= 25 - settings.AutoSpeed * 2)
                {
                    autoElapsed = 0;
                    if (!await surface.TurnAsync(1)) PauseReading();
                }
            }
        }
        catch (OperationCanceledException) { PauseReading(); }
        catch (Exception) { PauseReading(); module.Notify("自动阅读已暂停"); }
    }

    internal void PauseReading()
    {
        bool wasAutomatic = automatic;
        automatic = false;
        AutoToolLabel.Text = "自动阅读";
        CompositionTarget.Rendering -= Rendering;
        automaticTempPaused = false;
        autoElapsed = 0;
        autoResumeTimer.Stop();
        surface.MaterializeScrollPosition();
        AutoReadFloatPill.Visibility = Visibility.Collapsed;
        AutoReadPanel.Visibility = Visibility.Collapsed;
        if (wasAutomatic)
            module.RunUi(_ => SavePositionAsync());
    }

    private Task SavePositionAsync()
    {
        saveTimer.Stop();
        if (renderedSession is not { HasContent: true, IntroStage: false } session || renderedRoute != NovelCapability.ReaderRoute)
            return Task.CompletedTask;
        var anchor = surface.MaterializeScrollPosition();
        return saves.Run(async token => { await session.SaveProgressAsync(anchor, token); return true; });
    }

    internal async Task SaveAndPauseAsync() { PauseReading(); await SavePositionAsync(); }

    internal async Task<int?> SelectChapterAsync(IReadOnlyList<NovelChapter> chapters, CancellationToken token)
    {
        await SaveAndPauseAsync();
        var labels = await module.FormatChaptersForDisplayAsync(chapters, token);
        return await NovelCatalogDialogView.ShowAsync(this, module, labels, module.Session?.Chapter?.Index ?? 0, token);
    }

    private async Task CatalogAsync(CancellationToken token, Action? onOpened = null)
    {
        await SaveAndPauseAsync();
        if (module.Session is not { } session) return;
        if (session.Chapters.Count == 0) await session.LoadMetadataAsync(token);
        int? index = await NovelCatalogDialogView.ShowAsync(
            this,
            module,
            await module.FormatChaptersForDisplayAsync(session.Chapters, token),
            session.Chapter?.Index ?? 0,
            token,
            async ct =>
            {
                await session.LoadMetadataAsync(ct);
                return await module.FormatChaptersForDisplayAsync(session.Chapters, ct);
            },
            onOpened);
        if (index is not null) await ChangeChapterAsync(index.Value, token: token);
    }

    private async Task SwitchSourceAsync(CancellationToken token, Action? onOpened = null)
    {
        await SaveAndPauseAsync();
        if (module.Session is { } session)
            await NovelSwitchSourceDialogView.ShowAsync(this, module, session, token, onOpened);
    }

    private async Task AppearanceAsync(string? subPanel = null, Action? onOpened = null, CancellationToken token = default)
    {
        await SaveAndPauseAsync();
        var actualToken = token == default ? module.PresentationToken : token;
        var sheet = new NovelReaderSettingsSheet(
            module,
            actualToken,
            openClickAreaEditor: () => module.RunUi(ct => ClickZonesAsync(null, ct)));
        if (subPanel is not null) sheet.SelectSubPanel(subPanel);
        await DesktopModalHost.ShowSurfaceAsync(
            this,
            sheet,
            dismissOnOutside: true,
            onOpened: onOpened,
            cancellationToken: actualToken,
            showScrim: false,
            horizontalAlignment: HorizontalAlignment.Center,
            verticalAlignment: VerticalAlignment.Bottom);
        surface.MaterializeScrollPosition();
    }

    private async Task ClickZonesAsync(Action? onOpened = null, CancellationToken token = default)
    {
        await SaveAndPauseAsync();
        SetControlsVisible(false);
        var actualToken = token == default ? module.PresentationToken : token;
        await DesktopModalHost.ShowSurfaceAsync(
            this,
            new NovelClickAreaEditorView(module),
            dismissOnOutside: false,
            onOpened: onOpened,
            cancellationToken: actualToken,
            showScrim: false,
            horizontalAlignment: HorizontalAlignment.Stretch,
            verticalAlignment: VerticalAlignment.Stretch,
            constrainViewport: false);
    }

    internal void CloseActiveReaderModal()
    {
        var current = DesktopModalHost.Find(this)?.ActiveContent;
        if (current is NovelCatalogDialogView or NovelSwitchSourceDialogView or NovelReaderSettingsSheet or NovelClickAreaEditorView ||
            ReferenceEquals(current, activeIntroModal))
            DesktopModalHost.CloseFor(this, current);
    }

    internal async Task<object> DebugSetReaderPanelAsync(string panel, CancellationToken token)
    {
        CloseActiveReaderModal();
        switch (panel)
        {
            case "none":
                if (automatic) PauseReading();
                SetControlsVisible(false);
                break;
            case "controls":
                if (automatic) PauseReading();
                SetControlsVisible(true);
                break;
            case "auto_read":
                if (!automatic) ToggleAutomatic_Click(this, new RoutedEventArgs());
                automaticTempPaused = false;
                AutoReadPanel.Visibility = Visibility.Collapsed;
                AutoReadFloatPill.Visibility = Visibility.Visible;
                break;
            case "auto_panel":
                if (!automatic) ToggleAutomatic_Click(this, new RoutedEventArgs());
                automaticTempPaused = false;
                AutoReadFloatPill.Visibility = Visibility.Collapsed;
                AutoReadPanel.Visibility = Visibility.Visible;
                break;
            case "auto_pause":
                if (!automatic) ToggleAutomatic_Click(this, new RoutedEventArgs());
                TemporarilyPauseAutomatic();
                break;
            case "catalog":
            case "switch_source":
            case "intro_modal":
            case "settings":
            case "settings:font":
            case "settings:background":
            case "settings:spacing":
            case "settings:more":
            case "click_zones":
            {
                if (panel is "catalog" or "switch_source" || panel.StartsWith("settings", StringComparison.Ordinal))
                    SetControlsVisible(true);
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
        if (module.Route != NovelCapability.ReaderRoute || module.Session is not { IntroStage: false })
            throw DebugApiException.InvalidState("Novel reader is not showing chapter content.");
        surface.Seek(Math.Clamp(ratio, 0, 1));
        await SavePositionAsync();
        var anchor = surface.CaptureAnchor();
        return new
        {
            ratio = anchor.Ratio,
            blockIndex = anchor.BlockIndex,
            utf16Offset = anchor.Utf16Offset,
            sublineRatio = anchor.SublineRatio,
            inTitleZone = anchor.InTitleZone,
            pageStatus = surface.PageStatus
        };
    }

    private void AttachWindow()
    {
        DetachWindow();
        attachedWindow = DesktopWindow.GetWindow(this);
        if (attachedWindow is not null)
        {
            attachedWindow.Deactivated += WindowDeactivated;
            attachedWindow.WindowStateChanged += WindowStateChanged;
            attachedWindow.Closed += WindowClosed;
        }
    }

    private void WindowDeactivated(object? sender, EventArgs e) { PauseReading(); module.RunUi(_ => SavePositionAsync()); }
    private void WindowStateChanged(object? sender, EventArgs e)
    {
        if (attachedWindow?.WindowState == DesktopWindowState.Minimized)
        {
            PauseReading();
            module.RunUi(_ => SavePositionAsync());
        }
    }
    private void WindowClosed(object sender, WindowEventArgs e) { PauseReading(); DetachWindow(); }

    private void DetachWindow()
    {
        if (attachedWindow is null) return;
        attachedWindow.Deactivated -= WindowDeactivated;
        attachedWindow.WindowStateChanged -= WindowStateChanged;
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
        CompositionTarget.Rendering -= Rendering;
        saveTimer.Stop();
        autoResumeTimer.Stop();
        surface.Dispose();
        UnregisterPropertyChangedCallback(DesktopPresentation.IsVisibleProperty, visibleToken);
        UnregisterPropertyChangedCallback(DesktopPresentation.IsHostVisibleProperty, hostVisibleToken);
    }
}
