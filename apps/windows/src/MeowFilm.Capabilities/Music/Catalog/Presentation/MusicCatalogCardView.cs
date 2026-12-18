using System.Collections.Specialized;
using System.ComponentModel;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using MeowFilm.Desktop;
using MeowFilm.Desktop.Artwork;
using Windows.Foundation;

namespace MeowFilm.Capabilities;

public enum MusicCatalogCardLayout { Playlist, RankCover, Row, AlbumRank, Banner, Ranking, Song, Artist, Entry }

// Card layout owns only its native presentation and delegates every action to domain controllers.
public sealed class MusicCatalogCardView : UserControl
{
    public static readonly DependencyProperty PresentationProperty = DependencyProperty.Register(nameof(Presentation),
        typeof(MusicCatalogCardLayout), typeof(MusicCatalogCardView),
        new PropertyMetadata(MusicCatalogCardLayout.Playlist, (owner, _) => ((MusicCatalogCardView)owner).ApplyCardTemplate()));
    public MusicCatalogCardLayout Presentation { get => (MusicCatalogCardLayout)GetValue(PresentationProperty); set => SetValue(PresentationProperty, value); }

    private readonly ContentPresenter cardHost = new()
    {
        HorizontalContentAlignment = HorizontalAlignment.Stretch,
        VerticalContentAlignment = VerticalAlignment.Stretch
    };
    private readonly MusicCatalogSlot slot;
    private MusicCatalogCard? observed;
    private MusicCatalogContext? context;
    private FavoriteButton? favoriteButton;
    private FavoriteButton? syncedFavoriteButton;
    private SongRow? syncedFavoriteSong;
    private MenuFlyout? menu;
    private MusicCatalogCardLayout? appliedPresentation;

    public MusicCatalogCardView()
    {
        Content = cardHost;
        slot = new MusicCatalogSlot(this);
        DataContextChanged += (_, _) => { menu?.Hide(); Observe(); };
        Loaded += (_, _) => { SubscribeContext(); Observe(); };
        Unloaded += (_, _) =>
        {
            if (IsLoaded) return;
            menu?.Hide();
            UnsubscribeContext();
        };
        RightTapped += (_, e) => { if (DataContext is MusicCatalogCard card) { ShowMenu(this, card, e.GetPosition(this)); e.Handled = true; } };
    }

    internal void AttachContext(MusicCatalogContext? next)
    {
        if (ReferenceEquals(context, next)) return;
        UnsubscribeContext();
        context = next;
        slot.SetContext(next);
        syncedFavoriteButton = null;
        syncedFavoriteSong = null;
        if (IsLoaded) SubscribeContext();
        SyncFavorite();
        SyncPlaybackState();
    }

    internal static IEnumerable<ArtworkItemResource> ArtworkResources(MusicCatalogCard card)
    {
        yield return new("cover", card.Cover, card.ArtworkIdentity);
        yield return new("decoration", card.Decoration);
        yield return new("first", card.FirstPreviewCover, card.FirstPreviewIdentity);
        yield return new("second", card.SecondPreviewCover, card.SecondPreviewIdentity);
        yield return new("third", card.ThirdPreviewCover, card.ThirdPreviewIdentity);
    }

    private bool favoriteSubscribed, playbackSubscribed;

    private void SubscribeContext()
    {
        SyncFavoriteSubscription();
        SyncPlaybackSubscription();
    }

    private void SyncFavoriteSubscription()
    {
        bool want = IsLoaded && context is not null && Presentation == MusicCatalogCardLayout.Song;
        if (want == favoriteSubscribed) return;
        if (want)
        {
            favoriteSubscribed = true;
            context!.Library.SongFavoritesChanged += OnFavoritesChanged;
            context.Library.Playlists.CollectionChanged += OnPlaylistsChanged;
        }
        else
        {
            if (context is not null)
            {
                context.Library.SongFavoritesChanged -= OnFavoritesChanged;
                context.Library.Playlists.CollectionChanged -= OnPlaylistsChanged;
            }
            favoriteSubscribed = false;
        }
    }

    private void SyncPlaybackSubscription()
    {
        bool want = IsLoaded && context?.PlaybackState is not null;
        if (want == playbackSubscribed) return;
        if (want)
        {
            playbackSubscribed = true;
            context!.PlaybackState!.Changed += OnPlaybackStateChanged;
        }
        else
        {
            if (context?.PlaybackState is { } state) state.Changed -= OnPlaybackStateChanged;
            playbackSubscribed = false;
        }
    }

    private void UnsubscribeContext()
    {
        if (favoriteSubscribed && context is not null)
        {
            context.Library.SongFavoritesChanged -= OnFavoritesChanged;
            context.Library.Playlists.CollectionChanged -= OnPlaylistsChanged;
        }
        favoriteSubscribed = false;
        if (playbackSubscribed && context?.PlaybackState is { } state)
            state.Changed -= OnPlaybackStateChanged;
        playbackSubscribed = false;
    }

    private void OnPlaybackStateChanged() => SyncPlaybackState();

    private void SyncPlaybackState()
    {
        if (observed is not { } card) return;
        if (context?.PlaybackState is { } state)
            card.SetPlaybackState(state.IsBusy(card), state.IsPlaying(card));
        else
            card.SetPlaybackState(false, false);
    }

    private void OnPlaylistsChanged(object? sender, NotifyCollectionChangedEventArgs e) => SyncFavorite(force: true);
    private void OnFavoritesChanged() => SyncFavorite(force: true);

    private async void SyncFavorite(bool force = false)
    {
        var button = favoriteButton;
        var card = observed;
        var currentLibrary = context?.Library;
        if (button is null || card?.Song is not { } song || currentLibrary is null)
        {
            syncedFavoriteButton = null; syncedFavoriteSong = null;
            if (button is not null) { button.IsFavorited = false; AutomationProperties.SetName(button, "收藏"); }
            return;
        }
        bool samePair = ReferenceEquals(syncedFavoriteButton, button) && ReferenceEquals(syncedFavoriteSong, song);
        if (!force && samePair) return;
        if (!samePair) { button.IsFavorited = false; AutomationProperties.SetName(button, "收藏"); }
        syncedFavoriteButton = button; syncedFavoriteSong = song;
        bool favorited;
        try { favorited = await currentLibrary.IsSongFavoritedAsync(song); }
        catch (Exception error)
        {
            currentLibrary.ReportUiError(error);
            if (ReferenceEquals(observed, card)) { syncedFavoriteButton = null; syncedFavoriteSong = null; }
            return;
        }
        if (!ReferenceEquals(favoriteButton, button) || !ReferenceEquals(observed, card)) return;
        button.IsFavorited = favorited;
        AutomationProperties.SetName(button, favorited ? "取消收藏" : "收藏");
    }

    private void Observe()
    {
        observed = DataContext as MusicCatalogCard;
        ApplyCardTemplate();
        if (!ReferenceEquals(cardHost.Content, observed)) cardHost.Content = observed;
        SyncFavorite();
        SyncPlaybackState();
    }

    private void ApplyCardTemplate()
    {
        SyncFavoriteSubscription();
        if (observed is null)
        {
            if (cardHost.ContentTemplate is not null)
            {
                favoriteButton = syncedFavoriteButton = null; syncedFavoriteSong = null; appliedPresentation = null;
                cardHost.ContentTemplate = null; cardHost.Content = null;
            }
            return;
        }
        if (appliedPresentation == Presentation && cardHost.ContentTemplate is not null) return;
        favoriteButton = syncedFavoriteButton = null; syncedFavoriteSong = null;
        appliedPresentation = Presentation;
        cardHost.ContentTemplate = MusicCatalogCardTemplates.Shared.GetCardTemplate(Presentation);
        if (!ReferenceEquals(cardHost.Content, observed)) cardHost.Content = observed;
    }

    internal void HandleFavoriteButtonLoaded(object sender)
    { if (sender is FavoriteButton button) { favoriteButton = button; SyncFavorite(); } }

    private async void RunUiAction(Func<Task> action)
    {
        try { await action(); }
        catch (OperationCanceledException) { }
        catch (Exception error) { if (IsLoaded) context?.ReportError(error); }
    }

    internal MusicCatalogCard? Card => observed;
    internal void UpdateCard(MusicCatalogCard card)
    {
        if (ReferenceEquals(DataContext, card)) return;
        DataContext = card;
    }
    internal void HandleOpenClick() { if (context is { } owner && Card is { } card) RunUiAction(() => owner.Open(card)); }
    internal void HandlePlayClick() { if (context is { } owner && Card is { } card) RunUiAction(() => owner.Play(card)); }
    internal void HandleFavoriteClick() { if (context is { } owner && Card?.Song is { } song) RunUiAction(() => owner.Library.ToggleSongFavoriteAsync(song)); }
    internal void HandleHeartbeatClick() { if (context is { } owner && Card is { } card) RunUiAction(() => owner.Play(card.WithKind("heartbeat"))); }
    internal void HandleMoreClick(object sender) { if (sender is FrameworkElement anchor && Card is { } card) ShowMenu(anchor, card); }
    internal MenuFlyout? ShowMenu(FrameworkElement host, MusicCatalogCard card, Point? position = null)
    {
        if (context is not { } current || card.Kind != "playlist" && card.Song is null) return null;
        menu?.Hide();
        var next = new MenuFlyout { Placement = FlyoutPlacementMode.BottomEdgeAlignedLeft };
        bool Current() => IsLoaded && ReferenceEquals(Card, card) && ReferenceEquals(context, current);
        if (card.Song is { } song) MusicContentMenus.PopulateSongMenu(next, current.Library, song,
            () => current.Open(card), () => current.Append(card), Current, similar: () => current.Library.PlaySimilarSongsAsync(song), album: () => current.Library.OpenSongAlbumAsync(song));
        else MusicContentMenus.PopulatePlaylistMenu(next, current.Library, card,
            () => current.Open(card), () => current.Play(card), () => current.Append(card), Current);
        MusicContentMenus.ApplyStyles(host, next);
        next.Closed += (_, _) => { if (ReferenceEquals(menu, next)) menu = null; };
        menu = next;
        if (position is { } point) next.ShowAt(host, new FlyoutShowOptions { Position = point });
        else next.ShowAt(host);
        return next;
    }
}
