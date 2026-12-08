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
    private ScrollViewer? episodeScrollHost;

    internal FilmEpisodeDirectoryView(FilmPlaybackPage page, FilmEpisodeDirectory directory)
    {
        Page = page;
        Directory = directory;
        InitializeComponent();
        EpisodeList.ScrollHostChanged += OnEpisodeScrollHostChanged;
        object EpisodeKey(object item) => (directory, ((FilmEpisodeItem)item).Identity);
        EpisodeShelf.SetArtworkItemKeySelector(EpisodeKey);
        EpisodeShelf.SetArtworkItemResourcesSelector(item => MeowFilm.Desktop.Artwork.ArtworkItemResource.Cover(((FilmEpisodeItem)item).Image));
        ArtworkItemsScope.SetItemKeySelector(EpisodeList, EpisodeKey);
        ArtworkItemsScope.SetItemResourcesSelector(EpisodeList,
            item => MeowFilm.Desktop.Artwork.ArtworkItemResource.Cover(((FilmEpisodeItem)item).Image));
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
                    scroll.ChangeView(null, Directory.VerticalOffset, null, true);
            });
        }
        else
        {
            RoutedEventHandler? onLoaded = null;
            onLoaded = (_, _) =>
            {
                scroll.Loaded -= onLoaded;
                if (ReferenceEquals(episodeScrollHost, scroll))
                    scroll.ChangeView(null, Directory.VerticalOffset, null, true);
            };
            scroll.Loaded += onLoaded;
        }
    }

    private void EpisodeScroll_ViewChanged(object? s, ScrollViewerViewChangedEventArgs _)
    {
        if (s is ScrollViewer sv) Directory.VerticalOffset = sv.VerticalOffset;
    }

    internal void BindPage(FilmPlaybackPage page)
    {
        if (ReferenceEquals(Page, page)) return;
        Page = page;
        Bindings.Update();
    }

    private void Episode_Click(object sender, RoutedEventArgs e)
    {
        if (sender is Button { Tag: FilmEpisodeItem episode })
            EpisodeActivated?.Invoke(episode);
    }

    private void Candidate_Click(object sender, RoutedEventArgs e)
    {
        if (sender is Button { Tag: FilmCandidateItem candidate })
            CandidateActivated?.Invoke(candidate);
    }

    private void LoadMoreEpisodes_Click(object sender, RoutedEventArgs e)
    {
        LoadMoreRequested?.Invoke();
    }
}
