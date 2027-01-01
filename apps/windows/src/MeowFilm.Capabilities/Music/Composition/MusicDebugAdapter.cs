using System.Text.Json;
using MeowFilm.Core.Debug;
using MeowFilm.Desktop;

namespace MeowFilm.Capabilities;

/// <summary>Standalone debug control adapter for the music capability.</summary>
internal sealed partial class MusicDebugAdapter(MusicCapability capability) : IDebugModuleAdapter
{
    private static readonly IReadOnlyList<string> MusicTargets =
    [
        "music.home", "music.channels", "music.discovery", "music.personal", "music.daily", "music.fm",
        "music.library", "music.favorites", "music.history", "music.archives", "music.playlist",
        "music.player", "music.player.detail", "music.queue", "settings.music"
    ];

    public string DebugModuleId => capability.Id;
    public IReadOnlyList<string> SupportedDebugTargets => MusicTargets;

    public string? DescribeCurrentTarget(bool settingsOpen, out string? settingsSection)
    {
        if (settingsOpen)
        {
            settingsSection = capability.Presentation.Settings.CurrentSectionKey;
            return "settings.music";
        }
        settingsSection = null;
        var route = capability.CurrentRoute;
        if (route == "catalog-home") return "music.home";
        if (route == "catalog-channels" || route.StartsWith("catalog-channel/", StringComparison.Ordinal)) return "music.channels";
        if (route == "catalog-discovery") return "music.discovery";
        if (route == "catalog-personal") return "music.personal";
        if (route == "catalog-daily") return "music.daily";
        if (route == "catalog-fm") return "music.fm";
        if (route == "favorites") return "music.favorites";
        if (route == "history") return "music.history";
        if (route == "archives") return "music.archives";
        if (route.StartsWith("playlist/", StringComparison.Ordinal) || route.StartsWith("catalog-playlist/", StringComparison.Ordinal))
            return "music.playlist";
        return "music." + route;
    }

    public async Task<bool> TryOpenDebugTargetAsync(string target, JsonElement? parameters, CancellationToken cancellationToken)
    {
        DebugLog.Info(DebugCategories.MusicCatalog, "debug.nav", "open.target", new { target, @params = parameters });
        switch (target)
        {
            case "music.home":
                await capability.NavigateAsync("catalog-home", cancellationToken);
                await ApplyCatalogPlatformParamAsync(parameters);
                return true;
            case "music.channels":
            {
                var key = DebugParams.GetString(parameters, "channelKey");
                if (!string.IsNullOrWhiteSpace(key))
                {
                    var route = key.StartsWith("catalog-channel/", StringComparison.Ordinal) ? key : "catalog-channel/" + key;
                    await capability.NavigateAsync(route, cancellationToken);
                    return true;
                }
                await capability.NavigateAsync("catalog-channels", cancellationToken);
                if (DebugParams.GetInt(parameters, "channelIndex") is { } idx)
                {
                    if (idx < 0 || idx >= capability.Explore.ChannelTabs.Count)
                        throw DebugApiException.InvalidArgument($"channelIndex {idx} out of range (0..{Math.Max(0, capability.Explore.ChannelTabs.Count - 1)}).");
                    await capability.Explore.OpenCardAsync(capability.Explore.ChannelTabs[idx]);
                }
                return true;
            }
            case "music.discovery":
                await capability.NavigateAsync("catalog-discovery", cancellationToken);
                return true;
            case "music.personal":
                await capability.NavigateAsync("catalog-personal", cancellationToken);
                await ApplyCatalogPlatformParamAsync(parameters);
                return true;
            case "music.daily":
                await capability.NavigateAsync("catalog-daily", cancellationToken);
                await ApplyCatalogPlatformParamAsync(parameters);
                return true;
            case "music.fm":
                await capability.NavigateAsync("catalog-fm", cancellationToken);
                await ApplyCatalogPlatformParamAsync(parameters);
                return true;
            case "music.library":
            case "music.favorites":
                await capability.NavigateAsync("favorites", cancellationToken);
                return true;
            case "music.history":
                await capability.NavigateAsync("history", cancellationToken);
                if (DebugParams.GetString(parameters, "date") is { Length: > 0 } date)
                    await capability.Library.SelectHistoryDateAsync(date);
                return true;
            case "music.archives":
                await capability.NavigateAsync("archives", cancellationToken);
                return true;
            case "music.playlist":
            {
                var id = DebugParams.GetString(parameters, "id");
                var name = DebugParams.GetString(parameters, "name");
                var index = DebugParams.GetInt(parameters, "index");
                var platform = DebugParams.GetString(parameters, "platform");
                var remoteId = DebugParams.GetString(parameters, "remoteId");
                if (!string.IsNullOrWhiteSpace(platform) && !string.IsNullOrWhiteSpace(remoteId))
                {
                    await capability.NavigateAsync("catalog-playlist/" + platform + "/" + Uri.EscapeDataString(remoteId), cancellationToken);
                    return true;
                }
                if (!string.IsNullOrWhiteSpace(id))
                {
                    await capability.NavigateAsync(capability.Library.NetworkPlaylists.FirstOrDefault(row => row.Id == id)?.Route ?? (id == "favorites" ? id : "playlist/" + id), cancellationToken);
                    return true;
                }
                if (!string.IsNullOrWhiteSpace(name))
                {
                    var named = capability.Library.Playlists.FirstOrDefault(row => string.Equals(row.Name, name, StringComparison.OrdinalIgnoreCase))
                        ?? capability.Library.NetworkPlaylists.FirstOrDefault(row => string.Equals(row.Name, name, StringComparison.OrdinalIgnoreCase))
                        ?? throw DebugApiException.NotFound($"Playlist '{name}' not found.");
                    await capability.NavigateAsync(named.Route, cancellationToken);
                    return true;
                }
                if (index is { } idx)
                {
                    var all = capability.Library.Playlists.Concat(capability.Library.NetworkPlaylists).ToArray();
                    if (idx < 0 || idx >= all.Length)
                        throw DebugApiException.InvalidArgument($"Playlist index {idx} out of range (0..{Math.Max(0, all.Length - 1)}).");
                    await capability.NavigateAsync(all[idx].Route, cancellationToken);
                    return true;
                }
                var first = capability.Library.Playlists.FirstOrDefault() ?? capability.Library.NetworkPlaylists.FirstOrDefault();
                if (first is null) throw DebugApiException.InvalidState("No playlist available to open.");
                await capability.NavigateAsync(first.Route, cancellationToken);
                return true;
            }
            default:
                return false;
        }
    }

    public Task<bool> TryOpenDebugSettingsSectionAsync(string section, CancellationToken cancellationToken) =>
        Task.FromResult(capability.Presentation.Settings.SelectDebugSection(section));

    public Task<object?> BuildDebugContentAsync(bool settingsOpen, int maxItems, bool includeRaw, CancellationToken cancellationToken)
    {
        if (settingsOpen) return Task.FromResult<object?>(BuildSettingsContent());
        return Task.FromResult<object?>(BuildCatalogOrLibraryContent(maxItems, includeRaw));
    }

    public async Task<object?> TryHandleDebugActionAsync(string action, JsonElement? parameters, bool settingsOpen, CancellationToken cancellationToken)
    {
        switch (action)
        {
            case "setting.set":
                return await HandleSettingSetAsync(parameters);
            case "setting.action":
                return await HandleSettingActionAsync(parameters, cancellationToken);
            default:
                return await TryHandleCatalogOrLibraryActionAsync(action, parameters, settingsOpen, cancellationToken);
        }
    }


    private bool IsDetail => capability.Detail.IsActive;
    private IList<MusicCatalogSection> ActiveSections => capability.Home.IsActive ? capability.Home.HomeSections :
        capability.Explore.IsActive ? capability.Explore.ChannelSections : capability.Detail.CatalogSections;
    private async Task ApplyCatalogPlatformParamAsync(JsonElement? parameters)
    {
        if (DebugParams.GetString(parameters, "platform") is not { Length: > 0 } platform) return;
        var current = await capability.Preferences.GetCatalogSourceAsync();
        if (current.Platform != platform) await capability.Preferences.SaveCatalogSourceAsync(current.Revision, platform);
    }
    private object BuildCatalogOrLibraryContent(int maxItems, bool includeRaw)
    {
        if (capability.Discovery.IsActive) return new DebugContent("music.discovery", "discovery", capability.Discovery.IsLoading).WithExtra(new
        {
            history = capability.Discovery.HistoryKeywords.ToArray(), hot = capability.Discovery.HotKeywords.ToArray(),
            recommended = capability.Discovery.DiscoveryRecommended.Select(row => row.Text).ToArray(),
            charts = capability.Discovery.DiscoveryCharts.Take(maxItems).Select((chart, index) => new
            { index, chart.Id, chart.Name, chart.Creator, chart.Cover, songs = chart.Songs.Take(maxItems).Select((song, songIndex) => new { index = songIndex, id = song.Song.Id, song.Title, song.Artist }).ToArray() }).ToArray()
        });
        if (capability.Library.IsActive && capability.Library.IsArchives) return new DebugContent("music.archives", "list",
            Rows: capability.Library.Archives.Take(maxItems).Select((archive, index) => new
            { index, id = archive.Id, title = archive.Title, count = archive.Count, actions = new[] { "play", "delete" } }).ToArray());
        MusicContentController controller = capability.Home.IsActive ? capability.Home :
            capability.Explore.IsActive ? capability.Explore : IsDetail ? capability.Detail : capability.Library;
        return new DebugContent(DescribeCurrentTarget(false, out _)!, capability.Library.IsActive ? "list" : "sections",
            Loading: capability.Home.IsLoading || capability.Explore.IsLoading || capability.Detail.IsLoading,
            Error: controller.Status.Length == 0 ? null : controller.Status,
            Tabs: DesktopDebugTabs.FromDefinitions(capability.Explore.ChannelTabs.Select(card => (card.ActionId, card.Title)).ToArray(), capability.Explore.CurrentChannelKey, "channel"),
            Filters: capability.Explore.CatalogTags.Select((tag, index) => (object)new { index, id = tag.Id, title = tag.Name, selected = tag.Selected }).ToArray(),
            Sections: ProjectCatalogSections(ActiveSections, maxItems, includeRaw),
            Rows: capability.ActiveSongs.Take(maxItems).Select((song, index) => new
            { index, id = song.Id, title = song.Title, subtitle = song.Artist, duration = song.Duration,
                selected = ReferenceEquals(song, IsDetail ? capability.Detail.CatalogSelectedSong : capability.Library.SelectedSong),
                actions = new[] { "play", "select", "favorite" } }).ToArray(),
            HasMore: capability.Home.CanLoadMore || capability.Explore.CanLoadMore || capability.Detail.CanLoadMore || capability.Library.CanNextPage,
            Player: BuildMusicPlayerSnapshot());
    }
    private async Task<object?> TryHandleCatalogOrLibraryActionAsync(string action, JsonElement? parameters, bool settingsOpen,
        CancellationToken cancellationToken)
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
            case "section.page":
            {
                var sec = ResolveSection(ActiveSections, parameters);
                int direction = DebugParams.GetString(parameters, "direction")?.Trim().ToLowerInvariant() switch
                {
                    "previous" or "prev" or "left" => -1,
                    "next" or "right" or null => 1,
                    _ => throw DebugApiException.InvalidArgument("Invalid shelf page direction.")
                };
                var shelf = capability.Presentation.Page.CatalogViewControl.FindSectionShelf(sec)
                    ?? throw DebugApiException.InvalidState("Music section shelf is not mounted.");
                return await shelf.DebugPageAsync(direction, cancellationToken);
            }
            case "section.item.invoke":
            case "section.more":
                var section = ResolveSection(ActiveSections, parameters);
                var card = action == "section.more" ? section.Action ?? throw DebugApiException.InvalidState("No more action.") : ResolveCard(section.Items, parameters);
                string verb = DebugParams.GetString(parameters, "verb") ?? "open";
                if (verb == "favorite" && card.Song is { } favorite) await capability.Library.FavoriteSongAsync(favorite);
                else if (verb == "play")
                    await (capability.Home.IsActive ? capability.Home.PlayCardAsync(card) :
                        capability.Explore.IsActive ? capability.Explore.PlayCardAsync(card) : capability.Detail.PlayCardAsync(card));
                else
                    await (capability.Home.IsActive ? capability.Home.OpenCardAsync(card) :
                        capability.Explore.IsActive ? capability.Explore.OpenCardAsync(card) : capability.Detail.OpenCardAsync(card));
                return new { invoked = true, title = card.Title };
            case "tab.select":
                string group = DebugParams.GetString(parameters, "group") ?? "channel";
                string? id = DebugParams.GetString(parameters, "id"); int? index = DebugParams.GetInt(parameters, "index");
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
                    if (capability.Library.IsHistory)
                    {
                        string dateKey;
                        if (!string.IsNullOrWhiteSpace(id)) dateKey = id;
                        else
                        {
                            int dateIndex = index ?? 0;
                            if (dateIndex < 0 || dateIndex >= capability.Library.HistoryDates.Count)
                                throw DebugApiException.InvalidArgument($"History date index {dateIndex} out of range (count={capability.Library.HistoryDates.Count}).");
                            dateKey = capability.Library.HistoryDates[dateIndex];
                        }
                        await capability.Library.SelectHistoryDateAsync(dateKey);
                    }
                    else
                    {
                        MusicCatalogTag tag;
                        if (index is { } tagIndex)
                        {
                            if (tagIndex < 0 || tagIndex >= capability.Explore.CatalogTags.Count)
                                throw DebugApiException.InvalidArgument($"Catalog tag index {tagIndex} out of range (count={capability.Explore.CatalogTags.Count}).");
                            tag = capability.Explore.CatalogTags[tagIndex];
                        }
                        else
                        {
                            tag = capability.Explore.CatalogTags.FirstOrDefault(item => item.Id == id)
                                ?? throw DebugApiException.NotFound($"Catalog tag '{id}' not found.");
                        }
                        await capability.Explore.SelectTagAsync(tag);
                    }
                }
                else if (group == "section-tab")
                {
                    var tabs = ResolveSection(ActiveSections, parameters).Tabs ?? throw DebugApiException.InvalidState("No section tabs.");
                    MusicCatalogTab tab;
                    if (index is { } tabIndex)
                    {
                        if (tabIndex < 0 || tabIndex >= tabs.Count)
                            throw DebugApiException.InvalidArgument($"Section tab index {tabIndex} out of range (count={tabs.Count}).");
                        tab = tabs[tabIndex];
                    }
                    else
                    {
                        tab = tabs.FirstOrDefault(item => item.Id == id)
                            ?? throw DebugApiException.NotFound($"Section tab '{id}' not found.");
                    }
                    if (capability.Home.IsActive) capability.Home.SelectSectionTab(tab);
                    else if (capability.Explore.IsActive) capability.Explore.SelectSectionTab(tab);
                    else capability.Detail.SelectSectionTab(tab);
                }
                else
                {
                    MusicCatalogCard channel;
                    if (index is { } channelIndex)
                    {
                        if (channelIndex < 0 || channelIndex >= capability.Explore.ChannelTabs.Count)
                            throw DebugApiException.InvalidArgument($"Channel tab index {channelIndex} out of range (count={capability.Explore.ChannelTabs.Count}).");
                        channel = capability.Explore.ChannelTabs[channelIndex];
                    }
                    else
                    {
                        channel = capability.Explore.ChannelTabs.FirstOrDefault(card => card.ActionId == id || card.Id == id)
                            ?? throw DebugApiException.NotFound($"Channel tab '{id}' not found.");
                    }
                    await capability.Explore.SelectChannelAsync(channel);
                }
                return new { selected = id };
            case "list.item.invoke":
                if (capability.Library.IsActive && capability.Library.IsArchives)
                {
                    ArchivedPlaylist archive;
                    if (DebugParams.GetInt(parameters, "index") is { } archiveIndex)
                    {
                        if (archiveIndex < 0 || archiveIndex >= capability.Library.Archives.Count)
                            throw DebugApiException.InvalidArgument($"Archive index {archiveIndex} out of range (count={capability.Library.Archives.Count}).");
                        archive = capability.Library.Archives[archiveIndex];
                    }
                    else
                    {
                        var archiveId = DebugParams.GetString(parameters, "id");
                        archive = capability.Library.Archives.FirstOrDefault(row => row.Id == archiveId)
                            ?? throw DebugApiException.NotFound($"Archive '{archiveId}' not found.");
                    }
                    if (DebugParams.GetString(parameters, "verb") == "delete") await capability.Library.DeleteArchiveAsync(archive.Id);
                    else await capability.Library.RestoreArchiveAsync(archive.Id);
                    return new { invoked = true, id = archive.Id };
                }
                var songs = capability.ActiveSongs;
                SongRow song;
                if (DebugParams.GetInt(parameters, "index") is { } songIndex)
                {
                    if (songIndex < 0 || songIndex >= songs.Count)
                        throw DebugApiException.InvalidArgument($"Song index {songIndex} out of range (count={songs.Count}).");
                    song = songs[songIndex];
                }
                else
                {
                    var songId = DebugParams.GetString(parameters, "id");
                    song = songs.FirstOrDefault(row => row.Id == songId)
                        ?? throw DebugApiException.NotFound($"Song '{songId}' not found.");
                }
                string command = DebugParams.GetString(parameters, "verb") ?? "play";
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
            var items = sec.Items.Take(maxItems).Select((card, index) => DesktopDebugCatalog.ProjectCard(
                index, card.Id.Length > 0 ? card.Id : card.Key, card.Kind, card.Title, card.Subtitle,
                card.Label.Length > 0 ? card.Label : card.CoverLabel.Length > 0 ? card.CoverLabel : card.PlayCountText,
                card.Cover, new[] { card.CanOpen ? "open" : null, card.CanPlay ? "play" : null, card.CanFavorite ? "favorite" : null }
                    .OfType<string>().ToArray(), new
                {
                    platform = card.Platform, actionId = card.ActionId, available = card.Available, errorCode = card.ErrorCode,
                    raw = includeRaw && card.Song is { } song ? (JsonElement?)Library.MusicNodeSongCodec.SongToElement(song.Record) : null
                })).ToArray();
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
        return DebugLookup.ResolveSection(sections.ToArray(), parameters, "Section", (section, id) =>
            string.Equals(section.Id, id, StringComparison.OrdinalIgnoreCase) || string.Equals(section.Title, id, StringComparison.OrdinalIgnoreCase));
    }
    private static MusicCatalogCard ResolveCard(IReadOnlyList<MusicCatalogCard> items, JsonElement? parameters)
    {
        if (items.Count == 0) throw DebugApiException.InvalidState("Target section has no items.");
        return DebugLookup.ResolveSectionItem(items, parameters, "Item", (card, id) =>
            string.Equals(card.Id, id, StringComparison.OrdinalIgnoreCase) || string.Equals(card.Key, id, StringComparison.OrdinalIgnoreCase) ||
            string.Equals(card.Title, id, StringComparison.OrdinalIgnoreCase));
    }

    private object DescribeDesktopLyrics() => new
    {
        open = capability.DesktopLyrics.IsOpen, locked = capability.DesktopLyrics.Window?.IsLyricsLocked == true,
        layout = capability.DesktopLyrics.DesktopLyricLayout, translation = capability.Lyrics.ShowLyricTranslation,
        bounds = capability.DesktopLyrics.Window?.DescribeDebugBounds()
    };
    private async Task<object> ControlDesktopLyricsAsync(bool? open, bool? locked, string? layout, bool? translation)
    {
        if (open is { } requested && requested != capability.DesktopLyrics.IsOpen) await capability.DesktopLyrics.ToggleAsync();
        if (locked is { } lockValue) capability.DesktopLyrics.Window?.SetLocked(lockValue);
        if (layout is not null) await capability.DesktopLyrics.SetDesktopLyricLayoutAsync(layout);
        if (translation is { } show && show != capability.Lyrics.ShowLyricTranslation) capability.Lyrics.ToggleLyricTranslation();
        return DescribeDesktopLyrics();
    }
    public object? GetDebugAuxiliaryWindowRoot(string window) => window.Trim().ToLowerInvariant() is "desktop-lyrics" or "desktop_lyrics" or "desktoplyrics"
        ? capability.DesktopLyrics.Window?.LyricsSurface : null;
    public Task<object?> BuildDebugOverlayContentAsync(string target, int maxItems, bool includeRaw, CancellationToken cancellationToken)
    {
        var lyrics = capability.Lyrics;
        var playback = capability.Playback;
        var queue = capability.Queue;
        if (target is "music.player" or "music.player.detail")
        {
            var lyricRows = lyrics.Lyrics.Take(maxItems).Select((row, idx) => new
            {
                index = idx,
                id = idx.ToString(System.Globalization.CultureInfo.InvariantCulture),
                title = row.Text,
                subtitle = row.Translation,
                timeSec = Math.Round(row.Time, 3),
                selected = idx == lyrics.LyricDisplayIndex,
                state = idx == lyrics.ActiveLyricIndex ? "active" : "idle",
                actions = new[] { "seek", "preview" }
            }).ToArray();
            return Task.FromResult<object?>(new DebugContent(Target: target,
                Kind: "player",
                Loading: lyrics.IsLoadingLyrics,
                Rows: lyricRows,
                Detail: new
                {
                    title = playback.CurrentTitle,
                    artist = playback.CurrentArtist,
                    album = playback.CurrentAlbum,
                    source = playback.CurrentSource,
                    lyricStatus = lyrics.LyricStatus,
                    lyricCount = lyrics.Lyrics.Count,
                    activeLyricIndex = lyrics.ActiveLyricIndex,
                    lyricDisplayIndex = lyrics.LyricDisplayIndex,
                    showTranslation = lyrics.ShowLyricTranslation, showMainLyric = lyrics.ShowMainLyric, showRomanization = lyrics.ShowRomanization,
                    lyricOffsetSeconds = lyrics.LyricOffsetSeconds,
                    hasLyricPreview = lyrics.HasLyricPreview,
                    lyricPreviewTime = lyrics.LyricPreviewTime
                },
                Player: BuildMusicPlayerSnapshot()));
        }
        if (target == "music.queue")
        {
            var rows = queue.QueueSurfaceRows.Take(maxItems).Select((row, idx) => new
            {
                index = idx,
                id = row.EntryId.Length > 0 ? row.EntryId : row.Song.Id,
                title = row.Title,
                subtitle = row.Artist,
                duration = row.Duration,
                selected = row.IsCurrent,
                state = row.IsCurrent ? (playback.IsPlaying ? "playing" : "current") : "queued",
                actions = new[] { "play", "delete" },
                raw = includeRaw ? (JsonElement?)Library.MusicNodeSongCodec.SongToElement(row.Song.Record) : null
            }).ToArray();
            return Task.FromResult<object?>(new DebugContent(Target: "music.queue",
                Kind: "list",
                Rows: rows,
                HasMore: false,
                Detail: new
                {
                    totalText = queue.QueueSurfaceCountText,
                    loaded = queue.QueueSurfaceRows.Count,
                    hasRecommendationPanel = queue.HasRecommendationPanel,
                    recommendationTitle = queue.RecommendationTitle,
                    recommendationCount = queue.RecommendationCandidates.Count
                },
                Player: BuildMusicPlayerSnapshot()));
        }
        return Task.FromResult<object?>(null);
    }

    public async Task<object?> TryHandleDebugOverlayActionAsync(string target, string action, JsonElement? parameters, CancellationToken cancellationToken)
    {
        var lyrics = capability.Lyrics;
        var queue = capability.Queue;
        if (target is "music.player" or "music.player.detail")
        {
            if (action.StartsWith("playback.", StringComparison.Ordinal))
                return await HandleOverlayPlaybackActionAsync(action["playback.".Length..], parameters, cancellationToken);

            if (action.StartsWith("lyric.", StringComparison.Ordinal))
                return await HandleOverlayLyricActionAsync(action["lyric.".Length..], parameters);

            switch (action)
            {
                case "refresh":
                    await lyrics.RefreshLyricsAsync();
                    return new { refreshed = true, target, lyricCount = lyrics.Lyrics.Count };

                case "list.item.invoke":
                {
                    int idx = DebugParams.GetInt(parameters, "index")
                        ?? throw DebugApiException.InvalidArgument("lyric list.item.invoke requires 'index'.");
                    if (idx < 0 || idx >= lyrics.Lyrics.Count)
                        throw DebugApiException.InvalidArgument($"Lyric index {idx} out of range (0..{Math.Max(0, lyrics.Lyrics.Count - 1)}).");
                    var verb = (DebugParams.GetString(parameters, "verb") ?? "seek").Trim().ToLowerInvariant();
                    var row = lyrics.Lyrics[idx];
                    if (verb == "preview")
                    {
                        lyrics.PreviewLyric(row);
                        return new { invoked = true, target, verb, index = idx, text = row.Text, previewTime = lyrics.LyricPreviewTime };
                    }
                    await lyrics.SeekLyricAsync(row);
                    return new { invoked = true, target, verb = "seek", index = idx, text = row.Text, player = BuildMusicPlayerSnapshot() };
                }

                case "button.invoke":
                    return await HandlePlayerDetailButtonInvokeAsync(parameters);

                default:
                    return null;
            }
        }

        if (target == "music.queue")
        {
            if (action.StartsWith("playback.", StringComparison.Ordinal))
                return await HandleOverlayPlaybackActionAsync(action["playback.".Length..], parameters, cancellationToken);

            if (action.StartsWith("queue.", StringComparison.Ordinal))
                return await HandleOverlayQueueActionAsync(action["queue.".Length..], parameters);

            switch (action)
            {
                case "list.item.invoke":
                {
                    var verb = (DebugParams.GetString(parameters, "verb") ?? "play").Trim().ToLowerInvariant();
                    var row = ResolveQueueRow(parameters);
                    if (verb is "delete" or "remove")
                    {
                        await queue.RemoveQueueSurfaceItemAsync(row);
                        return new { invoked = true, target, verb = "delete", id = row.EntryId, title = row.Title, queueCount = queue.QueueSurfaceRows.Count };
                    }
                    await queue.PlayQueueSurfaceItemAsync(row);
                    return new { invoked = true, target, verb = "play", id = row.EntryId, title = row.Title, player = BuildMusicPlayerSnapshot() };
                }

                case "list.load_more":
                    return new { loadedMore = false, target, reason = "NO_MORE_ITEMS" };

                case "button.invoke":
                    return await HandleQueueButtonInvokeAsync(parameters);

                default:
                    return null;
            }
        }

        return null;
    }

    public async Task<byte[]?> CaptureDebugAuxiliaryWindowPngAsync(string window, CancellationToken cancellationToken)
    {
        var normalized = window.Trim().ToLowerInvariant();
        if (normalized is "desktop-lyrics" or "desktop_lyrics" or "desktoplyrics")
            return await DesktopWindowCapture.CaptureWindowHandlePngAsync(capability.DesktopLyrics.Window?.Handle ?? throw DebugApiException.InvalidState("Desktop lyrics is closed."), cancellationToken);
        return null;
    }

    private async Task<object?> HandleOverlayPlaybackActionAsync(string command, JsonElement? parameters, CancellationToken cancellationToken)
    {
        switch (command)
        {
            case "favorite":
                await capability.Playback.ToggleCurrentFavoriteAsync();
                return BuildMusicPlayerSnapshot();
            case "rate":
            {
                double rate = DebugParams.GetDouble(parameters, "rate") ?? DebugParams.GetDouble(parameters, "value")
                    ?? throw DebugApiException.InvalidArgument("playback.rate requires numeric 'rate'.");
                await capability.Playback.ChangePlaybackRateAsync(Math.Round(rate, 1));
                return BuildMusicPlayerSnapshot();
            }
            case "volume":
            {
                double vol = DebugParams.GetDouble(parameters, "volume") ?? DebugParams.GetDouble(parameters, "value")
                    ?? throw DebugApiException.InvalidArgument("playback.volume requires numeric 'volume'.");
                if (vol < 0 || vol > 1) throw DebugApiException.InvalidArgument("playback.volume must be between 0 and 1.");
                capability.Playback.Volume = (int)Math.Round(vol * 100);
                await capability.Playback.SaveVolumeAsync();
                return BuildMusicPlayerSnapshot();
            }
            default:
                return await TryDebugPlaybackCommandAsync(command, parameters, cancellationToken);
        }
    }

    private async Task<object> HandleOverlayLyricActionAsync(string command, JsonElement? parameters)
    {
        var lyrics = capability.Lyrics;
        switch (command)
        {
            case "search":
            {
                var keyword = DebugParams.GetString(parameters, "keyword")?.Trim() ?? "";
                var items = await lyrics.GetCandidatesAsync(keyword, () => lyrics.IsLyrics);
                if (DebugParams.GetInt(parameters, "index") is { } index)
                {
                    if (index < 0 || index >= items.Count) throw DebugApiException.InvalidArgument("Invalid lyric index.");
                    await lyrics.SelectLyricCandidateAsync(items[index]);
                }
                return new { command, items = items.Select((item, index) => new { index, item.Label, item.Platform, item.IsOfficial, item.Tags }) };
            }
            case "delay":
                lyrics.AdjustLyricOffset(.5);
                return new { command, lyricOffsetSeconds = lyrics.LyricOffsetSeconds };
            case "advance":
                lyrics.AdjustLyricOffset(-.5);
                return new { command, lyricOffsetSeconds = lyrics.LyricOffsetSeconds };
            case "offset":
            {
                double delta = DebugParams.GetDouble(parameters, "delta") ?? DebugParams.GetDouble(parameters, "seconds")
                    ?? throw DebugApiException.InvalidArgument("lyric.offset requires numeric 'delta'.");
                lyrics.AdjustLyricOffset(delta);
                return new { command, lyricOffsetSeconds = lyrics.LyricOffsetSeconds };
            }
            case "main":
                if (DebugParams.GetBool(parameters, "enabled") != lyrics.ShowMainLyric) lyrics.ToggleMainLyric();
                return new { command, showMainLyric = lyrics.ShowMainLyric };
            case "romanization":
                if (DebugParams.GetBool(parameters, "enabled") != lyrics.ShowRomanization) lyrics.ToggleRomanization();
                return new { command, showRomanization = lyrics.ShowRomanization };
            case "translation":
            {
                bool? want = DebugParams.GetBool(parameters, "show") ?? DebugParams.GetBool(parameters, "enabled") ?? DebugParams.GetBool(parameters, "value");
                if (want is null || lyrics.ShowLyricTranslation != want.Value)
                    lyrics.ToggleLyricTranslation();
                return new { command, showTranslation = lyrics.ShowLyricTranslation };
            }
            case "seek":
            {
                int idx = DebugParams.GetInt(parameters, "index")
                    ?? throw DebugApiException.InvalidArgument("lyric.seek requires 'index'.");
                if (idx < 0 || idx >= lyrics.Lyrics.Count)
                    throw DebugApiException.InvalidArgument($"Lyric index {idx} out of range (0..{Math.Max(0, lyrics.Lyrics.Count - 1)}).");
                await lyrics.SeekLyricAsync(lyrics.Lyrics[idx]);
                return new { command, index = idx, player = BuildMusicPlayerSnapshot() };
            }
            case "preview":
            {
                int idx = DebugParams.GetInt(parameters, "index")
                    ?? throw DebugApiException.InvalidArgument("lyric.preview requires 'index'.");
                if (idx < 0 || idx >= lyrics.Lyrics.Count)
                    throw DebugApiException.InvalidArgument($"Lyric index {idx} out of range (0..{Math.Max(0, lyrics.Lyrics.Count - 1)}).");
                lyrics.PreviewLyric(lyrics.Lyrics[idx]);
                return new { command, index = idx, hasLyricPreview = lyrics.HasLyricPreview, previewTime = lyrics.LyricPreviewTime };
            }
            case "confirm_preview":
                await lyrics.ConfirmLyricPreviewAsync();
                return new { command, hasLyricPreview = lyrics.HasLyricPreview, player = BuildMusicPlayerSnapshot() };
            case "cancel_preview":
                lyrics.CancelLyricPreview();
                return new { command, hasLyricPreview = lyrics.HasLyricPreview };
            case "refresh":
                await lyrics.RefreshLyricsAsync();
                return new { command, lyricCount = lyrics.Lyrics.Count, lyricStatus = lyrics.LyricStatus };
            default:
                throw DebugApiException.InvalidArgument($"Unsupported lyric action '{command}'.");
        }
    }

    private async Task<object> HandleOverlayQueueActionAsync(string command, JsonElement? parameters)
    {
        var queue = capability.Queue;
        switch (command)
        {
            case "play":
            {
                var row = ResolveQueueRow(parameters);
                await queue.PlayQueueSurfaceItemAsync(row);
                return new { command, id = row.EntryId, title = row.Title, player = BuildMusicPlayerSnapshot() };
            }
            case "remove":
            case "delete":
            {
                var row = ResolveQueueRow(parameters);
                await queue.RemoveQueueSurfaceItemAsync(row);
                return new { command, id = row.EntryId, title = row.Title, queueCount = queue.QueueSurfaceRows.Count };
            }
            case "clear":
                await queue.ClearQueueSurfaceAsync();
                return new { command, queueCount = queue.QueueSurfaceRows.Count };
            case "favorite_all":
                await queue.FavoriteQueueSurfaceAsync();
                return new { command, queueCount = queue.QueueSurfaceRows.Count };
            case "load_more":
                return new { command, loadedMore = false, queueCount = queue.QueueSurfaceRows.Count };
            case "recommendation.choose":
            {
                var candidates = queue.RecommendationCandidates;
                if (candidates.Count == 0) throw DebugApiException.InvalidState("No recommendation candidates available.");
                if (DebugParams.GetInt(parameters, "index") is null && DebugParams.GetString(parameters, "id") is null)
                    throw DebugApiException.NotFound("Recommendation candidate not found.");
                var picked = DebugLookup.ResolveItem(candidates, parameters, "Recommendation candidate",
                    (candidate, key) => candidate.Id == key || candidate.Song.Id == key, defaultIndex: null);
                await queue.ChooseRecommendationAsync(picked);
                return new { command, id = picked.Id, title = picked.Title, player = BuildMusicPlayerSnapshot() };
            }
            default:
                throw DebugApiException.InvalidArgument($"Unsupported queue action '{command}'.");
        }
    }

    private static string PlayerButtonAlias(string key) => key switch
    {
        "pause" or "toggle" or "playbutton" or "播放或暂停" => "play",
        "nextbutton" or "下一首" => "next",
        "previous" or "previousbutton" or "上一首" => "prev",
        "favoritebutton" or "收藏" or "收藏当前歌曲" or "取消收藏当前歌曲" => "favorite",
        "queuebutton" or "播放队列" => "queue",
        "desktoplyricsbutton" or "桌面歌词" or "打开桌面歌词" or "关闭桌面歌词" => "desktop_lyrics",
        "lyrictranslationbutton" or "译文" or "显示译文歌词" or "隐藏译文歌词" => "translation",
        "delaylyricbutton" or "歌词延后 0.5 秒" => "delay_lyric",
        "advancelyricbutton" or "歌词提前 0.5 秒" => "advance_lyric",
        "confirmlyric" or "播放此处" => "confirm_lyric",
        "关闭" => "close",
        "收藏全部" => "favorite_all",
        "清空" => "clear",
        _ => key
    };

    private static string GetButtonKey(JsonElement? parameters) =>
        (DebugParams.GetString(parameters, "button") ?? DebugParams.GetString(parameters, "name") ??
         DebugParams.GetString(parameters, "id") ?? DebugParams.GetString(parameters, "label") ??
         DebugParams.GetString(parameters, "automationName") ?? "").Trim().ToLowerInvariant();

    private async Task<object> HandlePlayerDetailButtonInvokeAsync(JsonElement? parameters)
    {
        var key = GetButtonKey(parameters);
        var command = PlayerButtonAlias(key);
        switch (command)
        {
            case "play":
                await capability.Playback.TogglePlaybackAsync();
                break;
            case "next":
            case "prev":
                await capability.Playback.StepAsync(command == "next", "manual");
                break;
            case "favorite":
                await capability.Playback.ToggleCurrentFavoriteAsync();
                return new { invoked = true, button = key, isCurrentFavorite = capability.Playback.IsCurrentFavorite };
            case "queue":
                await capability.OpenPlayQueueAsync();
                return new { invoked = true, button = key };
            case "source_picker":
            {
                bool open = DebugParams.GetBool(parameters, "open") ?? true;
                bool isOpen = await capability.Presentation.Player.SetDebugSourcePickerOpenAsync(open);
                return new
                {
                    open = isOpen,
                    hasSourceChoices = capability.Playback.HasSourceChoices,
                    count = capability.Playback.SourceChoices.Count,
                    choices = capability.Playback.SourceChoices.Select((c, idx) => new
                    {
                        index = idx, key = c.Key, provider = c.Provider, platform = c.Platform,
                        quality = c.QualitySymbol, current = c.Current, selectable = c.Selectable
                    }).ToArray()
                };
            }
            case "desktop_lyrics":
                await capability.ExecuteMediaShortcutAsync(MediaShortcutAction.ToggleDesktopLyrics);
                return new { invoked = true, button = key, desktopLyrics = DescribeDesktopLyrics() };
            case "translation":
                await capability.ExecuteMediaShortcutAsync(MediaShortcutAction.ToggleTranslation);
                return new { invoked = true, button = key, showTranslation = capability.Lyrics.ShowLyricTranslation };
            case "delay_lyric":
            case "advance_lyric":
                capability.Lyrics.AdjustLyricOffset(command == "delay_lyric" ? .5 : -.5);
                return new { invoked = true, button = key, lyricOffsetSeconds = capability.Lyrics.LyricOffsetSeconds };
            case "confirm_lyric":
                await capability.Lyrics.ConfirmLyricPreviewAsync();
                break;
            case "close":
                await capability.OpenPlayerDetailAsync();
                return new { invoked = true, button = key };
            default:
                throw DebugApiException.NotFound($"Unsupported player detail button '{key}'.");
        }
        return new { invoked = true, button = key, player = BuildMusicPlayerSnapshot() };
    }

    private async Task<object> HandleQueueButtonInvokeAsync(JsonElement? parameters)
    {
        var key = GetButtonKey(parameters);
        switch (key switch { "收藏全部" => "favorite_all", "清空" => "clear", "播放队列" => "close", _ => key })
        {
            case "favorite_all":
                await capability.Queue.FavoriteQueueSurfaceAsync();
                break;
            case "clear":
                await capability.Queue.ClearQueueSurfaceAsync();
                break;
            case "close":
                await capability.OpenPlayQueueAsync();
                break;
            default:
                throw DebugApiException.NotFound($"Unsupported queue button '{key}'.");
        }
        return new { invoked = true, button = key };
    }

    private MusicQueueSurfaceRow ResolveQueueRow(JsonElement? parameters)
    {
        var rows = capability.Queue.QueueSurfaceRows;
        if (rows.Count == 0) throw DebugApiException.InvalidState("Play queue is empty.");
        if (DebugParams.GetInt(parameters, "index") is null && DebugParams.GetString(parameters, "id") is null)
            throw DebugApiException.NotFound("Queue item not found.");
        return DebugLookup.ResolveItem(rows, parameters, "Queue item", (row, id) => row.EntryId == id || row.Song.Id == id, defaultIndex: null);
    }

    public Task<object?> GetDebugPlaybackStateAsync(CancellationToken cancellationToken) =>
        Task.FromResult<object?>(BuildMusicPlayerSnapshot());

    private object BuildMusicPlayerSnapshot()
    {
        var playback = capability.Playback;
        var lyrics = capability.Lyrics;
        var queue = capability.Queue;
        var current = playback.CurrentSong;
        int lyricIdx = lyrics.ActiveLyricIndex;
        string? activeLyric = lyricIdx >= 0 && lyricIdx < lyrics.Lyrics.Count ? lyrics.Lyrics[lyricIdx].Text : null;
        int queueIdx = -1;
        for (int i = 0; i < queue.QueueSurfaceRows.Count; i++)
        {
            if (queue.QueueSurfaceRows[i].IsCurrent) { queueIdx = i; break; }
        }
        var device = capability.PlaybackDevice;
        string state = !playback.HasCurrent ? "stopped"
            : playback.IsOpening ? "opening"
            : playback.IsBuffering ? "buffering"
            : playback.IsPlaying ? "playing"
            : capability.LastPlaybackError is not null && !device.HasMedia ? "error"
            : "paused";
        return new
        {
            state,
            track = current is null ? null : new
            {
                id = current.Id,
                entryId = current.EntryId,
                title = current.Title,
                artist = current.Artist,
                album = current.Album,
                cover = current.Cover,
                isOnline = current.IsOnline
            },
            source = playback.CurrentSource,
            quality = capability.Settings.PlaybackQualityRequest,
            rate = Math.Round(playback.PlaybackRate, 2),
            positionSec = Math.Round(playback.Clock.PositionSeconds, 3),
            durationSec = Math.Round(playback.Clock.DurationSeconds, 3),
            cacheFraction = Math.Round(playback.Clock.PlaybackCacheFraction, 4),
            bufferedSec = playback.OwnsCurrent ? Math.Round(device.BufferedSeconds, 3) : (double?)null,
            underrunCount = playback.OwnsCurrent ? device.UnderrunCount : 0,
            deviceId = playback.OwnsCurrent ? device.ActiveDeviceId : null,
            volume = playback.Volume,
            mode = playback.Mode,
            modeText = playback.ModeText,
            canPlay = playback.CanPlay,
            canStep = playback.CanStep,
            desiredPlaying = playback.DesiredPlaying,
            isPlaybackBusy = playback.IsPlaybackBusy,
            isMatchingSource = playback.IsMatchingSource,
            hasSourceChoices = playback.HasSourceChoices,
            sourceChoiceCount = playback.SourceChoices.Count,
            qualityButtonLabel = playback.QualityButtonLabel,
            canOpenQualityMenu = playback.CanOpenQualityMenu,
            canTogglePlayback = playback.CanTogglePlayback,
            canSeek = playback.CanSeek,
            canFavoriteCurrent = playback.CanFavoriteCurrent,
            isCurrentFavorite = playback.IsCurrentFavorite,
            canAddCurrentToPlaylist = playback.CanAddCurrentToPlaylist,
            canChangePlaybackMode = queue.CanChangePlaybackMode,
            queueIndex = queueIdx,
            queueCount = queue.QueueSurfaceRows.Count,
            queueTotalText = queue.QueueSurfaceCountText,
            lyricLine = activeLyric,
            lyricCount = lyrics.Lyrics.Count,
            desktopLyrics = DescribeDesktopLyrics(),
            lastErrorCode = capability.LastPlaybackError,
            lastError = capability.LastPlaybackError
        };
    }

    public async Task<object?> TryDebugPlaybackCommandAsync(string command, JsonElement? parameters, CancellationToken cancellationToken)
    {
        DebugLog.Info(DebugCategories.MusicPlayback, "debug.command", "playback." + command, new { @params = parameters });
        switch (command)
        {
            case "play":
                if (capability.Playback.HasCurrent)
                    await capability.Playback.ResumePlaybackAsync();
                else if (capability.Playback.CanPlay && !capability.Playback.DesiredPlaying)
                    await capability.Playback.TogglePlaybackAsync();
                return BuildMusicPlayerSnapshot();
            case "pause":
                await capability.Playback.PausePlaybackAsync();
                return BuildMusicPlayerSnapshot();
            case "toggle":
                await capability.Playback.TogglePlaybackAsync();
                return BuildMusicPlayerSnapshot();
            case "mute":
                capability.Playback.Volume = capability.Playback.Volume == 0 ? 100 : 0;
                await capability.Playback.SaveVolumeAsync();
                return BuildMusicPlayerSnapshot();
            case "rate":
                var rate = DebugParams.GetDouble(parameters, "rate") ?? DebugParams.GetDouble(parameters, "value") ?? throw DebugApiException.InvalidArgument("rate requires numeric value.");
                await capability.Playback.ChangePlaybackRateAsync(Math.Round(rate, 1));
                return BuildMusicPlayerSnapshot();
            case "volume":
                var volume = DebugParams.GetDouble(parameters, "volume") ?? DebugParams.GetDouble(parameters, "value") ?? throw DebugApiException.InvalidArgument("volume requires numeric value.");
                if (volume < 0 || volume > 1) throw DebugApiException.InvalidArgument("volume must be between 0 and 1.");
                capability.Playback.Volume = (int)Math.Round(volume * 100); await capability.Playback.SaveVolumeAsync();
                return BuildMusicPlayerSnapshot();
            case "stop":
                await capability.Playback.StopAsync();
                return BuildMusicPlayerSnapshot();
            case "next":
                await capability.Playback.StepAsync(true, "manual");
                return BuildMusicPlayerSnapshot();
            case "previous":
            case "prev":
                await capability.Playback.StepAsync(false, "manual");
                return BuildMusicPlayerSnapshot();
            case "seek":
            {
                double sec = DebugParams.GetDouble(parameters, "seconds")
                    ?? throw DebugApiException.InvalidArgument("seek requires numeric 'seconds'.");
                await capability.Playback.SeekAsync(sec);
                return BuildMusicPlayerSnapshot();
            }
            case "mode":
            {
                int m = DebugParams.GetInt(parameters, "mode") ?? throw DebugApiException.InvalidArgument("mode requires integer 'mode'.");
                await capability.Playback.ChangeModeAsync(m);
                return BuildMusicPlayerSnapshot();
            }
            case "play_queue_index":
            {
                int idx = DebugParams.GetInt(parameters, "index") ?? throw DebugApiException.InvalidArgument("play_queue_index requires 'index'.");
                if (idx < 0 || idx >= capability.Queue.QueueSurfaceRows.Count)
                    throw DebugApiException.InvalidArgument($"Queue index {idx} out of range (0..{capability.Queue.QueueSurfaceRows.Count - 1}).");
                await capability.Queue.PlayQueueSurfaceItemAsync(capability.Queue.QueueSurfaceRows[idx]);
                return BuildMusicPlayerSnapshot();
            }
            case "select_source":
            {
                if (!capability.Playback.HasSourceChoices)
                    capability.Playback.OpenSourceChoices();
                var choices = capability.Playback.SourceChoices;
                if (choices.Count == 0)
                    throw DebugApiException.InvalidState("No music sources available for current track.");
                MusicSourceChoice? choice;
                if (DebugParams.GetInt(parameters, "index") is not null ||
                    (DebugParams.GetString(parameters, "key") ?? DebugParams.GetString(parameters, "id")) is { Length: > 0 })
                    choice = DebugLookup.ResolveItem(choices, parameters, "Music source choice", (source, key) =>
                        string.Equals(source.Key, key, StringComparison.OrdinalIgnoreCase) || string.Equals(source.Provider, key, StringComparison.OrdinalIgnoreCase),
                        idKeys: ["key", "id"], defaultIndex: null);
                else
                {
                    var provider = DebugParams.GetString(parameters, "provider");
                    var platform = DebugParams.GetString(parameters, "platform");
                    choice = choices.FirstOrDefault(source => source.Selectable &&
                        (string.IsNullOrWhiteSpace(provider) || string.Equals(source.Provider, provider, StringComparison.OrdinalIgnoreCase)) &&
                        (string.IsNullOrWhiteSpace(platform) || string.Equals(source.Platform, platform, StringComparison.OrdinalIgnoreCase)));
                }
                if (choice is null) throw DebugApiException.NotFound("Matching music source choice not found.");
                if (!choice.Selectable) throw DebugApiException.InvalidState($"Music source '{choice.Key}' is not selectable.");
                await capability.Playback.SelectSourceChoiceAsync(choice);
                return BuildMusicPlayerSnapshot();
            }
            case "source_picker":
            {
                bool open = DebugParams.GetBool(parameters, "open") ?? true;
                bool isOpen = await capability.Presentation.Player.SetDebugSourcePickerOpenAsync(open);
                return new
                {
                    open = isOpen,
                    hasSourceChoices = capability.Playback.HasSourceChoices,
                    count = capability.Playback.SourceChoices.Count,
                    choices = capability.Playback.SourceChoices.Select((c, idx) => new
                    {
                        index = idx, key = c.Key, provider = c.Provider, platform = c.Platform,
                        quality = c.QualitySymbol, current = c.Current, selectable = c.Selectable
                    }).ToArray()
                };
            }
            case "desktop_lyrics":
            {
                var open = DebugParams.GetBool(parameters, "open");
                var locked = DebugParams.GetBool(parameters, "locked");
                var layout = DebugParams.GetString(parameters, "layout");
                var translation = DebugParams.GetBool(parameters, "translation");
                return await ControlDesktopLyricsAsync(open, locked, layout, translation);
            }
            default:
                return null;
        }
    }

    private object BuildSettingsContent()
    {
        var settingsController = capability.Settings;
        var accounts = capability.Accounts;
        var settings = new
        {
            domain = "music",
            section = capability.Presentation.Settings.CurrentSectionKey,
            tabs = capability.Presentation.Settings.DescribeDebugTabs(),
            lyricPriorityOrder = settingsController.LyricOrder.Select(row => row.Platform).ToArray(),
            metadataPlatforms = settingsController.MetadataPlatforms.Select(row => row.Platform).ToArray(),
            showMainLyric = capability.Lyrics.ShowMainLyric,
            showTranslation = capability.Lyrics.ShowLyricTranslation,
            showRomanization = capability.Lyrics.ShowRomanization,
            playbackQualityRequest = settingsController.PlaybackQualityRequest,
            playbackQualityOptions = settingsController.PlaybackQualityOptions,
            accounts = accounts.Accounts.Select(a =>
            {
                var row = accounts.PlatformSettings.FirstOrDefault(r => r.Platform == a.Platform);
                return new
                {
                    platform = a.Platform,
                    name = a.Name,
                    state = a.State,
                    stateText = a.StateText,
                    displayName = row?.DisplayName ?? a.DisplayName,
                    userId = a.UserId,
                    hasSession = a.HasSession,
                    avatar = row?.Avatar ?? a.Avatar,
                    membership = row?.Membership ?? "",
                    canDownloadPlaylists = row?.CanDownloadPlaylists,
                    canToggleFavoritesSync = row?.CanToggleFavoritesSync,
                    canTogglePlaylistsSync = row?.CanTogglePlaylistsSync,
                    canRefresh = row?.CanRefresh ?? false,
                    isRefreshing = row?.IsRefreshing ?? false,
                    detailsStatus = row?.DetailsStatus ?? "",
                    feedbackEnabled = row?.FeedbackEnabled ?? false,
                    favoritesSyncEnabled = row?.FavoritesSyncEnabled ?? false,
                    playlistsSyncEnabled = row?.PlaylistsSyncEnabled ?? false
                };
            }).ToArray(),
            sync = new
            {
                isActive = accounts.LibrarySync.IsActive,
                canEdit = accounts.LibrarySync.CanEdit,
                hasConfirmation = accounts.LibrarySync.HasConfirmation,
                confirmation = accounts.LibrarySync.Confirmation,
                confirmationPreview = accounts.ConfirmationPreview?.Describe(),
                needsAccountRebind = accounts.LibrarySync.NeedsAccountRebind,
                rebindPlatform = accounts.LibrarySync.RebindPlatform,
                status = accounts.LibrarySync.Status
            },
            exclusions = new
            {
                groups = settingsController.ExcludedSongGroups.Select(group => new
                {
                    songId = group.SongId, title = group.Title, artist = group.Artist, cover = group.Cover,
                    disabledCount = group.DisabledCount,
                    items = group.Items.Select(row => new { provider = row.Provider, platform = row.Platform,
                        sourceDisplay = row.SourceDisplayText, scope = row.ScopeBadgeText,
                        recording = row.IsRecordingExclusion }).ToArray()
                }).ToArray()
            },
            sources = settingsController.Sources.Items.Select((s, idx) => new
            {
                index = idx,
                key = s.Key,
                installationId = s.InstallationId,
                name = s.Name,
                version = s.Version,
                enabled = s.Enabled,
                state = s.State,
                summary = s.Summary
            }).ToArray()
        };
        return new DebugContent(Target: "settings.music",
                Kind: "settings",
                Tabs: capability.Presentation.Settings.DescribeDebugTabs(),
                Settings: settings);
    }

    private object HandleSettingsSectionSelect(string? id, int? index)
    {
        string targetKey = id ?? (index is { } idx && idx >= 0 && idx < 5
            ? new[] { "accounts", "search", "quality", "metadata", "sources" }[idx]
            : throw DebugApiException.InvalidArgument("Provide 'id' or valid 'index' for settings-section."));
        if (!capability.Presentation.Settings.SelectDebugSection(targetKey))
            throw DebugApiException.NotFound($"Music settings section not found: '{targetKey}'.");
        return new { group = "settings-section", selected = targetKey };
    }

    private async Task<object> HandleSettingSetAsync(JsonElement? parameters)
    {
        var key = (DebugParams.GetString(parameters, "key") ?? "").Trim().ToLowerInvariant();
        if (parameters is not { ValueKind: JsonValueKind.Object } obj || !obj.TryGetProperty("value", out var val))
            throw DebugApiException.InvalidArgument("Missing 'value'.");
        if (key is "lyricpriorityorder" or "metadataplatforms" && val.ValueKind == JsonValueKind.Array)
        {
            var values = val.EnumerateArray().Select(item => item.GetString()!).ToArray();
            var old = await capability.Preferences.GetMetadataPolicyAsync();
            var saved = await capability.Preferences.SaveMetadataPolicyAsync(old.Revision,
                key == "lyricpriorityorder" ? values : old.LyricPriorityOrder,
                key == "metadataplatforms" ? values : old.Platforms, old.Enabled);
            await capability.Settings.ReadPreferencesAsync();
            return new { saved = true, key, saved.LyricPriorityOrder, saved.Platforms };
        }
        if (key is "showmainlyric" or "showtranslation" or "showromanization" && val.ValueKind is JsonValueKind.True or JsonValueKind.False)
        {
            var current = await capability.Preferences.GetTracksAsync();
            var value = val.GetBoolean();
            await capability.Preferences.SaveTracksAsync(key switch
            {
                "showmainlyric" => current with { Main = value },
                "showtranslation" => current with { Translation = value },
                _ => current with { Romanization = value }
            });
            return new { saved = true, key, value };
        }
        if (key is "playbackquality" or "quality" && val.ValueKind == JsonValueKind.String)
        {
            var requested = val.GetString()!;
            if (!capability.Settings.PlaybackQualityOptions.Contains(requested))
                throw DebugApiException.InvalidArgument($"Unsupported playbackQuality '{requested}'.");
            await capability.Settings.ReadPreferencesAsync();
            await capability.Settings.SetPlaybackQualityRequestAsync(requested);
            return new { saved = capability.Settings.PlaybackQualityRequest == requested, key, value = capability.Settings.PlaybackQualityRequest };
        }
        if (key == "volume" && val.ValueKind == JsonValueKind.Number && val.TryGetInt32(out var vol))
        {
            capability.Playback.Volume = vol;
            await capability.Playback.SaveVolumeAsync();
            return new { saved = true, key, value = capability.Playback.Volume };
        }
        throw DebugApiException.InvalidArgument($"Unsupported music setting key '{key}'.");
    }

    private async Task<object> HandleSettingActionAsync(JsonElement? parameters, CancellationToken cancellationToken)
    {
        var cmd = (DebugParams.GetString(parameters, "command") ?? "").Trim().ToLowerInvariant();
        if (cmd.StartsWith("exclusions.", StringComparison.Ordinal))
        {
            var settings = capability.Settings;
            if (cmd == "exclusions.search")
            {
                var matches = await settings.SearchSongsForExclusionAsync(DebugParams.GetString(parameters, "query") ?? "",
                    DebugParams.GetString(parameters, "tab") ?? "online", cancellationToken);
                return new { results = matches.Select(song => new { song.SongId, song.Title, song.Artist, song.Cover }).ToArray() };
            }
            string songId = DebugParams.GetString(parameters, "songId") ?? "";
            if (cmd == "exclusions.restore") { await settings.RestoreSongExclusionsAsync(songId); return new { songId, restored = true }; }
            var choices = (await settings.BuildExclusionSourceChoicesAsync(songId)).ToArray();
            if (cmd == "exclusions.choices") return choices.Select(choice => new { choice.Provider, choice.Platform, choice.DisplayName, choice.AlreadyExcluded }).ToArray();
            if (cmd == "exclusions.add")
            {
                if (parameters is { ValueKind: JsonValueKind.Object } obj && obj.TryGetProperty("choices", out var selected) && selected.ValueKind == JsonValueKind.Array)
                    foreach (var choice in choices)
                        choice.IsSelected = selected.EnumerateArray().Any(value => value.ValueKind == JsonValueKind.Object &&
                            value.TryGetProperty("provider", out var provider) && provider.GetString() == choice.Provider &&
                            value.TryGetProperty("platform", out var platform) && platform.GetString() == choice.Platform);
                var record = await capability.Application.Songs.ReadSongAsync(songId, cancellationToken);
                if (record is null) throw DebugApiException.NotFound("Music song not found.");
                var song = new MusicExclusionSearchSongItem(record.SongId, record.Title, record.Artist, record.Album, record.CoverUrl, record);
                await settings.AddSongExclusionsAsync(song, choices);
                return new { songId, added = choices.Count(choice => choice.IsSelected && !choice.AlreadyExcluded) };
            }
            if (cmd == "exclusions.restore_one")
            {
                var row = settings.SourceExclusions.FirstOrDefault(item => item.SongId == songId &&
                    item.Provider == DebugParams.GetString(parameters, "provider") && item.Platform == DebugParams.GetString(parameters, "platform"));
                if (row is null) throw DebugApiException.NotFound("Music exclusion not found.");
                await settings.RestoreExclusionAsync(row);
                return new { songId, restored = true };
            }
            throw DebugApiException.InvalidArgument($"Unknown exclusion command '{cmd}'.");
        }
        if (cmd == "clear_cache")
        {
            await capability.ClearAllMusicCachesAsync(cancellationToken);
            var stats = await capability.GetCacheStatsAsync(cancellationToken);
            return new { executed = true, command = cmd, stats };
        }
        if (cmd is "account.login" or "account.login.close")
        {
            var platform = DebugParams.GetString(parameters, "platform") ?? DebugParams.GetString(parameters, "provider");
            var close = cmd.EndsWith(".close", StringComparison.Ordinal) || DebugParams.GetBool(parameters, "close") == true;
            if (close) { await capability.Accounts.CancelAccountAsync(); MeowFilm.Desktop.DesktopModalHost.CloseFor(capability.Presentation.Settings); }
            else
            {
                var row = capability.Accounts.PlatformSettings.First(item => item.Platform == platform);
                await capability.Accounts.OpenPlatformLoginAsync(row);
                _ = capability.RunAsync(async () =>
                {
                    try { await MeowFilm.Desktop.DesktopModalHost.ShowSurfaceAsync(capability.Presentation.Settings, new MusicAccountLoginDialogView(capability.Accounts)); }
                    finally { await capability.Accounts.CancelAccountAsync(); }
                });
            }
            return new { platform, closed = close };
        }
        if (cmd is "account.logout" or "account.logout.close")
        {
            var platform = DebugParams.GetString(parameters, "platform") ?? DebugParams.GetString(parameters, "provider");
            var close = cmd.EndsWith(".close", StringComparison.Ordinal) || DebugParams.GetBool(parameters, "close") == true;
            var confirm = DebugParams.GetBool(parameters, "confirm") == true;
            if (!close) await capability.Accounts.LogoutAccountAsync(capability.Accounts.Accounts.First(item => item.Platform == platform), confirm);
            return new { platform, closed = close };
        }
        if (cmd == "account.refresh")
        {
            var platform = (DebugParams.GetString(parameters, "platform") ?? DebugParams.GetString(parameters, "provider") ?? "").Trim().ToLowerInvariant();
            var row = capability.Accounts.PlatformSettings.FirstOrDefault(item => item.Platform == platform)
                ?? throw DebugApiException.InvalidArgument($"Unknown music platform '{platform}'.");
            if (!capability.Accounts.LibrarySync.IsActive) await capability.Accounts.ActivatePlatformSettingsAsync(cancellationToken);
            await row.RefreshDetailsAsync();
            string? avatarError = null;
            object[] avatarImages = [];
            if (!string.IsNullOrWhiteSpace(row.Avatar))
            {
                try
                {
                    using var _ = await capability.ArtworkLoader.AcquireAsync(row.Avatar, cancellationToken);
                    using var __ = await capability.ArtworkLoader.AcquireAsync(row.Avatar, cancellationToken, MeowFilm.Desktop.Artwork.ArtworkPixelTier.Compact);
                    if (capability.Presentation.Settings.IsLoaded)
                    {
                        (capability.Presentation.Settings.XamlRoot?.Content as Microsoft.UI.Xaml.UIElement)?.UpdateLayout();
                        capability.Presentation.Settings.UpdateLayout();
                        var mounted = FindLoadedArtworkImages(capability.Presentation.Settings, row.Avatar);
                        foreach (var avatarImage in mounted)
                        {
                            using var ___ = await avatarImage.PrepareForPresentationAsync(cancellationToken);
                        }
                        avatarImages = mounted.Select(img => (object)img.DescribeDebugImage()).ToArray();
                    }
                }
                catch (Exception ex) { avatarError = ex.Message; }
            }
            return new { command = cmd, platform, displayName = row.DisplayName, membership = row.Membership, avatar = row.Avatar, avatarLoaded = string.IsNullOrEmpty(avatarError) && !string.IsNullOrWhiteSpace(row.Avatar), avatarError, avatarImages, canRefresh = row.CanRefresh, isRefreshing = row.IsRefreshing, status = row.DetailsStatus };
        }
        if (cmd == "account.download_playlists")
        {
            var platform = (DebugParams.GetString(parameters, "platform") ?? DebugParams.GetString(parameters, "provider") ?? "").Trim().ToLowerInvariant();
            var row = capability.Accounts.PlatformSettings.FirstOrDefault(item => item.Platform == platform)
                ?? throw DebugApiException.InvalidArgument($"Unknown music platform '{platform}'.");
            var res = await capability.Accounts.DownloadPlatformPlaylistsAsync(row.Platform, cancellationToken);
            if (!res.Ok) throw new MusicOperationException(res.Code);
            return new { command = cmd, platform, ok = res.Ok, code = res.Code, phase = res.Phase, status = capability.Accounts.LibrarySync.Status };
        }
        if (cmd == "account.feedback.set")
        {
            var platform = (DebugParams.GetString(parameters, "platform") ?? DebugParams.GetString(parameters, "provider") ?? "").Trim().ToLowerInvariant();
            var row = capability.Accounts.PlatformSettings.FirstOrDefault(item => item.Platform == platform)
                ?? throw DebugApiException.InvalidArgument($"Unknown music platform '{platform}'.");
            bool enabled = DebugParams.GetBool(parameters, "enabled") ?? DebugParams.GetBool(parameters, "value")
                ?? throw DebugApiException.InvalidArgument("account.feedback.set requires boolean 'enabled'.");
            if (!capability.Accounts.LibrarySync.IsActive) await capability.Accounts.ActivatePlatformSettingsAsync(cancellationToken);
            await capability.Accounts.SetPlatformFeedbackAsync(row, enabled);
            return new { command = cmd, platform, feedbackEnabled = row.FeedbackEnabled };
        }
        if (cmd == "account.sync.set")
        {
            var platform = (DebugParams.GetString(parameters, "platform") ?? DebugParams.GetString(parameters, "provider") ?? "").Trim().ToLowerInvariant();
            var row = capability.Accounts.PlatformSettings.FirstOrDefault(item => item.Platform == platform)
                ?? throw DebugApiException.InvalidArgument($"Unknown music platform '{platform}'.");
            var kind = (DebugParams.GetString(parameters, "kind") ?? "").Trim().ToLowerInvariant();
            if (kind is not ("favorites" or "playlists"))
                throw DebugApiException.InvalidArgument("account.sync.set requires 'kind' ('favorites' or 'playlists').");
            bool enabled = DebugParams.GetBool(parameters, "enabled") ?? DebugParams.GetBool(parameters, "value")
                ?? throw DebugApiException.InvalidArgument("account.sync.set requires boolean 'enabled'.");
            if (!capability.Accounts.LibrarySync.IsActive) await capability.Accounts.ActivatePlatformSettingsAsync(cancellationToken);
            if (!row.IsLoggedIn) throw new MusicOperationException("AUTH_REQUIRED");
            if (enabled && row.Account.State == "saved") throw new MusicOperationException("VERIFICATION_REQUIRED");
            if (!capability.Accounts.LibrarySync.CanEdit) throw new MusicOperationException("SYNC_BUSY");
            if (enabled && await capability.Accounts.LibrarySync.RequiresEnableSyncChoiceAsync(platform, kind))
            {
                _ = capability.RunAsync(() => capability.Accounts.ChooseSyncModeAsync(row, kind));
                await Task.Yield();
                return new { command = cmd, platform, kind, enabled, dialogOpened = true };
            }
            await capability.Accounts.LibrarySync.SetAsync(row.Sync, kind, enabled);
            return new
            {
                command = cmd, platform, kind, dialogOpened = false,
                favoritesSyncEnabled = row.FavoritesSyncEnabled,
                playlistsSyncEnabled = row.PlaylistsSyncEnabled,
                hasConfirmation = capability.Accounts.LibrarySync.HasConfirmation,
                confirmation = capability.Accounts.LibrarySync.Confirmation,
                status = capability.Accounts.LibrarySync.Status
            };
        }
        if (cmd == "account.sync.confirm")
        {
            if (!capability.Accounts.LibrarySync.IsActive) await capability.Accounts.ActivatePlatformSettingsAsync(cancellationToken);
            _ = capability.RunAsync(capability.Accounts.ConfirmPlatformSyncAsync);
            return new { command = cmd, reviewRequested = true };
        }
        if (cmd == "account.sync.expand")
        {
            var view = capability.Accounts.ConfirmationPreview ?? throw DebugApiException.InvalidArgument("No sync preview.");
            view.Toggle(DebugParams.GetInt(parameters, "index") ?? throw DebugApiException.InvalidArgument("Missing group index."));
            return new { command = cmd, confirmationPreview = view.Describe() };
        }
        throw DebugApiException.InvalidArgument($"Unsupported music settings command '{cmd}'.");
    }

    private static List<MeowFilm.Desktop.Artwork.ArtworkImage> FindLoadedArtworkImages(
        Microsoft.UI.Xaml.DependencyObject root, string address)
    {
        var matches = new List<MeowFilm.Desktop.Artwork.ArtworkImage>();
        void Walk(Microsoft.UI.Xaml.DependencyObject node)
        {
            if (node is MeowFilm.Desktop.Artwork.ArtworkImage img && img.IsLoaded &&
                string.Equals(img.Address, address, StringComparison.Ordinal))
            {
                matches.Add(img);
            }
            int count = Microsoft.UI.Xaml.Media.VisualTreeHelper.GetChildrenCount(node);
            for (int i = 0; i < count; i++)
                Walk(Microsoft.UI.Xaml.Media.VisualTreeHelper.GetChild(node, i));
        }
        Walk(root);
        return matches;
    }

}
