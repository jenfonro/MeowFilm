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
    private sealed record DockRestoreState(bool ResumeAuto, bool ShowAutoPanel, NovelAnchor? Anchor);

    private readonly NovelCapability module;
    private readonly bool isPopoutHost;
    private readonly Action<bool>? requestDock;
    private readonly NovelSidebarView? sidebar;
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
    private FrameworkElement? activeReaderSheet;
    private TaskCompletionSource? activeReaderSheetTcs;
    private bool activeReaderSheetDismissOnOutside;
    private Func<bool>? activeReaderSheetCanDismiss;
    private Task automaticOperation = Task.CompletedTask;
    private string renderedRoute = "", renderedDataKey = "";
    private NovelBookSession? renderedSession;
    private DesktopWindow? attachedWindow;
    private NovelReaderWindow? readerWindow;
    private bool dockingReaderWindow;
    private DockRestoreState? pendingDockRestore;
    private TaskCompletionSource? dockReadyTcs;
    private readonly long visibleToken, hostVisibleToken;
    private readonly Dictionary<string, double> scrollPositions = [];

    internal IReadOnlyList<FrameworkElement> CaptionInteractiveRegions =>
        ReaderSurface.Visibility == Visibility.Visible && ReaderControls.Visibility == Visibility.Visible
            ? [BackButton, TopRightActions]
            : [];

    private FrameworkElement ReaderModalOwner => ReaderSurface;

    private NovelView ActiveReader => !isPopoutHost && readerWindow is { IsClosed: false } rw ? rw.ReaderView : this;

    internal bool IsReaderPoppedOut => !isPopoutHost && readerWindow is { IsClosed: false };
    internal object? ReaderWindowBounds => readerWindow is { IsClosed: false } rw ? rw.BoundsState : null;
    internal FrameworkElement? ReaderWindowRoot => readerWindow is { IsClosed: false } rw ? rw.Root : null;
    internal FrameworkElement? ActiveInteractionOwner =>
        readerWindow is { IsClosed: false } rw && DesktopVisual.IsVisible(rw.ReaderView)
            ? rw.ReaderView
            : DesktopVisual.IsVisible(this) ? this : null;

    internal bool IsAutoReadPanelOpen => automatic && AutoReadPanel.Visibility == Visibility.Visible;
    internal NovelAnchor CaptureLiveAnchor() => surface.MaterializeScrollPosition();
    internal void ApplyReadingAnchor(NovelAnchor nextAnchor) => surface.ApplyAnchor(nextAnchor);

    private string LocalActiveReaderPanel =>
        automatic
            ? (automaticTempPaused ? "auto_pause" : AutoReadPanel.Visibility == Visibility.Visible ? "auto_panel" : "auto_read")
            : activeReaderSheet switch
            {
                NovelCatalogDialogView => "catalog",
                NovelSwitchSourceDialogView => "switch_source",
                NovelReaderSettingsSheet sheet => sheet.ActiveSubPanelName,
                NovelClickAreaEditorView => "click_zones",
                FrameworkElement element when ReferenceEquals(element, activeIntroModal) => "intro_modal",
                _ => ReaderControls.Visibility == Visibility.Visible ? "controls" : "none"
            };

    internal string DebugActiveReaderPanel => ActiveReader.LocalActiveReaderPanel;
    internal bool DebugAutoReading => ActiveReader.automatic;
    internal string DebugReaderPageStatus => ActiveReader.surface.PageStatus;
    internal Task<bool> DebugTurnReaderPageAsync(int delta) => ActiveReader.surface.TurnAsync(delta);

    public NovelView(NovelCapability module) : this(module, isPopoutHost: false, requestDock: null) { }

    internal NovelView(NovelCapability module, bool isPopoutHost, Action<bool>? requestDock)
    {
        this.module = module;
        this.isPopoutHost = isPopoutHost;
        this.requestDock = requestDock;
        sidebar = isPopoutHost ? null : new(module);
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
        ReaderSurface.KeyDown += ReaderSheetLayer_KeyDown;
        KeyDown += (s, e) => { if (activeReaderSheet is not null && !e.Handled) ReaderSheetLayer_KeyDown(s, e); };
        intro.ControlsRequested = ToggleReaderControls;
        surface.CrossChapterAsync = index => ChangeChapterAsync(index, automatic, fromPage: true);
        surface.RunInteraction = module.RunUi;
        saveTimer.Tick += (_, _) => { saveTimer.Stop(); if (!disposed) module.RunUi(_ => SavePositionCoreAsync()); };
        autoResumeTimer.Tick += (_, _) => { autoResumeTimer.Stop(); if (!disposed) automaticTempPaused = false; };
        if (!isPopoutHost)
        {
            visibleToken = RegisterPropertyChangedCallback(DesktopPresentation.IsVisibleProperty, (_, _) =>
            {
                if (!disposed && !DesktopPresentation.GetIsVisible(this) && !IsReaderPoppedOut) PauseReadingCore();
            });
            hostVisibleToken = RegisterPropertyChangedCallback(DesktopPresentation.IsHostVisibleProperty, (_, _) => SyncHostVisible());
        }
        Loaded += (_, _) =>
        {
            if (disposed) return;
            AttachWindow();
            if (!isPopoutHost) SyncHostVisible();
            clock.Restart();
            lastFrame = 0;
        };
        Unloaded += (_, _) =>
        {
            if (IsLoaded) return;
            hostVisible = false;
            if (disposed)
            {
                CompositionTarget.Rendering -= Rendering;
                clock.Stop();
                DetachWindow();
                return;
            }
            if (isPopoutHost)
            {
                CompositionTarget.Rendering -= Rendering;
                clock.Stop();
                PauseReadingCore(save: false);
                DetachWindow();
                return;
            }
            if (!IsReaderPoppedOut)
            {
                CompositionTarget.Rendering -= Rendering;
                clock.Stop();
                PauseReadingCore();
                module.CancelPresentation();
                module.Session?.Cancel();
            }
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
        if (isPopoutHost) return;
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

    internal FrameworkElement SidebarView => sidebar ?? throw new InvalidOperationException("Popout novel reader host does not own a sidebar.");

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
    internal void PostNotice(string text) => NoticeOutlet.Post(ActiveReader, text);
    internal Task SavePositionOnlyAsync() => ActiveReader.SavePositionCoreAsync();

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

    private double ComputePaperWidth(NovelAppearance value)
    {
        double stageWidth = Stage.ActualWidth > 0 ? Stage.ActualWidth : 960;
        return stageWidth > 460
            ? Math.Clamp(value.ContentWidth, 320, Math.Max(320, stageWidth - 96))
            : Math.Max(320, stageWidth);
    }

    private double ComputeSheetWidth(double paperWidth)
    {
        double stageWidth = Stage.ActualWidth > 0 ? Stage.ActualWidth : paperWidth;
        return Math.Clamp(paperWidth - 24, 280, Math.Max(280, stageWidth - 24));
    }

    private void UpdatePaperGeometry(NovelAppearance value)
    {
        double paperWidth = ComputePaperWidth(value);
        double sheetWidth = ComputeSheetWidth(paperWidth);
        Paper.Width = paperWidth;
        ReaderControls.Width = paperWidth;
        AutoReadPanel.Width = sheetWidth;
        if (activeReaderSheet is FrameworkElement sheet &&
            (sheet is NovelCatalogDialogView or NovelSwitchSourceDialogView or NovelReaderSettingsSheet ||
             ReferenceEquals(sheet, activeIntroModal)))
        {
            sheet.Width = sheetWidth;
        }
    }

    private void Stage_SizeChanged(object sender, SizeChangedEventArgs e)
    {
        if (!disposed && ReaderSurface.Visibility == Visibility.Visible)
            UpdatePaperGeometry(module.Library.ReadingAppearance);
    }

    internal void Present()
    {
        if (disposed) return;
        sidebar?.Present();
        bool poppedOut = !isPopoutHost && readerWindow is { IsClosed: false } && module.Session is not null;
        bool showReader = isPopoutHost ? module.Session is not null : !poppedOut && module.Route == NovelCapability.ReaderRoute && module.Session is not null;
        bool changed = isPopoutHost ? !ReferenceEquals(renderedSession, module.Session) : renderedRoute != module.Route || !ReferenceEquals(renderedSession, module.Session);
        if (!isPopoutHost && changed) SaveCurrentScrollPosition();
        BrowseHost.Visibility = isPopoutHost || showReader ? Visibility.Collapsed : Visibility.Visible;
        ReaderSurface.Visibility = showReader ? Visibility.Visible : Visibility.Collapsed;
        if (showReader && module.Session is { } session)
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

            PopoutButton.Background = panelBrush;
            PopoutButton.BorderBrush = panelBorderBrush;
            PopoutButton.Foreground = panelFgBrush;
            PopoutButton.Visibility = isPopoutHost ? Visibility.Collapsed : Visibility.Visible;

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
            var dockRestore = !isPopoutHost ? pendingDockRestore : null;
            if (!isPopoutHost) pendingDockRestore = null;
            if (session.IntroStage)
            {
                intro.Present(session);
            }
            else
            {
                surface.Present(session, value);
                if (dockRestore?.Anchor is { } dockAnchor)
                    surface.ApplyAnchor(dockAnchor);
                surface.ResumeImages();
            }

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

            if (changed && dockRestore is null) SetControlsVisible(false);
            else NotifyCaptionRegionsChanged();
            UpdatePosition();
            if (dockRestore is { ResumeAuto: true } && !session.IntroStage)
                StartAutomaticReading(dockRestore.ShowAutoPanel);
            if (!isPopoutHost)
            {
                dockReadyTcs?.TrySetResult();
                dockReadyTcs = null;
            }
        }
        if (!isPopoutHost && !showReader)
        {
            if (!poppedOut) PauseReadingCore();
            if (module.Session is null)
            {
                dockReadyTcs?.TrySetResult();
                dockReadyTcs = null;
            }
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
        renderedDataKey = isPopoutHost ? "" : CurrentDataScrollKey;
        renderedSession = module.Session;
        if (!isPopoutHost)
        {
            if (changed) HeaderChanged?.Invoke(this, EventArgs.Empty);
            if (readerWindow is { IsClosed: false } rw)
                rw.ReaderView.Present();
        }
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
            module.RunUi(_ => SavePositionCoreAsync());
        }
        else { saveTimer.Stop(); saveTimer.Start(); }
    }

    private void Back_Click(object sender, RoutedEventArgs e)
    {
        PauseReadingCore();
        if (isPopoutHost)
        {
            module.RunUi(async _ =>
            {
                await SavePositionCoreAsync();
                requestDock?.Invoke(false);
            });
            return;
        }
        module.RunUi(async _ => { await SavePositionCoreAsync(); module.RequestBack(); });
    }

    private void Catalog_Click(object sender, RoutedEventArgs e) => module.RunUi(ct => CatalogAsync(ct));
    private void SwitchSource_Click(object sender, RoutedEventArgs e) => module.RunUi(ct => SwitchSourceAsync(ct));
    private void ToggleShelf_Click(object sender, RoutedEventArgs e)
    {
        if (module.Session is { } session) module.RunUi(ct => session.ShelfAsync(ct));
    }
    private void Appearance_Click(object sender, RoutedEventArgs e) => module.RunUi(ct => AppearanceAsync(token: ct));
    private void Popout_Click(object sender, RoutedEventArgs e)
    {
        if (!isPopoutHost) PopoutReader();
    }

    internal void PopoutReader()
    {
        if (isPopoutHost || readerWindow is { IsClosed: false } || module.Route != NovelCapability.ReaderRoute || module.Session is null) return;
        bool resumeAuto = automatic;
        bool showAutoPanel = resumeAuto && IsAutoReadPanelOpen;
        NovelAnchor? currentAnchor = module.Session is { IntroStage: false } ? surface.MaterializeScrollPosition() : null;
        _ = SavePositionCoreAsync(currentAnchor);
        CloseActiveReaderModal();
        PauseReadingCore(save: false);
        SetControlsVisible(false);
        surface.SuspendForHiddenHost();

        var popoutView = new NovelView(module, isPopoutHost: true, activateMain => DockReader(activateMain, fromWindowClosing: false));
        var window = new NovelReaderWindow(popoutView, activateMain => DockReader(activateMain, fromWindowClosing: false));
        readerWindow = window;
        module.RegisterTrustedWindow?.Invoke(window);
        window.Closing += (_, _) =>
        {
            if (!dockingReaderWindow)
                DockReader(activateMainReader: false, fromWindowClosing: true);
        };
        Present();
        if (currentAnchor is not null)
            popoutView.ApplyReadingAnchor(currentAnchor);
        window.Show();
        window.Activate();
        if (resumeAuto)
            popoutView.StartAutomaticReading(showAutoPanel);
    }

    internal void DockReader() => DockReader(activateMainReader: true, fromWindowClosing: false);

    internal async Task DockReaderAsync(CancellationToken token)
    {
        if (readerWindow is not { IsClosed: false } window) return;
        var closedTask = window.ClosedTask;
        var readyTcs = module.Session is not null
            ? new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously)
            : null;
        dockReadyTcs = readyTcs;
        DockReader(activateMainReader: true, fromWindowClosing: false);
        await closedTask.WaitAsync(token);
        if (readyTcs is not null)
            await readyTcs.Task.WaitAsync(token);
    }

    internal void DockReader(bool activateMainReader, bool fromWindowClosing = false)
    {
        if (isPopoutHost)
        {
            requestDock?.Invoke(activateMainReader);
            return;
        }
        var window = readerWindow;
        if (window is null) return;
        readerWindow = null;

        var popout = window.ReaderView;
        bool resumeAuto = activateMainReader && popout.automatic;
        bool showAutoPanel = resumeAuto && popout.IsAutoReadPanelOpen;
        NovelAnchor? latestAnchor = module.Session is { IntroStage: false } ? popout.CaptureLiveAnchor() : null;

        popout.CloseActiveReaderModal();
        _ = popout.SavePositionCoreAsync(latestAnchor);
        popout.PauseReadingCore(save: false);
        window.PrepareClose();
        popout.Dispose();

        if (activateMainReader && module.Session is not null)
        {
            pendingDockRestore = new DockRestoreState(resumeAuto, showAutoPanel, latestAnchor);
            module.RequestShowReaderInMainWindow();
            (attachedWindow ?? DesktopWindow.GetWindow(this))?.Activate();
        }
        else
        {
            pendingDockRestore = null;
            if (latestAnchor is not null)
                surface.ApplyAnchor(latestAnchor);
            dockReadyTcs?.TrySetResult();
            dockReadyTcs = null;
        }

        Present();

        if (!fromWindowClosing && !window.IsClosed)
        {
            _ = window.DispatcherQueue.TryEnqueue(() =>
            {
                if (window.IsClosed) return;
                dockingReaderWindow = true;
                try { window.Close(); }
                finally { dockingReaderWindow = false; }
            });
        }
    }

    internal Task<byte[]> CaptureReaderWindowPngAsync(CancellationToken token) =>
        readerWindow is { IsClosed: false } rw
            ? rw.CaptureReaderWindowPngAsync(token)
            : throw new InvalidOperationException("NOVEL_READER_WINDOW_CLOSED");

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
            PauseReadingCore();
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
        if (ReaderSheetLayer.Visibility == Visibility.Visible) return;
        if (e.OriginalSource is DependencyObject source && (DesktopVisual.Contains(ReaderControls, source) || DesktopVisual.Contains(AutoReadFloatPill, source) || DesktopVisual.Contains(AutoReadPanel, source) || DesktopVisual.Contains(ReaderSheetLayer, source)))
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
        if (ReaderSheetLayer.Visibility == Visibility.Visible) return;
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
        PauseReadingCore();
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
        if (await DesktopModalHost.ShowDialogAsync(ReaderModalOwner, request, token) == DesktopDialogResult.Primary &&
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
        await SaveAndPauseCoreAsync();
        if (module.Session is { } session)
        {
            if (session.IntroStage) await session.LoadMetadataAsync(ct);
            else await session.ReadAsync(session.Chapter!.Index, session.Entry.Anchor, ct);
        }
    });

    private void Night_Click(object sender, RoutedEventArgs e) => module.RunUi(async ct =>
    {
        await SaveAndPauseCoreAsync();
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
        await SaveAndPauseCoreAsync();
        SetControlsVisible(false);
        if (module.Session is not { } session) return;
        double sheetWidth = ComputeSheetWidth(ComputePaperWidth(module.Library.ReadingAppearance));
        var card = new NovelReaderIntroView(module, isModalCard: true)
        {
            Width = sheetWidth,
            MaxHeight = 460,
            Margin = new Thickness(12, 24, 12, 16)
        };
        card.DismissRequested = () => CloseReaderSheet(card);
        card.Present(session);
        activeIntroModal = card;
        try
        {
            await ShowReaderSheetAsync(
                card,
                dismissOnOutside: true,
                onOpened: onOpened,
                token: token,
                horizontalAlignment: HorizontalAlignment.Center,
                verticalAlignment: VerticalAlignment.Bottom);
        }
        finally
        {
            if (ReferenceEquals(activeIntroModal, card)) activeIntroModal = null;
        }
    }

    private async Task ChangeChapterAsync(int index, bool keepAutomatic = false, CancellationToken token = default, bool fromPage = false)
    {
        if (!keepAutomatic) PauseReadingCore();
        if (token == default) token = module.PresentationToken;
        if (module.Session is not { } session || index < -1 || index >= session.Chapters.Count) return;
        await SavePositionCoreAsync();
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

    internal void StartAutomaticReading(bool openPanel)
    {
        if (disposed || module.Session?.IntroStage != false) return;
        automatic = true;
        AutoToolLabel.Text = "退出自动";
        CompositionTarget.Rendering -= Rendering;
        CompositionTarget.Rendering += Rendering;
        automaticTempPaused = false;
        autoElapsed = 0;
        autoResumeTimer.Stop();
        SetControlsVisible(false);
        AutoReadPanel.Visibility = openPanel ? Visibility.Visible : Visibility.Collapsed;
        AutoReadFloatPill.Visibility = openPanel ? Visibility.Collapsed : Visibility.Visible;
        EnsureAutoReadModeSynced(module.Library.Appearance.AutoReadMode);
    }

    private void ToggleAutomatic_Click(object sender, RoutedEventArgs e)
    {
        if (module.Session?.IntroStage != false) return;
        if (automatic)
        {
            PauseReadingCore();
            SetControlsVisible(true);
            return;
        }
        StartAutomaticReading(openPanel: false);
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
        PauseReadingCore();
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
        bool active = isPopoutHost
            ? !disposed && IsLoaded && DesktopVisual.IsVisible(this) &&
              attachedWindow is { IsVisible: true } pw && pw.WindowState != DesktopWindowState.Minimized
            : !IsReaderPoppedOut && DesktopVisual.IsVisible(this) && DesktopPresentation.GetIsVisible(this) &&
              DesktopPresentation.GetIsHostVisible(this) && attachedWindow?.WindowState != DesktopWindowState.Minimized &&
              module.Route == NovelCapability.ReaderRoute;
        if (!active)
        {
            PauseReadingCore();
            return;
        }
        if (module.Session?.Loading == true) return;
        try
        {
            var settings = module.Library.ReadingAppearance;
            if (settings.Mode == "scroll")
            {
                if (!surface.AdvanceScroll((12 + (settings.AutoSpeed - 1) * 123 / 9) * dt) && !await surface.TurnAsync(1))
                    PauseReadingCore();
            }
            else
            {
                autoElapsed += dt;
                if (autoElapsed >= 25 - settings.AutoSpeed * 2)
                {
                    autoElapsed = 0;
                    if (!await surface.TurnAsync(1)) PauseReadingCore();
                }
            }
        }
        catch (OperationCanceledException) { PauseReadingCore(); }
        catch (Exception) { PauseReadingCore(); module.Notify("自动阅读已暂停"); }
    }

    internal void PauseReading()
    {
        PauseReadingCore();
        if (!isPopoutHost && readerWindow is { IsClosed: false } rw)
            rw.ReaderView.PauseReadingCore();
    }

    private void PauseReadingCore(bool save = true)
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
        if (save && wasAutomatic && !disposed)
            module.RunUi(_ => SavePositionCoreAsync());
    }

    private Task SavePositionCoreAsync(NovelAnchor? explicitAnchor = null)
    {
        saveTimer.Stop();
        bool canSave = isPopoutHost
            ? !disposed
            : renderedRoute == NovelCapability.ReaderRoute && !IsReaderPoppedOut;
        if (!canSave || (renderedSession ?? module.Session) is not { HasContent: true, IntroStage: false } session)
            return Task.CompletedTask;
        var anchor = explicitAnchor ?? surface.MaterializeScrollPosition();
        return saves.Run(async token => { await session.SaveProgressAsync(anchor, token); return true; });
    }

    internal Task SaveAndPauseAsync() => ActiveReader.SaveAndPauseCoreAsync();

    private async Task SaveAndPauseCoreAsync()
    {
        PauseReadingCore(save: false);
        string? bookId = (renderedSession ?? module.Session)?.Entry.BookId;
        await SavePositionCoreAsync();
        await module.Library.ReleaseReadingOutboxAsync(bookId);
    }

    private async Task SaveAndReleaseReadingOutboxAsync()
    {
        string? bookId = (renderedSession ?? module.Session)?.Entry.BookId;
        await SavePositionCoreAsync();
        await module.Library.ReleaseReadingOutboxAsync(bookId);
    }

    private async Task ShowReaderSheetAsync(
        FrameworkElement sheet,
        bool dismissOnOutside,
        Action? onOpened,
        CancellationToken token,
        Func<bool>? canDismiss = null,
        HorizontalAlignment horizontalAlignment = HorizontalAlignment.Center,
        VerticalAlignment verticalAlignment = VerticalAlignment.Bottom)
    {
        CloseLocalReaderModal();
        var tcs = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        activeReaderSheet = sheet;
        activeReaderSheetTcs = tcs;
        activeReaderSheetDismissOnOutside = dismissOnOutside;
        activeReaderSheetCanDismiss = canDismiss;
        ReaderSheetPresenter.HorizontalAlignment = horizontalAlignment;
        ReaderSheetPresenter.VerticalAlignment = verticalAlignment;
        ReaderSheetPresenter.Content = sheet;
        ReaderSheetLayer.Visibility = Visibility.Visible;
        UpdatePaperGeometry(module.Library.ReadingAppearance);
        _ = DispatcherQueue.TryEnqueue(() =>
        {
            if (!disposed && ReferenceEquals(activeReaderSheet, sheet))
                onOpened?.Invoke();
        });
        using var reg = token.Register(() => _ = DispatcherQueue.TryEnqueue(() =>
        {
            if (!disposed) CloseReaderSheet(sheet, force: true);
        }));
        try
        {
            await tcs.Task;
        }
        finally
        {
            if (ReferenceEquals(activeReaderSheet, sheet))
            {
                ReaderSheetPresenter.Content = null;
                ReaderSheetLayer.Visibility = Visibility.Collapsed;
                activeReaderSheet = null;
                activeReaderSheetTcs = null;
                activeReaderSheetCanDismiss = null;
            }
        }
    }

    private void CloseReaderSheet(FrameworkElement? expected = null, bool force = false)
    {
        if (activeReaderSheet is null) return;
        if (expected is not null && !ReferenceEquals(activeReaderSheet, expected)) return;
        if (!force && activeReaderSheetCanDismiss is not null && !activeReaderSheetCanDismiss()) return;
        var tcs = activeReaderSheetTcs;
        ReaderSheetPresenter.Content = null;
        ReaderSheetLayer.Visibility = Visibility.Collapsed;
        activeReaderSheet = null;
        activeReaderSheetTcs = null;
        activeReaderSheetCanDismiss = null;
        tcs?.TrySetResult();
    }

    private void ReaderSheetDismiss_PointerPressed(object sender, PointerRoutedEventArgs e)
    {
        e.Handled = true;
        if (activeReaderSheetDismissOnOutside)
            CloseReaderSheet();
    }

    private void ReaderSheetLayer_KeyDown(object sender, KeyRoutedEventArgs e)
    {
        if (e.Key != Windows.System.VirtualKey.Escape || activeReaderSheet is null) return;
        if (activeReaderSheet is IDesktopEscapeInterceptor interceptor && interceptor.TryHandleEscape())
        {
            e.Handled = true;
            return;
        }
        e.Handled = true;
        CloseReaderSheet();
    }

    internal Task<int?> SelectChapterAsync(IReadOnlyList<NovelChapter> chapters, CancellationToken token) =>
        ActiveReader.SelectChapterCoreAsync(chapters, token);

    private async Task<int?> SelectChapterCoreAsync(IReadOnlyList<NovelChapter> chapters, CancellationToken token)
    {
        await SaveAndPauseCoreAsync();
        SetControlsVisible(false);
        var labels = await module.FormatChaptersForDisplayAsync(chapters, token);
        NovelCatalogDialogView? sheet = null;
        sheet = NovelCatalogDialogView.CreateSheet(
            module,
            labels,
            module.Session?.Chapter?.Index ?? 0,
            token,
            () => CloseReaderSheet(sheet),
            refresh: null);
        await ShowReaderSheetAsync(
            sheet,
            dismissOnOutside: true,
            onOpened: () => sheet.OnSheetOpened(),
            token: token);
        return sheet.AcceptedIndex;
    }

    private async Task CatalogAsync(CancellationToken token, Action? onOpened = null)
    {
        await SaveAndPauseCoreAsync();
        SetControlsVisible(false);
        if (module.Session is not { } session) return;
        if (session.Chapters.Count == 0) await session.LoadMetadataAsync(token);
        var labels = await module.FormatChaptersForDisplayAsync(session.Chapters, token);
        NovelCatalogDialogView? sheet = null;
        sheet = NovelCatalogDialogView.CreateSheet(
            module,
            labels,
            session.Chapter?.Index ?? 0,
            token,
            () => CloseReaderSheet(sheet),
            async ct =>
            {
                await session.LoadMetadataAsync(ct);
                return await module.FormatChaptersForDisplayAsync(session.Chapters, ct);
            });
        await ShowReaderSheetAsync(
            sheet,
            dismissOnOutside: true,
            onOpened: () =>
            {
                sheet.OnSheetOpened();
                onOpened?.Invoke();
            },
            token: token);
        if (sheet.AcceptedIndex is int index) await ChangeChapterAsync(index, token: token);
    }

    private async Task SwitchSourceAsync(CancellationToken token, Action? onOpened = null)
    {
        await SaveAndPauseCoreAsync();
        SetControlsVisible(false);
        if (module.Session is { } session)
            await NovelSwitchSourceDialogView.ShowInSheetAsync(
                ReaderModalOwner,
                module,
                session,
                token,
                (sheet, opened, canDismiss) =>
                {
                    if (sheet is NovelSwitchSourceDialogView dialog)
                        dialog.RequestClose = () => CloseReaderSheet(dialog, force: true);
                    return ShowReaderSheetAsync(sheet, dismissOnOutside: true, onOpened: opened, token: token, canDismiss: canDismiss);
                },
                onOpened);
    }

    private async Task AppearanceAsync(string? subPanel = null, Action? onOpened = null, CancellationToken token = default)
    {
        await SaveAndPauseCoreAsync();
        SetControlsVisible(false);
        var actualToken = token == default ? module.PresentationToken : token;
        NovelReaderSettingsSheet? sheet = null;
        sheet = new NovelReaderSettingsSheet(
            module,
            actualToken,
            openClickAreaEditor: () => module.RunUi(ct => ClickZonesAsync(null, ct)))
        {
            Width = ComputeSheetWidth(ComputePaperWidth(module.Library.ReadingAppearance)),
            RequestClose = () => CloseReaderSheet(sheet)
        };
        if (subPanel is not null) sheet.SelectSubPanel(subPanel);
        await ShowReaderSheetAsync(
            sheet,
            dismissOnOutside: true,
            onOpened: onOpened,
            token: actualToken,
            horizontalAlignment: HorizontalAlignment.Center,
            verticalAlignment: VerticalAlignment.Bottom);
        surface.MaterializeScrollPosition();
    }

    private async Task ClickZonesAsync(Action? onOpened = null, CancellationToken token = default)
    {
        await SaveAndPauseCoreAsync();
        SetControlsVisible(false);
        var actualToken = token == default ? module.PresentationToken : token;
        NovelClickAreaEditorView? editor = null;
        editor = new NovelClickAreaEditorView(module)
        {
            RequestClose = () => CloseReaderSheet(editor)
        };
        await ShowReaderSheetAsync(
            editor,
            dismissOnOutside: false,
            onOpened: onOpened,
            token: actualToken,
            horizontalAlignment: HorizontalAlignment.Stretch,
            verticalAlignment: VerticalAlignment.Stretch);
    }

    private void CloseLocalReaderModal()
    {
        CloseReaderSheet(force: true);
        var current = DesktopModalHost.Find(ReaderModalOwner)?.ActiveContent;
        if (current is NovelCatalogDialogView or NovelSwitchSourceDialogView or NovelReaderSettingsSheet or NovelClickAreaEditorView ||
            ReferenceEquals(current, activeIntroModal))
            DesktopModalHost.CloseFor(ReaderModalOwner, current);
    }

    internal void CloseActiveReaderModal()
    {
        CloseLocalReaderModal();
        if (!isPopoutHost && readerWindow is { IsClosed: false } rw)
            rw.ReaderView.CloseLocalReaderModal();
    }

    internal Task<object> DebugSetReaderPanelAsync(string panel, CancellationToken token) =>
        ActiveReader.SetReaderPanelCoreAsync(panel, token);

    private async Task<object> SetReaderPanelCoreAsync(string panel, CancellationToken token)
    {
        string normalized = (panel ?? "none").Trim().ToLowerInvariant() switch
        {
            "" or "close" => "none",
            "toc" => "catalog",
            "source" or "sources" => "switch_source",
            "intro" => "intro_modal",
            "font" => "settings:font",
            "background" or "bg" or "theme" => "settings:background",
            "spacing" or "layout" => "settings:spacing",
            "more" => "settings:more",
            "zones" or "click_area" => "click_zones",
            var raw => raw
        };
        CloseLocalReaderModal();
        switch (normalized)
        {
            case "none":
                if (automatic) PauseReadingCore();
                SetControlsVisible(false);
                break;
            case "controls":
                if (automatic) PauseReadingCore();
                SetControlsVisible(true);
                break;
            case "auto_read":
                if (!automatic) StartAutomaticReading(openPanel: false);
                else
                {
                    automaticTempPaused = false;
                    AutoReadPanel.Visibility = Visibility.Collapsed;
                    AutoReadFloatPill.Visibility = Visibility.Visible;
                }
                break;
            case "auto_panel":
                if (!automatic) StartAutomaticReading(openPanel: true);
                else
                {
                    automaticTempPaused = false;
                    AutoReadFloatPill.Visibility = Visibility.Collapsed;
                    AutoReadPanel.Visibility = Visibility.Visible;
                }
                break;
            case "auto_pause":
                if (!automatic) StartAutomaticReading(openPanel: false);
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
                SetControlsVisible(false);
                var opened = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
                Action callback = () => opened.TrySetResult();
                module.RunUi(async ct =>
                {
                    try
                    {
                        switch (normalized)
                        {
                            case "catalog": await CatalogAsync(ct, callback); break;
                            case "switch_source": await SwitchSourceAsync(ct, callback); break;
                            case "intro_modal": await IntroModalAsync(ct, callback); break;
                            case "click_zones": await ClickZonesAsync(callback, ct); break;
                            default: await AppearanceAsync(normalized.Contains(':') ? normalized[(normalized.IndexOf(':') + 1)..] : null, callback, ct); break;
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
        return new { panel = normalized, activePanel = LocalActiveReaderPanel, autoReading = automatic };
    }

    internal Task<object> DebugSeekReaderRatioAsync(double ratio) =>
        ActiveReader.SeekReaderRatioCoreAsync(ratio);

    private async Task<object> SeekReaderRatioCoreAsync(double ratio)
    {
        if ((!isPopoutHost && module.Route != NovelCapability.ReaderRoute) || module.Session is not { IntroStage: false })
            throw DebugApiException.InvalidState("Novel reader is not showing chapter content.");
        surface.Seek(Math.Clamp(ratio, 0, 1));
        await SavePositionCoreAsync();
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

    internal Task<object> DebugReaderWheelAsync(int delta) =>
        ActiveReader.ReaderWheelCoreAsync(delta);

    private async Task<object> ReaderWheelCoreAsync(int delta)
    {
        if (module.Session?.IntroStage == true)
        {
            if (delta < 0) intro.StartReading();
        }
        else
        {
            surface.HandleWheel(delta);
            await SavePositionCoreAsync();
        }
        return new
        {
            delta,
            introStage = module.Session?.IntroStage,
            pageStatus = surface.PageStatus,
            ratio = surface.CaptureAnchor().Ratio
        };
    }

    internal Task<object> DebugReaderTapAsync(double xRatio, double yRatio) =>
        ActiveReader.ReaderTapCoreAsync(xRatio, yRatio);

    private Task<object> ReaderTapCoreAsync(double xRatio, double yRatio)
    {
        double w = Math.Max(1, Stage.ActualWidth);
        double h = Math.Max(1, Stage.ActualHeight);
        double rx = Math.Clamp(xRatio, 0, 1);
        double ry = Math.Clamp(yRatio, 0, 1);
        var pt = new Point(rx * w, ry * h);
        if (!InterceptAutoReadPanelTap())
        {
            if (module.Session?.IntroStage == true) ToggleReaderControls();
            else surface.HandleViewportClick(pt, new Windows.Foundation.Size(w, h));
        }
        return Task.FromResult<object>(new
        {
            xRatio = rx,
            yRatio = ry,
            activePanel = LocalActiveReaderPanel,
            pageStatus = surface.PageStatus
        });
    }

    internal Task<object> DebugReaderDragAsync(double startXRatio, double startYRatio, double endXRatio, double endYRatio, int steps) =>
        ActiveReader.ReaderDragCoreAsync(startXRatio, startYRatio, endXRatio, endYRatio, steps);

    private async Task<object> ReaderDragCoreAsync(double startXRatio, double startYRatio, double endXRatio, double endYRatio, int steps)
    {
        double w = Math.Max(1, surface.ActualWidth);
        double h = Math.Max(1, surface.ActualHeight);
        var startPt = new Point(Math.Clamp(startXRatio, 0, 1) * w, Math.Clamp(startYRatio, 0, 1) * h);
        var endPt = new Point(Math.Clamp(endXRatio, 0, 1) * w, Math.Clamp(endYRatio, 0, 1) * h);
        surface.DebugSimulatePointerDrag(startPt, endPt, Math.Clamp(steps, 2, 24));
        await SavePositionCoreAsync();
        return new
        {
            pageStatus = surface.PageStatus,
            ratio = surface.CaptureAnchor().Ratio,
            activePanel = LocalActiveReaderPanel
        };
    }

    private void WindowDeactivated(object? sender, EventArgs e)
    {
        if (isPopoutHost)
        {
            module.RunUi(_ => SaveAndReleaseReadingOutboxAsync());
            return;
        }
        if (IsReaderPoppedOut) return;
        PauseReadingCore();
        module.RunUi(_ => SaveAndReleaseReadingOutboxAsync());
    }

    private void WindowStateChanged(object? sender, EventArgs e)
    {
        if (!isPopoutHost && IsReaderPoppedOut) return;
        if (attachedWindow?.WindowState == DesktopWindowState.Minimized)
        {
            PauseReadingCore();
            module.RunUi(_ => SaveAndReleaseReadingOutboxAsync());
        }
    }

    private void WindowClosed(object sender, WindowEventArgs e)
    {
        PauseReadingCore(save: false);
        if (!disposed) module.RunUi(_ => SaveAndReleaseReadingOutboxAsync());
        DetachWindow();
    }

    private void DetachWindow()
    {
        if (attachedWindow is null) return;
        attachedWindow.Deactivated -= WindowDeactivated;
        attachedWindow.WindowStateChanged -= WindowStateChanged;
        attachedWindow.Closed -= WindowClosed;
        attachedWindow = null;
    }

    private async Task DrainSavesCoreAsync() { await automaticOperation; await saves.PauseAsync(); }

    internal async Task DrainSavesAsync()
    {
        if (!isPopoutHost && readerWindow is { IsClosed: false } rw)
            await rw.ReaderView.DrainSavesCoreAsync();
        await DrainSavesCoreAsync();
    }

    internal async Task DrainImagesAsync()
    {
        if (!isPopoutHost && readerWindow is { IsClosed: false } rw)
            await rw.ReaderView.surface.DrainImagesAsync();
        await surface.DrainImagesAsync();
    }

    public void Dispose()
    {
        if (disposed) return;
        disposed = true;
        if (!isPopoutHost && readerWindow is { } window)
        {
            readerWindow = null;
            window.PrepareClose();
            window.ReaderView.Dispose();
            if (!window.IsClosed)
            {
                dockingReaderWindow = true;
                try { window.Close(); }
                finally { dockingReaderWindow = false; }
            }
        }
        dockReadyTcs?.TrySetResult();
        dockReadyTcs = null;
        PauseReadingCore(save: false);
        DetachWindow();
        CompositionTarget.Rendering -= Rendering;
        saveTimer.Stop();
        autoResumeTimer.Stop();
        intro.Detach();
        surface.Dispose();
        if (!isPopoutHost)
        {
            UnregisterPropertyChangedCallback(DesktopPresentation.IsVisibleProperty, visibleToken);
            UnregisterPropertyChangedCallback(DesktopPresentation.IsHostVisibleProperty, hostVisibleToken);
        }
    }
}
