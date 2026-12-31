using System.Collections.ObjectModel;
using System.ComponentModel;
using MeowFilm.Capabilities.Library;
using MeowFilm.Desktop;
using MeowFilm.Desktop.Artwork;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Animation;
using Windows.System;

namespace MeowFilm.Capabilities;

/// <summary>The same control is hosted by the shell or the detail page; it owns no second playback state.</summary>
public partial class MusicPlayerView : UserControl
{
    public MusicPlaybackCoordinator Playback { get; }
    public MusicPlaybackClock Clock => Playback.Clock;
    public MusicQueueProjection Queue { get; }
    public MusicLyricCoordinator Lyrics { get; }
    public ObservableCollection<PlaylistRow> Playlists { get; } = [];
    private readonly MusicCollectionService collections;
    private PlayerMenuInput? menuInput;
    private PlayerSurfaceInput? surfaceInput;
    private FlyoutBase? activeFlyout;
    private Task flyoutRetired = Task.CompletedTask;
    private bool openingOverlay, inDetailMode;
    private Storyboard? queueBounceStoryboard;
    private readonly List<IDisposable> registrations = [];
    private IDisposable? themeObserver;
    private DesktopModalHost? sourceHost, fmHost;
    private MusicSourcePickerDialogView? sourcePicker;
    private DesktopModalHost? lyricsHost;
    private MusicLyricPickerDialogView? lyricsPicker;
    private string? scrubKey;
    private string? lastPresentationKey;
    private string rateKey = "", fmKey = "";
    internal MusicFmPanelView FmPanel { get; }

    public MusicPlayerView(MusicPlaybackCoordinator playback, MusicQueueProjection queue, MusicLyricCoordinator lyrics,
        MusicCollectionService collections)
    {
        Playback = playback; Queue = queue; Lyrics = lyrics; this.collections = collections;
        InitializeComponent();
        FmPanel = new(queue, playback, () => fmHost?.RequestClose(), ChooseFmAsync);
        Progress.ScrubStarted += (_, _) => scrubKey = Playback.PlaybackPresentationKey;
        Progress.ScrubCancelled += (_, _) => RestoreProgress();
        VolumeSlider.AddHandler(UIElement.PointerReleasedEvent, new PointerEventHandler(VolumeCommit_PointerReleased), true);
        RateSlider.AddHandler(UIElement.PointerReleasedEvent, new PointerEventHandler(Rate_PointerReleased), true);
        Progress.ScrubCommitted += async (_, _) =>
        {
            var key = scrubKey; double value = Progress.Value; scrubKey = null;
            if (key != Playback.PlaybackPresentationKey) { RestoreProgress(); return; }
            try { await Playback.SeekAsync(value); }
            catch (OperationCanceledException) { }
            catch (Exception error) { RestoreProgress(); NoticeOutlet.Post(this, MusicErrors.ErrorText(error), Playback); }
        };
        foreach (var (flyout, button) in new (FlyoutBase, Button)[] { (ModeMenu, ModeButton), (QualityMenu, QualityButton),
            (MoreMenu, MoreButton), (RatePopup, MoreButton), (VolumePopup, VolumeButton), (PlaylistPopup, PlaylistButton) })
            flyout.Closed += (_, _) =>
            {
                if (!ReferenceEquals(activeFlyout, flyout)) return;
                activeFlyout = null; menuInput?.Closed(button); surfaceInput?.LayerClosed();
            };
        Loaded += (_, _) => Activate();
        Unloaded += (_, _) => { if (!IsLoaded) Deactivate(); };
    }
    public void SetDetailMode(bool inFullscreen)
    {
        inDetailMode = inFullscreen;
        Deactivate();
        RequestedTheme = inFullscreen ? ElementTheme.Dark : ElementTheme.Light;
        ArtworkButton.Visibility = inFullscreen ? Visibility.Collapsed : Visibility.Visible;
        RefreshFooterPalette();
        if (IsLoaded) Activate();
    }
    internal FrameworkElement? ActiveQueueButton =>
        !inDetailMode && IsLoaded && DesktopVisual.IsVisible(QueueButton) &&
        QueueButton.ActualWidth > 0 && QueueButton.ActualHeight > 0
            ? QueueButton
            : null;
    internal void PlayQueueReceiveFeedback()
    {
        ResetQueueReceiveFeedback();
        if (inDetailMode || !IsLoaded || !DesktopVisual.IsVisible(QueueButton) || !DesktopVisual.CanAnimate(QueueButton)) return;
        var storyboard = new Storyboard();
        static DoubleAnimationUsingKeyFrames KeyFrames(DependencyObject target, string property, params (int Ms, double Value)[] frames)
        {
            var anim = new DoubleAnimationUsingKeyFrames { EnableDependentAnimation = true };
            foreach (var (ms, value) in frames)
                anim.KeyFrames.Add(new EasingDoubleKeyFrame { KeyTime = KeyTime.FromTimeSpan(TimeSpan.FromMilliseconds(ms)), Value = value });
            Storyboard.SetTarget(anim, target);
            Storyboard.SetTargetProperty(anim, property);
            return anim;
        }
        (int, double)[] scaleFrames = [(0, 1.0), (75, 1.24), (165, 0.90), (245, 1.07), (300, 0.98), (340, 1.0)];
        (int, double)[] rotationFrames = [(0, 0.0), (75, -8.0), (165, 6.0), (245, -3.0), (300, 1.0), (340, 0.0)];
        storyboard.Children.Add(KeyFrames(QueueButtonTransform, nameof(CompositeTransform.ScaleX), scaleFrames));
        storyboard.Children.Add(KeyFrames(QueueButtonTransform, nameof(CompositeTransform.ScaleY), scaleFrames));
        storyboard.Children.Add(KeyFrames(QueueButtonTransform, nameof(CompositeTransform.Rotation), rotationFrames));
        storyboard.Completed += (_, _) =>
        {
            if (ReferenceEquals(queueBounceStoryboard, storyboard))
                ResetQueueReceiveFeedback();
        };
        queueBounceStoryboard = storyboard;
        storyboard.Begin();
    }
    private void ResetQueueReceiveFeedback()
    {
        if (queueBounceStoryboard is { } current)
        {
            queueBounceStoryboard = null;
            current.Stop();
        }
        QueueButtonTransform.ScaleX = 1;
        QueueButtonTransform.ScaleY = 1;
        QueueButtonTransform.Rotation = 0;
        QueueButton.Opacity = 1;
    }
    private void Activate()
    {
        if (menuInput is not null) return;
        lastPresentationKey = Playback.PlaybackPresentationKey;
        Playback.PropertyChanged += PlaybackChanged; Clock.PropertyChanged += ClockChanged;
        Playback.SetVisible(true);
        menuInput = PlayerMenuInput.For(this);
        void Register(Button button, Func<bool> opened, Action action, bool isQueue = false) =>
            registrations.Add(menuInput.Register(button, opened, action, CloseFlyout, isQueue));
        Register(ModeButton, () => ModeMenu.IsOpen, OpenMode);
        Register(QualityButton, () => QualityMenu.IsOpen, () => _ = RunAsync(OpenQualityAsync));
        Register(MoreButton, () => MoreMenu.IsOpen || RatePopup.IsOpen, OpenMore);
        Register(VolumeButton, () => VolumePopup.IsOpen, () => Show(VolumePopup, VolumeButton));
        Register(PlaylistButton, () => PlaylistPopup.IsOpen, () => _ = RunAsync(OpenPlaylistsAsync));
        Register(QueueButton, () => PlayerSurfaceInput.GetQueueOpen(this), () => _ = RunAsync(Playback.OpenPlayQueueAsync), true);
        if (DesktopWindow.GetWindow(this) is { } window)
            surfaceInput = new(window, this, () => activeFlyout?.IsOpen == true || sourceHost?.IsOpen == true || fmHost?.IsOpen == true);
        themeObserver?.Dispose(); themeObserver = DesktopTheme.Observe(this, RefreshFooterPalette);
        Refresh();
    }
    internal void Deactivate()
    {
        ResetQueueReceiveFeedback();
        Playback.PropertyChanged -= PlaybackChanged; Clock.PropertyChanged -= ClockChanged;
        Playback.SetVisible(false); CloseFlyout(); sourceHost?.RequestClose(); lyricsHost?.RequestClose(); fmHost?.RequestClose();
        themeObserver?.Dispose(); themeObserver = null;
        foreach (var registration in registrations) registration.Dispose(); registrations.Clear();
        menuInput = null; surfaceInput?.Dispose(); surfaceInput = null;
        Progress.IsPageVisible = false; Progress.CancelScrub(); RestoreProgress();
    }
    private void Show(FlyoutBase flyout, Button anchor)
    {
        if (!IsLoaded || menuInput?.IsCurrent(anchor) != true) return;
        CloseFlyout(); activeFlyout = flyout;
        var retired = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        flyoutRetired = retired.Task;
        EventHandler<object>? onClosed = null;
        onClosed = (_, _) => { flyout.Closed -= onClosed; retired.TrySetResult(); };
        flyout.Closed += onClosed;
        if (ReferenceEquals(flyout, RatePopup)) rateKey = Playback.PlaybackPresentationKey;
        flyout.ShowAt(anchor);
    }
    private void CloseFlyout() { var old = activeFlyout; activeFlyout = null; old?.Hide(); }
    private async Task OpenQualityAsync()
    {
        string song = Playback.CurrentSongId;
        await Playback.EnsureSourceSessionForMenuAsync();
        if (!IsLoaded || !Playback.CanOpenQualityMenu || menuInput?.IsCurrent(QualityButton) != true || song != Playback.CurrentSongId) return;
        QualityMenu.Items.Clear();
        var sources = new MenuFlyoutItem { Text = "查看更多", IsEnabled = Playback.CanSwitchSource };
        sources.Click += (_, _) => _ = RunAsync(OpenSourcesAsync); QualityMenu.Items.Add(sources);
        QualityMenu.Items.Add(new MenuFlyoutSeparator());
        foreach (var choice in Playback.QualityChoices()) QualityMenu.Items.Add(QualityItem(choice));
        var spatial = Playback.SpatialChoices();
        if (spatial.Count > 0)
        {
            var submenu = new MenuFlyoutSubItem { Text = "空间音频" };
            foreach (var choice in spatial) submenu.Items.Add(QualityItem(choice));
            QualityMenu.Items.Add(submenu);
        }
        Show(QualityMenu, QualityButton);
    }
    private ToggleMenuFlyoutItem QualityItem(MusicQualityChoice choice)
    {
        string song = Playback.CurrentSongId;
        var item = new ToggleMenuFlyoutItem { Text = choice.Label, IsChecked = choice.Current, IsEnabled = Playback.CanSwitchSource };
        item.Click += async (_, _) => { if (IsLoaded && song == Playback.CurrentSongId) await RunAsync(() => Playback.SwitchQualityAsync(choice.Key)); };
        return item;
    }
    private async Task OpenSourcesAsync()
    {
        if (openingOverlay || !IsLoaded || !Playback.CanSwitchSource || DesktopModalHost.Find(this) is not { } host) return;
        openingOverlay = true; bool shown = false;
        try
        {
            var retiring = flyoutRetired; CloseFlyout(); await retiring;
            if (!IsLoaded || !Playback.CanSwitchSource) return;
            Playback.OpenSourceChoices(); sourceHost = host;
            sourcePicker = new(Playback, () => sourceHost?.RequestClose()); shown = true;
            host.Show(this, sourcePicker, () => { sourceHost = null; sourcePicker = null; Playback.CloseSourceChoices(); menuInput?.Closed(QualityButton); });
        }
        finally { openingOverlay = false; if (!shown) menuInput?.Closed(QualityButton); }
    }
    internal async Task<bool> SetDebugSourcePickerOpenAsync(bool open)
    {
        if (!open)
        {
            if (sourceHost is { } activeHost) activeHost.RequestClose();
            return false;
        }
        await Playback.EnsureSourceSessionForMenuAsync();
        if (sourcePicker is not null && sourceHost?.IsOpen == true) return true;
        await OpenSourcesAsync();
        return sourcePicker is not null && sourceHost?.IsOpen == true;
    }
    private void OpenMode()
    {
        ModeMenuItems.Children.Clear(); string key = Playback.PlaybackPresentationKey;
        void Add(string text, bool selected, string iconKey, Func<Task> action)
        {
            var button = new Button { HorizontalAlignment = HorizontalAlignment.Stretch, HorizontalContentAlignment = HorizontalAlignment.Left,
                Padding = new Thickness(10, 7, 10, 7), MinHeight = 34, CornerRadius = new CornerRadius(8),
                Style = (Style)DesktopVisual.Resource(ModeMenuItems, "MeowFilm.GhostButton"),
                Background = selected ? (Brush)DesktopVisual.Resource(ModeMenuItems, "MeowFilm.Brush.ItemSelected") : new SolidColorBrush(Windows.UI.Color.FromArgb(0, 0, 0, 0)),
                Foreground = selected ? (Brush)DesktopVisual.Resource(ModeMenuItems, "MeowFilm.Brush.ItemSelectedForeground") : (Brush)DesktopVisual.Resource(ModeMenuItems, "MeowFilm.Brush.Text") };
            var row = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 10 };
            row.Children.Add(new MusicPlaybackIcon { Key = iconKey, Width = 18, Height = 18, Foreground = button.Foreground });
            row.Children.Add(new TextBlock { Text = text, FontSize = (double)DesktopVisual.Resource(this, "MeowFilm.Font.Size.Compact"), VerticalAlignment = VerticalAlignment.Center, FontWeight = Microsoft.UI.Text.FontWeights.Normal });
            button.Content = row;
            button.Click += async (_, _) => { ModeMenu.Hide(); if (IsLoaded && key == Playback.PlaybackPresentationKey) await RunAsync(action); };
            ModeMenuItems.Children.Add(button);
        }
        if (Queue.CanReturnRecommendation) Add(Queue.HasPlaybackHeartbeat ? "退出心动模式" : "退出推荐模式", false, "return", Queue.ReturnRecommendationAsync);
        if (Queue.HasActiveRecommendation) Add(Queue.PlaybackSpecialModeText, Queue.RecommendationContinue, Queue.PlaybackSpecialModeIcon, () => Queue.ChangeRecommendationContinueAsync(!Queue.RecommendationContinue));
        else
        {
            if (Queue.CanRecommendCurrent) Add("推荐模式", false, "sparkles", () => Queue.RecommendCurrentAsync(key));
            if (Queue.CanHeartbeatCurrent) Add("心动模式", false, "heartbeat", () => Queue.HeartbeatCurrentAsync(key));
        }
        foreach (var (label, mode, icon) in new[] { ("列表循环", 1, "repeat"), ("单曲循环", 3, "single"), ("随机播放", 2, "shuffle") })
            Add(label, !Queue.RecommendationContinue && Playback.Mode == mode, icon, () => Playback.ChangeModeAsync(mode));
        if (Queue.HasPlaybackFm) Add("切换频道", false, "fm", OpenFmChoicesAsync);
        Show(ModeMenu, ModeButton);
    }
    private async Task OpenFmChoicesAsync()
    {
        if (openingOverlay || !IsLoaded || !Queue.HasPlaybackFm || DesktopModalHost.Find(this) is not { } host) return;
        openingOverlay = true; bool shown = false; string actionKey = Queue.PlaybackFmActionKey; var retiring = flyoutRetired;
        try
        {
            CloseFlyout(); await retiring;
            if (!IsLoaded || actionKey != Queue.PlaybackFmActionKey || !Queue.HasPlaybackFm) return;
            fmKey = actionKey; FmPanel.Populate(Queue.PlaybackFmModes, Queue.PlaybackFmScenes); fmHost = host; shown = true;
            host.Show(this, FmPanel, () => { fmHost = null; FmPanel.Clear(); menuInput?.Closed(ModeButton); }, showScrim: false);
        }
        finally { openingOverlay = false; if (!shown) menuInput?.Closed(ModeButton); }
    }
    private async Task ChooseFmAsync(MusicFmChoiceItem item)
    {
        if (!IsLoaded || fmKey != Queue.PlaybackFmActionKey || fmHost?.IsOpen != true) return;
        string key = fmKey; fmHost.Close(FmPanel);
        await RunAsync(() => Queue.ChangePlaybackFmAsync(item.IsScene ? "scene" : item.Choice.Key, item.IsScene ? item.Choice.Key : "", key));
    }
    private async Task OpenPlaylistsAsync()
    {
        string song = Playback.CurrentSongId;
        var result = await collections.ListCollectionsAsync();
        if (!IsLoaded || menuInput?.IsCurrent(PlaylistButton) != true || song != Playback.CurrentSongId) return;
        var next = result.Items.Where(item => item.Kind == "playlist").Select(item => new PlaylistRow(item.Id, item.Name, item.Kind, item.Revision, item.Count)).ToArray();
        var keyed = Playlists.Select((item, index) => (item.Id, index)).ToDictionary(item => item.Id, item => item.index);
        for (int i = Playlists.Count - 1; i >= 0; i--) if (!keyed.ContainsKey(Playlists[i].Id)) Playlists.RemoveAt(i);
        keyed = Playlists.Select((item, index) => (item.Id, index)).ToDictionary(item => item.Id, item => item.index);
        for (int i = 0; i < next.Length; i++)
        {
            var item = next[i];
            if (keyed.TryGetValue(item.Id, out var index)) { if (Playlists[index] != item) Playlists[index] = item; }
            else { Playlists.Add(item); keyed[item.Id] = Playlists.Count - 1; }
        }
        if (next.Length == 0) { NoticeOutlet.Post(this, "暂无自建歌单", Playback); return; }
        Show(PlaylistPopup, PlaylistButton);
    }
    private void OpenMore()
    {
        MoreMenu.Items.Clear();
        var rate = new MenuFlyoutItem { Text = "播放倍速 · " + Playback.PlaybackRateText };
        rate.Click += async (_, _) => await OpenRateAsync(); MoreMenu.Items.Add(rate);
        var wrong = new MenuFlyoutItem { Text = "错源", IsEnabled = Playback.CanSwitchSource };
        wrong.Click += async (_, _) => await RunAsync(Playback.ReportWrongSourceAsync); MoreMenu.Items.Add(wrong);
        var recording = new MenuFlyoutItem { Text = "排除当前音源", IsEnabled = Playback.CanExcludeCurrentRecording };
        recording.Click += async (_, _) => await RunAsync(Playback.ReportWrongRecordingAsync); MoreMenu.Items.Add(recording);
        var lyrics = new MenuFlyoutItem { Text = "更换歌词", IsEnabled = Playback.HasCurrent };
        lyrics.Click += async (_, _) => await RunAsync(OpenLyricsPickerAsync); MoreMenu.Items.Add(lyrics);
        Show(MoreMenu, MoreButton);
    }
    private async Task OpenLyricsPickerAsync()
    {
        if (openingOverlay || !IsLoaded || Playback.CurrentSong is null || DesktopModalHost.Find(this) is not { } host) return;
        openingOverlay = true;
        try
        {
            var retiring = flyoutRetired; CloseFlyout(); await retiring;
            if (!IsLoaded || Playback.CurrentSong is null) return;
            lyricsHost = host;
            lyricsPicker = new(Lyrics, () => lyricsHost?.RequestClose());
            host.Show(this, lyricsPicker, () => { lyricsHost = null; lyricsPicker = null; menuInput?.Closed(MoreButton); });
        }
        finally { openingOverlay = false; }
    }
    private async Task OpenRateAsync()
    {
        var retiring = flyoutRetired; CloseFlyout(); await retiring;
        if (!IsLoaded) return;
        rateKey = Playback.PlaybackPresentationKey;
        RatePopup.ShowAt(MoreButton);
    }
    private async Task RunAsync(Func<Task> action) { try { await action(); } catch (OperationCanceledException) { } catch (Exception error) { NoticeOutlet.Post(this, MusicErrors.ErrorText(error), this); } }
    private bool IsBlankSurface(object source)
    {
        var current = source as DependencyObject;
        while (current is not null)
        {
            if (current is ButtonBase or SeekBar or Slider) return false;
            if (ReferenceEquals(current, MetadataText) || ReferenceEquals(current, MetadataTitleText) ||
                ReferenceEquals(current, MetadataArtistText) || ReferenceEquals(current, MetadataPanel) || ReferenceEquals(current, PlayerSurface)) return true;
            current = VisualTreeHelper.GetParent(current);
        }
        return false;
    }
    internal void BeginSurfaceGesture(object originalSource) => surfaceInput?.Press(IsBlankSurface(originalSource));
    internal (bool Handled, Task Work) EndSurfaceGesture(object originalSource, bool handled = false)
    { bool open = surfaceInput?.Release(!handled && IsBlankSurface(originalSource)) == true; return (open, open ? Playback.OpenPlayerDetailAsync() : Task.CompletedTask); }
    private void Surface_PointerPressed(object sender, PointerRoutedEventArgs e) { if (!e.Handled && e.GetCurrentPoint(this).Properties.IsLeftButtonPressed) BeginSurfaceGesture(e.OriginalSource); }
    private async void Surface_PointerReleased(object sender, PointerRoutedEventArgs e) { var result = EndSurfaceGesture(e.OriginalSource, e.Handled); e.Handled |= result.Handled; await result.Work; }
    private async void Lyrics_Click(object sender, RoutedEventArgs e) => await RunAsync(Playback.OpenPlayerDetailAsync);
    private async void Favorite_Click(object sender, RoutedEventArgs e) => await RunAsync(Playback.ToggleCurrentFavoriteAsync);
    private async void DesktopLyrics_Click(object sender, RoutedEventArgs e) => await RunAsync(Lyrics.ToggleDesktopLyricsAsync);
    private void PlaylistMenu_Click(object sender, RoutedEventArgs e) => menuInput?.Toggle(PlaylistButton);
    private async void AddCurrent_Click(object sender, RoutedEventArgs e) { if (sender is Button { Tag: string id }) { PlaylistPopup.Hide(); await RunAsync(() => Playback.AddCurrentToPlaylistAsync(id)); } }
    private void Volume_Click(object sender, RoutedEventArgs e) => menuInput?.Toggle(VolumeButton);
    private async void VolumeCommit_PointerReleased(object sender, PointerRoutedEventArgs e) => await RunAsync(Playback.SaveVolumeAsync);
    private async void VolumeCommit_KeyUp(object sender, KeyRoutedEventArgs e) { if (IsRangeKey(e.Key)) await RunAsync(Playback.SaveVolumeAsync); }
    private void Quality_Click(object sender, RoutedEventArgs e) => menuInput?.Toggle(QualityButton);
    private void Quality_RightTapped(object sender, RightTappedRoutedEventArgs e) { e.Handled = true; menuInput?.Show(QualityButton); }
    private void Quality_KeyDown(object sender, KeyRoutedEventArgs e)
    {
        if (e.Key is VirtualKey.Application || e.Key == VirtualKey.F10 && DesktopVisual.Modifiers == VirtualKeyModifiers.Shift)
        { e.Handled = true; menuInput?.Show(QualityButton); }
    }
    private void More_Click(object sender, RoutedEventArgs e) => menuInput?.Toggle(MoreButton);
    private void Mode_Click(object sender, RoutedEventArgs e) => menuInput?.Toggle(ModeButton);
    private void Queue_Click(object sender, RoutedEventArgs e) => menuInput?.Toggle(QueueButton);
    private async void Play_Click(object sender, RoutedEventArgs e) => await RunAsync(Playback.TogglePlaybackAsync);
    private async void Previous_Click(object sender, RoutedEventArgs e) => await RunAsync(() => Playback.StepAsync(false));
    private async void Next_Click(object sender, RoutedEventArgs e) => await RunAsync(() => Playback.StepAsync(true));
    private async void Rate_PointerReleased(object sender, PointerRoutedEventArgs e) => await CommitRateAsync();
    private async void Rate_KeyUp(object sender, KeyRoutedEventArgs e) { if (IsRangeKey(e.Key)) await CommitRateAsync(); }
    private Task CommitRateAsync() => rateKey == Playback.PlaybackPresentationKey ? RunAsync(() => Playback.ChangePlaybackRateAsync(Math.Round(RateSlider.Value, 1))) : Task.CompletedTask;
    private async void RateDown_Click(object sender, RoutedEventArgs e) => await RunAsync(() => Playback.ChangePlaybackRateAsync(Math.Max(.5, Math.Round(Playback.PlaybackRate - .1, 1))));
    private async void RateUp_Click(object sender, RoutedEventArgs e) => await RunAsync(() => Playback.ChangePlaybackRateAsync(Math.Min(3, Math.Round(Playback.PlaybackRate + .1, 1))));
    private async void RateReset_Click(object sender, RoutedEventArgs e) => await RunAsync(() => Playback.ChangePlaybackRateAsync(1));
    private static bool IsRangeKey(VirtualKey key) => key is VirtualKey.Left or VirtualKey.Right or VirtualKey.Up or VirtualKey.Down or VirtualKey.Home or VirtualKey.End or VirtualKey.PageUp or VirtualKey.PageDown;
    private double ToVolumeDouble(int volume) => volume;
    private int FromVolumeDouble(double value) => (int)Math.Round(value);
    private double ChorusRatio(double seconds, double duration) => Playback.DurationSeconds > 0 && double.IsFinite(seconds) && double.IsFinite(duration) && duration > 0 && seconds > 0 && seconds < duration ? seconds / duration : double.NaN;
    private void RestoreProgress() { scrubKey = null; Progress.Value = Clock.PositionSeconds; }
    private void ClockChanged(object? sender, PropertyChangedEventArgs args) { if (scrubKey is null && args.PropertyName is null or "" or nameof(MusicPlaybackClock.PositionSeconds)) Progress.Value = Clock.PositionSeconds; }
    private void PlaybackChanged(object? sender, PropertyChangedEventArgs args)
    {
        string nextKey = Playback.PlaybackPresentationKey; bool presentationChanged = lastPresentationKey != nextKey; lastPresentationKey = nextKey;
        if (presentationChanged)
        {
            sourceHost?.RequestClose();
            fmHost?.RequestClose();
            QualityMenu.Hide(); ModeMenu.Hide(); RatePopup.Hide();
        }
        if (!Playback.CanOpenQualityMenu) { sourceHost?.RequestClose(); QualityMenu.Hide(); }
        if (!Queue.HasPlaybackFm) fmHost?.RequestClose();
        if (args.PropertyName is nameof(MusicPlaybackCoordinator.PlayerBackground) or "" || DesktopTheme.GetIsHighContrast(this)) FmPanel.RefreshPalette();
        Refresh();
    }
    private void Refresh()
    {
        RecordView.Playing = Playback.IsPlaying && ArtworkButton.Visibility == Visibility.Visible; Progress.IsPlaying = Playback.IsClockAdvancing; Progress.IsPageVisible = IsLoaded;
        PlayGlyph.Kind = Playback.IsPlaying ? DesktopIconKind.Pause : DesktopIconKind.Play;
        if (scrubKey is not null && scrubKey != Playback.PlaybackPresentationKey) { Progress.CancelScrub(); RestoreProgress(); }
    }
    private void RefreshFooterPalette()
    {
        bool contrast = DesktopTheme.GetIsHighContrast(this);
        static Brush SystemBrush(global::Windows.UI.ViewManagement.UIElementType type) => SystemAppearance.GetElementBrush(type);
        Brush Resource(string name) => (Brush)DesktopVisual.Resource(this, name);
        Brush title = contrast ? SystemBrush(global::Windows.UI.ViewManagement.UIElementType.WindowText) : Resource("MeowFilm.Brush.Text");
        Brush artist = contrast ? title : Resource("MeowFilm.Brush.Muted");
        Brush icon = contrast ? title : (Brush)DesktopVisual.Resource(this, "MeowFilm.Player.Foreground");
        MetadataTitleText.Foreground = title;
        MetadataArtistText.Foreground = artist;
        foreach (var button in new[] { ModeButton, PreviousButton, NextButton, QueueButton, QualityButton, PlaylistButton, FavoriteButton, DesktopLyricsButton, VolumeButton, MoreButton })
            button.Foreground = contrast ? SystemBrush(button.IsEnabled ? global::Windows.UI.ViewManagement.UIElementType.WindowText : global::Windows.UI.ViewManagement.UIElementType.GrayText) : icon;
        PlayButton.Background = Resource("MeowFilm.Player.ButtonBackground");
        PlayButton.Foreground = icon;
    }
}
