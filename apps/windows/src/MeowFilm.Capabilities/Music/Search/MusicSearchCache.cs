using System.Text.Json;
using MeowFilm.Capabilities.Library;
using MeowFilm.Capabilities.Platforms;
using MeowFilm.Platform.Storage;

namespace MeowFilm.Capabilities.Search;

public sealed partial class MusicSearchCoordinator
{
    private const string Match = "scope=$s AND kind=$k AND query_text=$q AND policy_signature=$sig";
    private const string MatchPlatform = Match + " AND platform=$p";
    private const string MatchItem = MatchPlatform + " AND item_position=$i";
    private const string Extras = "cached_music_search_item_source_extras";
    private static string Kind(Query query) => query.Kind == MusicSearchKind.Songs ? "songs" : "playlists";
    private static (string, object?)[] Key(Query query) =>
        [("$s", query.Scope), ("$k", Kind(query)), ("$q", query.Word), ("$sig", query.Signature)];
    private static (string, object)[] SourceKey(Query query, string platform, int item, int source) =>
        [("scope", query.Scope), ("kind", Kind(query)), ("query_text", query.Word), ("policy_signature", query.Signature),
         ("platform", platform), ("item_position", item), ("source_position", source)];

    private async Task<bool> RestoreAsync(Query query)
    {
        var providers = query.Order.Select(platform => new Provider(platform)).ToArray();
        var round = await database.WriteAsync(db =>
        {
            NativeSearchCache.Music.Expire(db);
            var key = Key(query);
            if (!db.TryQuerySingle($"SELECT round FROM cached_music_search_queries WHERE {Match}", r => r.GetInt32(0), out int current, key)) return 0;
            db.Execute($"UPDATE cached_music_search_queries SET last_used_at_ms=$now WHERE {Match}", [.. key, ("$now", NativeSearchCache.Now)]);
            foreach (var provider in providers)
            {
                (string, object?)[] id = [.. key, ("$p", provider.Platform)];
                provider.Remaining = query.Pages;
                if (!db.TryQuerySingle($"SELECT next_page,has_more,completed FROM cached_music_search_providers WHERE {MatchPlatform}",
                    r => (Page: r.GetInt32(0), More: r.GetBoolean(1), Completed: r.GetBoolean(2)), out var cursor, id)) continue;
                provider.Page = cursor.Page;
                provider.Remaining = Math.Clamp(current * query.Pages - cursor.Page + 1, 1, query.Pages);
                provider.More = cursor.More;
                provider.Completed = cursor.Completed;
                var rows = db.Query($"""
                    SELECT position,rank,item_key,song_id,remote_id,title,artist,album,duration_sec,cover_url,creator,song_count
                    FROM cached_music_search_items WHERE {MatchPlatform} ORDER BY position
                    """, r => (Position: r.GetInt32(0), Rank: r.GetInt64(1), Key: r.GetString(2), Song: r.GetNullableString(3),
                        Remote: r.GetNullableString(4), Title: r.GetString(5), Artist: r.GetString(6), Album: r.GetString(7),
                        Duration: r.GetNullableDouble(8), Cover: r.GetString(9), Creator: r.GetString(10), Count: r.GetNullableInt32(11)), id);
                int? firstMissing = null;
                foreach (var row in rows)
                {
                    if (query.Kind == MusicSearchKind.Playlists)
                    {
                        provider.Items.Add(new(provider.Platform, row.Key, null,
                            new(row.Remote!, row.Title, row.Cover, row.Count, row.Creator, provider.Platform, "", ""), row.Rank));
                        continue;
                    }
                    (string, object?)[] item = [.. id, ("$i", row.Position)];
                    var sources = db.Query($"""
                        SELECT source_key,source_platform,info_source,songmid,mid,native_id,hash,name,singer,album_name,duration,img,quality_known
                        FROM cached_music_search_item_sources WHERE {MatchItem} ORDER BY source_position
                        """, r => new MusicSongSourceRecord(r.GetString(0), r.GetString(1), r.GetString(2), r.GetNullableString(3),
                            r.GetNullableString(4), r.GetNullableString(5), r.GetNullableString(6), r.GetNullableString(7),
                            r.GetNullableString(8), r.GetNullableString(9), r.GetNullableDouble(10), r.GetNullableString(11),
                            r.GetNullableBool(12), [], null), item).ToArray();
                    if (sources.Length == 0)
                    {
                        firstMissing ??= provider.Items.Count;
                        continue;
                    }
                    var artists = db.Query($"SELECT name FROM cached_music_search_item_artists WHERE {MatchItem} ORDER BY artist_position", r => r.GetString(0), item);
                    for (int j = 0; j < sources.Length; j++)
                        sources[j] = sources[j] with
                        {
                            ArtistNames = db.Query($"SELECT name FROM cached_music_search_item_source_artists WHERE {MatchItem} AND source_position=$j ORDER BY artist_position",
                                r => r.GetString(0), [.. item, ("$j", j)]).ToArray(),
                            WireExtras = TypedValueNodes.ReadObject(db, Extras, SourceKey(query, provider.Platform, row.Position, j), "value_kind")
                        };
                    provider.Items.Add(new(provider.Platform, row.Key, new(row.Song!, row.Title, row.Artist, row.Album,
                        row.Duration, row.Duration, row.Cover, null, null, null, artists.ToArray(), sources), null, row.Rank));
                }
                if (firstMissing is { } start)
                {
                    // Keep positions contiguous for subsequent page-prefix checks. The provider cursor is unchanged.
                    db.Execute($"DELETE FROM cached_music_search_items WHERE {MatchPlatform} AND position >= $i",
                        [.. id, ("$i", start)]);
                    for (int i = start; i < provider.Items.Count; i++)
                        InsertItem(db, query, provider.Platform, i, provider.Items[i], (long)provider.Items[i].Rank);
                }
            }
            return current;
        }, CancellationToken.None).ConfigureAwait(false);
        if (round == 0) return false;
        if (query.Kind == MusicSearchKind.Songs && providers.Any(provider => provider.Items.Count != 0))
        {
            var records = providers.SelectMany(provider => provider.Items).Select(candidate => candidate.Song!).ToArray();
            var adopted = await songService.AdoptSongsAsync(records, authoritative: true, durable: false).ConfigureAwait(false);
            int index = 0;
            foreach (var provider in providers)
                for (int i = 0; i < provider.Items.Count; i++)
                    provider.Items[i] = provider.Items[i] with { Song = adopted[index++] };
        }
        var ordered = providers.SelectMany(provider => provider.Items).OrderBy(item => item.Rank);
        lock (gate)
        {
            query.Round = round;
            query.Providers = providers;
            if (query.Kind == MusicSearchKind.Songs)
                query.Songs = ordered.Select(item => item.Song!).DistinctBy(song => song.SongId).ToArray();
            else query.Playlists = ordered.Select(item => item.Playlist!).DistinctBy(list => (list.Source, list.Id)).ToArray();
        }
        return true;
    }

    // Capture the continuous prefix and its fusion order under gate. The SQLite
    // writer receives immutable data, never the live provider lists.
    private Task SavePageAsync(Query query, Provider provider, int requestedPage)
    {
        var key = Key(query);
        int round = query.Round, page = provider.Page;
        bool more = provider.More, completed = provider.Completed;
        var songs = query.Songs;
        var playlists = query.Playlists;
        var prefixes = query.Providers.ToDictionary(value => value.Platform, value => value.Items.ToArray());
        var items = prefixes[provider.Platform];
        return database.WriteAsync(db =>
        {
            bool retired;
            lock (gate)
            {
                if (query.ReplacedByRefresh) return false;
                retired = query.Retired;
            }
            NativeSearchCache.Music.Expire(db);
            (string, object?)[] id = [.. key, ("$p", provider.Platform)];
            bool exists = db.TryQuerySingle($"SELECT round FROM cached_music_search_queries WHERE {Match}",
                row => row.GetInt32(0), out int previousRound, key);
            bool replace = query.Refresh && requestedPage == 1 && !retired;
            if (retired && exists && db.TryQuerySingle(
                $"SELECT next_page,has_more FROM cached_music_search_providers WHERE {MatchPlatform}",
                row => (Page: row.GetInt32(0), More: row.GetBool(1)), out var saved, id) &&
                (!saved.More || previousRound > round || saved.Page != requestedPage)) return false;

            var rows = db.Query($"SELECT platform,position,item_key,rank FROM cached_music_search_items WHERE {Match} ORDER BY platform,position",
                r => (Platform: r.GetString(0), Position: r.GetInt32(1), Key: r.GetString(2), Rank: r.GetInt32(3)), key);
            int persisted = 0;
            if (!replace)
            {
                foreach (var row in rows)
                {
                    if (row.Platform != provider.Platform) continue;
                    if (row.Position != persisted || persisted >= items.Length || items[persisted].Key != row.Key)
                        return false;
                    persisted++;
                }
            }

            long now = NativeSearchCache.Now;
            long bytes = prefixes.Values.Sum(prefix => JsonSerializer.SerializeToUtf8Bytes(prefix).LongLength);
            db.Execute("""
                INSERT INTO cached_music_search_queries VALUES($s,$k,$q,$sig,$round,$now,$now,$expires,$bytes)
                ON CONFLICT(scope,kind,query_text,policy_signature) DO UPDATE SET
                    round=excluded.round, updated_at_ms=excluded.updated_at_ms, last_used_at_ms=excluded.last_used_at_ms,
                    expires_at_ms=excluded.expires_at_ms, estimated_bytes=max(estimated_bytes,excluded.estimated_bytes)
                """, [.. key, ("$round", retired ? Math.Max(previousRound, round) : round), ("$now", now),
                    ("$expires", now + query.CacheMinutes * 60000L), ("$bytes", bytes)]);
            if (exists && round > previousRound)
                db.Execute($"UPDATE cached_music_search_providers SET completed=0 WHERE {Match} AND has_more=1", key);

            var songRanks = songs.Select((song, rank) => (song.SongId, rank)).ToDictionary(row => row.SongId, row => row.rank);
            var playlistRanks = playlists.Select((list, rank) => (list.Source, list.Id, rank))
                .ToDictionary(row => (row.Source, row.Id), row => row.rank);
            if (replace) db.Execute($"DELETE FROM cached_music_search_providers WHERE {MatchPlatform}", id);
            db.Execute("""
                INSERT INTO cached_music_search_providers VALUES($s,$k,$q,$sig,$p,$page,$more,$completed,NULL)
                ON CONFLICT(scope,kind,query_text,policy_signature,platform) DO UPDATE SET
                    next_page=excluded.next_page, has_more=excluded.has_more, completed=excluded.completed, error_code=NULL
                """, [.. id, ("$page", page), ("$more", more), ("$completed", completed)]);
            // Existing items retain their recording graph. Only their fused rank can change.
            foreach (var row in rows)
            {
                if (row.Platform == provider.Platform ? replace : retired) continue;
                var prefix = prefixes[row.Platform];
                if (row.Position >= prefix.Length || prefix[row.Position].Key != row.Key) continue;
                var item = prefix[row.Position];
                int rank = item.Song is { } song ? songRanks[song.SongId] : playlistRanks[(item.Playlist!.Source, item.Playlist!.Id)];
                if (rank != row.Rank)
                    db.Execute($"UPDATE cached_music_search_items SET rank=$rank WHERE {MatchPlatform} AND position=$i",
                        [.. key, ("$p", row.Platform), ("$i", row.Position), ("$rank", rank)]);
            }
            for (int i = persisted; i < items.Length; i++)
            {
                var candidate = items[i];
                int rank = candidate.Song is { } song ? songRanks[song.SongId] : playlistRanks[(candidate.Playlist!.Source, candidate.Playlist!.Id)];
                InsertItem(db, query, provider.Platform, i, candidate, rank);
            }
            NativeSearchCache.Music.Trim(db);
            return true;
        }, CancellationToken.None);
    }

    private static void InsertItem(DatabaseSession db, Query query, string platform, int i, SearchCandidate candidate, long rank)
    {
        var song = candidate.Song;
        var list = candidate.Playlist;
        (string, object?)[] item = [.. Key(query), ("$p", platform), ("$i", i)];
        db.Execute("""
            INSERT INTO cached_music_search_items VALUES(
                $s,$k,$q,$sig,$p,$i,$rank,$key,$song,$remote,$title,$artist,$album,$duration,$cover,$creator,$count,NULL)
            """, [.. item, ("$rank", rank), ("$key", candidate.Key), ("$song", song?.SongId), ("$remote", list?.Id),
                ("$title", song?.Title ?? list!.Name), ("$artist", song?.Artist ?? ""), ("$album", song?.Album ?? ""),
                ("$duration", song?.Duration), ("$cover", song?.CoverUrl ?? list!.Cover), ("$creator", list?.Creator ?? ""), ("$count", list?.Count)]);
        if (song is null) return;
        for (int n = 0; n < song.ArtistNames.Length; n++)
            db.Execute("INSERT INTO cached_music_search_item_artists VALUES($s,$k,$q,$sig,$p,$i,$n,$name)",
                [.. item, ("$n", n), ("$name", song.ArtistNames[n])]);
        for (int j = 0; j < song.Sources.Length; j++)
        {
            var source = song.Sources[j];
            (string, object?)[] recording = [.. item, ("$j", j)];
            db.Execute("""
                INSERT INTO cached_music_search_item_sources VALUES(
                    $s,$k,$q,$sig,$p,$i,$j,$key,$platform,$info,$songmid,$mid,$native,$hash,$name,$singer,$album,$duration,$img,$quality)
                """, [.. recording, ("$key", source.SourceKey), ("$platform", source.Platform), ("$info", source.InfoSource),
                    ("$songmid", source.SongMid), ("$mid", source.Mid), ("$native", source.NativeId), ("$hash", source.Hash),
                    ("$name", source.Name), ("$singer", source.Singer), ("$album", source.AlbumName), ("$duration", source.Duration),
                    ("$img", source.Img), ("$quality", source.QualityKnown)]);
            for (int n = 0; n < source.ArtistNames.Length; n++)
                db.Execute("INSERT INTO cached_music_search_item_source_artists VALUES($s,$k,$q,$sig,$p,$i,$j,$n,$name)",
                    [.. recording, ("$n", n), ("$name", source.ArtistNames[n])]);
            if (source.WireExtras is not null)
                TypedValueNodes.Replace(db, Extras, SourceKey(query, platform, i, j), source.WireExtras, kindColumn: "value_kind");
        }
    }
}
