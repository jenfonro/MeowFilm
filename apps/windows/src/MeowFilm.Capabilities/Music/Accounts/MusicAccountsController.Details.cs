using System.Collections.ObjectModel;
using System.ComponentModel;
using System.Runtime.CompilerServices;
using MeowFilm.Capabilities.Accounts;
using MeowFilm.Core.Debug;

namespace MeowFilm.Capabilities;

public sealed class MusicPlatformSettingsRow : INotifyPropertyChanged, IAsyncDisposable
{
    private readonly MusicAccountsController owner;
    private readonly MusicAccountDetailsViewModel details;
    private readonly MusicFeedbackPlatformRow feedback;
    private readonly MusicLibrarySyncPlatformRow sync;

    internal MusicPlatformSettingsRow(MusicAccountsController owner, MusicFeedbackPlatformRow feedback,
        string platform, string name, MusicAccountOwner source)
    {
        this.owner = owner;
        Platform = platform;
        Name = name;
        this.feedback = feedback;
        sync = owner.LibrarySync.Platforms.Single(row => row.Platform == platform);
        feedback.PropertyChanged += ChildChanged;
        sync.PropertyChanged += ChildChanged;
        owner.LibrarySync.PropertyChanged += ChildChanged;
        details = new(source);
        details.Observed += owner.AccountDetailsObserved;
        details.PropertyChanged += ChildChanged;
        Refresh();
    }

    private static readonly string[] AllProperties =
    [
        nameof(IsLoggedIn), nameof(ShowLogin), nameof(CanLogin), nameof(CanEditFeedback),
        nameof(CanDownloadPlaylists), nameof(CanToggleFavoritesSync), nameof(CanTogglePlaylistsSync), nameof(ShowActionDash), nameof(DisplayName), nameof(Membership),
        nameof(Avatar), nameof(CanRefresh), nameof(CanLogout), nameof(IsRefreshing), nameof(DetailsStatus),
        nameof(FeedbackEnabled), nameof(FavoritesSyncEnabled), nameof(PlaylistsSyncEnabled),
        nameof(ShareEnabled), nameof(CanToggleShare)
    ];
    private static readonly string[] FeedbackProperties = [nameof(FeedbackEnabled), nameof(CanEditFeedback)];
    private static readonly string[] SyncProperties = [nameof(FavoritesSyncEnabled), nameof(PlaylistsSyncEnabled), nameof(CanDownloadPlaylists), nameof(CanToggleFavoritesSync), nameof(CanTogglePlaylistsSync)];
    private bool refreshing;

    public string Platform { get; }
    public string Name { get; }
    internal MusicPlatformAccount Account => owner.Accounts.Single(row => row.Platform == Platform);
    public bool IsLoggedIn => Account.State is "saved" or "verified";
    public bool ShowLogin => Account.State is "none" or "revoked";
    public bool CanLogin => ShowLogin && owner.CanEdit && !owner.AccountBusy;
    public bool CanEditFeedback => IsLoggedIn && owner.CanEditFeedback;
    public bool CanDownloadPlaylists => Account.State == "verified" && owner.LibrarySync.CanEdit;
    public bool CanToggleFavoritesSync => owner.LibrarySync.CanEdit && (Account.State == "verified" || Account.State == "saved" && sync.Favorites);
    public bool CanTogglePlaylistsSync => owner.LibrarySync.CanEdit && (Account.State == "verified" || Account.State == "saved" && sync.Playlists);
    public bool ShowActionDash => !IsLoggedIn && !ShowLogin;
    public string DisplayName => !IsLoggedIn ? Account.StateText :
        details.DisplayName is { Length: > 0 } detailName ? detailName :
        Account.DisplayName.Length > 0 ? Account.DisplayName : Name;
    public string Membership => IsLoggedIn ? details.MembershipSummary : "";
    public string Avatar => IsLoggedIn ? SafeAvatar(details.Avatar.Length > 0 ? details.Avatar : Account.Avatar) : "";
    public bool CanRefresh => IsLoggedIn && owner.CanEdit && !owner.AccountBusy && details.CanRefresh;
    public bool CanLogout => owner.CanEdit && owner.CanLogoutAccount(Account);
    public bool IsRefreshing => details.IsBusy;
    public string DetailsStatus => details.Status;
    public bool FeedbackEnabled => feedback.Enabled;
    public bool FavoritesSyncEnabled => sync.Favorites;
    public bool PlaylistsSyncEnabled => sync.Playlists;
    public bool ShareEnabled => Account.ShareEnabled;
    public bool CanToggleShare => IsLoggedIn && owner.CanEdit && !owner.AccountBusy;
    internal MusicFeedbackPlatformRow Feedback => feedback;
    internal MusicLibrarySyncPlatformRow Sync => sync;

    internal void Refresh()
    {
        if (refreshing) return;
        refreshing = true;
        try
        {
            details.SelectAccount(owner.AccountDetailsSelection(Platform));
            Notify(AllProperties);
        }
        finally { refreshing = false; }
    }

    internal Task ActivateAsync(CancellationToken token)
    {
        Refresh();
        return details.ActivateAsync(token);
    }

    private static string SafeAvatar(string value) => Uri.TryCreate(value, UriKind.Absolute, out var uri) && uri.Scheme is "https" or "http" && uri.UserInfo.Length == 0 ? value : "";
    internal void ReloadDetailsFromCache() => details.ReloadFromCache();

    internal Task DeactivateAsync() => details.DeactivateAsync();
    internal Task RefreshDetailsAsync() => CanRefresh ? details.RefreshAsync() : Task.CompletedTask;
    internal void InvalidateDetails() => details.Invalidate(Platform);

    private void ChildChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (refreshing) return;
        if (ReferenceEquals(sender, details))
        {
            string? mapped = e.PropertyName switch
            {
                nameof(MusicAccountDetailsViewModel.DisplayName) => nameof(DisplayName),
                nameof(MusicAccountDetailsViewModel.MembershipSummary) => nameof(Membership),
                nameof(MusicAccountDetailsViewModel.Avatar) => nameof(Avatar),
                nameof(MusicAccountDetailsViewModel.CanRefresh) => nameof(CanRefresh),
                nameof(MusicAccountDetailsViewModel.IsBusy) => nameof(IsRefreshing),
                nameof(MusicAccountDetailsViewModel.Status) => nameof(DetailsStatus),
                _ => null
            };
            if (mapped is not null) Changed(mapped);
            return;
        }
        if (ReferenceEquals(sender, feedback)) { Notify(FeedbackProperties); return; }
        if (ReferenceEquals(sender, sync)) { Notify(SyncProperties); return; }
        if (ReferenceEquals(sender, owner.LibrarySync)) Notify(SyncProperties);
    }
    private void Notify(string[] properties)
    {
        foreach (var property in properties) Changed(property);
    }
    public event PropertyChangedEventHandler? PropertyChanged;
    private void Changed([CallerMemberName] string name = "") =>
        PropertyChanged?.Invoke(this, new(name));

    public async ValueTask DisposeAsync()
    {
        feedback.PropertyChanged -= ChildChanged;
        sync.PropertyChanged -= ChildChanged;
        owner.LibrarySync.PropertyChanged -= ChildChanged;
        details.Observed -= owner.AccountDetailsObserved;
        details.PropertyChanged -= ChildChanged;
        await details.DisposeAsync();
    }
}
