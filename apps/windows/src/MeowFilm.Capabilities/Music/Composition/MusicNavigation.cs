using System.Text.Json;
using MeowFilm.Capabilities.Library;
using MeowFilm.Desktop;

namespace MeowFilm.Capabilities;

public sealed partial class MusicCapability
{
    internal string CurrentRoute { get; private set; } = "catalog-home";
    private MusicContentController[] ContentControllers => [Home, Explore, Detail, Discovery, Library];
    private void DeactivateContent() { foreach (var controller in ContentControllers) controller.Deactivate(); optionalReads.IsActive = false; }
    internal void SetContentVisible(bool visible)
    {
        if (!visible) { DeactivateContent(); return; }
        if (CurrentRoute == "catalog-home") Home.Activate();
        else if (CurrentRoute == "catalog-discovery") Discovery.Activate();
        else if (CurrentRoute == "catalog-channels" || CurrentRoute.StartsWith("catalog-channel/", StringComparison.Ordinal)) Explore.Activate();
        else if (CurrentRoute.StartsWith("catalog-", StringComparison.Ordinal)) Detail.Activate();
        else Library.Activate();
        optionalReads.IsActive = Home.IsActive || Explore.IsActive;
    }
    private void RebuildNavigation()
    {
        var rows = new List<NavigationItem>
        {
            new("catalog-home", "首页", "\uE80F"), new("catalog-channels", "发现", "\uE128"),
            new("catalog-discovery", "搜索", "\uE721"), new("favorites", "我喜欢", "\uEB51", "我的音乐"),
            new("history", "播放历史", "\uE81C", "我的音乐"), new("archives", "历史队列", "\uE8FD", "我的音乐")
        };
        rows.AddRange(Library.Playlists.Select(row => new NavigationItem(row.Route, row.Name, "\uE8F1", "歌单", GroupAction: Presentation.CreatePlaylistAction)));
        rows.AddRange(Library.NetworkPlaylists.Select(row => new NavigationItem(row.Route, row.Name, "\uE753", "网络歌单")));
        MusicContentController.Reconcile(Navigation, rows, row => row.Route);
    }
    public async Task InitializeAsync(CancellationToken cancellationToken)
    {
        await Application.InitializeAsync(cancellationToken);
        await Playback.InitializeAsync(); await recommendations.InitializeAsync(cancellationToken);
        await Library.RefreshPlaylists(cancellationToken);
    }
    public async Task NavigateAsync(string route, CancellationToken cancellationToken)
    {
        cancellationToken.ThrowIfCancellationRequested();
        if (stopping) return;
        DeactivateContent(); CurrentRoute = route; Presentation.Page.ShowRoute(route);
        if (route == "catalog-home") await Home.ActivateAsync();
        else if (route == "catalog-discovery") await Discovery.ActivateAsync();
        else if (route == "catalog-channels") await Explore.ActivateAsync();
        else if (route.StartsWith("catalog-channel/", StringComparison.Ordinal)) await Explore.ActivateAsync(Uri.UnescapeDataString(route[16..]));
        else if (route.StartsWith("catalog-target/", StringComparison.Ordinal))
            await OpenDetailCoreAsync(JsonSerializer.Deserialize<CatalogTarget>(Uri.UnescapeDataString(route[15..]))!);
        else if (route.StartsWith("catalog-playlist/", StringComparison.Ordinal))
        {
            var parts = route[17..].Split('/', 2);
            Detail.Activate(); await Detail.OpenAsync(new("playlist", parts[0], "歌单", new(Id: Uri.UnescapeDataString(parts[1]))));
        }
        else if (route.StartsWith("catalog-", StringComparison.Ordinal))
        {
            var source = await Preferences.GetCatalogSourceAsync(cancellationToken);
            await OpenDetailCoreAsync(MusicCatalogDispatcher.Target(route == "catalog-personal" ? "personalPlaylists" : route[8..], source.Platform, "音乐", CatalogTargetParams.Empty));
        }
        else await Library.ActivateAsync(route.StartsWith("search-local/", StringComparison.Ordinal)
            ? new("search", Uri.UnescapeDataString(route[13..])) : new(route));
        optionalReads.IsActive = Home.IsActive || Explore.IsActive;
        RaisePropertyChanged(nameof(CurrentRoute));
    }
    public string CaptureNavigationLocation() => JsonSerializer.Serialize(new MusicNavigationLocation(CurrentRoute,
        Library.IsActive ? Library.Location with { Selected = Library.SelectedSong?.Id } : null,
        Detail.IsActive ? Detail.Target : null, Presentation.Page.CaptureScroll()));
    public async Task RestoreNavigationAsync(string location, CancellationToken cancellationToken)
    {
        var target = JsonSerializer.Deserialize<MusicNavigationLocation>(location)!;
        cancellationToken.ThrowIfCancellationRequested();
        if (target.Detail is { } detail) await OpenDetailCoreAsync(detail);
        else if (target.Library is { } library)
        {
            DeactivateContent(); CurrentRoute = target.Route; Presentation.Page.ShowRoute(CurrentRoute);
            await Library.ActivateAsync(library);
        }
        else await NavigateAsync(target.Route, cancellationToken);
        cancellationToken.ThrowIfCancellationRequested();
        Presentation.Page.RestoreScroll(target.Scroll);
        RaisePropertyChanged(nameof(CurrentRoute));
    }
    public Task LeaveNavigationAsync() { DeactivateContent(); return Task.CompletedTask; }
    public Task SearchAsync(string query, CancellationToken token) => SearchOnlineAsync(query, token);
    public Func<string, string, Task>? OpenSearch { get; set; }
    public Task SearchOnlineAsync(string query, CancellationToken token) { token.ThrowIfCancellationRequested(); return OpenSearch!(query, "overview"); }
    private Task RequestNavigationAsync(string route)
    {
        if (NavigationRequested is { } handler) { handler(this, new(route)); return Task.CompletedTask; }
        return NavigateAsync(route, default);
    }
    Task IMusicContentActions.NavigateAsync(string route) => RequestNavigationAsync(route);
    Task IMusicContentActions.SearchAsync(string query, string tab) => OpenSearch!(query, tab);
    Task IMusicContentActions.PlayAsync(IReadOnlyList<MusicSongRecord> songs, int index, MusicPlayContextRecord? context,
        MusicQueueSourceRecord? source, bool searchDirect) => play.PlayAsync(songs, index, context, source);
    Task IMusicContentActions.AppendAsync(IReadOnlyList<MusicSongRecord> songs, MusicPlayContextRecord? context) => play.EnqueueAsync(songs, true, context);
    async Task IMusicContentActions.RestoreQueueAsync(MusicHistoryPlaylistRecord archive)
    {
        var current = await Application.Queue.ReadQueueAsync();
        var restored = await Application.Queue.SaveQueueAsync(current with { CurrentId = archive.CurrentId,
            Source = archive.Source, Entries = archive.Entries, Priority = archive.Priority }, current.Revision);
        await Playback.RestoreQueueAsync(restored); await OpenPlayQueueAsync();
    }
    async Task<IReadOnlyList<MusicSongRecord>> IMusicContentActions.SelectLocalSongsAsync()
    {
        var selected = await MusicDialogs.SelectAudioFilesAsync(Presentation.Page);
        if (selected is null) return [];
        var files = await localFiles.GrantAsync(selected);
        return await Application.Songs.AdoptSongsAsync(files.Select(file => NativeMusicSong.CreateLocal(file.Id, file.Title)).ToArray(), durable: true);
    }
    async Task IMusicContentActions.RecommendAsync(CatalogTarget target, MusicCatalogCard? card)
    {
        var p = target.Params;
        await recommendations.StartAsync(new(target.Operation, target.Platform, p.Mode, p.Submode, p.RuleId, p.TabTagId,
            p.SourceIds, p.SourceType, p.Entry, p.SongId, p.PlaylistId, p.SeedEntryId, Restore: p.Restore, Continue: p.Continue ?? true));
    }
    Task IMusicContentActions.OpenAsync(CatalogTarget target) =>
        RequestNavigationAsync("catalog-target/" + Uri.EscapeDataString(JsonSerializer.Serialize(target)));
    private async Task OpenDetailCoreAsync(CatalogTarget target)
    {
        DeactivateContent(); Detail.Activate();
        CurrentRoute = target.Operation == "playlist" ? "catalog-playlist/" + target.Platform + "/" + Uri.EscapeDataString(target.Params.Id!) :
            "catalog-" + (target.Operation == "personalPlaylists" ? "personal" : target.Operation);
        Presentation.Page.ShowRoute(CurrentRoute); await Detail.OpenAsync(target);
    }
    Task<MusicVipPageSnapshot> IMusicVipActions.ReadAsync() => Application.VipPage.ReadVipPageAsync();
    async Task<MusicVipPageSnapshot> IMusicVipActions.SignAsync(MusicVipPageSnapshot snapshot)
    {
        await Application.VipPage.SignVipPageAsync(snapshot.Generation);
        return await Application.VipPage.ReadVipPageAsync();
    }
}
