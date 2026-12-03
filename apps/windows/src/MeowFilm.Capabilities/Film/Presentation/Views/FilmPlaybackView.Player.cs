using MeowFilm.Desktop;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Animation;
using Microsoft.UI.Xaml.Shapes;
using System.ComponentModel;
using System.Globalization;
using Windows.Foundation;
using Windows.System;

namespace MeowFilm.Capabilities;

public partial class FilmPlaybackView
{
    internal bool DebugControlsVisible => PlayerChrome is not null && PlayerChrome.Visibility == Visibility.Visible && PlayerChrome.Opacity > 0.01 && (!shortVideoMode || ShortVideoChrome.Visibility == Visibility.Visible);
    internal string DebugActivePlayerPanel => SettingsPanel.Visibility == Visibility.Visible ? "settings" : ExtraMenuPanel.Visibility == Visibility.Visible && ReferenceEquals(extraMenuAnchor, PanButton) ? "pan" : ExtraMenuPanel.Visibility == Visibility.Visible && ReferenceEquals(extraMenuAnchor, QualityButton) ? "quality" : "none";

    internal void DebugSetPlayerPanel(string panel, bool? open)
    {
        if (boundPage is null) throw new InvalidOperationException("NO_ACTIVE_FILM_PAGE");
        bool wantOpen = panel != "none" && (open ?? (DebugActivePlayerPanel != panel));
        if (!wantOpen) { ClosePlayerMenus(); ShowPlayerControls(); return; }
        if (panel == "settings")
        {
            ClosePlayerMenus(); SettingsPanel.Visibility = Visibility.Visible;
            SetPlayerButtonActive(SettingsButton, true);
            AutomationProperties.SetItemStatus(SettingsButton, "已展开");
            PositionPlayerMenus(); ShowPlayerControls(); return;
        }
        var options = panel == "pan" ? boundPage.PlayerPanOptions : boundPage.PlayerQualityOptions;
        if (options.Count == 0) throw new InvalidOperationException("NO_PLAYER_PANEL_OPTIONS");
        if (DebugActivePlayerPanel != panel) ShowMenu(panel == "pan" ? PanButton : QualityButton, options, panel);
        else { PositionPlayerMenus(); ShowPlayerControls(); }
    }

    private readonly DispatcherTimer controlsTimer = new() { Interval = TimeSpan.FromMilliseconds(2200) };
    private readonly DispatcherTimer pictureClickTimer = new() { Interval = TimeSpan.FromMilliseconds(220) };
    private Button? extraMenuAnchor;
    private readonly Dictionary<Button, (INotifyPropertyChanged Model, PropertyChangedEventHandler Handler)> optionSubscriptions = [];
    private Storyboard? volumeAnimation;
    private bool volumeExpanded, sizingControls, controlsHovered;
    private bool projectedPan, projectedQuality, projectedActions, shortVideoMode;
    private readonly SolidColorBrush playerNormal = DesktopVisual.Brush("#0FFFFFFF");
    private readonly SolidColorBrush playerBorder = DesktopVisual.Brush("#1FFFFFFF");
    private readonly SolidColorBrush playerIconBorder = DesktopVisual.Brush("#14FFFFFF");
    private readonly SolidColorBrush playerMenuBorder = DesktopVisual.Brush("#1AFFFFFF");
    private readonly SolidColorBrush playerForeground = DesktopVisual.Brush("#EBFFFFFF");
    private readonly SolidColorBrush playerActive = DesktopVisual.Brush("#2E22C55E");
    private readonly SolidColorBrush playerActiveBorder = DesktopVisual.Brush("#8C22C55E");
    private readonly SolidColorBrush playerActiveForeground = DesktopVisual.Brush("#FF4ADE80");
    private LinearGradientBrush? stageGradient, errorGradient;
    private double stageFraction;

    private FilmPlaybackPage? clickPage;
    private string? clickIdentity;
    private bool playerInputInitialized, keyboardControls, wasPlaying, wasBusy, wasBuffering;
    private int audibleVolume = 80;
    private bool? playingGlyph;
    private Button[]? collapsibleButtons;
    private Geometry? playGlyphGeometry, pauseGlyphGeometry, fullscreenGlyphGeometry, exitFullscreenGlyphGeometry;
    private Button[]? iconButtons;
    private Microsoft.UI.Xaml.Shapes.Path[]? playerIcons;


    private void InitializePlayerInput()
    {
        if (playerInputInitialized) return;
        playerInputInitialized = true;
        controlsTimer.Tick += (_, _) =>
        {
            controlsTimer.Stop();
            if (CanHidePlayerControls()) SetPlayerControls(false);
        };
        pictureClickTimer.Tick += async (_, _) =>
        {
            pictureClickTimer.Stop();
            var page = clickPage; var identity = clickIdentity; clickPage = null; clickIdentity = null;
            if (page is not null && ReferenceEquals(page, boundPage) && identity == page.MediaIdentity)
                await ExecuteAsync(page, page.PauseOrResumeAsync);
        };
    }

    private void DetachControls()
    {
        if (mediaSurface is { } surface)
        {
            ClosePlayerMenus(); surface.Content = null; mediaSurface = null;
        }
        if (!VideoPicture.Children.Contains(PlayerOverlay)) VideoPicture.Children.Add(PlayerOverlay);
    }
    private void Overlay_Loaded(object sender, RoutedEventArgs e) { InitializePlayerInput(); ShowPlayerControls(); }
    private void Overlay_Unloaded(object sender, RoutedEventArgs e)
    {
        if (PlayerOverlay.IsLoaded) return;
        CancelPlayerInput();
    }
    private void Overlay_SizeChanged(object sender, SizeChangedEventArgs e)
    {
        UpdateControlLayout();
        PositionPlayerMenus();
        PlayerStatusStack.Width = Math.Max(0, Math.Min(520, PlayerOverlay.ActualWidth - 48));
    }
    private bool CanHidePlayerControls() => boundPage is { IsPlaying: true, PlayerBusy: false, PlayerBuffering: false } &&
        !controlsHovered && !HasPlayerMenu && seekingPage is null && !(keyboardControls &&
            DesktopVisual.ContainsFocus(ControlBar));
    private bool HasPlayerMenu => ExtraMenuPanel.Visibility == Visibility.Visible || SettingsPanel.Visibility == Visibility.Visible;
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
        if (becomingVisible) UpdateControlLayout();
    }
    private void Player_MouseEnter(object sender, PointerRoutedEventArgs e) => ShowPlayerControls();
    private void Player_MouseMove(object sender, PointerRoutedEventArgs e) { keyboardControls = false; ShowPlayerControls(); }
    private void Player_MouseLeave(object sender, PointerRoutedEventArgs e)
    {
        controlsTimer.Stop(); if (CanHidePlayerControls()) SetPlayerControls(false);
    }
    private void Controls_MouseDown(object sender, PointerRoutedEventArgs e) => ShowPlayerControls();
    private void SettingsPanel_Tapped(object sender, TappedRoutedEventArgs e)
    {
        e.Handled = true;
        ShowPlayerControls();
    }

    private async void AudioTrack_Click(object sender, RoutedEventArgs e)
    {
        ShowPlayerControls();
        if (boundPage is not { HasOutput: true } page ||
            sender is not Button { Tag: FilmTrackOption { TrackIndex: int index, IsSelected: false } }) return;
        await ExecuteAsync(page, () => page.SelectAudioTrackAsync(index), "切换音轨失败");
    }

    private async void SubtitleTrack_Click(object sender, RoutedEventArgs e)
    {
        ShowPlayerControls();
        if (boundPage is not { HasOutput: true } page ||
            sender is not Button { Tag: FilmTrackOption { IsSelected: false } option }) return;
        await ExecuteAsync(page, () => page.SelectSubtitleTrackAsync(option.TrackIndex), "切换字幕失败");
    }

    private async void VideoTrack_Click(object sender, RoutedEventArgs e)
    {
        ShowPlayerControls();
        if (boundPage is not { HasOutput: true } page ||
            sender is not Button { Tag: FilmTrackOption { TrackIndex: int index, IsSelected: false } }) return;
        await ExecuteAsync(page, () => page.SelectVideoTrackAsync(index), "切换视频轨失败");
    }

    private async void Chapter_Click(object sender, RoutedEventArgs e)
    {
        ShowPlayerControls();
        if (boundPage is not { CanSeek: true } page ||
            sender is not Button { Tag: FilmChapterOption chapter }) return;
        await ExecuteAsync(page, () => page.SelectChapterAsync(chapter), "章节跳转失败");
    }

    private async void SkipIntro_Click(object sender, RoutedEventArgs e)
    {
        ShowPlayerControls();
        if (boundPage is not { HasOutput: true, SkipIntroVisible: true } page) return;
        await ExecuteAsync(page, page.SkipIntroAsync, "跳过片头失败");
    }

    private async void SkipOutro_Click(object sender, RoutedEventArgs e)
    {
        ShowPlayerControls();
        if (boundPage is not { HasOutput: true, SkipOutroVisible: true } page) return;
        await ExecuteAsync(page, page.SkipOutroAsync, "跳过片尾失败");
    }

    private static bool IsPlayerControl(DependencyObject? target)
    {
        for (var item = target; item is not null; item = VisualTreeHelper.GetParent(item))
            if (item is ButtonBase or Slider or Selector or TextBox or PasswordBox or MenuFlyoutItemBase) return true;
        return false;
    }
    private void Picture_Tapped(object sender, TappedRoutedEventArgs e)
    {
        if (IsPlayerControl(e.OriginalSource as DependencyObject) || boundPage?.ShortVideo == true) return;
        e.Handled = true;
        if (HasPlayerMenu) { ClosePlayerMenus(); return; }
        SchedulePictureClick();
    }
    private void Picture_DoubleTapped(object sender, DoubleTappedRoutedEventArgs e)
    {
        if (IsPlayerControl(e.OriginalSource as DependencyObject)) return;
        e.Handled = true; pictureClickTimer.Stop(); clickPage = null; clickIdentity = null;
        ToggleFullscreen();
    }
    private void SchedulePictureClick()
    {
        InitializePlayerInput(); pictureClickTimer.Stop();
        clickPage = boundPage; clickIdentity = boundPage?.MediaIdentity;
        pictureClickTimer.Start(); ShowPlayerControls();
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
        if (key == VirtualKey.Escape && playerWindow is { } window)
        {
            window.Close(); return true;
        }
        keyboardControls = true; ShowPlayerControls();
        if (IsPlayerControl(source)) return false;
        switch (key)
        {
            case VirtualKey.Space:
                if (repeat) return false;
                work = ExecuteAsync(page, page.PauseOrResumeAsync);
                return true;
            case VirtualKey.Left when page.CanSeek:
            case VirtualKey.Right when page.CanSeek:
                double target = Math.Clamp(page.Position + (key == VirtualKey.Left ? -5 : 5), 0, page.Duration);
                work = ExecuteAsync(page, () => page.SeekAsync(target), "跳转失败");
                return true;
            default: return false;
        }
    }
    private void CancelPlayerInput()
    {
        controlsTimer.Stop(); pictureClickTimer.Stop(); clickPage = null; clickIdentity = null;
        controlsHovered = false; volumeAnimation?.Stop(); volumeExpanded = false; VolumeSlider.Width = 0; VolumeSlider.Margin = new Thickness(0);
        ClosePlayerMenus(); CancelSeek(); swipeStart = null; ShortVideoGesture.ReleasePointerCaptures();
        if (BufferSpinner is not null) UnloadObject(BufferSpinner); wasBuffering = false;
    }
    private void Settings_Click(object sender, RoutedEventArgs e)
    {
        bool opening = SettingsPanel.Visibility != Visibility.Visible; ClosePlayerMenus();
        SettingsPanel.Visibility = opening ? Visibility.Visible : Visibility.Collapsed;
        SetPlayerButtonActive(SettingsButton, opening);
        AutomationProperties.SetItemStatus(SettingsButton, opening ? "已展开" : "已收起");
        PositionPlayerMenus(); ShowPlayerControls();
    }
    private void ClosePlayerMenus()
    {
        if (extraMenuAnchor is { } button)
        {
            SetPlayerButtonActive(button, false);
            AutomationProperties.SetItemStatus(button, "已收起");
        }
        extraMenuAnchor = null;
        ExtraMenuPanel.Visibility = Visibility.Collapsed;
        ExtraMenuItems.Children.Clear();
        SettingsPanel.Visibility = Visibility.Collapsed;
        SetPlayerButtonActive(SettingsButton, false);
        SetPlayerButtonActive(ShortVideoRateButton, false);
        AutomationProperties.SetItemStatus(SettingsButton, "已收起");
    }
    private void Volume_Enter(object sender, PointerRoutedEventArgs e) => SetVolumeExpanded(true);
    private void Volume_Leave(object sender, PointerRoutedEventArgs e)
    {
        if (!DesktopVisual.ContainsFocus(VolumeSlider)) SetVolumeExpanded(false);
    }
    private void SetVolumeExpanded(bool expanded)
    {
        if (volumeExpanded == expanded) return;
        volumeExpanded = expanded;
        VolumeSlider.Margin = new Thickness(expanded ? 8 : 0, 0, 0, 0);
        volumeAnimation?.Stop();
        var animation = new DoubleAnimation { To = expanded ? 86 : 0, Duration = TimeSpan.FromMilliseconds(160), EnableDependentAnimation = true };
        Storyboard.SetTarget(animation, VolumeSlider); Storyboard.SetTargetProperty(animation, "Width");
        volumeAnimation = new Storyboard(); volumeAnimation.Children.Add(animation); volumeAnimation.Begin();
        ShowPlayerControls();
    }
    private void Volume_SizeChanged(object sender, SizeChangedEventArgs e) => UpdateControlLayout();
    private void Mute_Click(object sender, RoutedEventArgs e)
    {
        if (boundPage is not { HasOutput: true } page) return;
        if (page.Volume > 0) { audibleVolume = page.Volume; page.Volume = 0; } else page.Volume = audibleVolume;
        ShowPlayerControls();
    }
    private void UpdatePlayerWindowState()
    {
        bool full = playerWindow is not null && !pip;
        string fullscreenName = full ? "退出全屏" : "全屏";
        string pipName = playerWindow is not null && pip ? "退出画中画" : "画中画";
        AutomationProperties.SetName(FullscreenButton, fullscreenName);
        AutomationProperties.SetName(PipButton, pipName);
        AutomationProperties.SetItemStatus(PipButton, pip ? "已开启" : "已关闭");
        FullscreenIcon.Data = full
            ? exitFullscreenGlyphGeometry ??= DesktopVisual.Geometry("M5,16 H8 V19 H10 V14 H5 Z M5,10 H10 V5 H8 V8 H5 Z M19,16 V14 H14 V19 H16 V16 Z M14,5 V10 H19 V8 H16 V5 Z")
            : fullscreenGlyphGeometry ??= DesktopVisual.Geometry("M7,7 H10 V5 H5 V10 H7 Z M17,7 V10 H19 V5 H14 V7 Z M10,19 H7 V16 H5 V21 H10 Z M19,16 H17 V19 H14 V21 H19 Z");
        SetPlayerButtonActive(PipButton, pip);
        PipFrameIcon.Fill = PipInnerIcon.Fill = PipButton.Foreground;
        PipInnerIcon.Data = DesktopVisual.Geometry(pip ? "M14,10 H10 V14 H14 Z" : "M13,11 H19 V15 H13 Z");
        SetPlayerButtonActive(FullscreenButton, full);
        FullscreenIcon.Fill = FullscreenButton.Foreground;
        PipFrameIcon.Fill = PipInnerIcon.Fill = PipButton.Foreground;
        CardClip.SetRadius(PlayerFrame, playerWindow is null ? 12 : 0);
        UpdateControlLayout();
    }
    private void UpdatePlayerProgress()
    {
        if (boundPage is not { } page) return;
        SeekSlider.BufferedFraction = ShortVideoSeek.BufferedFraction = page.BufferedFraction;
        if (seekingPage is not null) return;
        int previousLength = PlayerTime.Text.Length;
        PlayerTime.Text = page.ProgressLabel;
        SeekSlider.Maximum = ShortVideoSeek.Maximum = Math.Max(0, page.Duration);
        SeekSlider.Value = ShortVideoSeek.Value = page.Position;
        if (PlayerTime.Text.Length != previousLength) UpdateControlLayout();
    }

    private void UpdatePlayerState()
    {
        if (boundPage is not { } page) return;
        projectedPan = page.PlayerPanVisible; projectedQuality = page.PlayerQualityVisible;
        projectedActions = page.ShowPlayerSwitchActions;
        PanButton.IsEnabled = page.CanPlay && page.PlayerPanOptionCount > 0;
        QualityButton.IsEnabled = page.CanPlay && page.PlayerQualityOptionCount > 0;
        shortVideoMode = page.ShortVideo;
        ControlBar.Visibility = page.ShortVideo ? Visibility.Collapsed : Visibility.Visible;
        ShortVideoChrome.Visibility = page.ShortVideo ? Visibility.Visible : Visibility.Collapsed;
        ShortVideoResume.Visibility = page.ShortVideo && page.HasOutput && !page.IsPlaying && !page.PlayerBusy && !page.PlayerBuffering ? Visibility.Visible : Visibility.Collapsed;
        ShortVideoRateButton.Content = page.PlaybackRate.ToString("0.##", CultureInfo.InvariantCulture) + "×";
        UpdateStageProgress(page);
        if (wasPlaying != page.IsPlaying || wasBusy != page.PlayerBusy || wasBuffering != page.PlayerBuffering || !page.IsPlaying)
        {
            wasPlaying = page.IsPlaying; wasBusy = page.PlayerBusy; ShowPlayerControls();
        }
        wasBuffering = page.PlayerBuffering;
        if (wasBuffering) FindName(nameof(BufferSpinner));
        else if (BufferSpinner is not null) UnloadObject(BufferSpinner);
        if (page.Volume > 0) audibleVolume = page.Volume;
        string muteLabel = page.Volume == 0 ? "取消静音" : "静音";
        AutomationProperties.SetName(MuteButton, muteLabel);
        VolumeIcon.Data = DesktopVisual.Geometry(page.Volume == 0
            ? "M3,10 V14 H7 L12,19 V5 L7,10 Z M16.59,12 L19.29,14.7 L17.88,16.11 L15.18,13.41 L12.48,16.11 L11.07,14.7 L13.77,12 L11.07,9.3 L12.48,7.89 L15.18,10.59 L17.88,7.89 L19.29,9.3 Z"
            : "M3,10 V14 H7 L12,19 V5 L7,10 Z M16.5,12 C16.5,10.23 15.48,8.71 14,7.97 V16.03 A4.5,4.5 0 0 0 16.5,12 Z");
        if (playingGlyph != page.IsPlaying)
        {
            playingGlyph = page.IsPlaying;
            PlayIcon.Data = page.IsPlaying
                ? pauseGlyphGeometry ??= DesktopVisual.Geometry("M6,5 H10 V19 H6 Z M14,5 H18 V19 H14 Z")
                : playGlyphGeometry ??= DesktopVisual.Geometry("M8,5 V19 L19,12 Z");
        }
        if (seekingPage is null)
        {
            PlayerTime.Text = page.ProgressLabel;
            SeekSlider.Maximum = ShortVideoSeek.Maximum = Math.Max(0, page.Duration); SeekSlider.Value = ShortVideoSeek.Value = page.Position;
        }
        RetryMediaRecoveryButton.Visibility = page.NoOutput && page.CanRetryMedia ? Visibility.Visible : Visibility.Collapsed;
        OverviewToggle.Content = page.OverviewExpanded ? "收起简介" : "简介";
        AutomationProperties.SetName(OverviewToggle, page.OverviewExpanded ? "收起简介" : "展开简介");
        AutomationProperties.SetItemStatus(OverviewToggle, page.OverviewExpanded ? "已展开" : "已收起");
        OverviewToggle.Opacity = page.HasOverview ? 1 : 0;
        OverviewToggle.IsHitTestVisible = page.HasOverview;
        OverviewToggle.IsTabStop = page.HasOverview;
        DirectorLabel.Opacity = page.HasDirectors ? 1 : 0;
        DirectorNames.Opacity = page.HasDirectors ? 1 : 0;
        CastLabel.Opacity = page.HasCast ? 1 : 0;
        CastNames.Opacity = page.HasCast ? 1 : 0;
        AutomationProperties.SetName(FavoriteButton, (page.IsFavorite ? "取消收藏 " : "收藏 ") + page.Title);
        UpdateControlLayout();
    }
    private void InitializePlayerControls()
    {
        iconButtons = [PlayButton, PreviousButton, NextButton, MuteButton, PipButton, SettingsButton, FullscreenButton];
        playerIcons = [PlayIcon, PreviousIcon, NextIcon, VolumeIcon, SettingsIcon, FullscreenIcon];
        collapsibleButtons = [PanButton, QualityButton, SwitchButton, BlockButton, PipButton];
        ControlBar.PointerEntered += (_, _) => { controlsHovered = true; controlsTimer.Stop(); SetPlayerControls(true); };
        ControlBar.PointerExited += (_, _) => { controlsHovered = false; ShowPlayerControls(); };
    }

    private void SetPlayerButtonActive(Button button, bool active)
    {
        if (ReferenceEquals(button, ShortVideoRateButton))
        {
            button.Background = active ? playerActive : DesktopVisual.Brush("#EB121212");
            button.BorderBrush = active ? playerActiveBorder : DesktopVisual.Brush("#1FFFFFFF");
            button.Foreground = active ? playerActiveForeground : playerForeground;
            return;
        }
        button.Background = active ? playerActive : playerNormal;
        button.BorderBrush = active ? playerActiveBorder : NormalPlayerButtonBorder(button);
        button.Foreground = active ? playerActiveForeground : playerForeground;
        if (button.Content is Microsoft.UI.Xaml.Shapes.Path icon) icon.Fill = button.Foreground;
        if (button == PipButton) PipFrameIcon.Fill = PipInnerIcon.Fill = button.Foreground;
        if (button == FullscreenButton) FullscreenIcon.Fill = button.Foreground;
    }

    private Microsoft.UI.Xaml.Media.Brush NormalPlayerButtonBorder(Button button)
    {
        var resources = Application.Current.Resources;
        if (ReferenceEquals(button.Style, resources["Film.PlayerMenuOption"]) ||
            ReferenceEquals(button.Style, resources["Film.PlayerOption"])) return playerMenuBorder;
        if (ReferenceEquals(button.Style, resources["Film.PlayerButton"])) return playerIconBorder;
        return playerBorder;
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

    private void PositionPlayerMenus()
    {
        if (PlayerOverlay.ActualHeight <= 0) return;
        double bottom = shortVideoMode ? ShortVideoBottom.ActualHeight + 10 : 12 + RightPill.ActualHeight + 10;
        SettingsPanel.Margin = new Thickness(12, 12, 12, bottom);
        SettingsPanel.MaxHeight = Math.Max(0, PlayerOverlay.ActualHeight - bottom - 12);
        ExtraMenuPanel.MaxHeight = Math.Max(0, PlayerOverlay.ActualHeight - bottom - 12);
        if (extraMenuAnchor is { Visibility: Visibility.Visible } anchor && ExtraMenuPanel.Visibility == Visibility.Visible)
        {
            double x = anchor.TransformToVisual(PlayerChrome).TransformPoint(new Point()).X;
            ExtraMenuPanel.Measure(new Size(Math.Max(0, PlayerOverlay.ActualWidth - 24), double.PositiveInfinity));
            double left = Math.Clamp(x, 12, Math.Max(12, PlayerOverlay.ActualWidth - ExtraMenuPanel.DesiredSize.Width - 12));
            ExtraMenuPanel.Margin = new Thickness(left, 12, 12, bottom);
        }
        SkipChapterBar.Margin = new Thickness(12, 0, 12, bottom);
    }

    private void StageProgress_SizeChanged(object sender, SizeChangedEventArgs e) => StageProgressFill.Width = StageProgressTrack.ActualWidth * stageFraction;
    private void UpdateStageProgress(FilmPlaybackPage page)
    {
        bool failed = page.ConnectionFailed || page.ExecutionFailed || page.CurrentStage is "error" or "unavailable";
        stageFraction = failed ? 1 : Math.Clamp(page.PlayerStageProgress, 0, 1);
        StageProgressFill.Width = StageProgressTrack.ActualWidth * stageFraction;
        stageGradient ??= new LinearGradientBrush
        {
            StartPoint = new Point(0, .5), EndPoint = new Point(1, .5),
            GradientStops = [new GradientStop { Color = DesktopVisual.Brush("#FF0EA5E9").Color }, new GradientStop { Color = DesktopVisual.Brush("#FF22C55E").Color, Offset = .5 }, new GradientStop { Color = DesktopVisual.Brush("#FF6366F1").Color, Offset = 1 }]
        };
        errorGradient ??= new LinearGradientBrush
        {
            StartPoint = new Point(0, .5), EndPoint = new Point(1, .5),
            GradientStops = [new GradientStop { Color = DesktopVisual.Brush("#FFF87171").Color }, new GradientStop { Color = DesktopVisual.Brush("#FFFB923C").Color, Offset = 1 }]
        };
        StageProgressFill.Background = failed ? errorGradient : stageGradient;
        PlayerStatus.Foreground = DesktopVisual.Brush(failed ? "#FAFEE2E2" : "#F5F8FAFC");
        StatusSpinner.IsActive = page.PlayerBusy;
    }

    private async void ExitShortVideo_Click(object sender, RoutedEventArgs e) => await ActAsync("shortvideo", new { enabled = false });
    private void ShortVideoRate_Click(object sender, RoutedEventArgs e)
    {
        Settings_Click(sender, e); SetPlayerButtonActive(ShortVideoRateButton, SettingsPanel.Visibility == Visibility.Visible);
    }

    private void ControlBar_SizeChanged(object sender, SizeChangedEventArgs e) => UpdateControlLayout();
    private void UpdateControlLayout()
    {
        if (sizingControls || ControlsRow is null || PlayerOverlay.ActualWidth <= 0) return;
        sizingControls = true;
        try
        {
            bool full = playerWindow is not null && !pip;
            double pillHeight = full ? Math.Clamp(PlayerOverlay.ActualWidth * .0195, 42, 50) : 50;
            double buttonSize = full ? pillHeight - 10 : 34;
            double iconSize = full ? buttonSize * .52 : 18;
            LeftPill.Padding = RightPill.Padding = new Thickness(10, full ? 5 : 8, 10, full ? 5 : 8);
            LeftPill.CornerRadius = RightPill.CornerRadius = new CornerRadius(pillHeight / 2);
            LeftPill.MinHeight = RightPill.MinHeight = pillHeight;
            if (iconButtons is not null) foreach (var button in iconButtons)
            { button.Width = button.Height = buttonSize; button.CornerRadius = new CornerRadius(buttonSize / 2); }
            if (playerIcons is not null) foreach (var icon in playerIcons) icon.Width = icon.Height = iconSize;
            PipIconBox.Width = PipIconBox.Height = iconSize;
            foreach (var button in new[] { PanButton, QualityButton, SwitchButton, BlockButton })
            { button.Height = buttonSize; button.CornerRadius = new CornerRadius(buttonSize / 2); }
            PlayerTime.FontSize = full ? Math.Clamp(pillHeight * .28, 12, 14) : 12;
            PanButton.Visibility = projectedPan ? Visibility.Visible : Visibility.Collapsed;
            QualityButton.Visibility = projectedQuality ? Visibility.Visible : Visibility.Collapsed;
            SwitchButton.Visibility = BlockButton.Visibility = projectedActions ? Visibility.Visible : Visibility.Collapsed;
            PipButton.Visibility = Visibility.Visible;
            LeftPill.Measure(new Size(double.PositiveInfinity, double.PositiveInfinity));
            RightPill.Measure(new Size(double.PositiveInfinity, double.PositiveInfinity));
            double available = Math.Max(0, PlayerOverlay.ActualWidth - 24);
            double required = LeftPill.DesiredSize.Width + RightPill.DesiredSize.Width + 12;
            if (collapsibleButtons is not null) foreach (var button in collapsibleButtons)
            {
                if (required <= available) break;
                if (button.Visibility != Visibility.Visible) continue;
                required -= button.DesiredSize.Width;
                button.Visibility = Visibility.Collapsed;
            }
            Grid.SetRow(RightPill, 0);
            PositionPlayerMenus();
        }
        finally { sizingControls = false; }
    }
}
