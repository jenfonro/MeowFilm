using System.Collections.Specialized;
using System.ComponentModel;
using MeowFilm.Desktop;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;

namespace MeowFilm.Capabilities;

public partial class MusicDiscoveryView : UserControl
{
    public MusicDiscoveryController? Discovery { get; private set; }
    private MusicDiscoveryController? observed;
    private MusicPlaybackCoordinator? playback;
    private Action<FrameworkElement>? animateQueueAdd;
    private readonly Dictionary<FrameworkElement, MusicDiscoverySong> rows = [];

    public MusicDiscoveryView()
    {
        InitializeComponent();
        Loaded += (_, _) => { Observe(Discovery); Subscribe(); RefreshSongRows(); };
        Unloaded += (_, _) => { if (!IsLoaded) { Observe(null); Unsubscribe(); rows.Clear(); } };
    }

    internal void Bind(MusicDiscoveryController discovery, MusicPlaybackCoordinator playback, Action<FrameworkElement>? animateQueueAdd = null)
    {
        Discovery = discovery;
        this.playback = playback;
        this.animateQueueAdd = animateQueueAdd;
        if (IsLoaded) Observe(discovery);
        Subscribe();
        Bindings.Update();
        RefreshSongRows();
    }

    private void Observe(MusicDiscoveryController? next)
    {
        if (ReferenceEquals(observed, next)) return;
        if (observed is not null)
        {
            observed.PropertyChanged -= DiscoveryChanged;
            observed.DiscoveryFailures.CollectionChanged -= FailuresChanged;
            observed.DiscoveryCharts.CollectionChanged -= ChartsChanged;
        }
        observed = next;
        if (observed is not null)
        {
            observed.PropertyChanged += DiscoveryChanged;
            observed.DiscoveryFailures.CollectionChanged += FailuresChanged;
            observed.DiscoveryCharts.CollectionChanged += ChartsChanged;
        }
    }

    private void Subscribe()
    {
        if (playback is null) return;
        playback.PropertyChanged -= PlaybackChanged;
        playback.PropertyChanged += PlaybackChanged;
    }

    private void Unsubscribe()
    {
        if (playback is not null) playback.PropertyChanged -= PlaybackChanged;
    }

    private void ChartsChanged(object? sender, NotifyCollectionChangedEventArgs e) => RefreshSongRows();

    private void DiscoveryChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (observed is not null && e.PropertyName == nameof(MusicDiscoveryController.DiscoveryStatus))
            NoticeOutlet.Post(this, observed.DiscoveryStatus, observed);
    }

    private void PlaybackChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (string.IsNullOrEmpty(e.PropertyName) ||
            e.PropertyName is nameof(MusicPlaybackCoordinator.CurrentSongId) or nameof(MusicPlaybackCoordinator.PlaybackPresentationKey) or
                nameof(MusicPlaybackCoordinator.IsPlaying) or nameof(MusicPlaybackCoordinator.IsPlaybackBusy))
            RefreshSongRows();
    }

    private void SongRow_Loaded(object sender, RoutedEventArgs e)
    {
        if (sender is not FrameworkElement { DataContext: MusicDiscoverySong song } row) return;
        rows[row] = song;
        UpdateSongRow(row, song);
    }

    private void SongRow_Unloaded(object sender, RoutedEventArgs e)
    {
        if (sender is not FrameworkElement row) return;
        rows.Remove(row);
    }

    private void RefreshSongRows()
    {
        foreach (var pair in rows.ToArray()) UpdateSongRow(pair.Key, pair.Value);
    }

    private void UpdateSongRow(FrameworkElement row, MusicDiscoverySong song)
    {
        bool current = playback is not null && !string.IsNullOrEmpty(song.Song.Id) && playback.CurrentSongId == song.Song.Id;
        bool playing = current && playback is { IsPlaying: true };
        if (row.FindName("DiscoverySongBars") is MusicEqualizerBars bars)
        {
            bars.Visibility = current ? Visibility.Visible : Visibility.Collapsed;
            bars.BarBrush = (Brush)DesktopVisual.Resource(row, "MeowFilm.Brush.Accent");
            bars.IsPlaying = playing;
        }
        if (row.FindName("DiscoverySongTitle") is TextBlock title)
            title.Foreground = (Brush)DesktopVisual.Resource(row, current ? "MeowFilm.Brush.Accent" : "MeowFilm.Brush.Text");
        if (row is Grid grid)
            grid.Background = current ? (Brush)DesktopVisual.Resource(row, "MeowFilm.Brush.ItemSelected") : DesktopVisual.TransparentBrush;
    }

    private void FailuresChanged(object? sender, NotifyCollectionChangedEventArgs e)
    {
        if (e.NewItems is null) return;
        foreach (MusicDiscoveryFailure failure in e.NewItems)
            NoticeOutlet.Post(this, failure.Text, failure);
    }

    private async void RunUiAction(Func<Task> action)
    {
        try { await action(); }
        catch (OperationCanceledException) { }
        catch (Exception error)
        {
            if (IsLoaded) Discovery?.PublishDiscoveryError(error);
        }
    }

    private void Rotate_Click(object sender, RoutedEventArgs e)
    { if (Discovery is { } d) RunUiAction(d.RotateDiscoveryAsync); }
    private void Keyword_Click(object sender, RoutedEventArgs e)
    { if (Discovery is { } d && sender is Button { Tag: MusicDiscoveryKeyword word }) RunUiAction(() => d.SearchDiscoveryKeywordAsync(word)); }
    private void Chart_Click(object sender, RoutedEventArgs e)
    { if (Discovery is { } d && sender is Button { Tag: MusicDiscoveryChart chart }) RunUiAction(() => d.OpenDiscoveryChartAsync(chart)); }
    private void Play_Click(object sender, RoutedEventArgs e)
    { if (Discovery is { } d && sender is Button { Tag: MusicDiscoverySong song }) RunUiAction(() => d.UseDiscoverySongAsync(song, true)); }
    private void Queue_Click(object sender, RoutedEventArgs e)
    {
        if (Discovery is { } d && sender is Button { Tag: MusicDiscoverySong song } button)
        {
            animateQueueAdd?.Invoke(button);
            RunUiAction(() => d.UseDiscoverySongAsync(song, false));
        }
    }
    private void History_Click(object sender, RoutedEventArgs e)
    { if (Discovery is { } d && sender is Button { Tag: string word }) RunUiAction(() => d.SearchKeywordAsync(word)); }

    private void Song_DoubleTapped(object sender, DoubleTappedRoutedEventArgs e)
    {
        if (sender is not FrameworkElement { DataContext: MusicDiscoverySong song } || Discovery is not { } discovery) return;
        if (playback is not null && !string.IsNullOrEmpty(song.Song.Id) && playback.CurrentSongId == song.Song.Id)
        {
            e.Handled = true;
            RunUiAction(playback.TogglePlaybackAsync);
            return;
        }
        e.Handled = true;
        RunUiAction(() => discovery.UseDiscoverySongAsync(song, true));
    }
}
