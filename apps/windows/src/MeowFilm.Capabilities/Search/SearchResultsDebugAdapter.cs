using System.Text.Json;
using MeowFilm.Core.Debug;
using MeowFilm.Desktop;

namespace MeowFilm.Capabilities;

internal sealed class SearchResultsDebugAdapter(SearchResultsPage page) : IDebugModuleAdapter
{
    private static readonly IReadOnlyList<string> SearchTargets = ["search"];
    private bool HasSongHeader => page.SelectedTab is "overview" or "songs" &&
        page.Music.Search.IsActive && page.Music.Search.ActiveTab == page.SelectedTab &&
        page.Query.Length > 0 && page.Music.Search.ActiveQuery == page.Query &&
        (page.SelectedTab == "songs" || !page.Music.Search.ShowSearchEmpty &&
            page.Music.Search.OverviewSections.Any(section => section.Id == "search-songs"));

    public string DebugModuleId => page.Id;
    public IReadOnlyList<string> SupportedDebugTargets => SearchTargets;

    public string? DescribeCurrentTarget(bool settingsOpen, out string? settingsSection)
    {
        settingsSection = null;
        return "search";
    }

    public async Task<bool> TryOpenDebugTargetAsync(string target, JsonElement? parameters, CancellationToken cancellationToken)
    {
        if (target.StartsWith("search:", StringComparison.Ordinal))
        {
            var tabId = target["search:".Length..];
            var matched = page.Tabs.FirstOrDefault(t => string.Equals(t.Id, tabId, StringComparison.OrdinalIgnoreCase))
                ?? throw DebugApiException.NotFound($"Unknown search tab: '{tabId}'.");
            await page.OpenTabAsync(matched.Id);
            return true;
        }
        return target == "search";
    }


    public Task<object?> BuildDebugContentAsync(bool settingsOpen, int maxItems, bool includeRaw, CancellationToken cancellationToken)
    {
        var tabs = DesktopDebugTabs.FromDefinitions(page.Tabs.Select(tab => (tab.Id, tab.Label)).ToArray(), page.SelectedTab, "search-tab");

        if (page.SelectedTab == "film")
        {
            var filters = new object[]
            {
                new { group = "filter", index = 0, id = "aggregate", title = "聚合列表", selected = !page.RawListMode },
                new { group = "filter", index = 1, id = "raw", title = "原始列表", selected = page.RawListMode }
            };
            var rows = page.Cards.Take(maxItems).Select((c, idx) => new
            {
                index = idx,
                id = c.Id,
                targetId = c.SearchContext.Entry.TargetId,
                title = c.Title,
                subtitle = c.Score,
                badge = c.TextBadge,
                siteLabel = c.Subtitle,
                selected = false,
                state = "film",
                actions = new[] { "open" }
            }).ToArray();
            return Task.FromResult<object?>(new DebugContent(Target: "search",
                Kind: "search",
                Loading: page.FilmLoading,
                Error: string.IsNullOrWhiteSpace(page.Error) ? null : page.Error,
                Tabs: tabs,
                Filters: filters,
                Rows: rows,
                HasMore: page.HasMore).WithExtra(new { query = page.Query, searchTarget = "film", selectedTab = page.SelectedTab, rawListMode = page.RawListMode, metadataStatus = page.MetadataStatus, sitesCompleted = page.FilmSitesCompleted, sitesTotal = page.FilmSitesTotal, siteProgressText = page.SiteProgressText, metadataError = page.FilmMetadataError }));
        }

        if (page.SelectedTab == "novel" && page.Novel is { } novel)
        {
            var filters = new object[]
            {
                new { group = "filter", index = 0, id = "aggregate", title = "聚合列表", selected = !page.RawListMode },
                new { group = "filter", index = 1, id = "raw", title = "原始列表", selected = page.RawListMode }
            };
            var rows = page.NovelCards.Take(maxItems).Select((c, index) => new
            {
                index,
                id = c.DisplayKey,
                title = c.Title,
                subtitle = c.Subtitle,
                badge = c.TextBadge,
                selected = false,
                state = "novel",
                actions = new[] { "open" }
            }).ToArray();
            return Task.FromResult<object?>(new DebugContent(Target: "search",
                Kind: "search",
                Loading: page.NovelLoading,
                Error: string.IsNullOrWhiteSpace(page.Error) ? null : page.Error,
                Tabs: tabs,
                Filters: filters,
                Rows: rows,
                HasMore: page.NovelConsumer?.CanLoadMore == true).WithExtra(new { query = page.Query, searchTarget = "novel", selectedTab = page.SelectedTab, rawListMode = page.RawListMode, siteProgressText = page.NovelProgressText }));
        }

        var musicSections = page.Music.DebugAdapterInstance.ProjectCatalogSections(page.Music.Search.ActiveSections, maxItems, includeRaw);
        var musicRows = page.Music.Search.SearchSongsSource.Take(maxItems).Select((song, idx) => new
        {
            index = idx,
            id = song.Id,
            title = song.Title,
            subtitle = string.IsNullOrEmpty(song.Album) ? song.Artist : $"{song.Artist} · {song.Album}",
            duration = song.Duration,
            selected = ReferenceEquals(song, page.Music.Search.SearchSelectedSong),
            state = "song",
            actions = new[] { "play", "append", "select", "favorite" }
        }).ToArray();
        object[] sectionActions = HasSongHeader
            ? [new { sectionId = "search-songs", id = "append", label = "添加到播放列表", enabled = page.Music.Search.SearchSongsSource.Count > 0 }]
            : [];
        return Task.FromResult<object?>(new DebugContent(Target: "search",
                Kind: "search",
                Loading: page.Music.Search.IsLoading,
                Error: string.IsNullOrWhiteSpace(page.Error) ? null : page.Error,
                Tabs: tabs,
                Sections: musicSections,
                Rows: musicRows,
                HasMore: page.Music.Search.CanSearchMore).WithExtra(new { query = page.Query, searchTarget = "music", selectedTab = page.SelectedTab, sectionActions }));
    }

    public async Task<object?> TryHandleDebugActionAsync(string action, JsonElement? parameters, bool settingsOpen, CancellationToken cancellationToken)
    {
        switch (action)
        {
            case "refresh":
            {
                if (string.IsNullOrWhiteSpace(page.Query)) return new { refreshed = false, reason = "EMPTY_QUERY" };
                var targetDomain = page.SelectedTab is "film" or "novel" ? page.SelectedTab : "music";
                await page.SubmitAsync(page.Query, targetDomain, cancellationToken);
                return new { refreshed = true, query = page.Query, tab = page.SelectedTab };
            }

            case "tab.select":
            case "filter.select":
            {
                var group = action == "filter.select" ? "filter" : (DebugParams.GetString(parameters, "group") ?? "search-tab").Trim().ToLowerInvariant();
                var id = DebugParams.GetString(parameters, "id");
                var idx = DebugParams.GetInt(parameters, "index");
                if (group is "filter" or "mode" && page.SelectedTab is "film" or "novel")
                {
                    bool wantRaw = idx == 1 || string.Equals(id, "raw", StringComparison.OrdinalIgnoreCase) ||
                        string.Equals(id, "原始列表", StringComparison.Ordinal);
                    page.RawListMode = wantRaw;
                    return new { group = "filter", selected = wantRaw ? "raw" : "aggregate", rawListMode = page.RawListMode };
                }
                if (idx is null && string.IsNullOrWhiteSpace(id)) throw DebugApiException.NotFound($"Search tab not found (id='{id}', index={idx}).");
                var matched = DebugLookup.ResolveTab(page.Tabs, parameters, "Search tab",
                    (tab, key) => string.Equals(tab.Id, key, StringComparison.OrdinalIgnoreCase));
                await page.OpenTabAsync(matched.Id);
                DebugLog.Info(DebugCategories.Search, "debug.action", "tab.select", new { query = page.Query, tab = matched.Id });
                return new { group = "search-tab", selected = matched.Id };
            }

            case "list.item.invoke":
            {
                var id = DebugParams.GetString(parameters, "id");
                var idxParam = DebugParams.GetInt(parameters, "index");
                if (page.SelectedTab == "film")
                {
                    if (page.Cards.Count == 0 && idxParam is null && string.IsNullOrWhiteSpace(id)) throw DebugApiException.InvalidState("No film search results.");
                    var card = DebugLookup.ResolveItem(page.Cards, parameters, "Film search card",
                        (item, key) => new[] { item.Id, item.SearchContext.Entry.TargetId, item.Title }.Contains(key, StringComparer.OrdinalIgnoreCase), idKeys: ["id"]);
                    await page.OpenCardAsync(card);
                    return new { invoked = true, domain = "film", title = card.Title };
                }
                if (page.SelectedTab == "novel" && page.Novel is { } novel)
                {
                    if (page.NovelCards.Count == 0 && idxParam is null && string.IsNullOrWhiteSpace(id)) throw DebugApiException.InvalidState("No novel search results.");
                    var card = DebugLookup.ResolveItem(page.NovelCards, parameters, "Novel search item",
                        (item, key) => string.Equals(item.DisplayKey, key, StringComparison.OrdinalIgnoreCase) || string.Equals(item.Title, key, StringComparison.OrdinalIgnoreCase), idKeys: ["id"]);
                    await page.OpenNovelAsync(card);
                    return new { invoked = true, domain = "novel", title = card.Title };
                }
                var search = page.Music.Search;
                if (search.SearchSongsSource.Count == 0 && idxParam is null && string.IsNullOrWhiteSpace(id)) throw DebugApiException.InvalidState("No music search results.");
                var musicSong = DebugLookup.ResolveItem(search.SearchSongsSource, parameters, "Music search item", (song, key) => song.Id == key, idKeys: ["id"]);
                search.SearchSelectedSong = musicSong;
                string musicVerb = DebugParams.GetString(parameters, "verb") ?? "play";
                if (musicVerb == "favorite") await page.Music.Library.FavoriteSongAsync(musicSong);
                else if (musicVerb == "append")
                {
                    if (page.View is SearchResultsView { MusicResultsView: { } musicResults })
                        await musicResults.InvokeAppendSongAsync(musicSong);
                    else
                        await search.AppendSongAsync(musicSong);
                }
                else if (musicVerb != "select") await search.PlaySongAsync(musicSong);
                return new { invoked = true, id = musicSong.Id };
            }

            case "section.action.invoke":
            {
                if (DebugParams.GetString(parameters, "sectionId") != "search-songs" || DebugParams.GetString(parameters, "id") != "append")
                    throw DebugApiException.NotFound("Unknown search section action.");
                if (!HasSongHeader || page.Music.Search.SearchSongsSource.Count == 0)
                    throw DebugApiException.InvalidState("No loaded songs on the current search tab.");
                int requested = page.Music.Search.SearchSongsSource.Count;
                if (page.View is SearchResultsView { MusicResultsView: { } musicResults })
                    await musicResults.InvokeAppendLoadedSongsAsync();
                else
                    await page.Music.Search.AppendLoadedSongsAsync();
                var queue = await page.Music.Application.Queue.ReadQueueAsync();
                return new { invoked = true, requested, queueCount = queue.Entries.Length,
                    distinctSongCount = queue.Entries.Select(entry => entry.SongId).Distinct().Count(), currentEntryId = queue.CurrentId };
            }

            case "section.item.invoke":
            case "section.more":
                if (page.SelectedTab is "film" or "novel")
                    throw DebugApiException.InvalidState($"'{action}' is only supported on music search tabs; use list.item.invoke on '{page.SelectedTab}' tab.");
                return await InvokeMusicSectionAsync(action, parameters);

            case "list.load_more":
            {
                if (page.SelectedTab == "film") { await page.LoadMoreAsync(); return new { loadedMore = true, domain = "film" }; }
                if (page.SelectedTab == "novel" && page.Novel is not null) { await page.LoadMoreNovelAsync(); return new { loadedMore = true, domain = "novel" }; }
                await page.Music.Search.LoadMoreAsync();
                return new { loadedMore = true, domain = "music" };
            }

            default:
                return null;
        }
    }



    private async Task<object> InvokeMusicSectionAsync(string action, JsonElement? parameters)
    {
        var sections = page.Music.Search.ActiveSections;
        if (sections.Count == 0) throw DebugApiException.InvalidState("No music search sections.");
        var section = DebugLookup.ResolveItem(sections, parameters, "Music search section", (item, key) => item.Id == key,
            indexKeys: DebugParams.GetString(parameters, "sectionId") is null ? ["sectionIndex"] : [], idKeys: ["sectionId"]);
        if (action == "section.more") await page.Music.Search.OpenSearchTabAsync(section.Id == "search-playlists" ? "playlists" : "songs");
        else
        {
            if (section.Items.Count == 0) throw DebugApiException.InvalidState("No music search section items.");
            var card = DebugLookup.ResolveItem(section.Items, parameters, "Music search section item", (item, key) => item.Id == key || item.Key == key,
                indexKeys: DebugParams.GetString(parameters, "itemId") is null ? ["itemIndex"] : [], idKeys: ["itemId"]);
            await page.Music.Search.OpenCardAsync(card);
        }
        return new { invoked = true };
    }
}
