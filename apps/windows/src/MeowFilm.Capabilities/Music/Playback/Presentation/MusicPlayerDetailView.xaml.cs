using System.Collections.Specialized;
using System.ComponentModel;
using Microsoft.UI.Xaml;
using Windows.System;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Animation;
using Microsoft.UI.Composition;
using Microsoft.UI.Xaml.Hosting;
using MeowFilm.Desktop;
using MeowFilm.Desktop.Artwork;

namespace MeowFilm.Capabilities;

public partial class MusicPlayerDetailView : UserControl
{
    private const double ScrollLeadSeconds = 0.16;
    private async Task RunUiAction(Func<Task> action)
    {
        try { await action(); }
        catch (OperationCanceledException) { }
        catch (Exception error) { NoticeOutlet.Post(this, MusicErrors.ErrorText(error), this); }
    }
    public MusicPlaybackCoordinator Playback { get; }
    public MusicLyricCoordinator Lyrics { get; }
    private readonly Action<bool>? onDetailVisibilityChanged;
    private readonly MusicPlayerView footer;
    private CancellationTokenSource? lyricResume;
    private bool alignQueued;
    private bool lastShowTranslation, lastHasPreview;
    private int lastDisplayIndex = -1;
    private bool surfaceOpen;
    internal bool IsHostingPlayer => ReferenceEquals(DetailPlayerHost.Content, footer);
    internal void OpenSurface() { surfaceOpen = true; Lyrics.SetPlayerDetailOpen(true); if (IsLoaded) AttachPlayer(); }
    private Storyboard? needleMotion;
    private bool IsVisible => IsLoaded && Visibility == Visibility.Visible && DesktopPresentation.GetIsVisible(this);
    private IDisposable? themeObserver;
    private bool observingVisible;
    private bool? needlePlaying;
    private string lyricPresentationKey;
    private bool playbackSpacePressed;
    private int lastScrollTarget = -1;
    private CompositionScopedBatch? backdropBatch;
    private CancellationTokenSource? artworkRequest;
    private IDisposable? artworkPresentation;

    public MusicPlayerDetailView(
        MusicPlaybackCoordinator playback,
        MusicLyricCoordinator lyrics,
        MusicPlayerView player,
        Action<bool>? onDetailVisibilityChanged = null)
    {
        Playback = playback;
        Lyrics = lyrics;
        this.onDetailVisibilityChanged = onDetailVisibilityChanged;
        lyricPresentationKey = playback.PlaybackPresentationKey;
        InitializeComponent();
        footer = player;
        LyricList.AttachLyrics(lyrics);
        LyricList.BrowseHeld += CancelLyricResume;
        LyricList.BrowseInterrupted += ScheduleLyricResume;
        LyricViewport.PointerWheelChanged += OnLyricViewportPointerWheelChanged;
        LyricList.BrowsePreviewChanged += (row, _) =>
        {
            if (row is not null) Lyrics.PreviewLyric(row);
            UpdatePreviewFrame();
        };
        LyricList.SizeChanged += (_, _) => QueueLyricAlignment(animate: false);
        KeyDown += Detail_KeyDown; KeyUp += Detail_KeyUp;
        LostFocus += (_, _) => playbackSpacePressed = false;
        Loaded += (_, _) =>
        {
            if (surfaceOpen) AttachPlayer();
            SetVisible(IsVisible);
        };
        Unloaded += (_, _) =>
        {
            if (IsLoaded) return;
            SetVisible(false);
            if (!surfaceOpen) ReleasePlayer();
            needleMotion = null;
        };
        RegisterPropertyChangedCallback(DesktopPresentation.IsVisibleProperty, (_, _) => SetVisible(IsVisible));
        RegisterPropertyChangedCallback(UIElement.VisibilityProperty, (_, _) => SetVisible(IsVisible));
        RefreshTranslation();
    }

    private void SetVisible(bool visible)
    {
        DetailRecord.Playing = Playback.IsPlaying && visible;
        if (!visible) ResetBackdropTransition();
        LyricList.SetHostVisible(visible);
        SyncBackgroundVisuals(visible);
        if (visible)
        {
            if (!observingVisible)
            {
                observingVisible = true;
                Lyrics.PropertyChanged += OnLyricsChanged;
                Playback.PropertyChanged += OnPlaybackChanged;
                Lyrics.Lyrics.CollectionChanged += OnLyricRowsChanged;
                themeObserver?.Dispose();
                themeObserver = DesktopTheme.Observe(this, RefreshDetailPalette);
            }
            if (lyricPresentationKey != Playback.PlaybackPresentationKey)
            {
                lyricPresentationKey = Playback.PlaybackPresentationKey;
                StopLyricMotion();
            }
            lastShowTranslation = Lyrics.ShowLyricTranslation; lastDisplayIndex = Lyrics.LyricDisplayIndex; lastHasPreview = Lyrics.HasLyricPreview;
            RefreshTranslation();
            QueueLyricAlignment();
            SyncNeedle();
            return;
        }
        if (observingVisible)
        {
            observingVisible = false;
            Lyrics.PropertyChanged -= OnLyricsChanged;
            Playback.PropertyChanged -= OnPlaybackChanged;
            Lyrics.Lyrics.CollectionChanged -= OnLyricRowsChanged;
            themeObserver?.Dispose(); themeObserver = null;
        }
        StopLyricMotion();
        playbackSpacePressed = false;
        needleMotion?.Stop(); needlePlaying = null;
        artworkRequest?.Cancel();
        artworkPresentation?.Dispose(); artworkPresentation = null;
    }

    private void SyncBackgroundVisuals(bool detailVisible)
    {
        if (surfaceOpen) AttachPlayer();
        onDetailVisibilityChanged?.Invoke(detailVisible);
    }

    private void OnPlaybackChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (string.IsNullOrEmpty(e.PropertyName) || e.PropertyName == nameof(MusicPlaybackCoordinator.IsPlaying))
            DetailRecord.Playing = Playback.IsPlaying && IsVisible;
        if ((string.IsNullOrEmpty(e.PropertyName) || e.PropertyName == nameof(MusicPlaybackCoordinator.PlayerBackground)) && !DesktopTheme.GetIsHighContrast(this))
        {
            SetPlayerBackground(Playback.PlayerBackground);
            ApplyLyricPalette();
        }
        if ((string.IsNullOrEmpty(e.PropertyName) || e.PropertyName == nameof(MusicPlaybackCoordinator.PlaybackPresentationKey)) &&
            lyricPresentationKey != Playback.PlaybackPresentationKey)
        {
            lyricPresentationKey = Playback.PlaybackPresentationKey;
            StopLyricMotion();
            QueueLyricAlignment();
        }
        if ((string.IsNullOrEmpty(e.PropertyName) || e.PropertyName == nameof(MusicPlaybackCoordinator.IsPlaying)) && IsVisible)
            SyncNeedle();
    }

    private void RefreshDetailPalette()
    {
        bool contrast = DesktopTheme.GetIsHighContrast(this);
        if (contrast) ResetBackdropTransition();
        Foreground = contrast
            ? SystemAppearance.GetElementBrush(global::Windows.UI.ViewManagement.UIElementType.WindowText)
            : (Brush)DesktopVisual.Resource(this, "Player.DetailText");
        DetailMetadata.Opacity = contrast ? 1 : .68;
        if (!contrast) ApplyLyricPalette();
        PageBackdrop.Background = contrast
            ? SystemAppearance.GetElementBrush(global::Windows.UI.ViewManagement.UIElementType.Window)
            : Playback.PlayerBackground;
    }

    private void ApplyLyricPalette()
    {
        LyricList.Resources["LyricHighlight"] = MusicPlayerArtwork.LyricHighlight(Playback.PlayerBackground);
        LyricList.Resources["LyricUnsung"] = MusicPlayerArtwork.LyricUnsung(Playback.PlayerBackground);
        LyricList.Resources["LyricNormal"] = MusicPlayerArtwork.LyricNormal(Playback.PlayerBackground);
        LyricList.Resources["LyricHighlightGlow"] = MusicPlayerArtwork.LyricHighlightGlow(Playback.PlayerBackground);
        LyricList.Resources["LyricBackdrop"] = MusicPlayerArtwork.Backdrop(Playback.PlayerBackground);
        LyricList.RefreshPalette();
    }

    private void SetPlayerBackground(Brush background)
    {
        var previous = PageBackdrop.Background;
        if (!IsVisible || !DesktopVisual.CanAnimate(this) || previous is null || ReferenceEquals(previous, background))
        {
            ResetBackdropTransition();
            PageBackdrop.Background = background;
            return;
        }

        ResetBackdropTransition();
        PageBackdropPrevious.Background = previous;
        PageBackdrop.Background = background;
        var visual = ElementCompositionPreview.GetElementVisual(PageBackdrop);
        visual.Opacity = 0;
        var animation = visual.Compositor.CreateScalarKeyFrameAnimation();
        animation.InsertKeyFrame(0, 0);
        animation.InsertKeyFrame(1, 1);
        animation.Duration = TimeSpan.FromMilliseconds(300);
        var batch = visual.Compositor.CreateScopedBatch(CompositionBatchTypes.Animation);
        backdropBatch = batch;
        batch.Completed += (_, _) =>
        {
            if (!ReferenceEquals(backdropBatch, batch)) return;
            visual.Opacity = 1;
            PageBackdropPrevious.Background = null;
            backdropBatch = null;
        };
        visual.StartAnimation("Opacity", animation);
        batch.End();
    }

    private void ResetBackdropTransition()
    {
        backdropBatch?.Dispose();
        backdropBatch = null;
        if (PageBackdrop is null) return;
        ElementCompositionPreview.GetElementVisual(PageBackdrop).StopAnimation("Opacity");
        ElementCompositionPreview.GetElementVisual(PageBackdrop).Opacity = 1;
        PageBackdropPrevious.Background = null;
    }

    private void RefreshTranslation()
    {
        LyricTranslationButton.Visibility = Lyrics.HasTranslation ? Visibility.Visible : Visibility.Collapsed;
        LyricRomanizationButton.Visibility = Lyrics.HasRomanization ? Visibility.Visible : Visibility.Collapsed;
        LyricMainButton.Visibility = Lyrics.HasTranslation && Lyrics.HasRomanization ? Visibility.Visible : Visibility.Collapsed;
        TranslationSlash.Visibility = Lyrics.ShowLyricTranslation ? Visibility.Collapsed : Visibility.Visible;
        RomanizationSlash.Visibility = Lyrics.ShowRomanization ? Visibility.Collapsed : Visibility.Visible;
        MainSlash.Visibility = Lyrics.ShowMainLyric ? Visibility.Collapsed : Visibility.Visible;
        string label = Lyrics.ShowLyricTranslation ? "隐藏译文歌词" : "显示译文歌词";
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(LyricTranslationButton, label);
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetItemStatus(LyricTranslationButton, Lyrics.ShowLyricTranslation ? "已显示" : "已隐藏");
        LyricTranslationButton.Background = Lyrics.ShowLyricTranslation ? (Brush)Resources["Player.TranslationActiveBg"] : DesktopVisual.TransparentBrush;
    }

    private async void Detail_KeyDown(object sender, KeyRoutedEventArgs e)
    {
        if (e.Key != VirtualKey.Space) return;
        var command = HandlePlaybackSpace(e.OriginalSource, true, e.KeyStatus.WasKeyDown, DesktopVisual.Modifiers);
        e.Handled |= command.Handled;
        await RunUiAction(() => command.Work);
    }

    private void DelayLyric_Click(object sender, RoutedEventArgs e) => Lyrics.AdjustLyricOffset(.5);
    private void AdvanceLyric_Click(object sender, RoutedEventArgs e) => Lyrics.AdjustLyricOffset(-.5);
    private void Main_Click(object sender, RoutedEventArgs e) => Lyrics.ToggleMainLyric();
    private void Romanization_Click(object sender, RoutedEventArgs e) => Lyrics.ToggleRomanization();
    private async void Translation_Click(object sender, RoutedEventArgs e) => await RunUiAction(() => Playback.ExecuteMediaShortcutAsync(MediaShortcutAction.ToggleTranslation));

    private void Detail_KeyUp(object sender, KeyRoutedEventArgs e)
    {
        if (e.Key == VirtualKey.Space) e.Handled |= HandlePlaybackSpace(e.OriginalSource, false).Handled;
    }

    internal (bool Handled, Task Work) HandlePlaybackSpace(object originalSource, bool down,
        bool repeat = false, VirtualKeyModifiers modifiers = VirtualKeyModifiers.None)
    {
        if (!down)
        {
            if (!playbackSpacePressed) return (false, Task.CompletedTask);
            playbackSpacePressed = false;
            return (IsVisible && Lyrics.IsLyrics && IsPlaybackKeySource(originalSource), Task.CompletedTask);
        }
        if (!IsVisible || !Lyrics.IsLyrics || !IsPlaybackKeySource(originalSource) ||
            modifiers != VirtualKeyModifiers.None) return (false, Task.CompletedTask);
        if (playbackSpacePressed) return (true, Task.CompletedTask);
        if (!Playback.CanTogglePlayback) return (false, Task.CompletedTask);
        playbackSpacePressed = true;
        return (true, repeat ? Task.CompletedTask : Playback.TogglePlaybackAsync());
    }

    private bool IsPlaybackKeySource(object originalSource)
    {
        for (var node = originalSource as DependencyObject; node is not null; node = VisualTreeHelper.GetParent(node))
        {
            if (node is TextBox or RichEditBox or PasswordBox or ComboBox or MenuFlyoutPresenter or Popup or Slider) return false;
            if (ReferenceEquals(node, this)) return true;
        }
        return false;
    }

    internal Task ActivateAsync(CancellationToken cancellationToken)
    {
        cancellationToken.ThrowIfCancellationRequested();
        artworkRequest?.Cancel();
        var request = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
        artworkRequest = request;
        var artwork = PrepareArtwork();
        var lyrics = Lyrics.RestoreLyricsAsync().WaitAsync(cancellationToken);
        return Task.WhenAll(artwork, lyrics);

        async Task PrepareArtwork()
        {
            try
            {
                var prepared = await DetailRecord.PrepareArtworkAsync(request.Token);
                if (request.IsCancellationRequested || !ReferenceEquals(artworkRequest, request))
                { prepared.Dispose(); return; }
                artworkPresentation?.Dispose(); artworkPresentation = prepared;
            }
            catch (OperationCanceledException) { }
            finally
            {
                if (ReferenceEquals(artworkRequest, request)) artworkRequest = null;
                request.Dispose();
            }
        }
    }

    internal void Deactivate()
    {
        surfaceOpen = false;
        Lyrics.SetPlayerDetailOpen(false);
        playbackSpacePressed = false;
        artworkRequest?.Cancel();
        if (!IsVisible) { artworkPresentation?.Dispose(); artworkPresentation = null; }
        StopLyricMotion();
        SyncBackgroundVisuals(detailVisible: false);
        ReleasePlayer();
    }

    private void OnLyricsChanged(object? sender, PropertyChangedEventArgs e)
    {
        bool positionChanged = e.PropertyName == nameof(MusicLyricCoordinator.LyricPositionSeconds);
        if (positionChanged || string.IsNullOrEmpty(e.PropertyName))
        {
            if (IsVisible && !LyricList.IsBrowsing && lyricResume is null && !Lyrics.HasLyricPreview)
            {
                int target = ScrollTargetIndex();
                if (target != lastScrollTarget)
                {
                    lastScrollTarget = target;
                    QueueLyricAlignment();
                }
            }
            if (positionChanged) return;
        }
        if (Lyrics.ShowLyricTranslation != lastShowTranslation || e.PropertyName == nameof(MusicLyricCoordinator.ShowLyricTranslation))
        {
            lastShowTranslation = Lyrics.ShowLyricTranslation; RefreshTranslation(); LyricList.InvalidateRowHeights();
            if (Lyrics.HasLyricPreview && (LyricList.IsBrowsing || lyricResume is not null)) DispatcherQueue.TryEnqueue(() => { if (!IsLoaded || !IsVisible || !Lyrics.HasLyricPreview) return; UpdatePreviewFrame(); if (!LyricList.IsManipulating) LyricList.AlignIndex(Lyrics.LyricDisplayIndex, animate: false, preview: true); });
            else { LyricList.InvalidateAlignment(); QueueLyricAlignment(); }
        }
        if (Lyrics.LyricDisplayIndex != lastDisplayIndex || Lyrics.HasLyricPreview != lastHasPreview)
        {
            lastDisplayIndex = Lyrics.LyricDisplayIndex; lastHasPreview = Lyrics.HasLyricPreview;
            if (IsVisible && !LyricList.IsBrowsing && lyricResume is null) { if (Lyrics.HasLyricPreview) LyricList.InvalidateAlignment(); QueueLyricAlignment(); }
        }
    }

    private int ScrollTargetIndex()
    {
        if (Lyrics.HasLyricPreview) return Math.Max(0, Lyrics.LyricDisplayIndex);
        int count = Lyrics.Lyrics.Count;
        if (count == 0) return 0;
        int active = Lyrics.ActiveLyricIndex;
        if (active < 0) return 0;
        double position = Lyrics.LyricPositionSeconds;
        int target = active;
        if (active + 1 < count)
        {
            var current = Lyrics.Lyrics[active];
            var next = Lyrics.Lyrics[active + 1];
            double trigger = Math.Max(LastWordEnd(current), next.Time - ScrollLeadSeconds);
            if (position >= trigger) target = active + 1;
        }
        return target;
    }
    private static double LastWordEnd(MusicLyricRow row) => row.Words is { Count: > 0 } words
        ? words.Max(word => word.Time + Math.Max(0, word.Duration))
        : row.Time;

    private void OnLyricViewportPointerWheelChanged(object sender, PointerRoutedEventArgs e)
    {
        if (!e.Handled) { var properties = e.GetCurrentPoint(LyricList).Properties; if (!properties.IsHorizontalMouseWheel && properties.MouseWheelDelta != 0 && LyricList.BrowseWheel(properties.MouseWheelDelta)) e.Handled = true; }
    }

    private void OnLyricRowsChanged(object? sender, NotifyCollectionChangedEventArgs e)
    {
        LyricList.ResetRows();
        QueueLyricAlignment();
    }

    private void SyncNeedle()
    {
        if (needlePlaying == Playback.IsPlaying) return;
        needlePlaying = Playback.IsPlaying; double from = NeedleRotation.Angle;
        needleMotion?.Stop(); NeedleRotation.Angle = Playback.IsPlaying ? 25 : 0;
        if (IsVisible && DesktopVisual.CanAnimate(this))
            needleMotion = DesktopVisual.AnimateDouble(NeedleRotation, "Angle", from, NeedleRotation.Angle, TimeSpan.FromMilliseconds(450));
    }

    private void UpdatePreviewFrame()
    {
        if (!Lyrics.HasLyricPreview) return;
        LyricPreviewFrame.Height = LyricList.RowHeight(Lyrics.LyricDisplayIndex);
    }

    private void QueueLyricAlignment(bool animate = true)
    {
        if (alignQueued) return;
        alignQueued = DispatcherQueue.TryEnqueue(() =>
        {
            alignQueued = false;
            if (!IsLoaded || !IsVisible) return;
            if (Lyrics.HasLyricPreview)
            {
                UpdatePreviewFrame();
                if (!LyricList.IsBrowsing && lyricResume is null)
                    LyricList.AlignIndex(Lyrics.LyricDisplayIndex, animate: true, preview: true);
            }
            else if (!LyricList.IsBrowsing && lyricResume is null)
                AlignActiveLyric(animate);
        });
    }

    private void AlignActiveLyric(bool? animate = null)
    {
        int index = ScrollTargetIndex();
        if (index >= Lyrics.Lyrics.Count) return;
        lastScrollTarget = index;
        LyricList.AlignIndex(index, animate ?? Lyrics.ActiveLyricIndex >= 0);
    }

    private void CancelLyricResume() { lyricResume?.Cancel(); lyricResume = null; }

    private async void ScheduleLyricResume()
    {
        CancelLyricResume();
        var delay = new CancellationTokenSource(); lyricResume = delay;
        try
        {
            await Task.Delay(TimeSpan.FromSeconds(5), delay.Token);
            if (!ReferenceEquals(lyricResume, delay) || !IsVisible) return;
            lyricResume = null; Lyrics.CancelLyricPreview(); if (Lyrics.Lyrics.Count == 0) LyricList.StopMotion(); else AlignActiveLyric(animate: true);
        }
        catch (OperationCanceledException) when (delay.IsCancellationRequested) { }
        finally { if (ReferenceEquals(lyricResume, delay)) lyricResume = null; delay.Dispose(); }
    }

    public event Action<MusicPlayerView>? PlayerReleased;
    private void AttachPlayer()
    {
        if (ReferenceEquals(DetailPlayerHost.Content, footer)) return;
        if (footer.Parent is ContentControl host) host.Content = null;
        else if (footer.Parent is Panel panel) panel.Children.Remove(footer);
        footer.SetDetailMode(true); DetailPlayerHost.Content = footer;
    }
    private void ReleasePlayer()
    {
        if (!ReferenceEquals(DetailPlayerHost.Content, footer)) return;
        DetailPlayerHost.Content = null; footer.SetDetailMode(false); PlayerReleased?.Invoke(footer);
    }

    private void StopLyricMotion()
    {
        CancelLyricResume();
        Lyrics.CancelLyricPreview();
        alignQueued = false;
        lastScrollTarget = -1;
        LyricList.StopMotion();
    }

    private async void PlayLyric_Click(object sender, RoutedEventArgs e)
    {
        if (!Lyrics.CanConfirmLyricPreview) return;
        CancelLyricResume();
        LyricList.StopMotion();
        await RunUiAction(Lyrics.ConfirmLyricPreviewAsync);
        QueueLyricAlignment();
    }

    private async void DetailRecord_SwipeCommitted(object? sender, MusicRecordSwipeEventArgs e)
    {
        try { await RunUiAction(() => Playback.StepFromPresentationAsync(e.Direction > 0, e.Identity)); }
        finally { DetailRecord.ResolveSwipe(e.Identity); }
    }
}
