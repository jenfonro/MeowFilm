using System.Collections.Specialized;
using System.ComponentModel;
using MeowFilm.Desktop;
using MeowFilm.Desktop.Artwork;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Windows.System;

namespace MeowFilm.Capabilities;

/// <summary>Dedicated search surface. Its result sources never depend on the home or catalog route.</summary>
public partial class MusicSearchResultsView : UserControl
{
    public MusicSearchController Search { get; }
    private readonly MusicLibraryController library;
    private readonly MusicCatalogSectionDisplayCollection overview = new(), playlists = new();
    private readonly MusicCatalogContext context;
    private bool loadingMore;
    private MenuFlyout? menu;
    internal MusicSearchResultsView(MusicSearchController search, MusicLibraryController library)
    {
        Search = search; this.library = library;
        context = new(library, search.OpenCardAsync, search.OpenCardAsync,
            card => card.Song is { } song ? search.AppendSongAsync(song) : Task.CompletedTask,
            search.ReportUiError, _ => { }, More: section => search.OpenSearchTabAsync(section.Id == "search-playlists" ? "playlists" : "songs"));
        InitializeComponent();
        overview.SetContext(context); overview.Observe(search.OverviewSections); OverviewItems.ItemsSource = overview.Items;
        playlists.SetContext(context); playlists.Observe(search.PlaylistSections);
        ArtworkItemsScope.SetItemKeySelector(SongsList, item => ((SongRow)item).Id);
        ArtworkItemsScope.SetItemResourcesSelector(SongsList, item => { var song = (SongRow)item; return [new ArtworkItemResource("cover", song.Cover, song.Id)]; });
        Loaded += (_, _) => { Search.PropertyChanged += Changed; Search.PlaylistSections.CollectionChanged += PlaylistsChanged; Refresh(); };
        Unloaded += (_, _) => { if (IsLoaded) return; Search.PropertyChanged -= Changed; Search.PlaylistSections.CollectionChanged -= PlaylistsChanged; menu?.Hide(); };
        Refresh();
    }
    private void PlaylistsChanged(object? sender, NotifyCollectionChangedEventArgs args) => RefreshPlaylists();
    private void RefreshPlaylists()
    {
        if (playlists.Items.FirstOrDefault() is not { } display) return;
        foreach (var card in display.Cards) card.Presentation = MusicCatalogCardLayout.Playlist;
        if (!ReferenceEquals(PlaylistsList.ItemsSource, display.Cards)) PlaylistsList.ItemsSource = display.Cards;
    }
    private void Changed(object? sender, PropertyChangedEventArgs args)
    {
        if (args.PropertyName == nameof(MusicContentController.Status)) NoticeOutlet.Post(this, Search.Status, Search);
        if (string.IsNullOrEmpty(args.PropertyName) || args.PropertyName == nameof(MusicSearchController.ActiveTab)) Refresh();
    }
    private void Refresh()
    {
        OverviewTab.IsChecked = Search.IsSearchOverview; SongsTab.IsChecked = Search.IsSearchSongs; PlaylistsTab.IsChecked = Search.IsSearchPlaylists;
        OverviewScroll.Visibility = Search.IsSearchOverview ? Visibility.Visible : Visibility.Collapsed;
        SongsList.Visibility = Search.IsSearchSongs ? Visibility.Visible : Visibility.Collapsed;
        PlaylistsList.Visibility = Search.IsSearchPlaylists ? Visibility.Visible : Visibility.Collapsed;
        RefreshPlaylists();
    }
    private async void Run(Func<Task> action)
    { try { await action(); } catch (Exception error) { Search.ReportUiError(error); } }
    private void Tab_Click(object sender, RoutedEventArgs args)
    { if (sender is FrameworkElement { Tag: string tab }) Run(() => Search.OpenSearchTabAsync(tab)); }
    private void Song_Click(object sender, ItemClickEventArgs args)
    { if (args.ClickedItem is SongRow song) Run(() => Search.PlaySongAsync(song)); }
    private void Song_KeyDown(object sender, KeyRoutedEventArgs args)
    { if (args.Key == VirtualKey.Enter && Search.SearchSelectedSong is { } song) { args.Handled = true; Run(() => Search.PlaySongAsync(song)); } }
    private void Song_RightTapped(object sender, RightTappedRoutedEventArgs args)
    {
        if (sender is not FrameworkElement { DataContext: SongRow song } host) return;
        menu?.Hide(); menu = new();
        MusicContentMenus.PopulateSongMenu(menu, library, song, () => Search.PlaySongAsync(song), () => Search.AppendSongAsync(song),
            () => IsLoaded && ReferenceEquals(host.DataContext, song));
        MusicContentMenus.ApplyStyles(host, menu); menu.ShowAt(host); args.Handled = true;
    }
    private async void End_Visible(FrameworkElement sender, EffectiveViewportChangedEventArgs args)
    {
        if (loadingMore || !IsLoaded || !Search.CanSearchMore || args.EffectiveViewport.Width <= 0 || args.EffectiveViewport.Height <= 0) return;
        loadingMore = true;
        try { await Search.LoadMoreAsync(); }
        catch (Exception error) { Search.ReportUiError(error); }
        finally { loadingMore = false; }
    }
}
