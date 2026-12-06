using System.Text.Json;
using MeowFilm.Core.Debug;

namespace MeowFilm.Capabilities;

internal sealed partial class MusicDebugAdapter
{
    private bool IsDetail => capability.Detail.IsActive;
    private IList<MusicCatalogSection> ActiveSections => capability.Home.IsActive ? capability.Home.HomeSections :
        capability.Explore.IsActive ? capability.Explore.ChannelSections : capability.Detail.CatalogSections;
    private async Task ApplyCatalogPlatformParamAsync(JsonElement? parameters)
    {
        if (GetStr(parameters, "platform") is not { Length: > 0 } platform) return;
        var current = await capability.Preferences.GetCatalogSourceAsync();
        if (current.Platform != platform) await capability.Preferences.SaveCatalogSourceAsync(current.Revision, platform);
    }
    private object BuildCatalogOrLibraryContent(int maxItems, bool includeRaw)
    {
        if (capability.Discovery.IsActive) return new
        {
            target = "music.discovery", kind = "discovery", loading = capability.Discovery.IsLoading,
            history = capability.Discovery.HistoryKeywords.ToArray(), hot = capability.Discovery.HotKeywords.ToArray(),
            recommended = capability.Discovery.DiscoveryRecommended.Select(row => row.Text).ToArray(),
            charts = capability.Discovery.DiscoveryCharts.Take(maxItems).Select((chart, index) => new
            { index, chart.Id, chart.Name, chart.Creator, chart.Cover, songs = chart.Songs.Take(maxItems).Select((song, songIndex) => new { index = songIndex, id = song.Song.Id, song.Title, song.Artist }).ToArray() }).ToArray()
        };
        if (capability.Library.IsActive && capability.Library.IsArchives) return new
        {
            target = "music.archives", kind = "list", loading = false,
            rows = capability.Library.Archives.Take(maxItems).Select((archive, index) => new
            { index, id = archive.Id, title = archive.Title, count = archive.Count, actions = new[] { "play", "delete" } }).ToArray(),
            hasMore = false
        };
        MusicContentController controller = capability.Home.IsActive ? capability.Home :
            capability.Explore.IsActive ? capability.Explore : IsDetail ? capability.Detail : capability.Library;
        return new
        {
            target = DescribeCurrentTarget(false, out _), kind = capability.Library.IsActive ? "list" : "sections",
            loading = capability.Home.IsLoading || capability.Explore.IsLoading || capability.Detail.IsLoading,
            error = controller.Status.Length == 0 ? null : controller.Status,
            tabs = capability.Explore.ChannelTabs.Select((card, index) => new { index, id = card.ActionId, title = card.Title, group = "channel", selected = card.ActionId == capability.Explore.CurrentChannelKey }).ToArray(),
            filters = capability.Explore.CatalogTags.Select((tag, index) => new { index, id = tag.Id, title = tag.Name, selected = tag.Selected }).ToArray(),
            sections = ProjectCatalogSections(ActiveSections, maxItems, includeRaw),
            rows = capability.ActiveSongs.Take(maxItems).Select((song, index) => new
            { index, id = song.Id, title = song.Title, subtitle = song.Artist, duration = song.Duration,
                selected = ReferenceEquals(song, IsDetail ? capability.Detail.CatalogSelectedSong : capability.Library.SelectedSong),
                actions = new[] { "play", "select", "favorite" } }).ToArray(),
            hasMore = capability.Home.CanLoadMore || capability.Explore.CanLoadMore || capability.Detail.CanLoadMore || capability.Library.CanNextPage,
            player = BuildMusicPlayerSnapshot()
        };
    }
    private async Task<object?> TryHandleCatalogOrLibraryActionAsync(string action, JsonElement? parameters, bool settingsOpen)
    {
        switch (action)
        {
            case "refresh":
                if (capability.Home.IsActive) await capability.Home.RefreshAsync();
                else if (capability.Explore.IsActive) await capability.Explore.RefreshAsync();
                else if (IsDetail) await capability.Detail.RefreshAsync();
                else if (capability.Discovery.IsActive) await capability.Discovery.RefreshDiscoveryAsync();
                else await capability.Library.RefreshAsync();
                return new { refreshed = true };
            case "section.item.invoke":
            case "section.more":
                var section = ResolveSection(ActiveSections, parameters);
                var card = action == "section.more" ? section.Action ?? throw DebugApiException.InvalidState("No more action.") : ResolveCard(section.Items, parameters);
                string verb = GetStr(parameters, "verb") ?? "open";
                if (verb == "favorite" && card.Song is { } favorite) await capability.Library.FavoriteSongAsync(favorite);
                else if (verb == "play") await MusicCatalogActions.PlayAsync(capability.Application.Catalog, capability, card);
                else await MusicCatalogActions.OpenAsync(capability, card);
                return new { invoked = true, title = card.Title };
            case "tab.select":
                string group = GetStr(parameters, "group") ?? "channel";
                string? id = GetStr(parameters, "id"); int? index = GetInt(parameters, "index");
                if (settingsOpen || group == "settings-section") return HandleSettingsSectionSelect(id, index);
                if (group == "platform")
                {
                    string platform = id ?? throw DebugApiException.InvalidArgument("Provide platform id.");
                    var source = await capability.Preferences.GetCatalogSourceAsync();
                    await capability.Preferences.SaveCatalogSourceAsync(source.Revision, platform);
                    return new { selected = platform };
                }
                if (group == "filter")
                {
                    if (capability.Library.IsHistory) await capability.Library.SelectHistoryDateAsync(id ?? capability.Library.HistoryDates[index ?? 0]);
                    else await capability.Explore.SelectTagAsync(index is { } tagIndex ? capability.Explore.CatalogTags[tagIndex] : capability.Explore.CatalogTags.First(tag => tag.Id == id));
                }
                else if (group == "section-tab")
                {
                    var tabs = ResolveSection(ActiveSections, parameters).Tabs ?? throw DebugApiException.InvalidState("No section tabs.");
                    var tab = index is { } tabIndex ? tabs[tabIndex] : tabs.First(tab => tab.Id == id);
                    if (capability.Home.IsActive) capability.Home.SelectSectionTab(tab);
                    else if (capability.Explore.IsActive) capability.Explore.SelectSectionTab(tab);
                    else capability.Detail.SelectSectionTab(tab);
                }
                else await capability.Explore.SelectChannelAsync(index is { } channelIndex ? capability.Explore.ChannelTabs[channelIndex] : capability.Explore.ChannelTabs.First(card => card.ActionId == id || card.Id == id));
                return new { selected = id };
            case "list.item.invoke":
                if (capability.Library.IsActive && capability.Library.IsArchives)
                {
                    var archive = GetInt(parameters, "index") is { } archiveIndex ? capability.Library.Archives[archiveIndex]
                        : capability.Library.Archives.First(row => row.Id == GetStr(parameters, "id"));
                    if (GetStr(parameters, "verb") == "delete") await capability.Library.DeleteArchiveAsync(archive.Id);
                    else await capability.Library.RestoreArchiveAsync(archive.Id);
                    return new { invoked = true, id = archive.Id };
                }
                var songs = capability.ActiveSongs;
                var song = GetInt(parameters, "index") is { } songIndex ? songs[songIndex] : songs.First(row => row.Id == GetStr(parameters, "id"));
                string command = GetStr(parameters, "verb") ?? "play";
                if (IsDetail) capability.Detail.CatalogSelectedSong = song; else capability.Library.SelectedSong = song;
                if (command == "favorite") await capability.Library.FavoriteSongAsync(song);
                else if (command == "delete") await capability.Library.RemoveSongAsync();
                else if (command != "select") { if (IsDetail) await capability.Detail.PlayAsync(song); else await capability.Library.PlaySelectionAsync(); }
                return new { invoked = true, id = song.Id };
            case "list.load_more":
                if (capability.Home.IsActive) await capability.Home.LoadMoreAsync();
                else if (capability.Explore.IsActive) await capability.Explore.LoadMoreAsync();
                else if (IsDetail) await capability.Detail.LoadMoreAsync();
                else if (capability.Library.CanLoadMoreCollection) await capability.Library.LoadMoreCollectionAsync();
                else if (capability.Library.CanNextPage) await capability.Library.PageAsync(1);
                return new { loadedMore = true };
            default: return null;
        }
    }
    internal object[] ProjectCatalogSections(IEnumerable<MusicCatalogSection> source, int maxItems, bool includeRaw)
    {
        var result = new List<object>();
        int secIdx = 0;
        foreach (var sec in source)
        {
            var items = new List<object>();
            int itemIdx = 0;
            foreach (var card in sec.Items.Take(maxItems))
            {
                var actions = new List<string>();
                if (card.CanOpen) actions.Add("open");
                if (card.CanPlay) actions.Add("play");
                if (card.CanFavorite) actions.Add("favorite");
                items.Add(new
                {
                    index = itemIdx++,
                    id = card.Id.Length > 0 ? card.Id : card.Key,
                    kind = card.Kind,
                    title = card.Title,
                    subtitle = card.Subtitle,
                    badge = card.Label.Length > 0 ? card.Label : card.CoverLabel.Length > 0 ? card.CoverLabel : card.PlayCountText,
                    coverUrl = card.Cover,
                    actions,
                    meta = new
                    {
                        platform = card.Platform,
                        actionId = card.ActionId,
                        available = card.Available,
                        errorCode = card.ErrorCode,
                        raw = includeRaw && card.Song is { } cardSong ? (JsonElement?)Library.MusicNodeSongCodec.SongToElement(cardSong.Record) : null
                    }
                });
            }
            result.Add(new
            {
                index = secIdx++,
                id = sec.Id.Length > 0 ? sec.Id : $"section_{secIdx - 1}",
                title = sec.Title,
                kind = sec.Type.Length > 0 ? sec.Type : "mixed",
                layout = sec.Layout.Length > 0 ? sec.Layout : sec.Presentation.ToString().ToLowerInvariant(),
                hasMore = sec.Action is { CanOpen: true },
                isLoading = sec.IsLoading,
                errorCode = sec.ErrorCode,
                selectedTab = sec.SelectedTab,
                sectionTabs = sec.Tabs?.Select((t, ti) => new { index = ti, id = t.Id, title = t.Title, selected = t.Id == sec.SelectedTab }).ToArray(),
                itemCount = sec.Items.Count,
                items
            });
        }
        return result.ToArray();
    }

    private static MusicCatalogSection ResolveSection(IList<MusicCatalogSection> sections, JsonElement? parameters)
    {
        if (sections.Count == 0) throw DebugApiException.InvalidState("No catalog sections are currently loaded.");
        if (GetInt(parameters, "sectionIndex") is { } idx)
        {
            if (idx < 0 || idx >= sections.Count)
                throw DebugApiException.InvalidArgument($"sectionIndex {idx} out of range (0..{sections.Count - 1}).");
            return sections[idx];
        }
        if (GetStr(parameters, "sectionId") is { Length: > 0 } sid)
        {
            return sections.FirstOrDefault(s =>
                string.Equals(s.Id, sid, StringComparison.OrdinalIgnoreCase) ||
                string.Equals(s.Title, sid, StringComparison.OrdinalIgnoreCase))
                ?? throw DebugApiException.NotFound($"Section '{sid}' not found.");
        }
        return sections[0];
    }

    private static MusicCatalogCard ResolveCard(IReadOnlyList<MusicCatalogCard> items, JsonElement? parameters)
    {
        if (items.Count == 0) throw DebugApiException.InvalidState("Target section has no items.");
        if (GetInt(parameters, "itemIndex") is { } idx)
        {
            if (idx < 0 || idx >= items.Count)
                throw DebugApiException.InvalidArgument($"itemIndex {idx} out of range (0..{items.Count - 1}).");
            return items[idx];
        }
        if (GetStr(parameters, "itemId") is { Length: > 0 } iid)
        {
            return items.FirstOrDefault(c =>
                string.Equals(c.Id, iid, StringComparison.OrdinalIgnoreCase) ||
                string.Equals(c.Key, iid, StringComparison.OrdinalIgnoreCase) ||
                string.Equals(c.Title, iid, StringComparison.OrdinalIgnoreCase))
                ?? throw DebugApiException.NotFound($"Item '{iid}' not found.");
        }
        return items[0];
    }
}
