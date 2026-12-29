using MeowFilm.Capabilities.Library;

namespace MeowFilm.Capabilities;

internal static class MusicCatalogActions
{
    internal static async Task PlaySongFromSectionsAsync(MusicNativeCatalogOwner catalog, IMusicContentActions actions,
        IReadOnlyList<MusicCatalogSection> sections, MusicCatalogCard card, bool openOnly)
    {
        var section = sections.FirstOrDefault(item => (item.IsSongSection || item.IsSongShelfSection) &&
            item.Items.Any(candidate => candidate.Key == card.Key));
        if (section is null || card.Song is null)
        {
            if (openOnly) await OpenAsync(actions, card);
            else await PlayAsync(catalog, actions, card);
            return;
        }
        var songs = section.Items.Where(item => item.Song is not null).Select(item => item.Song!.Record).ToArray();
        int index = section.Items.Where(item => item.Song is not null).TakeWhile(item => item.Key != card.Key).Count();
        var context = MusicPlayContextRecord.Empty with { SourceType = section.Type, SourceId = section.Id,
            SourcePlatform = card.Platform, SourceTitle = section.Title };
        await actions.PlayAsync(songs, index, context, new(section.Id, section.Title, section.Type, card.Platform));
    }

    internal static CatalogTarget Target(MusicCatalogCard card) => MusicCatalogDispatcher.Target(
        card.Kind, card.Platform, card.Title, new(Id: card.ActionId, Personal: card.Locator,
            PageCode: card.PageCode, Branch: MusicCatalogDispatcher.CardDailyBranch(card),
            Mode: card.Action is { } action ? MusicCatalogDto.Text(action, "mode") : null,
            Submode: card.Action is { } submode ? MusicCatalogDto.Text(submode, "submode") : null,
            SongId: card.Action is { } song ? MusicCatalogDto.Text(song, "songId") : null,
            PlaylistId: card.Action is { } playlist ? MusicCatalogDto.Text(playlist, "playlistId") : null,
            RuleId: card.Action is { } rule ? MusicCatalogDto.Text(rule, "ruleId") : null,
            TabTagId: card.Action is { } tag ? MusicCatalogDto.Text(tag, "tabTagId") : null,
            SourceIds: card.Action is { } similar ? MusicCatalogDto.Rows(MusicCatalogDto.Field(similar, "sourceIds")).Select(id => id.GetString()!).ToArray() : null,
            SourceType: card.Action is { } source ? MusicCatalogDto.Text(source, "sourceType") : null,
            Entry: card.Action is { } entry ? MusicCatalogDto.Text(entry, "entry") : card.IsCloudFavorites ? "favorites" : null))
        with { Artwork = card.Cover, Subtitle = card.Subtitle, Count = card.Count, ManagedPlaylist = card.IsManagedPlaylist };

    internal static Task OpenAsync(IMusicContentActions actions, MusicCatalogCard card) => !card.CanOpen
        ? Task.CompletedTask : card.Song is { } song ? actions.PlayAsync([song.Record], 0)
        : card.Kind is "fm" or "similar" or "heartbeat" ? actions.RecommendAsync(Target(card) with { Params = Target(card).Params with { Restore = card.Kind != "fm" } }, card)
        : actions.OpenAsync(Target(card));

    internal static async Task PlayAsync(MusicNativeCatalogOwner catalog, IMusicContentActions actions, MusicCatalogCard card, bool append = false)
    {
        if (!card.CanPlay) return;
        if (card.Song is { } song)
        { if (append) await actions.AppendAsync([song.Record]); else await actions.PlayAsync([song.Record], 0); return; }
        if (card.Kind is "fm" or "similar" or "heartbeat") { await actions.RecommendAsync(Target(card), card); return; }
        var target = Target(card);
        using var intent = append ? null : actions.CatalogPlayback.BeginAsyncCollectionPlay();
        var signal = intent?.Token ?? CancellationToken.None;
        System.Text.Json.JsonElement reply;
        try
        {
            reply = card.Kind == "playlist"
                ? await catalog.QueryAsync(card.Platform, MusicPlatformSongShape.Page,
                    (port, token) => port.CompletePlaylistAsync(new(card.Platform, card.ActionId, Personal: card.Locator), token), signal)
                : await MusicCatalogDispatcher.InvokeOperationAsync(catalog, target.Operation, target.Platform, target,
                    null, "", "", 1, null, false, signal);
        }
        catch (OperationCanceledException) when (signal.IsCancellationRequested) { return; }
        catch
        {
            if (intent is not null) actions.CatalogPlayback.TryConsumeCollectionPlay(intent);
            throw;
        }
        if (intent is not null && !actions.CatalogPlayback.TryConsumeCollectionPlay(intent)) return;
        var records = MusicCatalogDto.Rows(MusicCatalogDto.Field(reply, "items")).Select(item => MusicNodeSongCodec.ReadSong(item)).ToArray();
        var context = MusicPlayContextRecord.Empty with { SourceType = card.Kind, SourceId = card.ActionId,
            SourcePlatform = card.Platform, SourceTitle = card.Title };
        if (card.Platform == "wy" && card.Kind == "playlist")
        {
            context = context with { HeartbeatPlaylistId = card.ActionId };
        }
        string sourceId = card.Kind == "daily" ? (target.Params.Branch == "style" ? "daily:style" : "daily") : card.ActionId;
        if (append) await actions.AppendAsync(records, context);
        else await actions.PlayAsync(records, 0, context, new(sourceId, card.Title, card.Kind, card.Platform));
    }
}
