using MeowFilm.Core.Debug;
using MeowFilm.Core.Media;
using System.ComponentModel;
using System.Globalization;
using System.Numerics;
using Microsoft.UI.Composition;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Hosting;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Windows.System;
using MeowFilm.Media;
using Microsoft.UI.Windowing;
using Microsoft.UI;
using MeowFilm.Desktop;
using Microsoft.UI.Xaml.Media.Animation;
using Microsoft.UI.Xaml.Documents;
using MeowFilm.Desktop.Artwork;
using Windows.Foundation;

namespace MeowFilm.Capabilities;

public partial class FilmPlaybackView : UserControl
{
    private FilmPlaybackPage? boundPage, seekingPage;
    private SeekBar? seekingSlider;
    private string? seekingIdentity;
    private FilmEpisodeDirectory? shownDirectory;
    private FilmListView? episodeList;
    private bool restoringPage, shownList;
    private FilmDirectoryDialogView? directory;
    private CancellationTokenSource? blockConfirmLifetime;
    private DesktopWindow? playerWindow;
    private Action<DesktopWindow>? trustedWindowRegistrar;
    private bool pip, selectingControl, projectingSources, controlsSynced, syncingDanmaku;
    private enum PlayerPopoverKind { None, Settings, Danmaku, Extra }
    private PlayerPopoverKind playerPopoverKind;
    private readonly SolidColorBrush playerActive = DesktopVisual.Brush("#FF242424");
    private readonly SolidColorBrush playerActiveBorder = DesktopVisual.Brush("#FF4A4A4A");
    private readonly SolidColorBrush playerActiveForeground = DesktopVisual.Brush("#FFFFFFFF");
    private readonly SolidColorBrush favoriteHeroBackground = DesktopVisual.Brush("#4D141414");
    private readonly SolidColorBrush favoriteHeroBorder = DesktopVisual.Brush("#38FFFFFF");
    private readonly SolidColorBrush overviewLinkDark = DesktopVisual.Brush("#FF60A5FA");
    private readonly SolidColorBrush overviewLinkLight = DesktopVisual.Brush("#FF2563EB");
    private readonly SolidColorBrush danmakuSelectedBackground = DesktopVisual.Brush("#FF2E2E2E");
    private readonly SolidColorBrush danmakuNormalBackground = DesktopVisual.Brush("#FF1C1C1C");
    private readonly SolidColorBrush danmakuSelectedBorder = DesktopVisual.Brush("#FF5A5A5A");
    private readonly SolidColorBrush danmakuNoBorder = DesktopVisual.Brush("#00000000");
    private readonly SolidColorBrush danmakuSelectedForeground = DesktopVisual.Brush("#FFFFFFFF");
    private readonly SolidColorBrush danmakuNormalForeground = DesktopVisual.Brush("#FFA0A0A0");
    private Brush OverviewLinkBrush => BackdropImage.HasImage || ActualTheme == ElementTheme.Dark ? overviewLinkDark : overviewLinkLight;
    private double shortVideoScrollOffset;
    private bool shortVideoLayoutActive;
    private int wheelDeltaAccumulator;
    private string? controlsIdentity;
    private readonly long[] uiProgressUpdateTicks = new long[128];
    private int uiProgressUpdateCursor;
    private readonly long[] uiFullMediaUpdateTicks = new long[128];
    private int uiFullMediaUpdateCursor;

    private void RecordUiProgressUpdate()
    {
        if (!DebugLog.IsEnabled) return;
        uiProgressUpdateTicks[uiProgressUpdateCursor] = Environment.TickCount64;
        uiProgressUpdateCursor = (uiProgressUpdateCursor + 1) % uiProgressUpdateTicks.Length;
    }

    private void RecordUiFullMediaUpdate()
    {
        if (!DebugLog.IsEnabled) return;
        uiFullMediaUpdateTicks[uiFullMediaUpdateCursor] = Environment.TickCount64;
        uiFullMediaUpdateCursor = (uiFullMediaUpdateCursor + 1) % uiFullMediaUpdateTicks.Length;
    }

    internal (int UiProgressUpdatesPerSec, int UiFullMediaUpdatesPerSec) DebugReadUiUpdateRates()
    {
        long cutoff = Environment.TickCount64 - 1000;
        int progressCount = 0;
        for (int i = 0; i < uiProgressUpdateTicks.Length; i++)
            if (uiProgressUpdateTicks[i] >= cutoff) progressCount++;
        int fullCount = 0;
        for (int i = 0; i < uiFullMediaUpdateTicks.Length; i++)
            if (uiFullMediaUpdateTicks[i] >= cutoff) fullCount++;
        return (progressCount, fullCount);
    }

    public FilmPlaybackPage? Page => boundPage;
    public event EventHandler<FilmCardActivatedEventArgs>? RecommendationRequested;
    internal bool IsPipActive => playerWindow is not null && pip;
    internal bool IsFullscreenActive => playerWindow is not null && !pip;
    internal UIElement? DebugPlayerWindowRoot => playerWindow is { IsVisible: true } w ? w.Root : null;
    internal void ClosePlayerWindow() => playerWindow?.Close();

    internal void SetTrustedWindowRegistrar(Action<DesktopWindow>? registrar) => trustedWindowRegistrar = registrar;

    internal bool TrySetPip(bool enabled)
    {
        if (enabled)
        {
            if (IsPipActive) return true;
            if (boundPage is not { CanPlay: true, Session.HasOutput: true }) return false;
            OpenPlayerWindow(pictureInPicture: true);
            return IsPipActive;
        }
        if (IsPipActive) playerWindow?.Close();
        return !IsPipActive;
    }

    internal bool TrySetFullscreen(bool enabled)
    {
        if (enabled)
        {
            if (IsFullscreenActive) return true;
            if (boundPage is not { CanPlay: true }) return false;
            OpenPlayerWindow(pictureInPicture: false);
            return IsFullscreenActive;
        }
        if (IsFullscreenActive) playerWindow?.Close();
        return !IsFullscreenActive;
    }

    internal async Task<byte[]?> CapturePlayerWindowPngAsync(CancellationToken cancellationToken)
    {
        if (playerWindow is not { } window || !window.IsVisible) return null;
        return await DesktopWindowCapture.CaptureWindowHandlePngAsync(window.Handle, cancellationToken);
    }

    private readonly FilmDanmakuOverlay comments = new();
    private void UpdateDanmaku()
    {
        var settings = boundPage?.Session.PlayerSettings.Current;
        DanmakuSlash.Visibility = settings?.Enabled == false ? Visibility.Visible : Visibility.Collapsed;
        if (settings is null) return;
        syncingDanmaku = true;
        try
        {
            DanmakuEnabled.IsChecked = settings.Enabled;
            DanmakuAreaValue.Text = $"{settings.DisplayArea}%";
            DanmakuOpacity.Value = settings.Opacity;
            DanmakuOpacityValue.Text = $"{settings.Opacity}%";
            DanmakuFontScaleValue.Text = $"{settings.FontScale}%";
            foreach (var button in DanmakuAreaChoices.Children.OfType<Button>()) SetDanmakuChoice(button, button.Tag is string area && int.Parse(area, CultureInfo.InvariantCulture) == settings.DisplayArea);
            foreach (var button in DanmakuFontChoices.Children.OfType<Button>()) SetDanmakuChoice(button, button.Tag is string scale && int.Parse(scale, CultureInfo.InvariantCulture) == settings.FontScale);
            SetDanmakuBlock(BlockFixed, settings.BlockFixed); SetDanmakuBlock(BlockScroll, settings.BlockScroll);
            SetDanmakuBlock(BlockColor, settings.BlockColor); SetDanmakuBlock(BlockAdvanced, settings.BlockAdvanced);
            SetDanmakuBlock(BlockRepeatCount, settings.BlockRepeatCount);
        }
        finally { syncingDanmaku = false; }
    }
    private void SetDanmakuChoice(Button button, bool selected)
    {
        button.Background = selected ? danmakuSelectedBackground : danmakuNormalBackground;
        button.BorderBrush = selected ? danmakuSelectedBorder : danmakuNoBorder;
        button.BorderThickness = new Thickness(selected ? 1 : 0);
        button.Foreground = selected ? danmakuSelectedForeground : danmakuNormalForeground;
        AutomationProperties.SetItemStatus(button, selected ? "已选中" : "");
    }
    private void SetDanmakuBlock(Button button, bool blocked)
    {
        button.Background = blocked ? danmakuSelectedBackground : danmakuNormalBackground;
        button.BorderBrush = blocked ? danmakuSelectedBorder : danmakuNoBorder;
        button.BorderThickness = new Thickness(blocked ? 1 : 0);
        button.Foreground = blocked ? danmakuSelectedForeground : danmakuNormalForeground;
        AutomationProperties.SetItemStatus(button, blocked ? "已屏蔽" : "未屏蔽");
        if (button.Content is StackPanel stack && stack.Children.FirstOrDefault() is Grid icon)
        {
            foreach (var path in icon.Children.OfType<Microsoft.UI.Xaml.Shapes.Path>()) path.Stroke = blocked ? danmakuSelectedForeground : danmakuNormalForeground;
            if (icon.Children.OfType<Microsoft.UI.Xaml.Shapes.Line>().FirstOrDefault() is { } slash)
                slash.Visibility = blocked ? Visibility.Visible : Visibility.Collapsed;
        }
    }
    private async void DanmakuEnabled_Click(object sender, RoutedEventArgs args)
    {
        if (syncingDanmaku || boundPage is not { } page) return;
        await ExecuteAsync(page, () => page.Session.PlayerSettings.SetAsync(s => s with { Enabled = DanmakuEnabled.IsChecked == true }));
    }
    private async void DanmakuArea_Click(object sender, RoutedEventArgs args)
    {
        if (syncingDanmaku || boundPage is not { } page || sender is not Button { Tag: string value }) return;
        int area = int.Parse(value, CultureInfo.InvariantCulture);
        await ExecuteAsync(page, () => page.Session.PlayerSettings.SetAsync(s => s with { DisplayArea = area }));
    }
    private async void DanmakuFontScale_Click(object sender, RoutedEventArgs args)
    {
        if (syncingDanmaku || boundPage is not { } page || sender is not Button { Tag: string value }) return;
        int scale = int.Parse(value, CultureInfo.InvariantCulture);
        await ExecuteAsync(page, () => page.Session.PlayerSettings.SetAsync(s => s with { FontScale = scale }));
    }
    private async void DanmakuBlock_Click(object sender, RoutedEventArgs args)
    {
        if (syncingDanmaku || boundPage is not { } page || sender is not Button { Tag: string value }) return;
        await ExecuteAsync(page, () => page.Session.PlayerSettings.SetAsync(s => value switch
        {
            "fixed" => s with { BlockFixed = !s.BlockFixed }, "scroll" => s with { BlockScroll = !s.BlockScroll },
            "color" => s with { BlockColor = !s.BlockColor }, "advanced" => s with { BlockAdvanced = !s.BlockAdvanced },
            "repeat" => s with { BlockRepeatCount = !s.BlockRepeatCount }, _ => s
        }));
    }
    private async void DanmakuOpacity_Changed(object sender, RangeBaseValueChangedEventArgs args)
    {
        DanmakuOpacityValue.Text = $"{(int)Math.Round(args.NewValue / 5) * 5}%";
        if (syncingDanmaku || boundPage is not { } page) return;
        int opacity = Math.Clamp((int)Math.Round(args.NewValue / 5) * 5, 10, 100);
        if (opacity == page.Session.PlayerSettings.Current.Opacity) return;
        await ExecuteAsync(page, () => page.Session.PlayerSettings.SetAsync(s => s with { Opacity = opacity }));
    }
    private async void Danmaku_Click(object sender, RoutedEventArgs args)
    {
        if (boundPage is { } page)
            await ExecuteAsync(page, () => page.Session.PlayerSettings.SetAsync(s => s with { Enabled = !s.Enabled }));
    }
    private void DefaultRate_Click(object sender, RoutedEventArgs args) =>
        DefaultRatePicker.Visibility = DefaultRatePicker.Visibility == Visibility.Visible ? Visibility.Collapsed : Visibility.Visible;
    private void Info_Click(object sender, RoutedEventArgs args)
    {
        SetMediaInfoVisible(ShowInfo.IsChecked == true);
    }

    public FilmPlaybackView()
    {
        InitializeComponent();
        CommentsHost.Content = comments;
        RelatedItems.SetArtworkItemKeySelector(item => ((FilmCardItem)item).Id);
        RelatedItems.SetArtworkItemResourcesSelector(item =>
            ((ICatalogCardDisplay)item).ArtworkResources);
        DataContextChanged += (_, _) =>
        {
            var nextPage = DataContext as FilmPlaybackPage;
            if (ReferenceEquals(boundPage, nextPage)) return;
            LogoImage.Width = 1; LogoImage.Height = 1; LogoImage.Opacity = 0; LogoImage.Address = "";
            LogoImage.DisplayIdentity = nextPage is { } identityPage ? $"{identityPage.TargetId}:logo" : "";
            RememberPagePosition();
            SetMediaInfoVisible(false);
            CancelPlayerInput();
            if (boundPage is not null) { boundPage.PropertyChanged -= PageChanged; boundPage.Session.PropertyChanged -= SessionChanged; boundPage.NoticeRequested -= PlaybackNotice; }
            directory?.Hide(); directory = null;
            blockConfirmLifetime?.Cancel();
            playerWindow?.Close();
            if (!ReferenceEquals(VideoHost.Content, nextPage?.Session.MediaView))
                VideoHost.Content = null;
            if (boundPage is not null) boundPage.Session.PlayerSettings.Changed -= UpdateDanmaku;
            ResetShortVideoTransitionState();
            ResetMetadataAnimations();
            metadataAnimatedTargetId = null;
            metadataHadDetails = false;
            boundPage = nextPage;
            comments.Bind(nextPage?.Session);
            if (nextPage is not null)
            {
                var store = nextPage.Session.PlayerSettings;
                store.Changed += UpdateDanmaku;
                DefaultRatePicker.Content = new FilmPlayerPreferencesView(store, rateOnly: true);
                UpdateDanmaku();
            }
            if (boundPage is not null && (IsLoaded || pip)) { boundPage.PropertyChanged += PageChanged; boundPage.Session.PropertyChanged += SessionChanged; boundPage.NoticeRequested += PlaybackNotice; }
            Bindings.Update();
            UpdateSourceSelections();
            if (boundPage is null) DetachMainInput(); else if (IsLoaded) AttachMainInput();
            controlsIdentity = null;
            controlsSynced = false;
            RestorePagePosition();
            RestoreDirectory();
            UpdateMedia();
        };
        Loaded += (_, _) =>
        {
            AttachMainInput();
            comments.Bind(boundPage?.Session);
            if (boundPage is not null)
            {
                boundPage.Session.PlayerSettings.Changed -= UpdateDanmaku;
                boundPage.Session.PlayerSettings.Changed += UpdateDanmaku;
                UpdateDanmaku();
            }
            if (boundPage is not null) { boundPage.PropertyChanged -= PageChanged; boundPage.Session.PropertyChanged -= SessionChanged; boundPage.NoticeRequested -= PlaybackNotice; boundPage.PropertyChanged += PageChanged; boundPage.Session.PropertyChanged += SessionChanged; boundPage.NoticeRequested += PlaybackNotice; }
            Bindings.Update(); UpdateSourceSelections(); UpdateMetadataPresentation(); UpdateCornerMask(); UpdateMedia();
        };
        Unloaded += (_, _) =>
        {
            if (IsLoaded) return;
            ResetShortVideoTransitionState();
            DetachMainInput();
            SetMediaInfoVisible(false);
            RememberPagePosition();
            if (!pip)
            {
                comments.Bind(null);
                if (boundPage is not null) boundPage.Session.PlayerSettings.Changed -= UpdateDanmaku;
                if (boundPage is not null) { boundPage.PropertyChanged -= PageChanged; boundPage.Session.PropertyChanged -= SessionChanged; boundPage.NoticeRequested -= PlaybackNotice; }
                blockConfirmLifetime?.Cancel();
                playerWindow?.Close();
                CancelPlayerInput(); VideoHost.Content = null;
            }
        };
        RegisterPropertyChangedCallback(VisibilityProperty, (_, _) =>
        {
            if (Visibility != Visibility.Visible) { RememberPagePosition(); SetMediaInfoVisible(false); }
            else { RestorePagePosition(); UpdateMedia(); }
        });
        PageScroll.SizeChanged += (_, _) => UpdateDirectoryHeight();
        ExtraMenuPanel.SizeChanged += (_, _) => { if (ExtraMenuPanel.Visibility == Visibility.Visible) PositionPlayerMenus(); };
        RightPill.SizeChanged += (_, _) => { if (ExtraMenuPanel.Visibility == Visibility.Visible) PositionPlayerMenus(); };
        RelatedItems.HorizontalOffsetCommitted += (_, offset) =>
        {
            if (!restoringPage && DesktopVisual.IsVisible(this) && boundPage is { } page)
                page.RecommendationOffset = offset;
        };
        PageScroll.ViewChanged += (_, _) =>
        {
            alignMask?.Invoke();
            if (!restoringPage && DesktopVisual.IsVisible(this) && boundPage is { } page)
                page.PageOffset = PageScroll.VerticalOffset;
        };
        BackdropImage.RegisterPropertyChangedCallback(ArtworkImage.HasImageProperty, (_, _) => { UpdateMetadataPresentation(); UpdateLogoPresentation(); });
        BackdropImage.RegisterPropertyChangedCallback(ArtworkImage.AspectRatioProperty, (_, _) => { UpdateMetadataPresentation(); UpdateLogoPresentation(); });
        LogoImage.RegisterPropertyChangedCallback(ArtworkImage.HasImageProperty, (_, _) => UpdateLogoPresentation());
        LogoImage.RegisterPropertyChangedCallback(ArtworkImage.AspectRatioProperty, (_, _) => UpdateLogoPresentation());
        ActualThemeChanged += (_, _) => { overviewLayout = null; UpdateMetadataPresentation(); UpdateMetadataLayout(); UpdateCornerMask(); };
        VideoHost.LostFocus += (_, _) => { if (playerWindow is null) VideoHost.IsTabStop = false; };
        InitializePlayerControls();
    }

    private void RememberPagePosition()
    {
        if (restoringPage || boundPage is not { } page) return;
        page.PageOffset = PageScroll.VerticalOffset;
        page.RecommendationOffset = RelatedItems.HorizontalOffset;
    }

    private void RestorePagePosition()
    {
        restoringPage = true;
        var page = boundPage;
        DispatcherQueue.TryEnqueue(() =>
        {
            if (!ReferenceEquals(page, boundPage)) return;
            PageScroll.ChangeView(null, page?.PageOffset ?? 0, null, true);
            if (RelatedItems is not null) RelatedItems.HorizontalOffset = page?.RecommendationOffset ?? 0;
            restoringPage = false;
        });
    }

    private void OnSizeChanged(object sender, SizeChangedEventArgs e)
    {
        UpdateCornerMask();
        UpdateShortVideoPendingOffsetOnResize();
    }

    private Task TogglePlaybackAsync(FilmPlaybackPage page)
    {
        if (page.Session.HasOutput || page.PlayerBusy || page.Session.IsTransitioning)
            return ExecuteAsync(page, page.Session.TogglePlaybackAsync, "播放操作失败");
        return page.CanPlay ? ExecuteAsync(page, page.Session.TogglePlaybackAsync, "播放操作失败") : Task.CompletedTask;
    }

    private readonly RichTextBlock overviewMeasure = new()
    {
        FontSize = 13, LineHeight = 22, LineStackingStrategy = LineStackingStrategy.BlockLineHeight,
        TextWrapping = TextWrapping.Wrap
    };
    private (string Text, double Width, bool Expanded)? overviewLayout;
    private (string Text, string? Label)? overviewPresentation;
    private Paragraph? overviewParagraph;
    private string? measuredTitle;
    private double titleNaturalWidth;
    private string? metadataAnimatedTargetId;
    private bool metadataHadDetails;
    private readonly SolidColorBrush metadataTitle = new(Colors.White);
    private readonly SolidColorBrush metadataMuted = DesktopVisual.Brush("#D9FFFFFF");
    private readonly LinearGradientBrush landscapeMetadataScrim = CreateMetadataScrim(compact: false, portrait: false);
    private readonly LinearGradientBrush portraitMetadataScrim = CreateMetadataScrim(compact: false, portrait: true);
    private readonly LinearGradientBrush compactMetadataScrim = CreateMetadataScrim(compact: true, portrait: true);

    private static LinearGradientBrush CreateMetadataScrim(bool compact, bool portrait)
    {
        var brush = new LinearGradientBrush { StartPoint = new Point(0, 0), EndPoint = new Point(0, 1) };
        if (compact)
        {
            brush.GradientStops.Add(new GradientStop { Color = Windows.UI.Color.FromArgb(0x00, 0x00, 0x00, 0x00), Offset = 0.00 });
            brush.GradientStops.Add(new GradientStop { Color = Windows.UI.Color.FromArgb(0x00, 0x00, 0x00, 0x00), Offset = 0.55 });
            brush.GradientStops.Add(new GradientStop { Color = Windows.UI.Color.FromArgb(0x4A, 0x00, 0x00, 0x00), Offset = 0.78 });
            brush.GradientStops.Add(new GradientStop { Color = Windows.UI.Color.FromArgb(0x99, 0x00, 0x00, 0x00), Offset = 1.00 });
        }
        else if (portrait)
        {
            brush.GradientStops.Add(new GradientStop { Color = Windows.UI.Color.FromArgb(0x00, 0x00, 0x00, 0x00), Offset = 0.00 });
            brush.GradientStops.Add(new GradientStop { Color = Windows.UI.Color.FromArgb(0x00, 0x00, 0x00, 0x00), Offset = 0.42 });
            brush.GradientStops.Add(new GradientStop { Color = Windows.UI.Color.FromArgb(0x38, 0x00, 0x00, 0x00), Offset = 0.64 });
            brush.GradientStops.Add(new GradientStop { Color = Windows.UI.Color.FromArgb(0x7A, 0x00, 0x00, 0x00), Offset = 0.82 });
            brush.GradientStops.Add(new GradientStop { Color = Windows.UI.Color.FromArgb(0xA8, 0x00, 0x00, 0x00), Offset = 1.00 });
        }
        else
        {
            brush.GradientStops.Add(new GradientStop { Color = Windows.UI.Color.FromArgb(0x00, 0x00, 0x00, 0x00), Offset = 0.00 });
            brush.GradientStops.Add(new GradientStop { Color = Windows.UI.Color.FromArgb(0x14, 0x00, 0x00, 0x00), Offset = 0.35 });
            brush.GradientStops.Add(new GradientStop { Color = Windows.UI.Color.FromArgb(0x4D, 0x00, 0x00, 0x00), Offset = 0.62 });
            brush.GradientStops.Add(new GradientStop { Color = Windows.UI.Color.FromArgb(0x8A, 0x00, 0x00, 0x00), Offset = 0.84 });
            brush.GradientStops.Add(new GradientStop { Color = Windows.UI.Color.FromArgb(0xB0, 0x00, 0x00, 0x00), Offset = 1.00 });
        }
        return brush;
    }

    private void ResetMetadataAnimations()
    {
        if (MetadataHeaderGroup is not null)
        {
            ElementCompositionPreview.SetIsTranslationEnabled(MetadataHeaderGroup, true);
            var headerVisual = ElementCompositionPreview.GetElementVisual(MetadataHeaderGroup);
            headerVisual.StopAnimation("Translation");
            headerVisual.Properties.InsertVector3("Translation", Vector3.Zero);
        }
        if (SingleLineMetadata is not null)
        {
            ElementCompositionPreview.SetIsTranslationEnabled(SingleLineMetadata, true);
            var metaVisual = ElementCompositionPreview.GetElementVisual(SingleLineMetadata);
            metaVisual.StopAnimation("Translation");
            metaVisual.StopAnimation("Opacity");
            metaVisual.Properties.InsertVector3("Translation", Vector3.Zero);
            metaVisual.Opacity = 1f;
        }
        if (OverviewScroll is not null)
        {
            ElementCompositionPreview.SetIsTranslationEnabled(OverviewScroll, true);
            var overviewVisual = ElementCompositionPreview.GetElementVisual(OverviewScroll);
            overviewVisual.StopAnimation("Translation");
            overviewVisual.StopAnimation("Opacity");
            overviewVisual.Properties.InsertVector3("Translation", Vector3.Zero);
            overviewVisual.Opacity = 1f;
        }
    }

    private void AnimateMetadataDetailsArrival(bool hasMeta, bool hasOverview, double width)
    {
        float deltaY = 0f;
        if (hasMeta) deltaY += 28f;
        if (hasOverview)
        {
            double overviewHeight = 66;
            if (width > 0)
            {
                OverviewScroll.Measure(new Size(width, 66));
                if (OverviewScroll.DesiredSize.Height > 0)
                    overviewHeight = Math.Min(66, OverviewScroll.DesiredSize.Height);
            }
            deltaY += (float)overviewHeight + 12f;
        }
        deltaY = Math.Min(120f, deltaY);
        if (deltaY <= 0.5f) return;

        ElementCompositionPreview.SetIsTranslationEnabled(MetadataHeaderGroup, true);
        var headerVisual = ElementCompositionPreview.GetElementVisual(MetadataHeaderGroup);
        headerVisual.StopAnimation("Translation");
        var compositor = headerVisual.Compositor;
        var easing = compositor.CreateCubicBezierEasingFunction(new Vector2(.22f, 1f), new Vector2(.36f, 1f));
        var duration = TimeSpan.FromMilliseconds(240);

        using var headerAnim = compositor.CreateVector3KeyFrameAnimation();
        headerAnim.InsertKeyFrame(0f, new Vector3(0, deltaY, 0));
        headerAnim.InsertKeyFrame(1f, Vector3.Zero, easing);
        headerAnim.Duration = duration;
        headerVisual.StartAnimation("Translation", headerAnim);

        if (hasMeta) AnimateDetailElement(SingleLineMetadata, compositor, easing, duration);
        if (hasOverview) AnimateDetailElement(OverviewScroll, compositor, easing, duration);
    }

    private static void AnimateDetailElement(UIElement element, Compositor compositor, CompositionEasingFunction easing, TimeSpan duration)
    {
        ElementCompositionPreview.SetIsTranslationEnabled(element, true);
        var visual = ElementCompositionPreview.GetElementVisual(element);
        visual.StopAnimation("Translation");
        using var offsetAnim = compositor.CreateVector3KeyFrameAnimation();
        offsetAnim.InsertKeyFrame(0f, new Vector3(0, 16f, 0));
        offsetAnim.InsertKeyFrame(1f, Vector3.Zero, easing);
        offsetAnim.Duration = duration;
        using var opacityAnim = compositor.CreateScalarKeyFrameAnimation();
        opacityAnim.InsertKeyFrame(0f, 0f);
        opacityAnim.InsertKeyFrame(1f, 1f, easing);
        opacityAnim.Duration = duration;
        visual.StartAnimation("Translation", offsetAnim);
        visual.StartAnimation("Opacity", opacityAnim);
    }

    private void MetadataPanel_SizeChanged(object sender, SizeChangedEventArgs e) { UpdateMetadataLayout(); UpdateLogoPresentation(); }
    private void UpdateLogoPresentation()
    {
        LogoImage.DisplayIdentity = boundPage is { } p ? $"{p.TargetId}:logo" : "";
        string? address = boundPage?.Work?.Logo;
        if (string.IsNullOrWhiteSpace(address))
        {
            LogoImage.Address = ""; LogoImage.Visibility = Visibility.Collapsed; LogoImage.Opacity = 0;
            FilmTitle.Visibility = Visibility.Visible;
            return;
        }
        LogoImage.Address = address;
        LogoImage.Visibility = Visibility.Visible;
        bool ready = LogoImage.HasImage && LogoImage.AspectRatio > 0;
        if (!ready)
        {
            LogoImage.Width = 1; LogoImage.Height = 1; LogoImage.Opacity = 0;
            FilmTitle.Visibility = Visibility.Visible;
            return;
        }
        double maxWidth = Math.Clamp(MetadataPanel.ActualWidth - 40, 120, 320);
        double ratio = LogoImage.AspectRatio;
        double maxHeight = ratio < 1.5 ? 88d : 72d;
        double height = Math.Min(maxHeight, maxWidth / ratio);
        LogoImage.Width = Math.Max(1, height * ratio); LogoImage.Height = height;
        LogoImage.Opacity = 1; FilmTitle.Visibility = Visibility.Collapsed;
    }
    private void UpdateDanmakuSafeInsets()
    {
        double top = shortVideoMode ? (ShortVideoTop.ActualHeight > 0 ? ShortVideoTop.ActualHeight : 64) + 6
            : IsFullscreenActive ? 60 : 16;
        double bottom = shortVideoMode ? (ShortVideoBottom.ActualHeight > 0 ? ShortVideoBottom.ActualHeight : 86) + 8
            : (ControlBar.ActualHeight > 0 ? ControlBar.ActualHeight : 82) + 8;
        comments.SetSafeInsets(top, bottom);
    }

    private void UpdateMetadataPresentation()
    {
        bool hasImage = BackdropImage.HasImage;
        bool hasDetails = boundPage?.HasSingleLineMetadata == true || boundPage?.HasOverview == true;
        bool isPortraitArtwork = hasImage &&
            (BackdropImage.AspectRatio > 0 ? BackdropImage.AspectRatio < 1.0 : boundPage?.IsFallbackPosterBackdrop == true);
        MetadataScrim.Visibility = hasImage ? Visibility.Visible : Visibility.Collapsed;
        if (hasImage)
        {
            var targetScrim = !hasDetails ? compactMetadataScrim
                : isPortraitArtwork ? portraitMetadataScrim : landscapeMetadataScrim;
            if (!ReferenceEquals(MetadataScrim.Background, targetScrim))
                MetadataScrim.Background = targetScrim;
        }
        MetadataContent.RequestedTheme = hasImage ? ElementTheme.Dark : ElementTheme.Default;
        MetadataContent.VerticalAlignment = VerticalAlignment.Bottom;
        if (overviewParagraph is not null) foreach (var link in overviewParagraph.Inlines.OfType<Hyperlink>()) link.Foreground = OverviewLinkBrush;
        if (hasImage) { FavoriteButton.Foreground = metadataTitle; FavoriteButton.Background = favoriteHeroBackground; FavoriteButton.BorderBrush = favoriteHeroBorder; FavoriteButton.BorderThickness = new Thickness(1); }
        else { FavoriteButton.ClearValue(Control.ForegroundProperty); FavoriteButton.ClearValue(Control.BackgroundProperty); FavoriteButton.ClearValue(Control.BorderBrushProperty); FavoriteButton.BorderThickness = new Thickness(0); }
        var text = hasImage ? metadataTitle : (Brush)DesktopVisual.Resource(this, "MeowFilm.Brush.Text");
        var muted = hasImage ? metadataMuted : (Brush)DesktopVisual.Resource(this, "MeowFilm.Brush.Muted");
        FilmTitle.Foreground = text;
        SingleLineMetadata.Foreground = OverviewRichText.Foreground = muted;
        UpdateLogoPresentation();
        UpdateMetadataLayout();
    }

    private void UpdateMetadataLayout()
    {
        if (boundPage is not { } page) return;
        bool hasMeta = page.HasSingleLineMetadata;
        bool hasOverview = page.HasOverview;
        bool hasDetails = hasMeta || hasOverview;
        if (!string.Equals(metadataAnimatedTargetId, page.TargetId, StringComparison.Ordinal))
        {
            ResetMetadataAnimations();
            metadataAnimatedTargetId = page.TargetId;
            metadataHadDetails = hasDetails;
        }

        SingleLineMetadata.Visibility = hasMeta ? Visibility.Visible : Visibility.Collapsed;
        OverviewScroll.Visibility = hasOverview ? Visibility.Visible : Visibility.Collapsed;

        double width = Math.Max(0, MetadataPanel.ActualWidth - 40);
        if (width <= 0)
        {
            metadataHadDetails = hasDetails;
            return;
        }

        if (measuredTitle != page.Title)
        {
            var titleMeasure = new TextBlock { Text = page.Title, FontSize = 20, FontWeight = Microsoft.UI.Text.FontWeights.Normal, FontFamily = FilmTitle.FontFamily };
            titleMeasure.Measure(new Size(double.PositiveInfinity, double.PositiveInfinity));
            titleNaturalWidth = titleMeasure.DesiredSize.Width;
            measuredTitle = page.Title;
        }
        double titleSize = titleNaturalWidth > width ? Math.Clamp(20 * width / titleNaturalWidth, 15, 20) : 20;
        if (FilmTitle.FontSize != titleSize) FilmTitle.FontSize = titleSize;

        if (hasOverview)
        {
            OverviewScroll.Height = double.NaN;
            OverviewScroll.MinHeight = 0;
            OverviewScroll.MaxHeight = page.OverviewExpanded ? Math.Max(66, MetadataPanel.ActualHeight - 180) : 66;
            OverviewScroll.VerticalScrollBarVisibility = page.OverviewExpanded ? ScrollBarVisibility.Auto : ScrollBarVisibility.Disabled;
            var key = (page.Overview, width, page.OverviewExpanded);
            if (overviewLayout != key)
            {
                overviewLayout = key;
                overviewMeasure.FontFamily = OverviewRichText.FontFamily;
                bool Fits(string value, string? link)
                {
                    overviewMeasure.Blocks.Clear();
                    overviewMeasure.Blocks.Add(OverviewParagraph(value, link));
                    overviewMeasure.Measure(new Size(width, double.PositiveInfinity));
                    return overviewMeasure.DesiredSize.Height <= 66;
                }
                string content = page.Overview;
                string? suffix = null;
                if (page.OverviewExpanded) suffix = "收起";
                else if (!Fits(content, null))
                {
                    int[] boundaries = StringInfo.ParseCombiningCharacters(content);
                    int low = 0, high = boundaries.Length;
                    while (low < high)
                    {
                        int middle = (low + high + 1) / 2;
                        int end = middle == boundaries.Length ? content.Length : boundaries[middle];
                        if (Fits(content[..end] + "… ", "更多")) low = middle;
                        else high = middle - 1;
                    }
                    content = content[..(low == boundaries.Length ? content.Length : boundaries[low])] + "… ";
                    suffix = "更多";
                }
                if (overviewPresentation is { } previous && previous.Text == content && previous.Label == suffix)
                {
                    if (overviewParagraph is not null)
                        foreach (var link in overviewParagraph.Inlines.OfType<Hyperlink>())
                        { link.Foreground = OverviewLinkBrush; link.FontWeight = Microsoft.UI.Text.FontWeights.Normal; }
                }
                else
                {
                    overviewPresentation = (content, suffix);
                    if (overviewParagraph is null)
                    {
                        overviewParagraph = OverviewParagraph(content, suffix);
                        OverviewRichText.Blocks.Add(overviewParagraph);
                    }
                    else
                    {
                        var firstRun = overviewParagraph.Inlines.FirstOrDefault() as Run;
                        if (firstRun is null) overviewParagraph.Inlines.Insert(0, new Run { Text = content });
                        else firstRun.Text = content;
                        var link = overviewParagraph.Inlines.OfType<Hyperlink>().FirstOrDefault();
                        if (suffix is null)
                        {
                            if (link is not null) overviewParagraph.Inlines.Remove(link);
                        }
                        else if (link is not null)
                        {
                            var linkRun = link.Inlines.FirstOrDefault() as Run;
                            if (linkRun is null) link.Inlines.Add(new Run { Text = suffix });
                            else linkRun.Text = suffix;
                        }
                        else
                        {
                            var next = new Hyperlink { UnderlineStyle = UnderlineStyle.None, Foreground = OverviewLinkBrush, FontWeight = Microsoft.UI.Text.FontWeights.Normal };
                            next.Inlines.Add(new Run { Text = suffix });
                            next.Click += (_, _) => boundPage?.ToggleOverview();
                            overviewParagraph.Inlines.Add(next);
                        }
                    }
                }
            }
        }

        if (!metadataHadDetails && hasDetails && IsLoaded && !shortVideoLayoutActive)
            AnimateMetadataDetailsArrival(hasMeta, hasOverview, width);
        metadataHadDetails = hasDetails;
    }

    private Paragraph OverviewParagraph(string text, string? label)
    {
        var paragraph = new Paragraph();
        paragraph.Inlines.Add(new Run { Text = text });
        if (label is not null)
        {
            var link = new Hyperlink
            {
                UnderlineStyle = UnderlineStyle.None,
                Foreground = OverviewLinkBrush, FontWeight = Microsoft.UI.Text.FontWeights.Normal
            };
            link.Inlines.Add(new Run { Text = label });
            link.Click += (_, _) => boundPage?.ToggleOverview();
            paragraph.Inlines.Add(link);
        }
        return paragraph;
    }

    private void PlayerFrame_SizeChanged(object sender, SizeChangedEventArgs e) => UpdateCornerMask();
    private (double Width, double Height)? cornerSize;

    private Action? alignMask;
    private void UpdateCornerMask()
    {
        PlayerCornerMask.Visibility = playerWindow is null && !shortVideoMode ? Visibility.Visible : Visibility.Collapsed;
        if (playerWindow is not null || shortVideoMode || PlayerFrame.ActualWidth <= 0 || PlayerFrame.ActualHeight <= 0) return;
        double w = PlayerFrame.ActualWidth, h = PlayerFrame.ActualHeight;
        if (cornerSize != (w, h))
        {
            cornerSize = (w, h);
            const double r = 12;
            string geometry = FormattableString.Invariant($"M0,0 H{r} A{r},{r} 0 0 0 0,{r} Z M{w-r},0 H{w} V{r} A{r},{r} 0 0 0 {w-r},0 Z M{w},{h-r} V{h} H{w-r} A{r},{r} 0 0 0 {w},{h-r} Z M{r},{h} H0 V{h-r} A{r},{r} 0 0 0 {r},{h} Z");
            PlayerCornerMask.Data = DesktopVisual.Geometry(geometry);
        }
        alignMask = null;
        for (DependencyObject? ancestor = VisualTreeHelper.GetParent(PlayerSlot); ancestor is not null; ancestor = VisualTreeHelper.GetParent(ancestor))
        {
            Brush? background = ancestor switch
            {
                Panel panel => panel.Background,
                Border border => border.Background,
                Control control => control.Background,
                _ => null
            };
            if (background is SolidColorBrush { Color.A: > 0 } solid)
            {
                PlayerCornerMask.Fill = solid;
                return;
            }
            if (background is LinearGradientBrush gradient && ancestor is FrameworkElement root)
            {
                Point offset = default;
                Point Start(Point point) => gradient.MappingMode == BrushMappingMode.RelativeToBoundingBox
                    ? new Point((point.X * root.ActualWidth - offset.X) / w, (point.Y * root.ActualHeight - offset.Y) / h)
                    : new Point((point.X - offset.X) / w, (point.Y - offset.Y) / h);
                var aligned = new LinearGradientBrush
                {

                    MappingMode = BrushMappingMode.RelativeToBoundingBox, SpreadMethod = gradient.SpreadMethod,
                    Opacity = gradient.Opacity
                };
                foreach (var stop in gradient.GradientStops)
                    aligned.GradientStops.Add(new GradientStop { Color = stop.Color, Offset = stop.Offset });
                alignMask = () =>
                {
                    offset = PlayerFrame.TransformToVisual(root).TransformPoint(new Point());
                    aligned.StartPoint = Start(gradient.StartPoint);
                    aligned.EndPoint = Start(gradient.EndPoint);
                };
                alignMask();
                PlayerCornerMask.Fill = aligned;
                return;
            }
        }
    }

    private async void LoadEpisodes_Click(object sender, RoutedEventArgs args)
    {
        if (boundPage is { } page) await ExecuteAsync(page, page.LoadMoreEpisodesAsync, "加载更多选集失败");
    }

    private void HorizontalLayout_Click(object sender, RoutedEventArgs e)
    {
        if (DataContext is not FilmPlaybackPage page) return;
        page.SetListLayout(false);
    }

    private void SessionChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (!ReferenceEquals(sender, boundPage?.Session)) return;
        switch (e.PropertyName)
        {
            case nameof(FilmPlaybackSession.CurrentUrl):
                string nextUrl = boundPage?.Session.CurrentUrl ?? "";
                if (!string.Equals(nextUrl, mediaInfoLastUrl, StringComparison.Ordinal))
                { mediaInfoLastUrl = nextUrl; urlLayoutKey = ""; mediaInfoExpanded = false; }
                if (MediaInfoPanel.Visibility == Visibility.Visible)
                { UpdateMediaInfo(); UpdateMediaInfoUrlLayout(); }
                break;
            case nameof(FilmPlaybackSession.PlaybackProgress):
                RecordUiProgressUpdate();
                UpdatePlayerProgress();
                break;
            case nameof(FilmPlaybackSession.ExecutionError):
            case nameof(FilmPlaybackSession.SwitchFeedbackKind):
            case nameof(FilmPlaybackSession.SwitchFeedbackText):
            case nameof(FilmPlaybackSession.SwitchFeedbackCanCancel):
            case nameof(FilmPlaybackSession.DesiredPlaying):
                UpdatePlayerState();
                break;
            case nameof(FilmPlaybackSession.PlaybackMedia):
                boundPage?.SyncPlaying();
                UpdateControlSelections();
                RecordUiFullMediaUpdate();
                UpdateMedia();
                break;
        }
    }

    private void SetShortVideoLayout(bool enabled)
    {
        wheelDeltaAccumulator = 0;
        ClosePlayerMenus(animateSettings: false);
        if (enabled)
        {
            var picture = Microsoft.UI.Xaml.Hosting.ElementCompositionPreview.GetElementVisual(VideoPicture);
            picture.Clip ??= picture.Compositor.CreateInsetClip();
            shortVideoScrollOffset = PageScroll.VerticalOffset;
            shortVideoLayoutActive = true;
            PageScroll.Visibility = Visibility.Collapsed;
            ShortVideoStage.Visibility = Visibility.Visible;
            if (ReferenceEquals(PlayerSlot.Child, PlayerFrame)) PlayerSlot.Child = null;
            if (!ShortVideoStage.Children.Contains(PlayerFrame)) ShortVideoStage.Children.Add(PlayerFrame);
            PlayerFrame.HorizontalAlignment = HorizontalAlignment.Stretch;
            PlayerFrame.VerticalAlignment = VerticalAlignment.Stretch;
            boundPage?.Session.VideoStage.SetShortVideoMode(playerWindow is null);
        }
        else
        {
            ResetShortVideoTransitionState();
            boundPage?.Session.VideoStage.SetShortVideoMode(false);
            shortVideoLayoutActive = false;
            if (ShortVideoStage.Children.Contains(PlayerFrame)) ShortVideoStage.Children.Remove(PlayerFrame);
            if (!ReferenceEquals(PlayerSlot.Child, PlayerFrame)) PlayerSlot.Child = PlayerFrame;
            ShortVideoStage.Visibility = Visibility.Collapsed;
            PageScroll.Visibility = Visibility.Visible;
            PlayerFrame.ClearValue(FrameworkElement.HorizontalAlignmentProperty);
            PlayerFrame.ClearValue(FrameworkElement.VerticalAlignmentProperty);
            restoringPage = true;
            PageScroll.ChangeView(null, shortVideoScrollOffset, null, true);
            restoringPage = false;
            UpdateSourceSelections();
            RestoreDirectory();
            boundPage?.DirectoryView?.SyncActiveEpisode();
            UpdateMetadataPresentation();
        }
        UpdateCornerMask();
    }

    private void PlaybackNotice(string message) => NoticeOutlet.Post(this, message, boundPage);

    private void PageChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (!ReferenceEquals(sender, boundPage)) return;
        string? name = e.PropertyName;
        if (name == nameof(FilmPlaybackPage.ReportFailed) && boundPage?.ReportFailed == true)
            NoticeOutlet.Post(this, "观看上报失败", boundPage);
        if (name == nameof(FilmPlaybackPage.ShortVideo) && playerWindow is null && boundPage is { } shortPage) SetShortVideoLayout(shortPage.ShortVideo);
        if (name is nameof(FilmPlaybackPage.CanTogglePlayback) or nameof(FilmPlaybackPage.PlayerStatusText)
            or nameof(FilmPlaybackPage.StatusText) or nameof(FilmPlaybackPage.PlayerPanVisible)
            or nameof(FilmPlaybackPage.PlayerQualityVisible) or nameof(FilmPlaybackPage.PlayerQualityLabel)
            or nameof(FilmPlaybackPage.PlayerSourceLabel) or nameof(FilmPlaybackPage.PlayerPanLabel)
            or nameof(FilmPlaybackPage.ShowListLoading) or nameof(FilmPlaybackPage.ShowListMessage)
            or nameof(FilmPlaybackPage.ListStatus) or nameof(FilmPlaybackPage.ListMessage)
            or nameof(FilmPlaybackPage.PlayerBuffering) or nameof(FilmPlaybackPage.PlayerStatusVisible))
            return;
        if (!shortVideoLayoutActive &&
            (string.IsNullOrEmpty(name) || name is nameof(FilmPlaybackPage.Sources) or nameof(FilmPlaybackPage.Lines)
                or nameof(FilmPlaybackPage.Episodes) or nameof(FilmPlaybackPage.Candidates)
                or nameof(FilmPlaybackPage.ShowEpisodeList) or nameof(FilmPlaybackPage.IsListLayout)
                or nameof(FilmPlaybackPage.Seasons) or nameof(FilmPlaybackPage.EpisodeRanges)))
        {
            UpdateSourceSelections();
            if (directory is { } dialog && boundPage is { } page)
            {
                if (dialog.IsCurrent(page)) dialog.RefreshCurrent();
                else { dialog.Hide(); directory = null; }
            }
            RestoreDirectory();
            boundPage?.DirectoryView?.SyncActiveEpisode();
        }
        UpdateMedia();
        if (MediaInfoPanel.Visibility == Visibility.Visible) UpdateMediaInfo();
    }

    private void RestoreDirectory()
    {
        bool showingList = boundPage?.ShowEpisodeList == true;
        bool changedLayout = showingList != shownList;
        shownList = showingList;
        bool changedDirectory = !ReferenceEquals(shownDirectory, boundPage?.EpisodeDirectory);
        if (!changedLayout && !changedDirectory) return;
        if (changedDirectory)
        {
            shownDirectory = boundPage?.EpisodeDirectory;
            DirectoryHost.Children.Clear();
            episodeList = null;
            if (shownDirectory is { } selected && boundPage is { } page)
            {
                if (page.DirectoryView is not { } view)
                {
                    view = new FilmEpisodeDirectoryView(page, selected);
                    view.EpisodeActivated += async episode =>
                    {
                        if (boundPage is { } current)
                            await ExecuteAsync(current, () => current.SelectEpisodeAsync(episode));
                    };
                    view.CandidateActivated += async candidate =>
                    {
                        if (boundPage is { } current)
                            await ExecuteAsync(current, () => current.SelectCandidateAsync(candidate.Id), "候选播放失败");
                    };
                    view.ToggleCurrentPlaybackRequested += async () =>
                    {
                        if (boundPage is { } current)
                            await TogglePlaybackAsync(current);
                    };
                    view.VisibleEpisodeNumberChanged += OnVisibleEpisodeNumberChanged;
                    page.DirectoryView = view;
                }
                else
                {
                    view.BindPage(page);
                }
                DirectoryHost.Children.Add(view);
                episodeList = view.EpisodeListControl;
            }
        }
        UpdateDirectoryHeight();
        if (changedLayout) boundPage?.DirectoryView?.SyncActiveEpisode(force: true);
    }

    private void UpdateDirectoryHeight()
    {
        if (episodeList is { Visibility: Visibility.Visible } list && Math.Abs(list.MaxHeight - PageScroll.ActualHeight) >= 1)
            list.MaxHeight = PageScroll.ActualHeight;
    }

    private void UpdateMedia()
    {
        if (controlsIdentity != boundPage?.Session.MediaIdentity) { pictureClickTimer.Stop(); pendingClickPage = null; }
        if (boundPage is not { } page)
        {
            if (!controlsSynced) { controlsSynced = true; UpdateControlSelections(); }
            return;
        }
        TryCompletePendingShortVideoFirstFrame(page);
        if (!controlsSynced || controlsIdentity != page.Session.MediaIdentity)
        {
            controlsSynced = true;
            controlsIdentity = page.Session.MediaIdentity;
            ClosePlayerMenus(animateSettings: false);
            CancelSeek();
            UpdateControlSelections();
        }
        // Mount the stable 3-slot composition stage in VideoHost while keeping PlayerOverlay permanently at VideoPicture top-level.
        if (pip ? !page.Session.OwnsNativeMedia && !page.PlayerBusy : !IsLoaded)
        {
            VideoHost.Content = null;
            if (!pip && !page.CanPlay) playerWindow?.Close();
        }
        else
        {
            if (!ReferenceEquals(VideoHost.Content, page.Session.MediaView)) VideoHost.Content = page.Session.MediaView;
        }
        UpdatePlayerState();
        if (MediaInfoPanel.Visibility == Visibility.Visible) UpdateMediaInfo();
    }
    private void UpdateControlSelections()
    {
        selectingControl = true;
        try
        {
            double rate = boundPage?.Session.PlaybackRate ?? 1;
            foreach (var button in RateBox.Children.OfType<Button>())
            {
                bool selected = button.Tag is string value && double.Parse(value, CultureInfo.InvariantCulture) == rate;
                SetPlayerButtonActive(button, selected);
                if (selected) { button.Background = danmakuSelectedBackground; button.Foreground = playerActiveForeground; }
                AutomationProperties.SetItemStatus(button, selected ? "已选中" : "");
            }
            foreach (var button in AspectBox.Children.OfType<Button>())
            {
                string? value = button.Tag as string;
                bool selected = string.Equals(value, boundPage?.Session.PlaybackAspect ?? "default", StringComparison.Ordinal);
                SetPlayerButtonActive(button, selected);
                if (selected) { button.Background = danmakuSelectedBackground; button.Foreground = playerActiveForeground; }
                AutomationProperties.SetItemStatus(button, selected ? "已选中" : "");
            }
            ShortVideoRateButton.Content = rate.ToString("0.##", CultureInfo.InvariantCulture) + "×";
        }
        finally { selectingControl = false; }
    }

    private async Task ExecuteAsync(FilmPlaybackPage page, Func<Task> operation, string failure = "操作失败，请重试")
    {
        try { await operation(); }
        catch (OperationCanceledException) { }
        catch (Exception error)
        {
            if (FilmPlaybackError.Code(error) == "STALE_SESSION" &&
                (!ReferenceEquals(boundPage, page) || !page.HasExecution)) return;
            if (ReferenceEquals(boundPage, page) && !FilmPlaybackError.IsCancelled(error))
                NoticeOutlet.Post(this, FilmPlaybackError.Message(error, failure));
        }
    }

    private Task ActAsync(string action, object? parameters = null, string failure = "操作失败，请重试") =>
        DataContext is FilmPlaybackPage page ? ExecuteAsync(page, () => page.Session.CommandAsync(action, parameters), failure) : Task.CompletedTask;
    private async void PauseOrResume_Click(object sender, RoutedEventArgs e)
    {
        pictureClickTimer.Stop(); pendingClickPage = null;
        ShowPlayerControls();
        if (DataContext is FilmPlaybackPage page) await TogglePlaybackAsync(page);
    }
    private async void Previous_Click(object sender, RoutedEventArgs e)
    {
        if (DataContext is FilmPlaybackPage page) await ExecuteAsync(page, () => page.Session.StepAsync(page, false), "操作失败，请重试");
    }
    private async void Next_Click(object sender, RoutedEventArgs e)
    {
        if (DataContext is FilmPlaybackPage page) await ExecuteAsync(page, () => page.Session.StepAsync(page, true), "操作失败，请重试");
    }
    private async void Switch_Click(object sender, RoutedEventArgs e)
    {

        if (boundPage is { } page && !page.PlayerActionPending("switch"))
            await ExecuteAsync(page, () => page.Session.SwitchSourceAsync(page), "操作失败，请重试");
    }
    private async void Block_Click(object sender, RoutedEventArgs e)
    {
        if (DataContext is not FilmPlaybackPage { CanBlockAttempt: true } page || blockConfirmLifetime is not null) return;
        string? occurrenceId = page.Session.BlockOccurrenceId;
        if (string.IsNullOrEmpty(occurrenceId)) return;
        using var cts = new CancellationTokenSource();
        blockConfirmLifetime = cts;
        var request = new DesktopDialogRequest
        {
            Title = "错源",
            Message = string.IsNullOrEmpty(page.Title)
                ? "屏蔽当前片源并尝试切换其他片源？"
                : $"屏蔽《{page.Title}》当前片源并尝试切换其他片源？",
            PrimaryButtonText = "屏蔽并换源",
            CloseButtonText = "取消",
            DefaultButton = DesktopDialogDefaultButton.Close
        };
        bool confirmed;
        try
        {
            confirmed = await DesktopModalHost.ShowDialogAsync(PlayerOverlay, request, cts.Token) == DesktopDialogResult.Primary;
        }
        catch (OperationCanceledException) { return; }
        finally { if (ReferenceEquals(blockConfirmLifetime, cts)) blockConfirmLifetime = null; }
        if (!confirmed || !ReferenceEquals(boundPage, page)) return;
        await ExecuteAsync(page, () => page.Session.BlockSourceAsync(page, occurrenceId, false), "片源屏蔽保存失败");
    }
    private void Pan_Click(object sender, RoutedEventArgs e)
    {

        if (boundPage is { } page && sender is Button button)
            ShowMenu(button, page.PlayerPanOptions, "pan");
    }
    private void Quality_Click(object sender, RoutedEventArgs e)
    {

        if (boundPage is { } page && sender is Button button)
            ShowMenu(button, page.PlayerQualityOptions, "quality");
    }
    private void ShowMenu(Button button, IReadOnlyList<FilmPlayerOption> options, string action)
    {
        if (boundPage is not { } page || options.Count == 0) return;
        bool opening = extraMenuAnchor != button || ExtraMenuPanel.Visibility != Visibility.Visible;
        ClosePlayerMenus();
        if (!opening) { ShowPlayerControls(); return; }
        extraMenuAnchor = button;
        foreach (var choice in options)
        {
            var item = new Button
            {
                Content = choice.Label,
                Tag = choice,
                Style = (Style)Application.Current.Resources["Film.PlayerMenuOption"],
                Margin = new Thickness(0)
            };
            SetPlayerButtonActive(item, choice.IsSelected);
            AutomationProperties.SetName(item, choice.Label);
            AutomationProperties.SetItemStatus(item, choice.IsSelected ? "已选中" : "");
            item.Click += async (_, _) =>
            {
                ClosePlayerMenus();
                if (ReferenceEquals(boundPage, page) && !choice.IsSelected && !page.PlayerActionPending(action, choice.Value))
                    await ExecuteAsync(page, () => action == "pan"
                        ? page.Session.ChangePanAsync(page, choice.Value) : page.Session.ChangeQualityAsync(page, choice.Value));
            };
            ExtraMenuItems.Children.Add(item);
        }
        ExtraMenuPanel.Visibility = Visibility.Visible; playerPopoverKind = PlayerPopoverKind.Extra;
        SetPlayerButtonActive(button, true);
        AutomationProperties.SetItemStatus(button, "已展开");
        PositionPlayerMenus();
        ShowPlayerControls();
    }
    private async void Favorite_Changed(object sender, RoutedEventArgs e)
    {
        if (DataContext is not FilmPlaybackPage { CanFavorite: true } page) return;
        await ExecuteAsync(page, page.ToggleFavoriteAsync, "收藏保存失败");
    }
    private async void Preview_Click(object sender, RoutedEventArgs e)
    {
        if (sender is not CheckBox box) return;
        await ActAsync("preview", new { enabled = box.IsChecked == true }, "点映设置保存失败");
    }
    private async void ShortVideo_Click(object sender, RoutedEventArgs e)
    {
        if (sender is not ToggleButton box || Page?.HasExecution != true) return;
        controlsHovered = false;
        ClosePlayerMenus();
        await ActAsync("shortvideo", new { enabled = box.IsChecked == true });
    }
    private void Volume_Changed(object sender, RangeBaseValueChangedEventArgs e)
    {
        if (boundPage is not { Session.HasOutput: true } page) return;
        int next = (int)Math.Round(e.NewValue);
        if (page.Session.Volume != next) page.Session.Volume = next;
    }
    private void UpdateSourceSelections()
    {
        projectingSources = true;
        try
        {
            SourcePicker.Bind(boundPage);
            if (!ReferenceEquals(LinePicker.ItemsSource, boundPage?.Lines)) LinePicker.ItemsSource = boundPage?.Lines;
            LinePicker.SelectedItem = boundPage?.SelectedLine;
        }
        finally { projectingSources = false; }
    }
    private async void Line_Changed(object sender, SelectionChangedEventArgs e)
    {
        if (!projectingSources && DataContext is FilmPlaybackPage { Applying: false } page &&
            LinePicker.SelectedItem is FilmSelection value && value != page.SelectedLine)
        {
            try { await ExecuteAsync(page, () => page.BrowseLineAsync(value), "线路加载失败"); }
            finally { UpdateSourceSelections(); }
        }
    }
    private async void Season_Click(object sender, RoutedEventArgs e)
    {
        if (DataContext is not FilmPlaybackPage page || sender is not ToggleButton { Tag: FilmSelection item } button) return;
        try
        {
            if (item.Season != page.SelectedSeason?.Season)
                await ExecuteAsync(page, () => page.BrowseSeasonAsync(item), "季度加载失败");
        }
        finally { }
    }
    private void Range_Click(object sender, RoutedEventArgs e)
    {
        if (sender is not ToggleButton { Tag: FilmEpisodeRange item } button || boundPage is not { } page) return;
        page.SetVisibleEpisodeRange(item);
        button.IsChecked = item.IsSelected;
        ScrollRangeIntoView(item);
        page.DirectoryView?.ScrollToEpisodeRange(item);
    }

    private void OnVisibleEpisodeNumberChanged(int? episodeNumber)
    {
        if (boundPage is not { HasEpisodeRanges: true } page) return;
        if (page.SetVisibleEpisodeRangeByNumber(episodeNumber) is { } range)
            ScrollRangeIntoView(range);
    }

    private void ScrollRangeIntoView(FilmEpisodeRange range)
    {
        if (EpisodeNavScroll is null || boundPage is not { } page || !DesktopVisual.IsVisible(EpisodeNavScroll)) return;
        int index = -1;
        for (int i = 0; i < page.EpisodeRanges.Count; i++)
        {
            if (page.EpisodeRanges[i] == range) { index = i; break; }
        }
        if (index < 0) return;
        if (RangePicker.ContainerFromIndex(index) is FrameworkElement container && container.ActualWidth > 0)
        {
            double viewWidth = EpisodeNavScroll.ViewportWidth;
            if (viewWidth <= 0) return;
            var point = container.TransformToVisual(EpisodeNavScroll).TransformPoint(new Point(0, 0));
            double itemLeft = EpisodeNavScroll.HorizontalOffset + point.X;
            double itemRight = itemLeft + container.ActualWidth;
            double visibleLeft = EpisodeNavScroll.HorizontalOffset;
            double visibleRight = visibleLeft + viewWidth;
            if (itemLeft < visibleLeft)
                EpisodeNavScroll.ChangeView(Math.Max(0, itemLeft - 12), null, null, false);
            else if (itemRight > visibleRight)
                EpisodeNavScroll.ChangeView(Math.Min(EpisodeNavScroll.ScrollableWidth, itemRight - viewWidth + 12), null, null, false);
        }
    }
    private async void Directory_Click(object sender, RoutedEventArgs e)
    {
        if (DataContext is not FilmPlaybackPage { CanBrowseRaw: true } page || directory is not null) return;
        FilmDirectoryDialogView? dialog = null;
        try
        {
            dialog = new FilmDirectoryDialogView(this, page);
            directory = dialog;
            await dialog.ShowAsync();
        }
        catch (OperationCanceledException) { }
        catch (Exception error)
        {
            if (ReferenceEquals(boundPage, page) && !FilmPlaybackError.IsCancelled(error))
                NoticeOutlet.Post(this, FilmPlaybackError.Message(error, "原始目录打开失败"));
        }
        finally { if (dialog is not null && ReferenceEquals(directory, dialog)) directory = null; }
    }
    private void Seek_Begin(object? sender, EventArgs e) => BeginSeek((SeekBar)sender!);
    private void BeginSeek(SeekBar slider)
    {
        if (boundPage is not { Session.CanSeek: true } page) return;
        seekingPage = page; seekingIdentity = page.Session.MediaIdentity; seekingSlider = slider;
        ShowPlayerControls(); PreviewSeek(page, slider.Value);
    }
    private async void Seek_End(object? sender, EventArgs e) => await CommitSeekAsync(sender!);
    private async Task CommitSeekAsync(object sender)
    {
        if (seekingPage is not { } page || seekingSlider is not { } slider || !ReferenceEquals(sender, slider)) return;
        double target = slider.Value;
        bool current = ReferenceEquals(page, boundPage) && page.Session.MediaIdentity == seekingIdentity;
        seekingPage = null; seekingSlider = null; seekingIdentity = null;
        if (current) await ExecuteAsync(page, () => page.Session.SeekAsync(target), "跳转失败");
        UpdatePlayerProgress(); ShowPlayerControls();
    }
    private void Seek_Cancelled(object? sender, EventArgs e) { if (ReferenceEquals(sender, seekingSlider)) CancelSeek(); }
    private void CancelSeek()
    {
        var slider = seekingSlider;
        seekingPage = null; seekingSlider = null; seekingIdentity = null;
        slider?.CancelScrub();
        UpdatePlayerProgress();
    }
    private void Seek_Preview(object sender, RangeBaseValueChangedEventArgs e)
    { if (seekingPage is { } page && ReferenceEquals(sender, seekingSlider)) PreviewSeek(page, e.NewValue); }
    private void PreviewSeek(FilmPlaybackPage page, double position) => PlayerTime.Text = ShortVideoTime.Text = $"{FilmJson.Time(position)} / {FilmJson.Time(page.Session.Duration)}";
    private async void RateOption_Click(object sender, RoutedEventArgs e)
    {
        if (selectingControl || DataContext is not FilmPlaybackPage { Session.HasOutput: true } page ||
            sender is not Button { Tag: string text }) return;
        string? identity = page.Session.MediaIdentity;
        try
        {
            await page.Session.RateAsync(double.Parse(text, CultureInfo.InvariantCulture));
            if (ReferenceEquals(page, boundPage) && identity == page.Session.MediaIdentity)
                UpdateControlSelections();
        }
        catch (Exception error)
        {
            if (!ReferenceEquals(page, boundPage) || identity != page.Session.MediaIdentity) return;
            if (!FilmPlaybackError.IsCancelled(error)) NoticeOutlet.Post(this, FilmPlaybackError.Message(error, "倍速设置失败"));
        }
    }
    private async void AspectOption_Click(object sender, RoutedEventArgs e)
    {
        if (selectingControl || DataContext is not FilmPlaybackPage { Session.HasOutput: true } page ||
            sender is not Button { Tag: string tag }) return;
        string? value = tag == "default" ? null : tag;
        string? identity = page.Session.MediaIdentity;
        try
        {
            await page.Session.AspectAsync(value);
            if (ReferenceEquals(page, boundPage) && identity == page.Session.MediaIdentity)
                UpdateControlSelections();
        }
        catch (Exception error)
        {
            if (!ReferenceEquals(page, boundPage) || identity != page.Session.MediaIdentity) return;
            if (!FilmPlaybackError.IsCancelled(error)) NoticeOutlet.Post(this, FilmPlaybackError.Message(error, "比例设置失败"));
        }
    }
    private void ExitFullscreen_Click(object sender, RoutedEventArgs e)
    {
        if (IsFullscreenActive) playerWindow?.Close();
    }
    private void Fullscreen_Click(object sender, RoutedEventArgs e) { ToggleFullscreen(); }
    private void Pip_Click(object sender, RoutedEventArgs e)
    {

        if (playerWindow is not null && pip) playerWindow.Close(); else OpenPlayerWindow(true);
    }
    private void ToggleFullscreen()
    {
        if (playerWindow is not null && !pip) playerWindow.Close(); else OpenPlayerWindow(false);
    }
    private void OpenPlayerWindow(bool pictureInPicture)
    {
        if (boundPage is not { CanPlay: true } page || pictureInPicture && !page.Session.HasOutput) return;
        ResetShortVideoTransitionState();
        page.Session.VideoStage.SetShortVideoMode(false);
        ClosePlayerMenus(animateSettings: false); playerWindow?.Close();
        Grid? host = null;
        FilmPlayerWindow? dialog = null;
        DesktopModalHost? modalHost = null;
        bool restored = false;
        void Restore()
        {
            if (restored) return;
            ResetShortVideoTransitionState();
            restored = true; ClosePlayerMenus(animateSettings: false); CancelPlayerInput();
            modalHost?.CloseAll(restoreFocus: false);
            if (host is not null) host.PreviewKeyDown -= PlayerWindow_KeyDown;
            host?.Children.Remove(PlayerFrame);
            VideoHost.IsTabStop = false;
            if (ShortVideoStage.Children.Contains(PlayerFrame)) ShortVideoStage.Children.Remove(PlayerFrame);
            if (boundPage?.ShortVideo == true)
            {
                if (!shortVideoLayoutActive) shortVideoScrollOffset = PageScroll.VerticalOffset;
                shortVideoLayoutActive = true;
                if (ReferenceEquals(PlayerSlot.Child, PlayerFrame)) PlayerSlot.Child = null;
                if (!ShortVideoStage.Children.Contains(PlayerFrame)) ShortVideoStage.Children.Add(PlayerFrame);
                ShortVideoStage.Visibility = Visibility.Visible;
                PageScroll.Visibility = Visibility.Collapsed;
                PlayerFrame.HorizontalAlignment = HorizontalAlignment.Stretch;
                PlayerFrame.VerticalAlignment = VerticalAlignment.Stretch;
                boundPage.Session.VideoStage.SetShortVideoMode(true);
            }
            else
            {
                bool restoreShortVideoOffset = shortVideoLayoutActive;
                shortVideoLayoutActive = false;
                boundPage?.Session.VideoStage.SetShortVideoMode(false);
                if (ReferenceEquals(PlayerSlot.Child, PlayerFrame)) PlayerSlot.Child = null;
                PlayerSlot.Child = PlayerFrame;
                ShortVideoStage.Visibility = Visibility.Collapsed;
                PageScroll.Visibility = Visibility.Visible;
                PlayerFrame.ClearValue(FrameworkElement.HorizontalAlignmentProperty);
                PlayerFrame.ClearValue(FrameworkElement.VerticalAlignmentProperty);
                if (restoreShortVideoOffset)
                {
                    restoringPage = true;
                    PageScroll.ChangeView(null, shortVideoScrollOffset, null, true);
                    restoringPage = false;
                    UpdateSourceSelections();
                    RestoreDirectory();
                    boundPage?.DirectoryView?.SyncActiveEpisode();
                }
            }
            page.Session.RetainOwner(page, null);
            if (dialog is not null && ReferenceEquals(playerWindow, dialog)) { playerWindow = null; pip = false; }
            if (!IsLoaded && boundPage is not null) { boundPage.PropertyChanged -= PageChanged; boundPage.Session.PropertyChanged -= SessionChanged; boundPage.NoticeRequested -= PlaybackNotice; }
            if (IsLoaded && boundPage is not null) AttachMainInput();
            UpdatePlayerWindowState(); UpdatePlayerState(); UpdateMetadataPresentation(); UpdateMedia(); ShowPlayerControls();
        }
        try
        {
            if (ReferenceEquals(PlayerSlot.Child, PlayerFrame)) PlayerSlot.Child = null;
            if (ShortVideoStage.Children.Contains(PlayerFrame)) ShortVideoStage.Children.Remove(PlayerFrame);
            host = new Grid { Background = new SolidColorBrush(Colors.Black), DataContext = page };
            host.Children.Add(PlayerFrame);
            dialog = new FilmPlayerWindow(host) { Title = page.Title, MinWidth = 380, MinHeight = 214 };
            trustedWindowRegistrar?.Invoke(dialog);
            modalHost = new DesktopModalHost { Style = DesktopVisual.TryAppStyle("MeowFilm.DialogHost") };
            host.Children.Add(modalHost);
            modalHost.Attach(dialog);
            host.PreviewKeyDown += PlayerWindow_KeyDown;
            if (pictureInPicture) dialog.Resize(640, 360);
            playerWindow = dialog; pip = pictureInPicture;
            UpdatePlayerWindowState();
            dialog.Closing += (_, _) => Restore();
            dialog.Closed += async (_, _) =>
            {
                Restore(); await ExecuteAsync(page, () => page.Session.EndRetainedOwnerAsync(page), "停止画中画失败");
            };
            dialog.Activate();
            dialog.AppWindow.SetPresenter(pictureInPicture ? AppWindowPresenterKind.CompactOverlay : AppWindowPresenterKind.FullScreen);
            VideoHost.IsTabStop = true; VideoHost.UseSystemFocusVisuals = false; VideoHost.Focus(FocusState.Programmatic);
            if (pictureInPicture) page.Session.RetainOwner(page, dialog);
            ShowPlayerControls();
        }
        catch (Exception error)
        {
            DebugLog.Error(DebugCategories.FilmPlayback, "player.window", "open.failed", error: error);
            Restore(); dialog?.Close(); NoticeOutlet.Post(this, "播放器窗口打开失败");
        }
    }
    private sealed class FilmPlayerWindow : DesktopWindow
    {
        internal FilmPlayerWindow(Grid root) { Content = root; AttachRoot(); }
    }
    private void ShortVideo_Tapped(object sender, TappedRoutedEventArgs e)
    {
        e.Handled = true;
        if (HasPlayerMenu) { ClosePlayerMenus(); ShowPlayerControls(); return; }
        SchedulePictureClick();
    }
    private async void ShortVideo_Wheel(object sender, PointerRoutedEventArgs e)
    {
        if (boundPage is not { ShortVideo: true }) return;
        var properties = e.GetCurrentPoint(sender as UIElement ?? PlayerOverlay).Properties;
        e.Handled = true;
        int delta = properties.MouseWheelDelta;
        if (properties.IsHorizontalMouseWheel || delta == 0) return;
        if (!shortVideoLayoutActive || playerWindow is not null || shortVideoDragging)
        {
            wheelDeltaAccumulator = 0;
            return;
        }
        if (wheelDeltaAccumulator != 0 && Math.Sign(wheelDeltaAccumulator) != Math.Sign(delta)) wheelDeltaAccumulator = 0;
        wheelDeltaAccumulator += delta;
        if (wheelDeltaAccumulator <= -120)
        {
            wheelDeltaAccumulator = 0;
            await AnimateShortVideoStepAsync(1);
        }
        else if (wheelDeltaAccumulator >= 120)
        {
            wheelDeltaAccumulator = 0;
            await AnimateShortVideoStepAsync(-1);
        }
    }

    private void ListLayout_Click(object sender, RoutedEventArgs e)
    {
        if (DataContext is FilmPlaybackPage page)
        {
            page.SetListLayout(true);
            ListLayout.IsChecked = page.IsListLayout;
        }
    }

    private void RelatedCard_Activated(object? sender, CatalogCardActivatedEventArgs e)
    {
        if (e.Item is IFilmCardDisplay item) RecommendationRequested?.Invoke(this, new(item.ToCard()));
    }

    internal bool DebugControlsVisible => PlayerChrome is not null && PlayerChrome.Visibility == Visibility.Visible && PlayerChrome.Opacity > 0.01 && (!shortVideoMode || ShortVideoChrome.Visibility == Visibility.Visible);
    internal bool IsSourcePickerOpen => SourcePicker.IsOpen;
    internal object DebugSourcePickerState => SourcePicker.BuildDebugState();
    internal bool DebugSetSourcePickerOpen(bool open) => SourcePicker.SetDebugOpen(open);
    internal Task<object> DebugClickSourcePickerRowAsync(string? sourceId, int? index, CancellationToken cancellationToken) =>
        SourcePicker.DebugClickRowAsync(sourceId, index, cancellationToken);
    internal Task<object> DebugClickSourcePickerLineAsync(string? sourceId, string? lineId, int? index, CancellationToken cancellationToken) =>
        SourcePicker.DebugClickInlineLineAsync(sourceId, lineId, index, cancellationToken);
    internal void DebugSelectEpisodeRange(FilmEpisodeRange range)
    {
        if (boundPage is not { } page) throw new InvalidOperationException("NO_ACTIVE_FILM_PAGE");
        page.SetVisibleEpisodeRange(range);
        ScrollRangeIntoView(range);
        page.DirectoryView?.ScrollToEpisodeRange(range);
    }

    internal string DebugActivePlayerPanel => MediaInfoPanel.Visibility == Visibility.Visible ? "info" : playerPopoverKind switch
    {
        PlayerPopoverKind.Settings => "settings", PlayerPopoverKind.Danmaku => "danmaku",
        PlayerPopoverKind.Extra when ReferenceEquals(extraMenuAnchor, PanButton) => "pan",
        PlayerPopoverKind.Extra when ReferenceEquals(extraMenuAnchor, QualityButton) => "quality",
        PlayerPopoverKind.Extra when ReferenceEquals(extraMenuAnchor, ShortVideoRateButton) => "rate", _ => "none"
    };
    internal void DebugSetPlayerPanel(string panel, bool? open)
    {
        if (boundPage is null) throw new InvalidOperationException("NO_ACTIVE_FILM_PAGE");
        bool wantOpen = panel != "none" && (open ?? (DebugActivePlayerPanel != panel));
        if (panel == "info") { SetMediaInfoVisible(wantOpen); ShowPlayerControls(); return; }
        if (!wantOpen) { SetMediaInfoVisible(false); ClosePlayerMenus(animateSettings: false); ShowPlayerControls(); return; }
        if (panel is "settings" or "danmaku")
        {
            ClosePlayerMenus();
            ShowSettingsPopover(panel == "danmaku" ? PlayerPopoverKind.Danmaku : PlayerPopoverKind.Settings);
            ShowPlayerControls(); return;
        }
        if (panel == "rate")
        {
            if (!boundPage.ShortVideo) throw new InvalidOperationException("SHORT_VIDEO_REQUIRED");
            if (DebugActivePlayerPanel != panel) ShortVideoRate_Click(ShortVideoRateButton, new RoutedEventArgs());
            else { PositionPlayerMenus(); ShowPlayerControls(); }
            return;
        }
        var options = panel == "pan" ? boundPage.PlayerPanOptions : boundPage.PlayerQualityOptions;
        if (options.Count == 0) throw new InvalidOperationException("NO_PLAYER_PANEL_OPTIONS");
        if (DebugActivePlayerPanel != panel) ShowMenu(panel == "pan" ? PanButton : QualityButton, options, panel);
        else { PositionPlayerMenus(); ShowPlayerControls(); }
    }

    private readonly DispatcherTimer controlsTimer = new() { Interval = TimeSpan.FromMilliseconds(3000) };
    private Button? extraMenuAnchor;
    private readonly Dictionary<Button, (INotifyPropertyChanged Model, PropertyChangedEventHandler Handler)> optionSubscriptions = [];
    private Storyboard? volumeAnimation;
    private bool volumeExpanded, sizingControls, controlsHovered;
    private bool projectedPan, projectedQuality, projectedActions, shortVideoMode;
    private readonly SolidColorBrush playerNormal = DesktopVisual.Brush("#14FFFFFF");
    private readonly SolidColorBrush playerBorder = DesktopVisual.Brush("#24FFFFFF");
    private readonly SolidColorBrush playerIconBorder = DesktopVisual.Brush("#20FFFFFF");
    private readonly SolidColorBrush playerMenuBorder = DesktopVisual.Brush("#1AFFFFFF");
    private readonly SolidColorBrush playerForeground = DesktopVisual.Brush("#EBFFFFFF");

    private bool playerInputInitialized, wasPlaying, wasBusy, wasBuffering;
    private readonly DispatcherTimer pictureClickTimer = new() { Interval = TimeSpan.FromMilliseconds(220) };
    private FilmPlaybackPage? pendingClickPage;
    private Storyboard? centerBufferStoryboard;
    private Point? lastPointerPoint;
    private int audibleVolume = 80;
    private Button[]? collapsibleButtons;
    private Button[]? iconButtons;
    private DesktopIcon[]? playerIcons;


    private void InitializePlayerInput()
    {
        if (playerInputInitialized) return;
        playerInputInitialized = true;
        controlsTimer.Tick += (_, _) =>
        {
            controlsTimer.Stop();
            if (CanHidePlayerControls()) SetPlayerControls(false);
        };
        var rotation = new DoubleAnimation { From = 0, To = 360, Duration = TimeSpan.FromSeconds(.9), RepeatBehavior = RepeatBehavior.Forever,  };
        Storyboard.SetTarget(rotation, CenterBufferRotation); Storyboard.SetTargetProperty(rotation, "Angle");
        centerBufferStoryboard = new Storyboard(); centerBufferStoryboard.Children.Add(rotation);
        pictureClickTimer.Tick += (_, _) =>
        {
            pictureClickTimer.Stop();
            var page = pendingClickPage; pendingClickPage = null;
            if (ReferenceEquals(page, boundPage) && page is not null) _ = TogglePlaybackAsync(page);
        };
    }

    private void Overlay_Loaded(object sender, RoutedEventArgs e) { InitializePlayerInput(); ShowPlayerControls(); }
    private void Overlay_Unloaded(object sender, RoutedEventArgs e)
    {
        if (PlayerOverlay.IsLoaded) return;
        CancelPlayerInput();
    }
    private void Overlay_SizeChanged(object sender, SizeChangedEventArgs e)
    {
        UpdateControlLayout(); UpdateDanmakuSafeInsets();
    }
    private bool CanHidePlayerControls() => boundPage is { Session.IsPlaying: true, PlayerBuffering: false } &&
        (boundPage.PlayerBusy == false || boundPage.Session.SwitchFeedbackKind == FilmSwitchFeedbackKind.Searching) &&
        !controlsHovered && !HasPlayerMenu && seekingPage is null && !KeyboardFocusInControls();

    private bool KeyboardFocusInControls() =>
        DesktopVisual.Focused(PlayerOverlay) is Control { FocusState: FocusState.Keyboard } focused &&
        (DesktopVisual.Contains(ControlBar, focused) || DesktopVisual.Contains(TopControlBar, focused) || DesktopVisual.Contains(ShortVideoChrome, focused));
    private bool HasPlayerMenu => playerPopoverKind != PlayerPopoverKind.None;
    private void ShowPlayerControls()
    {
        if (PlayerChrome is null) return;
        InitializePlayerInput(); controlsTimer.Stop(); SetPlayerControls(true);
        if (CanHidePlayerControls()) controlsTimer.Start();
    }
    private void SetPlayerControls(bool visible)
    {
        bool becomingVisible = visible && PlayerChrome.Opacity == 0;
        PlayerChrome.IsHitTestVisible = visible;
        // Keep the measured control tree; opacity is composed with the picture, never in another window.
        PlayerChrome.Opacity = visible ? 1 : 0;
        if (becomingVisible)
        {
            UpdatePlayerProgress();
            UpdateControlLayout();
        }
    }
    private void Player_MouseEnter(object sender, PointerRoutedEventArgs e)
    {
        if (IsShortVideoVisualTransitionActive) return;
        ShowPlayerControls();
    }
    private void Player_MouseMove(object sender, PointerRoutedEventArgs e)
    {
        if (IsShortVideoVisualTransitionActive) return;
        var point = e.GetCurrentPoint(PlayerOverlay).Position;
        if (lastPointerPoint is { } previous &&
            Math.Abs(point.X - previous.X) < 1 && Math.Abs(point.Y - previous.Y) < 1) return;
        lastPointerPoint = point;
        ShowPlayerControls();
    }
    private void Player_MouseLeave(object sender, PointerRoutedEventArgs e)
    {
        if (IsShortVideoVisualTransitionActive) return;
        controlsHovered = false;
        controlsTimer.Stop(); if (CanHidePlayerControls()) SetPlayerControls(false);
    }
    private void ClearPlayerHover()
    {
        controlsHovered = false; lastPointerPoint = null;
        ShowPlayerControls();
    }
    private void Controls_MouseDown(object sender, PointerRoutedEventArgs e) => ShowPlayerControls();
    private void PlayerOverlay_Tapped(object sender, TappedRoutedEventArgs e)
    {
        e.Handled = true;
        ShowPlayerControls();
    }

    private void Controls_DoubleTapped(object sender, DoubleTappedRoutedEventArgs e) => e.Handled = true;

    private async void Track_Click(object sender, RoutedEventArgs e)
    {
        ShowPlayerControls();
        if (boundPage is not { Session.HasOutput: true } page || sender is not Button { Tag: FilmTrackOption { IsSelected: false } option }) return;
        await ExecuteAsync(page, () => option.Kind switch
        {
            FilmTrackKind.Video => page.Session.SelectVideoTrackAsync(option.TrackIndex!.Value),
            FilmTrackKind.Audio => page.Session.SelectAudioTrackAsync(option.TrackIndex!.Value),
            _ => page.Session.SelectSubtitleTrackAsync(option.TrackIndex)
        }, "切换轨道失败");
    }

    private async void Chapter_Click(object sender, RoutedEventArgs e)
    {
        ShowPlayerControls();
        if (boundPage is not { Session.CanSeek: true } page ||
            sender is not Button { Tag: FilmChapterOption chapter }) return;
        await ExecuteAsync(page, () => page.Session.SelectChapterAsync(chapter), "章节跳转失败");
    }

    private async void SkipIntro_Click(object sender, RoutedEventArgs e)
    {
        ShowPlayerControls();
        if (boundPage is not { Session.HasOutput: true, Session.SkipIntroVisible: true } page) return;
        await ExecuteAsync(page, page.Session.SkipIntroAsync, "跳过片头失败");
    }

    private async void SkipOutro_Click(object sender, RoutedEventArgs e)
    {
        ShowPlayerControls();
        if (boundPage is not { Session.HasOutput: true, Session.SkipOutroVisible: true } page) return;
        await ExecuteAsync(page, page.Session.SkipOutroAsync, "跳过片尾失败");
    }

    private bool IsPlayerControl(DependencyObject? target)
    {
        for (var node = target; node is not null && !ReferenceEquals(node, PlayerOverlay); node = VisualTreeHelper.GetParent(node))
        {
            if (node is ButtonBase or Slider or Selector or TextBox or RichEditBox or PasswordBox or MenuFlyoutItemBase ||
                ReferenceEquals(node, MediaInfoPanel)) return true;
        }
        return false;
    }
    private void Picture_Tapped(object sender, TappedRoutedEventArgs e)
    {
        if (IsPlayerControl(e.OriginalSource as DependencyObject) || boundPage?.ShortVideo == true) return;
        e.Handled = true;
        if (HasPlayerMenu) { ClosePlayerMenus(); ShowPlayerControls(); return; }
        SchedulePictureClick();
    }
    private void Picture_DoubleTapped(object sender, DoubleTappedRoutedEventArgs e)
    {
        var target = e.OriginalSource as DependencyObject;
        if (IsPlayerControl(target) && (target is null || !DesktopVisual.Contains(CenterPlayButton, target))) return;
        e.Handled = true;
        pictureClickTimer.Stop(); pendingClickPage = null;
        ToggleFullscreen();
    }
    private void SchedulePictureClick()
    {
        ShowPlayerControls();
        pictureClickTimer.Stop(); pendingClickPage = boundPage; pictureClickTimer.Start();
    }
    private DesktopWindow? mainInputWindow;
    private UIElement? mainInputRoot;

    private void AttachMainInput()
    {
        DetachMainInput();
        mainInputWindow = DesktopWindow.GetWindow(this);
        if (mainInputWindow is not { } window) return;
        mainInputRoot = window.Root;
        mainInputRoot.PreviewKeyDown += MainPlayer_KeyDown;
        window.Closed += MainInput_Closed;
        window.Deactivated += MainInput_Deactivated;
    }
    private void DetachMainInput()
    {
        if (mainInputRoot is not null) mainInputRoot.PreviewKeyDown -= MainPlayer_KeyDown;
        if (mainInputWindow is not null)
        {
            mainInputWindow.Closed -= MainInput_Closed;
            mainInputWindow.Deactivated -= MainInput_Deactivated;
        }
        mainInputRoot = null; mainInputWindow = null;
    }
    private void MainInput_Deactivated(object? sender, EventArgs e) => ClearPlayerHover();
    private void MainInput_Closed(object sender, WindowEventArgs e) => DetachMainInput();
    private void MainPlayer_KeyDown(object sender, KeyRoutedEventArgs e)
    {
        if (playerWindow is not null || !IsLoaded || !DesktopPresentation.GetIsVisible(this) || IsInputBlocked(this)) return;
        Player_KeyDown(sender, e);
    }
    private void PlayerWindow_KeyDown(object sender, KeyRoutedEventArgs e)
    {
        if (sender is not FrameworkElement root) return;
        if (DesktopModalHost.Find(root) is { IsOpen: true } modalHost)
        {
            modalHost.HandleEscape(e);
            if (e.Key is VirtualKey.Escape) return;
            if ((e.Key is VirtualKey.Space or VirtualKey.Left or VirtualKey.Right) &&
                IsTextInputFocused(root)) return;
            return;
        }
        if (!IsInputBlocked(root)) Player_KeyDown(sender, e);
    }
    private static bool IsTextInputFocused(FrameworkElement root) =>
        DesktopVisual.Focused(root) is TextBox or RichEditBox or PasswordBox or AutoSuggestBox or ComboBox or WebView2;
    private static bool IsInputBlocked(FrameworkElement root)
    {
        if (IsTextInputFocused(root)) return true;
        if (DesktopModalHost.Find(root)?.IsOpen == true) return true;
        return root.XamlRoot is { } xamlRoot && VisualTreeHelper.GetOpenPopupsForXamlRoot(xamlRoot).Count > 0;
    }

    private void Player_RightTapped(object sender, RightTappedRoutedEventArgs e)
    {
        if (IsPlayerControl(e.OriginalSource as DependencyObject)) return;
        e.Handled = true;
        controlsHovered = false;
        var details = new ToggleMenuFlyoutItem
        {
            Text = "统计信息",
            IsChecked = MediaInfoPanel.Visibility == Visibility.Visible,
            Style = (Style)DesktopVisual.Resource(PlayerOverlay, "Film.PlayerToggleMenuItem")
        };
        details.Click += (_, _) =>
        {
            SetMediaInfoVisible(details.IsChecked);
        };
        var menu = new MenuFlyout { MenuFlyoutPresenterStyle = (Style)DesktopVisual.Resource(PlayerOverlay, "Film.PlayerContextMenu") };
        menu.Items.Add(details);
        menu.Items.Add(new MenuFlyoutSeparator { Style = (Style)DesktopVisual.Resource(PlayerOverlay, "Film.PlayerMenuSeparator") });
        menu.Items.Add(new MenuFlyoutItem { Text = boundPage?.Session.EngineVersion ?? "", IsEnabled = false, Style = (Style)DesktopVisual.Resource(PlayerOverlay, "Film.PlayerMenuItem") });
        menu.Items.Add(new MenuFlyoutSeparator { Style = (Style)DesktopVisual.Resource(PlayerOverlay, "Film.PlayerMenuSeparator") });
        var close = new MenuFlyoutItem { Text = "关闭", Style = (Style)DesktopVisual.Resource(PlayerOverlay, "Film.PlayerMenuItem") };
        close.Click += (_, _) => menu.Hide();
        menu.Items.Add(close);
        menu.Closed += (_, _) => ShowPlayerControls();
        menu.ShowAt(PlayerOverlay, e.GetPosition(PlayerOverlay));
    }
    private void MediaInfo_Close(object sender, RoutedEventArgs e) => SetMediaInfoVisible(false);
    private bool mediaInfoExpanded;
    private string urlLayoutKey = "";
    private string mediaInfoLastUrl = "";
    private int urlTotalLines;
    private void SetMediaInfoVisible(bool visible)
    {
        MediaInfoPanel.Visibility = visible ? Visibility.Visible : Visibility.Collapsed;
        ShowInfo.IsChecked = visible;
        if (!visible) { mediaInfoExpanded = false; mediaInfoLastUrl = ""; MediaInfoUrlToggle.Visibility = Visibility.Collapsed; }
        else { mediaInfoLastUrl = boundPage?.Session.CurrentUrl ?? ""; UpdateMediaInfo(); UpdateMediaInfoUrlLayout(); }
    }
    private void MediaInfoUrlToggle_Click(object sender, RoutedEventArgs e)
    { mediaInfoExpanded = !mediaInfoExpanded; UpdateMediaInfoUrlLayout(); }
    private void MediaInfoUrl_SizeChanged(object sender, SizeChangedEventArgs e) => UpdateMediaInfoUrlLayout();
    private void UpdateMediaInfoUrlLayout()
    {
        if (!IsLoaded || MediaInfoPanel.Visibility != Visibility.Visible || MediaInfoUrl.ActualWidth <= 0) return;
        string key = MediaInfoUrl.Text + "|" + Math.Round(MediaInfoUrl.ActualWidth) + "|" + mediaInfoExpanded;
        if (key == urlLayoutKey) return;
        var twoLine = new TextBlock { Text = MediaInfoUrl.Text, FontSize = MediaInfoUrl.FontSize, FontFamily = MediaInfoUrl.FontFamily, TextWrapping = TextWrapping.Wrap, FontWeight = Microsoft.UI.Text.FontWeights.Normal, MaxLines = 2 };
        var unlimited = new TextBlock { Text = MediaInfoUrl.Text, FontSize = MediaInfoUrl.FontSize, FontFamily = MediaInfoUrl.FontFamily, TextWrapping = TextWrapping.Wrap, FontWeight = Microsoft.UI.Text.FontWeights.Normal, MaxLines = 0 };
        var oneLine = new TextBlock { Text = MediaInfoUrl.Text, FontSize = MediaInfoUrl.FontSize, FontFamily = MediaInfoUrl.FontFamily, TextWrapping = TextWrapping.NoWrap, FontWeight = Microsoft.UI.Text.FontWeights.Normal };
        var available = new Size(MediaInfoUrl.ActualWidth, double.PositiveInfinity);
        twoLine.Measure(available);
        unlimited.Measure(available);
        oneLine.Measure(available);
        bool canExpand = unlimited.DesiredSize.Height > twoLine.DesiredSize.Height + 0.5;
        if (!canExpand) mediaInfoExpanded = false;
        key = MediaInfoUrl.Text + "|" + Math.Round(MediaInfoUrl.ActualWidth) + "|" + mediaInfoExpanded;
        urlLayoutKey = key;
        double lineHeight = oneLine.DesiredSize.Height > 0 ? oneLine.DesiredSize.Height : MediaInfoUrl.FontSize;
        urlTotalLines = MediaInfoUrl.Text.Length == 0 ? 0 : Math.Max(1, (int)Math.Round(unlimited.DesiredSize.Height / lineHeight));
        MediaInfoUrl.MaxLines = mediaInfoExpanded ? 0 : 2;
        MediaInfoUrlToggle.Content = mediaInfoExpanded ? "收起" : "更多";
        MediaInfoUrlToggle.Visibility = canExpand ? Visibility.Visible : Visibility.Collapsed;
    }
    internal object DebugBuildInfoPanelState()
    {
        string url = boundPage?.Session.CurrentUrl ?? "";
        Uri? parsed = Uri.TryCreate(url, UriKind.Absolute, out var address) ? address : null;
        int rendered = url.Length == 0 ? 0 : mediaInfoExpanded ? urlTotalLines : Math.Min(2, urlTotalLines);
        bool truncated = urlTotalLines > rendered;
        return new
        {
            visible = MediaInfoPanel.Visibility == Visibility.Visible,
            urlPresent = url.Length > 0,
            urlIsLoopback = parsed?.IsLoopback == true,
            transportIsLoopback = boundPage?.Session.IsTransportLoopback == true,
            urlScheme = parsed?.Scheme,
            urlHost = parsed?.Host,
            urlLength = url.Length,
            urlTruncated = truncated,
            urlExpanded = mediaInfoExpanded,
            urlToggleVisible = MediaInfoUrlToggle.Visibility == Visibility.Visible,
            urlToggleLabel = MediaInfoUrlToggle.Visibility == Visibility.Visible ? MediaInfoUrlToggle.Content?.ToString() : null,
            urlRenderedLines = rendered,
            urlTotalLines,
            urlSelectionEnabled = true
        };
    }
    internal void DebugToggleMediaInfoUrl(bool? expanded)
    {
        if (MediaInfoPanel.Visibility != Visibility.Visible || MediaInfoUrlToggle.Visibility != Visibility.Visible)
            throw new InvalidOperationException("INFO_URL_TOGGLE_UNAVAILABLE");
        mediaInfoExpanded = expanded ?? !mediaInfoExpanded;
        UpdateMediaInfoUrlLayout();
    }
    private void UpdateMediaInfo(FilmPlaybackPage? page = null)
    {
        page ??= boundPage;
        var current = page?.Session.SnapshotFor(page)?.Player.Current;
        SetMediaInfoRow(MediaInfoTitleRow, MediaInfoTitle, !string.IsNullOrEmpty(page?.Title) ? page.Title : current?.Title);
        SetMediaInfoRow(MediaInfoSiteRow, MediaInfoSite, current?.SiteLabel);
        SetMediaInfoRow(MediaInfoLineRow, MediaInfoLine, current?.LineLabel);
        SetMediaInfoRow(MediaInfoPathRow, MediaInfoPath, current?.Path);
        SetMediaInfoRow(MediaInfoFileRow, MediaInfoFile, current?.FileName);
        if (page is { } active)
        {
            MediaInfoVersion.Text = active.Session.EngineVersion;
            string currentUrl = active.Session.CurrentUrl;
            if (!string.Equals(MediaInfoUrl.Text, currentUrl, StringComparison.Ordinal))
            {
                MediaInfoUrl.Text = currentUrl;
                urlLayoutKey = "";
                mediaInfoExpanded = false;
            }
            UpdateMediaInfoUrlLayout();
            MediaInfoVolume.Text = $"{active.Session.Volume}%";
            MediaInfoTime.Text = FormatTime(active.Session.Position);
            MediaInfoDuration.Text = FormatTime(active.Session.Duration);
            MediaInfoResolution.Text = active.Session.VideoWidth > 0 && active.Session.VideoHeight > 0 ? $"{active.Session.VideoWidth} × {active.Session.VideoHeight}" : "";
        }
    }
    private static string FormatTime(double seconds)
    {
        if (!double.IsFinite(seconds) || seconds < 0) return "00:00";
        var span = TimeSpan.FromSeconds(seconds);
        return span.TotalHours >= 1 ? $"{(int)span.TotalHours:00}:{span.Minutes:00}:{span.Seconds:00}" : $"{span.Minutes:00}:{span.Seconds:00}";
    }
    private static void SetMediaInfoRow(Grid row, TextBlock text, string? value)
    {
        text.Text = value ?? "";
        row.Visibility = string.IsNullOrEmpty(value) ? Visibility.Collapsed : Visibility.Visible;
    }
    private async void Player_KeyDown(object sender, KeyRoutedEventArgs e)
    {
        if (e.Handled) return;
        if (!TryHandlePlayerKey(e.Key, e.KeyStatus.WasKeyDown, DesktopVisual.Modifiers, e.OriginalSource as DependencyObject, out var work))
            return;
        e.Handled = true;
        if (work is not null)
        {
            try { await work; }
            catch (OperationCanceledException) { }
            catch (ObjectDisposedException) { }
        }
    }
    private bool TryHandlePlayerKey(VirtualKey key, bool repeat, VirtualKeyModifiers modifiers,
        DependencyObject? source, out Task? work)
    {
        work = null;
        if (modifiers != VirtualKeyModifiers.None || boundPage is not { } page) return false;
        ShowPlayerControls();
        if (key == VirtualKey.Escape)
        {
            if (HasPlayerMenu) { ClosePlayerMenus(); ShowPlayerControls(); return true; }
            if (playerWindow is { } window) { window.Close(); return true; }
            if (page.ShortVideo) { ClosePlayerMenus(); work = ActAsync("shortvideo", new { enabled = false }); return true; }
        }
        if (IsPlayerControl(source)) return false;
        if (page.ShortVideo && key is VirtualKey.Down or VirtualKey.PageDown or VirtualKey.Up or VirtualKey.PageUp)
        {
            if (!repeat) work = AnimateShortVideoStepAsync(key is VirtualKey.Down or VirtualKey.PageDown ? 1 : -1);
            return true;
        }
        switch (key)
        {
            case VirtualKey.Space:
                if (repeat) return false;
                pictureClickTimer.Stop(); pendingClickPage = null;
                work = TogglePlaybackAsync(page);
                return true;
            case VirtualKey.Left when page.Session.CanSeek:
            case VirtualKey.Right when page.Session.CanSeek:
                double target = Math.Clamp(page.Session.Position + (key == VirtualKey.Left ? -5 : 5), 0, page.Session.Duration);
                work = ExecuteAsync(page, () => page.Session.SeekAsync(target), "跳转失败");
                return true;
            default: return false;
        }
    }
    private void CancelPlayerInput()
    {
        pictureClickTimer.Stop(); pendingClickPage = null;
        controlsTimer.Stop();
        controlsHovered = false; lastPointerPoint = null; volumeAnimation?.Stop(); volumeExpanded = false; VolumeSlider.Width = 0; VolumeSlider.Margin = new Thickness(0);
        ClosePlayerMenus(animateSettings: false); CancelSeek();
        CenterBufferRing.Visibility = Visibility.Collapsed; CenterPlayButton.Visibility = Visibility.Collapsed; centerBufferStoryboard?.Stop(); wasBuffering = false;
    }
    private void ShowSettingsPopover(PlayerPopoverKind kind)
    {
        bool danmaku = kind == PlayerPopoverKind.Danmaku;
        playerPopoverKind = kind;
        PlayerCards.Visibility = danmaku ? Visibility.Collapsed : Visibility.Visible;
        DanmakuSettingsSubpage.Visibility = danmaku ? Visibility.Visible : Visibility.Collapsed;
        AutomationProperties.SetName(SettingsPopover, danmaku ? "弹幕设置菜单" : "播放器设置菜单");
        SettingsPopover.Visibility = Visibility.Visible;
        SetPlayerButtonActive(SettingsButton, true);
        AutomationProperties.SetItemStatus(SettingsButton, "已展开");
        SettingsScroll.ChangeView(null, 0, null, disableAnimation: true);
        PositionPlayerMenus();
    }
    private void Settings_Click(object sender, RoutedEventArgs e)
    {
        bool opening = playerPopoverKind is not (PlayerPopoverKind.Settings or PlayerPopoverKind.Danmaku); ClosePlayerMenus();
        if (opening) ShowSettingsPopover(PlayerPopoverKind.Settings);
        ShowPlayerControls();
    }
    private void OpenDanmakuSettings_Click(object sender, RoutedEventArgs e)
    {
        ShowSettingsPopover(PlayerPopoverKind.Danmaku);
        ShowPlayerControls();
    }
    private void BackFromDanmakuSettings_Click(object sender, RoutedEventArgs e)
    {
        ShowSettingsPopover(PlayerPopoverKind.Settings);
        ShowPlayerControls();
    }
    private void ClosePlayerMenus(bool animateSettings = false)
    {
        pictureClickTimer.Stop(); pendingClickPage = null;
        if (DesktopVisual.Focused(PlayerOverlay) is Control focused
            && (DesktopVisual.Contains(SettingsPopover, focused)
                || DesktopVisual.Contains(ExtraMenuPanel, focused)))
        {
            VideoHost.IsTabStop = true;
            VideoHost.UseSystemFocusVisuals = false;
            VideoHost.Focus(FocusState.Programmatic);
        }
        ExtraMenuPanel.Visibility = Visibility.Collapsed; ExtraMenuOffset.X = 0; ExtraMenuItems.Children.Clear();
        SettingsPopover.Visibility = Visibility.Collapsed;
        PlayerCards.Visibility = Visibility.Visible; DanmakuSettingsSubpage.Visibility = Visibility.Collapsed;
        AutomationProperties.SetName(SettingsPopover, "播放器设置菜单");
        SetPlayerButtonActive(SettingsButton, false);
        AutomationProperties.SetItemStatus(SettingsButton, "已收起");
        if (extraMenuAnchor is { } button) { SetPlayerButtonActive(button, false); AutomationProperties.SetItemStatus(button, "已收起"); }
        extraMenuAnchor = null; playerPopoverKind = PlayerPopoverKind.None; SetPlayerButtonActive(ShortVideoRateButton, false);
    }
    private bool volumeHovered;
    private void Volume_Enter(object sender, PointerRoutedEventArgs e) { volumeHovered = true; SetVolumeExpanded(true); }
    private void Volume_LostFocus(object sender, RoutedEventArgs e)
    {
        if (!volumeHovered) SetVolumeExpanded(false);
    }
    private void Volume_Leave(object sender, PointerRoutedEventArgs e)
    {
        volumeHovered = false;
        if (!DesktopVisual.ContainsFocus(VolumeSlider)) SetVolumeExpanded(false);
    }
    private void SetVolumeExpanded(bool expanded)
    {
        if (volumeExpanded == expanded) return;
        volumeExpanded = expanded;
        VolumeSlider.Margin = new Thickness(expanded ? 8 : 0, 0, 0, 0);
        double currentWidth = VolumeSlider.ActualWidth;
        volumeAnimation?.Stop();
        VolumeSlider.Width = currentWidth;
        var animation = new DoubleAnimation { From = currentWidth, To = expanded ? 86 : 0, Duration = TimeSpan.FromMilliseconds(160), EnableDependentAnimation = true };
        Storyboard.SetTarget(animation, VolumeSlider); Storyboard.SetTargetProperty(animation, "Width");
        volumeAnimation = new Storyboard(); volumeAnimation.Children.Add(animation); volumeAnimation.Begin();
        ShowPlayerControls();
    }
    private void Volume_SizeChanged(object sender, SizeChangedEventArgs e) => UpdateControlLayout();
    private void Mute_Click(object sender, RoutedEventArgs e)
    {
        if (boundPage is not { Session.HasOutput: true } page) return;
        if (page.Session.Volume > 0) { audibleVolume = page.Session.Volume; page.Session.Volume = 0; } else page.Session.Volume = audibleVolume;
        ShowPlayerControls();
    }
    private void UpdatePlayerWindowState()
    {
        pictureClickTimer.Stop(); pendingClickPage = null;
        bool full = playerWindow is not null && !pip;
        string fullscreenName = full ? "退出全屏" : "全屏";
        string pipName = playerWindow is not null && pip ? "退出画中画" : "画中画";
        AutomationProperties.SetName(FullscreenButton, fullscreenName);
        AutomationProperties.SetName(PipButton, pipName);
        AutomationProperties.SetItemStatus(PipButton, pip ? "已开启" : "已关闭");
        FullscreenIcon.Kind = full ? DesktopIconKind.ExitFullscreen : DesktopIconKind.Fullscreen;
        ShortVideoFullscreenIcon.Kind = FullscreenIcon.Kind;
        AutomationProperties.SetName(ShortVideoFullscreenButton, fullscreenName);
        SetPlayerButtonActive(PipButton, pip);
        PipFrameIcon.Fill = PipInnerIcon.Fill = PipButton.Foreground;
        PipInnerIcon.Data = DesktopVisual.Geometry(pip ? "M14,10 H10 V14 H14 Z" : "M13,11 H19 V15 H13 Z");
                PipFrameIcon.Fill = PipInnerIcon.Fill = PipButton.Foreground;
        UpdateTopControlBar();
        UpdateCornerMask();
        UpdateControlLayout(); UpdateDanmakuSafeInsets();
    }
    private void UpdateBottomGradientScrim()
    {
        bool showBottom = !shortVideoMode;
        BottomGradientScrim.Visibility = showBottom ? Visibility.Visible : Visibility.Collapsed;
        if (showBottom && ControlBar.ActualHeight > 0)
            BottomGradientScrim.Height = Math.Max(140, ControlBar.ActualHeight + 68);
    }
    private void ControlBar_SizeChanged(object sender, SizeChangedEventArgs e)
    {
        UpdateBottomGradientScrim();
        PositionPlayerMenus();
        UpdateDanmakuSafeInsets();
    }
    private void UpdateTopControlBar()
    {
        bool showTop = !shortVideoMode;
        TopControlBar.Visibility = showTop ? Visibility.Visible : Visibility.Collapsed;
        bool full = IsFullscreenActive;
        ExitFullscreenButton.Visibility = showTop && full ? Visibility.Visible : Visibility.Collapsed;
        TopTitleText.Visibility = showTop && full ? Visibility.Visible : Visibility.Collapsed;
        TopControlBar.MinHeight = full ? 72 : 56;
    }
    private void UpdateMediaInfoProgress(FilmPlaybackPage page)
    {
        string timeText = FormatTime(page.Session.Position);
        if (!string.Equals(MediaInfoTime.Text, timeText, StringComparison.Ordinal))
            MediaInfoTime.Text = timeText;
        string durationText = FormatTime(page.Session.Duration);
        if (!string.Equals(MediaInfoDuration.Text, durationText, StringComparison.Ordinal))
            MediaInfoDuration.Text = durationText;
    }

    private void UpdatePlayerProgress()
    {
        if (boundPage is not { } page) return;
        if (MediaInfoPanel.Visibility == Visibility.Visible) UpdateMediaInfoProgress(page);
        if (PlayerChrome.Opacity <= 0.01 && seekingPage is null) return;

        double cacheFraction = page.Session.BufferedFraction;
        if (shortVideoMode)
        {
            if (ShortVideoSeek.CacheFraction != cacheFraction) ShortVideoSeek.CacheFraction = cacheFraction;
            if (seekingPage is not null) return;
            string progressLabel = page.Session.ProgressLabel;
            if (!string.Equals(ShortVideoTime.Text, progressLabel, StringComparison.Ordinal)) ShortVideoTime.Text = progressLabel;
            double maxDuration = Math.Max(0, page.Session.DisplayDuration);
            if (ShortVideoSeek.Maximum != maxDuration) ShortVideoSeek.Maximum = maxDuration;
            double displayPosition = page.Session.DisplayPosition;
            if (ShortVideoSeek.Value != displayPosition) ShortVideoSeek.Value = displayPosition;
            return;
        }

        var skipIntroVis = page.Session.SkipIntroVisible ? Visibility.Visible : Visibility.Collapsed;
        if (SkipIntroButton.Visibility != skipIntroVis) SkipIntroButton.Visibility = skipIntroVis;
        var skipOutroVis = page.Session.SkipOutroVisible ? Visibility.Visible : Visibility.Collapsed;
        if (SkipOutroButton.Visibility != skipOutroVis) SkipOutroButton.Visibility = skipOutroVis;
        if (SeekSlider.CacheFraction != cacheFraction) SeekSlider.CacheFraction = cacheFraction;
        if (seekingPage is not null) return;

        string label = page.Session.ProgressLabel;
        int previousLength = PlayerTime.Text.Length;
        if (!string.Equals(PlayerTime.Text, label, StringComparison.Ordinal)) PlayerTime.Text = label;
        double duration = Math.Max(0, page.Session.DisplayDuration);
        if (SeekSlider.Maximum != duration) SeekSlider.Maximum = duration;
        double position = page.Session.DisplayPosition;
        if (SeekSlider.Value != position) SeekSlider.Value = position;
        if (label.Length != previousLength) UpdateControlLayout();
    }

    private void UpdatePlayerState()
    {
        if (boundPage is not { } page) return;
        if (MediaInfoPanel.Visibility == Visibility.Visible) UpdateMediaInfo(page);
        bool suppressOverlay = IsShortVideoVisualTransitionActive;
        bool statusVisible = !suppressOverlay && page.PlayerStatusVisible;
        var statusVis = statusVisible ? Visibility.Visible : Visibility.Collapsed;
        if (PlayerStatusPanel.Visibility != statusVis) PlayerStatusPanel.Visibility = statusVis;
        if (PlayerStatusShade.Visibility != statusVis) PlayerStatusShade.Visibility = statusVis;
        if (!string.Equals(PlayerStatus.Text, page.PlayerStatusText, StringComparison.Ordinal)) PlayerStatus.Text = page.PlayerStatusText;
        bool spinnerVisible = statusVisible && page.PlayerBusy;
        var spinnerVis = spinnerVisible ? Visibility.Visible : Visibility.Collapsed;
        if (StatusSpinner.Visibility != spinnerVis) StatusSpinner.Visibility = spinnerVis;
        if (StatusSpinner.IsActive != spinnerVisible) StatusSpinner.IsActive = spinnerVisible;
        projectedPan = page.PlayerPanVisible; projectedQuality = page.PlayerQualityVisible;
        projectedActions = page.ShowPlayerSwitchActions;
        PanButton.IsEnabled = page.CanPlay && page.PlayerPanOptions.Count > 0;
        QualityButton.IsEnabled = page.CanPlay && page.PlayerQualityOptions.Count > 0;
        PreviousButton.Visibility = page.CanPrevious ? Visibility.Visible : Visibility.Collapsed;
        NextButton.Visibility = page.CanNext ? Visibility.Visible : Visibility.Collapsed;
        if (shortVideoLayoutActive != page.ShortVideo && playerWindow is null) SetShortVideoLayout(page.ShortVideo);
        shortVideoMode = page.ShortVideo;
        page.Session.VideoStage.SetShortVideoMode(page.ShortVideo && playerWindow is null);
        ControlBar.Visibility = page.ShortVideo ? Visibility.Collapsed : Visibility.Visible;
        UpdateBottomGradientScrim();
        ShortVideoChrome.Visibility = page.ShortVideo && !suppressOverlay ? Visibility.Visible : Visibility.Collapsed;
        UpdateTopControlBar();
        ShortVideoRateButton.Content = page.Session.PlaybackRate.ToString("0.##", CultureInfo.InvariantCulture) + "×";
        UpdatePlayerProgress();
        if (!suppressOverlay && (wasPlaying != page.Session.IsPlaying || wasBusy != page.PlayerBusy || wasBuffering != page.PlayerBuffering || !page.Session.IsPlaying))
        {
            wasPlaying = page.Session.IsPlaying; wasBusy = page.PlayerBusy;
            if (!shortVideoMode || !page.Session.DesiredPlaying || statusVisible)
                ShowPlayerControls();
        }
        bool buffering = !suppressOverlay && page.PlayerBuffering;
        if (wasBuffering != buffering)
        {
            CenterBufferRing.Visibility = buffering ? Visibility.Visible : Visibility.Collapsed;
            if (buffering) centerBufferStoryboard?.Begin(); else centerBufferStoryboard?.Stop();
        }
        wasBuffering = buffering;
        CenterPlayButton.Visibility = !suppressOverlay && !page.Session.DesiredPlaying ? Visibility.Visible : Visibility.Collapsed;
        if (page.Session.Volume > 0) audibleVolume = page.Session.Volume;
        string muteLabel = page.Session.Volume == 0 ? "取消静音" : "静音";
        AutomationProperties.SetName(MuteButton, muteLabel);
        VolumeIcon.Kind = page.Session.Volume == 0 ? DesktopIconKind.VolumeMute : DesktopIconKind.Volume;
        PlayIcon.Kind = page.Session.DesiredPlaying ? DesktopIconKind.Pause : DesktopIconKind.Play;
        AutomationProperties.SetName(PlayButton, page.Session.DesiredPlaying ? "暂停" : "播放");
        if (!shortVideoLayoutActive)
        {
            UpdateMetadataPresentation();
            AutomationProperties.SetName(FavoriteButton, (page.IsFavorite ? "取消收藏 " : "收藏 ") + page.Title);
        }
        UpdateControlLayout(); UpdateDanmakuSafeInsets();
        UpdateSwitchFeedback();
    }
    private void UpdateSwitchFeedback()
    {
        if (boundPage is not { } page) { SwitchFeedbackCapsule.Visibility = Visibility.Collapsed; return; }
        var kind = page.Session.SwitchFeedbackKind;
        bool visible = kind != FilmSwitchFeedbackKind.None && !IsShortVideoVisualTransitionActive;
        SwitchFeedbackCapsule.Visibility = visible ? Visibility.Visible : Visibility.Collapsed;
        SwitchFeedbackLabel.Text = page.Session.SwitchFeedbackText;
        SwitchFeedbackCancelButton.Visibility = page.Session.SwitchFeedbackCanCancel ? Visibility.Visible : Visibility.Collapsed;
        SwitchFeedbackCapsule.IsHitTestVisible = visible && page.Session.SwitchFeedbackCanCancel;
    }
    private void SwitchFeedback_PointerPressed(object sender, PointerRoutedEventArgs e) => e.Handled = true;
    private void SwitchFeedback_Tapped(object sender, TappedRoutedEventArgs e) => e.Handled = true;
    private async void SwitchFeedbackCancel_Click(object sender, RoutedEventArgs e)
    { if (boundPage is { } page) await ExecuteAsync(page, page.Session.CancelActiveSourceSwitchAsync); }
    private void InitializePlayerControls()
    {
        iconButtons = [PlayButton, PreviousButton, NextButton, MuteButton, PipButton, SettingsButton, DanmakuButton, FullscreenButton, ExitShortVideoButton, ShortVideoFullscreenButton];
        playerIcons = [PlayIcon, PreviousIcon, NextIcon, VolumeIcon, SettingsIcon, FullscreenIcon, ExitShortVideoIcon, ShortVideoFullscreenIcon];
        collapsibleButtons = [PanButton, QualityButton, SwitchButton, BlockButton, PipButton];
        ControlBar.PointerEntered += (_, _) => { controlsHovered = true; controlsTimer.Stop(); SetPlayerControls(true); };
        ControlBar.PointerExited += (_, _) => { controlsHovered = false; ShowPlayerControls(); };
        ExitFullscreenButton.PointerEntered += (_, _) => { controlsHovered = true; controlsTimer.Stop(); SetPlayerControls(true); };
        ExitFullscreenButton.PointerExited += (_, _) => { controlsHovered = false; ShowPlayerControls(); };
        ShortVideoChrome.PointerEntered += (_, _) => { controlsHovered = true; controlsTimer.Stop(); SetPlayerControls(true); };
        ShortVideoChrome.PointerExited += (_, _) => { controlsHovered = false; ShowPlayerControls(); };
    }

    private void SetPlayerButtonActive(Button button, bool active)
    {
        button.Background = active ? playerActive : playerNormal;
        button.BorderBrush = active ? playerActiveBorder : NormalPlayerButtonBorder(button);
        button.Foreground = active ? playerActiveForeground : playerForeground;
        if (button.Content is Viewbox { Child: Canvas canvas } && canvas.Children.OfType<Microsoft.UI.Xaml.Shapes.Path>() is var paths)
            foreach (var icon in paths)
            {
                if (icon.Fill is not null) icon.Fill = button.Foreground;
                if (icon.Stroke is not null) icon.Stroke = button.Foreground;
            }
        if (button == PlayButton) PlayIcon.Foreground = button.Foreground;
        if (button == PreviousButton) PreviousIcon.Foreground = button.Foreground;
        if (button == NextButton) NextIcon.Foreground = button.Foreground;
        if (button == MuteButton) VolumeIcon.Foreground = button.Foreground;
        if (button == SettingsButton) SettingsIcon.Foreground = button.Foreground;
        if (button == PipButton) PipFrameIcon.Fill = PipInnerIcon.Fill = button.Foreground;
        if (button == FullscreenButton) FullscreenIcon.Foreground = button.Foreground;
    }

    private Microsoft.UI.Xaml.Media.Brush NormalPlayerButtonBorder(Button button)
    {
        var resources = Application.Current.Resources;
        if (ReferenceEquals(button.Style, resources["Film.PlayerMenuOption"]) ||
            ReferenceEquals(button.Style, resources["Film.PlayerOption"])) return playerMenuBorder;
        if (ReferenceEquals(button.Style, resources["Film.PlayerButton"])) return playerBorder;
        return playerIconBorder;
    }

    private void PlayerOption_Loaded(object sender, RoutedEventArgs e)
    {
        if (sender is not Button { Tag: INotifyPropertyChanged model } button) return;
        PlayerOption_Unloaded(button, e);
        void Update() => SetPlayerButtonActive(button, model is FilmTrackOption { IsSelected: true } or FilmChapterOption { IsCurrent: true });
        PropertyChangedEventHandler handler = (_, _) => Update();
        optionSubscriptions.Add(button, (model, handler)); model.PropertyChanged += handler; Update();
    }
    private void PlayerOption_Unloaded(object sender, RoutedEventArgs e)
    {
        if (sender is Button button && optionSubscriptions.Remove(button, out var subscription))
            subscription.Model.PropertyChanged -= subscription.Handler;
    }

    private void PositionAnchoredPopover(FrameworkElement panel, TranslateTransform offset, FrameworkElement anchor, double bottom)
    {
        if (panel.Visibility != Visibility.Visible || PlayerOverlay.ActualWidth <= 0) return;
        double topSafe = !shortVideoMode && IsFullscreenActive ? 60 : 12;
        panel.Width = Math.Min(320, Math.Max(220, PlayerOverlay.ActualWidth - 24));
        panel.MaxHeight = Math.Max(140, PlayerOverlay.ActualHeight - bottom - topSafe - 16);
        panel.Margin = new Thickness(0, topSafe, 0, bottom);
        panel.Measure(new Size(panel.Width, panel.MaxHeight)); double width = panel.Width; double left;
        try { left = anchor.Visibility == Visibility.Visible && anchor.ActualWidth > 0 ? anchor.TransformToVisual(PlayerOverlay).TransformPoint(new Point(anchor.ActualWidth / 2, 0)).X - width / 2 : anchor == SettingsButton ? PlayerOverlay.ActualWidth - width - 12 : 12; }
        catch (ArgumentException) { left = anchor == SettingsButton ? PlayerOverlay.ActualWidth - width - 12 : 12; }
        offset.X = Math.Clamp(left, 12, Math.Max(12, PlayerOverlay.ActualWidth - width - 12)); offset.Y = 0;
    }

    private void PositionPlayerMenus()
    {
        if (PlayerOverlay.ActualHeight <= 0) return;
        MediaInfoPanel.MaxWidth = Math.Max(320, PlayerOverlay.ActualWidth - 24);
        MediaInfoPanel.MaxHeight = Math.Max(180, PlayerOverlay.ActualHeight - 24);
        double bottom = shortVideoMode ? (ShortVideoBottom.ActualHeight > 0 ? ShortVideoBottom.ActualHeight : 86) + 10 : (ControlBar.ActualHeight > 0 ? ControlBar.ActualHeight + 10 : 90);
        PositionAnchoredPopover(SettingsPopover, SettingsPopoverOffset, SettingsButton, bottom);
        if (ExtraMenuPanel.Visibility == Visibility.Visible)
            ExtraMenuPanel.MaxHeight = Math.Max(0, PlayerOverlay.ActualHeight - bottom - 12);
        if (extraMenuAnchor is { Visibility: Visibility.Visible } anchor && ExtraMenuPanel.Visibility == Visibility.Visible)
        {
            double anchorCenter = anchor.TransformToVisual(PlayerOverlay).TransformPoint(new Point(anchor.ActualWidth / 2, 0)).X;
            ExtraMenuPanel.Measure(new Size(double.PositiveInfinity, double.PositiveInfinity));
            double panelWidth = ExtraMenuPanel.DesiredSize.Width > 0 ? ExtraMenuPanel.DesiredSize.Width : ExtraMenuPanel.ActualWidth;
            double left = Math.Clamp(anchorCenter - panelWidth / 2, 12, Math.Max(12, PlayerOverlay.ActualWidth - panelWidth - 12));
            ExtraMenuOffset.X = left;
            ExtraMenuPanel.Margin = new Thickness(0, 12, 0, bottom);
        }
        SkipChapterBar.Margin = new Thickness(12, 0, 12, bottom);
        SwitchFeedbackCapsule.Margin = new Thickness(0, 0, 0, bottom);
    }

    private async void ExitShortVideo_Click(object sender, RoutedEventArgs e)
    {
        ClosePlayerMenus();
        if (IsFullscreenActive) { playerWindow?.Close(); return; }
        await ActAsync("shortvideo", new { enabled = false });
    }
    private void ShortVideoBottom_SizeChanged(object sender, SizeChangedEventArgs e) { PositionPlayerMenus(); UpdateDanmakuSafeInsets(); }
    private void ShortVideoRate_Click(object sender, RoutedEventArgs e)
    {
        if (boundPage is not { } page || sender is not Button button) return;
        bool opening = extraMenuAnchor != button || ExtraMenuPanel.Visibility != Visibility.Visible;
        ClosePlayerMenus();
        if (!opening) { ShowPlayerControls(); return; }
        extraMenuAnchor = button;
        foreach (double rate in FilmDanmakuSettingsStore.Rates)
        {
            string label = rate.ToString("0.##", CultureInfo.InvariantCulture) + "×";
            var row = new Grid { ColumnSpacing = 6 };
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(16) });
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            bool selected = page.Session.PlaybackRate == rate;
            var check = new DesktopIcon { Kind = DesktopIconKind.Check, Size = 12, Foreground = playerActiveForeground, VerticalAlignment = VerticalAlignment.Center, Visibility = selected ? Visibility.Visible : Visibility.Collapsed };
            var text = new TextBlock { Text = label, Foreground = selected ? playerActiveForeground : playerForeground, VerticalAlignment = VerticalAlignment.Center };
            Grid.SetColumn(text, 1); row.Children.Add(check); row.Children.Add(text);
            var item = new Button { Content = row, Tag = rate.ToString("0.##", CultureInfo.InvariantCulture), Style = (Style)Application.Current.Resources["Film.PlayerMenuOption"] };
            SetPlayerButtonActive(item, selected);
            item.Click += async (_, _) => { ClosePlayerMenus(); await ExecuteAsync(page, () => page.Session.RateAsync(rate)); UpdateControlSelections(); };
            ExtraMenuItems.Children.Add(item);
        }
        ExtraMenuPanel.Visibility = Visibility.Visible; playerPopoverKind = PlayerPopoverKind.Extra;
        SetPlayerButtonActive(button, true); AutomationProperties.SetItemStatus(button, "已展开");
        PositionPlayerMenus(); ShowPlayerControls();
    }

    private (bool Full, double PillHeight)? controlMetrics;
    private (bool Full, double PillHeight, string Pan, string Quality, int TimeLength,
        bool Previous, bool Next, bool PanVisible, bool QualityVisible, bool ActionsVisible)? controlMeasure;
    private readonly Dictionary<Button, double> naturalButtonWidths = [];
    private double naturalControlWidth;

    private void UpdateControlLayout()
    {
        if (sizingControls || ControlsRow is null || PlayerOverlay.ActualWidth <= 0) return;
        if (shortVideoMode)
        {
            UpdateBottomGradientScrim();
            PositionPlayerMenus();
            UpdateDanmakuSafeInsets();
            return;
        }
        sizingControls = true;
        try
        {
            bool menuVisibilityChanged = false;
            bool full = playerWindow is not null && !pip;
            double pillHeight = full ? Math.Clamp(PlayerOverlay.ActualWidth * .023, 42, 48) : 38;
            double buttonSize = full ? pillHeight - 10 : 30;
            double iconSize = full ? buttonSize * .52 : 15;
            if (controlMetrics != (full, pillHeight))
            {
                controlMetrics = (full, pillHeight);
                LeftPill.Padding = RightPill.Padding = new Thickness(8, 4, 8, 4);
                LeftPill.CornerRadius = RightPill.CornerRadius = new CornerRadius(pillHeight / 2);
                LeftPill.MinHeight = RightPill.MinHeight = pillHeight;
                if (iconButtons is not null) foreach (var button in iconButtons)
                { button.Width = button.Height = buttonSize; button.CornerRadius = new CornerRadius(buttonSize / 2); }
                if (playerIcons is not null) foreach (var icon in playerIcons) icon.Size = iconSize;
                PipIconBox.Width = PipIconBox.Height = iconSize;
                foreach (var button in new[] { PanButton, QualityButton, SwitchButton, BlockButton })
                { button.Height = buttonSize; button.CornerRadius = new CornerRadius(buttonSize / 2); }
                PlayerTime.FontSize = full ? Math.Clamp(pillHeight * .28, 12, 14) : 12;
            }
            var measureKey = (full, pillHeight, PanButton.Content?.ToString() ?? "", QualityButton.Content?.ToString() ?? "",
                PlayerTime.Text.Length, PreviousButton.Visibility == Visibility.Visible, NextButton.Visibility == Visibility.Visible,
                projectedPan, projectedQuality, projectedActions);
            bool Available(Button button) => button == PanButton ? projectedPan : button == QualityButton ? projectedQuality
                : button == SwitchButton || button == BlockButton ? projectedActions : true;
            if (controlMeasure != measureKey)
            {
                controlMeasure = measureKey;
                if (collapsibleButtons is not null) foreach (var button in collapsibleButtons)
                    button.Visibility = Available(button) ? Visibility.Visible : Visibility.Collapsed;
                LeftPill.Measure(new Size(double.PositiveInfinity, double.PositiveInfinity));
                RightPill.Measure(new Size(double.PositiveInfinity, double.PositiveInfinity));
                naturalControlWidth = LeftPill.DesiredSize.Width + RightPill.DesiredSize.Width + 12 - VolumeSlider.Width - VolumeSlider.Margin.Left;
                if (collapsibleButtons is not null) foreach (var button in collapsibleButtons)
                    naturalButtonWidths[button] = button.DesiredSize.Width;
            }
            double available = Math.Max(0, PlayerOverlay.ActualWidth - 20);
            double requiredWidth = naturalControlWidth + VolumeSlider.Width + VolumeSlider.Margin.Left;
            if (collapsibleButtons is not null) foreach (var button in collapsibleButtons)
            {
                bool visible = Available(button);
                if (visible && requiredWidth > available)
                {
                    requiredWidth -= naturalButtonWidths[button];
                    visible = false;
                }
                var nextVisibility = visible ? Visibility.Visible : Visibility.Collapsed;
                if (button.Visibility != nextVisibility) menuVisibilityChanged = true;
                button.Visibility = nextVisibility;
                if (!visible && ReferenceEquals(extraMenuAnchor, button)) ClosePlayerMenus();
            }
            UpdateBottomGradientScrim();
            PositionPlayerMenus();
            if (menuVisibilityChanged)
                DispatcherQueue.TryEnqueue(() => { if (ExtraMenuPanel.Visibility == Visibility.Visible) PositionPlayerMenus(); });
        }
        finally { sizingControls = false; }
        UpdateDanmakuSafeInsets();
    }
}
