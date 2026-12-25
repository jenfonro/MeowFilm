using MeowFilm.Desktop;
using MeowFilm.Desktop.Artwork;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace MeowFilm.Capabilities;

public sealed partial class FilmEpisodeDirectoryView : UserControl
{
    public FilmPlaybackPage Page { get; private set; }
    public FilmEpisodeDirectory Directory { get; }
    internal FilmListView EpisodeListControl => EpisodeList;

    internal event Action<FilmEpisodeItem>? EpisodeActivated;
    internal event Action<FilmCandidateItem>? CandidateActivated;
    internal event Action? LoadMoreRequested;
    internal event Action? ToggleCurrentPlaybackRequested;
    private ScrollViewer? episodeScrollHost;
    private string activeScope = "";
    private string activeEpisodeIdentity = "";
    private string activeEpisodeSlot = "";

    internal FilmEpisodeDirectoryView(FilmPlaybackPage page, FilmEpisodeDirectory directory)
    {
        Page = page;
        Directory = directory;
        InitializeComponent();
        EpisodeList.ScrollHostChanged += OnEpisodeScrollHostChanged;
        EpisodeShelf.NearEndReached += OnEpisodeShelfNearEnd;
        object EpisodeKey(object item) => (directory, ((FilmEpisodeItem)item).SlotId);
        EpisodeShelf.SetArtworkItemKeySelector(EpisodeKey);
        EpisodeShelf.SetArtworkItemResourcesSelector(item =>
        {
            string image = ((FilmEpisodeItem)item).Image;
            return ArtworkItemResource.Cover(image, image);
        });
        ArtworkItemsScope.SetItemKeySelector(EpisodeList, EpisodeKey);
        ArtworkItemsScope.SetItemResourcesSelector(EpisodeList, item =>
        {
            string image = ((FilmEpisodeItem)item).Image;
            return ArtworkItemResource.Cover(image, image);
        });
        Directory.PropertyChanged += Directory_PropertyChanged;
        EpisodeList.RegisterPropertyChangedCallback(VisibilityProperty, (_, _) => SyncActiveEpisode(force: true));
        EpisodeShelf.RegisterPropertyChangedCallback(VisibilityProperty, (_, _) => SyncActiveEpisode(force: true));
        EpisodeShelf.SizeChanged += OnEpisodeViewSizeChanged;
        EpisodeList.SizeChanged += OnEpisodeViewSizeChanged;
        Loaded += (_, _) => SyncActiveEpisode();
        SyncActiveEpisode();
    }

    private void OnEpisodeViewSizeChanged(object sender, SizeChangedEventArgs e)
    {
        if (e.PreviousSize.Width != e.NewSize.Width && e.NewSize.Width > 0) SyncActiveEpisode(force: true);
    }

    private void Directory_PropertyChanged(object? sender, System.ComponentModel.PropertyChangedEventArgs e)
    {
        if (e.PropertyName is nameof(FilmEpisodeDirectory.Episodes) or "") SyncActiveEpisode();
    }

    private void OnEpisodeShelfNearEnd(object? sender, EventArgs e)
    {
        if (Page.CanLoadMoreEpisodes) LoadMoreRequested?.Invoke();
    }

    private void OnEpisodeScrollHostChanged(object? sender, EventArgs e)
    {
        var scroll = EpisodeList.ScrollHost;
        if (ReferenceEquals(episodeScrollHost, scroll)) return;
        if (episodeScrollHost is not null) episodeScrollHost.ViewChanged -= EpisodeScroll_ViewChanged;
        episodeScrollHost = scroll;
        if (scroll is null) return;
        scroll.ViewChanged += EpisodeScroll_ViewChanged;
        if (scroll.IsLoaded)
        {
            DispatcherQueue.TryEnqueue(() =>
            {
                if (ReferenceEquals(episodeScrollHost, scroll))
                {
                    scroll.ChangeView(null, Directory.VerticalOffset, null, true);
                    SyncActiveEpisode(force: true);
                }
            });
        }
        else
        {
            RoutedEventHandler? onLoaded = null;
            onLoaded = (_, _) =>
            {
                scroll.Loaded -= onLoaded;
                if (ReferenceEquals(episodeScrollHost, scroll))
                {
                    scroll.ChangeView(null, Directory.VerticalOffset, null, true);
                    SyncActiveEpisode(force: true);
                }
            };
            scroll.Loaded += onLoaded;
        }
    }

    private void EpisodeScroll_ViewChanged(object? s, ScrollViewerViewChangedEventArgs e)
    {
        if (s is ScrollViewer sv)
        {
            Directory.VerticalOffset = sv.VerticalOffset;
            if (!e.IsIntermediate && sv.ScrollableHeight > 0 &&
                sv.ScrollableHeight - sv.VerticalOffset <= Math.Max(200, sv.ViewportHeight * 0.5) &&
                Page.CanLoadMoreEpisodes)
                LoadMoreRequested?.Invoke();
        }
    }

    internal void BindPage(FilmPlaybackPage page)
    {
        if (ReferenceEquals(Page, page)) return;
        Page = page;
        activeScope = "";
        activeEpisodeIdentity = "";
        Bindings.Update();
        SyncActiveEpisode();
    }

    internal void SyncActiveEpisode(bool force = false)
    {
        string scope = Page.NavigationIdentity;
        var selected = Directory.Episodes.FirstOrDefault(item => item.IsSelected);
        string identity = selected?.Identity ?? "";
        string slot = selected is null ? "" : selected.SlotId.ToString("N");
        if (!force && scope == activeScope && identity == activeEpisodeIdentity && slot == activeEpisodeSlot) return;
        bool shelfReady = DesktopVisual.IsVisible(EpisodeShelf) && EpisodeShelf.ActualWidth > 0;
        bool listReady = DesktopVisual.IsVisible(EpisodeList) && EpisodeList.ActualWidth > 0;
        if (selected is not null && !shelfReady && !listReady) return;
        string previousScope = activeScope;
        activeScope = scope;
        activeEpisodeIdentity = identity;
        activeEpisodeSlot = slot;
        if (selected is null) return;
        int index = Directory.Episodes.ToList().IndexOf(selected);
        if (index < 0) return;
        if (shelfReady) EpisodeShelf.ScrollToItemPage(index, animate: previousScope.Length > 0 && scope == previousScope);
        if (listReady) EpisodeList.ScrollIntoView(selected, ScrollIntoViewAlignment.Leading);
    }

    internal void ScrollToEpisodeIndex(int index)
    {
        if (index < 0 || index >= Directory.Episodes.Count) return;
        EpisodeShelf.ScrollToItemPage(index);
        EpisodeList.ScrollIntoView(Directory.Episodes[index], ScrollIntoViewAlignment.Leading);
    }

    private void Episode_Click(object sender, RoutedEventArgs e)
    {
        if (sender is not Button { Tag: FilmEpisodeItem episode }) return;
        if (episode.IsSelected)
        {
            ToggleCurrentPlaybackRequested?.Invoke();
            return;
        }
        EpisodeActivated?.Invoke(episode);
    }

    private void Candidate_Click(object sender, RoutedEventArgs e)
    {
        if (sender is Button { Tag: FilmCandidateItem candidate })
            CandidateActivated?.Invoke(candidate);
    }
}
