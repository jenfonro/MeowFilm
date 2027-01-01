using System.Collections.ObjectModel;
using System.Text.Json;
using MeowFilm.Capabilities.Accounts;
using MeowFilm.Capabilities.Library;
using MeowFilm.Threading;

namespace MeowFilm.Capabilities;

/// <summary>Home snapshots and personalized shelves, independent of navigation and playback state.</summary>
public sealed class MusicHomeController : MusicContentController
{
    private sealed record HomeScope(string Platform, string Account);
    private sealed record HomeKey(HomeScope Scope, string Cursor);
    private sealed record HomePage(MusicCatalogSection[] Sections, JsonElement? Continuation, bool More);
    private readonly MusicPreferencesService preferences;
    private readonly MusicSongService songs;
    private readonly MusicHomeSnapshotStore store;
    private readonly MusicNativeCatalogOwner catalog;
    private readonly MusicAccountOwner accounts;
    private readonly IMusicContentActions actions;
    private readonly Dictionary<HomeKey, Task<HomePage>> flights = [];
    private readonly Dictionary<HomeKey, HomePage> cache = [];
    private HomeScope? active;
    private MusicHomeSnapshot? hydratedSnapshot;
    private JsonElement? continuation;
    private bool more;
    private Task? hydration;
    public string Platform { get; private set; } = "";
    internal MusicCatalogPlaybackState CatalogPlayback => actions.CatalogPlayback;
    public bool IsLoading => active is { } scope && flights.Keys.Any(key => key.Scope == scope);
    public bool CanLoadMore => IsActive && !IsLoading && more;
    public ObservableCollection<MusicCatalogSection> HomeSections { get; } = [];
    public event Action<bool>? PlaylistListViewChanged;
    private bool playlistListView;
    public bool PlaylistListView => playlistListView;

    internal MusicHomeController(MusicPreferencesService preferences, MusicSongService songs,
        MusicHomeSnapshotStore store, MusicNativeCatalogOwner catalog, MusicAccountOwner accounts,
        IMusicContentActions actions, OwnerDispatcher dispatcher) : base(dispatcher)
    {
        (this.preferences, this.songs, this.store, this.catalog, this.accounts, this.actions) =
            (preferences, songs, store, catalog, accounts, actions);
        preferences.CatalogSourceChanged += SourceChanged;
        preferences.AppearanceChanged += AppearanceChanged;
        accounts.SessionChanged += SessionChanged;
    }

    public async Task ActivateAsync()
    {
        Activate();
        var appearance = await preferences.GetAppearanceAsync();
        playlistListView = appearance.PlaylistView == "list";
        PlaylistListViewChanged?.Invoke(playlistListView);
        await (hydration ??= HydrateAsync());
        await SelectSourceAsync(false);
    }

    private void AppearanceChanged(MusicAppearanceRecord value) => _ = Dispatcher.EnqueueAsync(() =>
    {
        if (!CanEdit) return;
        playlistListView = value.PlaylistView == "list";
        PlaylistListViewChanged?.Invoke(playlistListView);
    });

    private async Task HydrateAsync()
    {
        var record = await store.ReadRecordAsync();
        if (record is null) return;
        var ids = record.Pages.SelectMany(page => page.Sections).SelectMany(section =>
            (section.Items ?? []).Concat(section.Tabs.SelectMany(tab => tab.Items ?? [])))
            .SelectMany(card => new[] { card.RefSongId }.Concat(card.Previews?.Select(preview => preview.SongId) ?? []))
            .OfType<string>().Distinct(StringComparer.Ordinal).ToArray();
        var records = await songs.ReadSongsAsync(ids);
        var snapshot = MusicHomeSnapshotCodec.Project(record, id => records.GetValueOrDefault(id));
        if (snapshot.Pages.Length == 0) return;
        hydratedSnapshot = snapshot;
        Platform = snapshot.Platform;
        ReconcileSections(HomeSections, MusicCatalogDispatcher.MergeSections([], snapshot.Pages.SelectMany(page => page).ToArray())
            .Select(section => section.DisplayableCards(false)).ToArray());
    }

    private Task SelectSourceAsync(bool refresh) => TrackAsync(async () =>
    {
        var source = await preferences.GetCatalogSourceAsync();
        var session = source.Platform is "wy" or "kg" ? await accounts.AcquireAsync(source.Platform) : null;
        if (!IsActive || (await preferences.GetCatalogSourceAsync()).Platform != source.Platform ||
            session is not null && !accounts.IsCurrent(session)) return;
        active = new(source.Platform, session is null ? "" : session.Scope + "/" + session.UserId);
        Platform = source.Platform;
        var key = new HomeKey(active, "");
        if (hydratedSnapshot is { } restored)
        {
            hydratedSnapshot = null;
            if (!refresh && restored.Platform == active.Platform && !cache.ContainsKey(key))
            {
                var merged = MusicCatalogDispatcher.MergeSections([], restored.Pages.SelectMany(page => page).ToArray());
                cache[key] = new HomePage(merged, null, false);
            }
        }
        if (!refresh && cache.ContainsKey(key)) Publish(active);
        else await LoadAsync(key, null, refresh);
    });
    public Task RefreshAsync() => SelectSourceAsync(true);
    public Task LoadMoreAsync() => CanLoadMore && active is { } scope
        ? LoadAsync(new(scope, continuation?.GetRawText() ?? ""), continuation, false) : Task.CompletedTask;
    private Task LoadAsync(HomeKey key, JsonElement? cursor, bool refresh)
    {
        bool contextualReported = false;
        return TrackAsync(async () =>
    {
        if (!IsActive || active != key.Scope) return;
        if (!flights.TryGetValue(key, out var flight)) flights[key] = flight = ReadAsync(key, cursor, refresh);
        NotifyAll();
        try
        {
            await flight;
            if (IsActive && active == key.Scope) Publish(key.Scope);
        }
        catch (Exception error)
        {
            contextualReported = true; ReportUiError(error, "音乐首页加载失败："); throw;
        }
        finally
        {
            if (flights.TryGetValue(key, out var current) && ReferenceEquals(current, flight)) flights.Remove(key);
            NotifyAll();
        }
    }, () => !contextualReported && IsActive && active == key.Scope);
    }
    private IReadOnlyList<HomePage> Pages(HomeScope scope)
    {
        var result = new List<HomePage>();
        var seen = new HashSet<string>(StringComparer.Ordinal);
        string cursor = "";
        while (seen.Add(cursor) && cache.TryGetValue(new(scope, cursor), out var page))
        {
            result.Add(page);
            if (!page.More || page.Continuation is null) break;
            cursor = page.Continuation.Value.GetRawText();
        }
        return result;
    }
    private void Publish(HomeScope scope)
    {
        var pages = Pages(scope);
        continuation = pages.LastOrDefault()?.Continuation; more = pages.LastOrDefault()?.More == true;
        ReconcileSections(HomeSections, MusicCatalogDispatcher.MergeSections([], pages.SelectMany(page => page.Sections).ToArray())
            .Select(section => section.DisplayableCards(scope.Account.Length > 0)).ToArray());
        NotifyAll();
    }
    private async Task<HomePage> ReadAsync(HomeKey key, JsonElement? cursor, bool refresh)
    {
        await Task.Yield();
        try
        {
            var reply = await catalog.QueryAsync(key.Scope.Platform, MusicPlatformSongShape.Catalog,
                (port, token) => port.HomeAsync(new(key.Scope.Platform, cursor, refresh), token));
            var page = new HomePage(MusicCatalogDto.Read(reply, key.Scope.Platform, "home", "推荐").ToArray(),
                MusicCatalogDto.Field(reply, "continuation") is { ValueKind: not (JsonValueKind.Null or JsonValueKind.Undefined) } next ? next.Clone() : null,
                MusicCatalogDto.Boolean(reply, "more", false));
            if (key.Cursor.Length == 0)
                foreach (var cached in cache.Keys.Where(cached => cached.Scope == key.Scope).ToArray()) cache.Remove(cached);
            if (active == key.Scope)
            {
                cache[key] = page;
                if ((await preferences.GetCatalogSourceAsync()).Platform == key.Scope.Platform && active == key.Scope)
                {
                    if (key.Cursor.Length == 0)
                        await MusicHomeSnapshotCodec.SaveAsync(store, new(key.Scope.Platform, [page.Sections]));
                    else
                    {
                        var allPages = Pages(key.Scope);
                        int pageIndex = -1;
                        for (int i = 0; i < allPages.Count; i++)
                            if (ReferenceEquals(allPages[i], page)) { pageIndex = i; break; }
                        if (pageIndex > 0)
                            await MusicHomeSnapshotCodec.AppendPageAsync(store, key.Scope.Platform, pageIndex, page.Sections);
                    }
                }
            }
            return page;
        }
        finally { NotifyAll(); }
    }
    private void SourceChanged(MusicCatalogSourceRecord source) => _ = Dispatcher.EnqueueAsync(async () =>
    { hydratedSnapshot = null; active = null; Platform = source.Platform; more = false; ReconcileSections(HomeSections, []); NotifyAll(); if (IsActive) await SelectSourceAsync(false); });
    private void SessionChanged(string platform) => _ = Dispatcher.EnqueueAsync(async () =>
    {
        foreach (var key in flights.Keys.Where(key => key.Scope.Platform == platform).ToArray()) flights.Remove(key);
        if (hydratedSnapshot?.Platform == platform) hydratedSnapshot = null;
        if (platform != Platform) return;
        active = null; more = false;
        foreach (var key in cache.Keys.Where(key => key.Scope.Platform == platform).ToArray()) cache.Remove(key);
        ReconcileSections(HomeSections, HomeSections.Select(section => section.DisplayableCards(false)).ToArray());
        NotifyAll(); if (IsActive) await SelectSourceAsync(true);
    });
    public void SelectSectionTab(MusicCatalogTab tab)
    { foreach (var section in HomeSections.Where(section => section.Tabs?.Contains(tab) == true)) section.SelectTab(tab); }
    public Task OpenCardAsync(MusicCatalogCard card) => TrackAsync(() => CatalogPlayback.OpenCardAsync(card, () => MusicCatalogActions.PlaySongFromSectionsAsync(catalog, actions, HomeSections, card, true)));
    public Task PlayCardAsync(MusicCatalogCard card) => TrackAsync(() => CatalogPlayback.PlayCardAsync(card, () => MusicCatalogActions.PlaySongFromSectionsAsync(catalog, actions, HomeSections, card, false)));
    public override async ValueTask DisposeAsync()
    { preferences.CatalogSourceChanged -= SourceChanged; preferences.AppearanceChanged -= AppearanceChanged; accounts.SessionChanged -= SessionChanged; await base.DisposeAsync(); }
}
