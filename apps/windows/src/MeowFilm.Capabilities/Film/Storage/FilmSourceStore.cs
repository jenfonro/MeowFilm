using MeowFilm.Platform.Storage;

namespace MeowFilm.Capabilities;

internal sealed record StoredFilmSourceState(
    IReadOnlyList<FilmVideoSource> Videos,
    IReadOnlyList<FilmSourceKey> Deleted);

internal static class FilmSourceStore
{
    internal const string Owner = "film.video-sources";

    internal static (StoredFilmSourceState State, StorageRevision Revision) Read(DatabaseSession db)
    {
        var revision = db.Revision(Owner);

        var videoActionRows = db.Query("""
            SELECT installation_id,site_key,action
            FROM film_video_actions
            ORDER BY installation_id, site_key, position
            """,
            row => (Key: new FilmSourceKey(row.GetString(0), row.GetString(1)), Action: row.GetString(2)));
        var videoActions = GroupLists(videoActionRows, item => item.Key, item => item.Action);

        var videoMethodRows = db.Query("""
            SELECT installation_id,site_key,action,method
            FROM film_video_methods
            ORDER BY installation_id, site_key, action
            """,
            row => (Key: new FilmSourceKey(row.GetString(0), row.GetString(1)), Action: row.GetString(2), Method: row.GetString(3)));
        var videoMethods = GroupDicts(videoMethodRows, item => item.Key, item => item.Action, item => item.Method);

        var videoStepRows = db.Query("""
            SELECT installation_id,site_key,operation,state,error
            FROM film_video_probe_steps
            ORDER BY installation_id, site_key, position
            """,
            row => (Key: new FilmSourceKey(row.GetString(0), row.GetString(1)),
                Step: new FilmSourceProbeStep(row.GetString(2), row.GetString(3), row.GetNullableString(4))));
        var videoSteps = GroupLists(videoStepRows, item => item.Key, item => item.Step);

        var videos = db.Query("""
            SELECT installation_id,site_key,sort_order,name,api,enabled,home_visible,search_enabled,aggregate_images,
                   detection_result,detection_checked_at_ms,detection_playback_resolved
            FROM film_video_sources
            ORDER BY position
            """,
            row =>
            {
                var key = new FilmSourceKey(row.GetString(0), row.GetString(1));
                string? detResult = row.GetNullableString(9);
                long? detCheckedAt = row.GetNullableInt64(10);
                bool? detResolved = row.GetNullableBool(11);
                FilmSourceDetection? detection = detResult is not null && detCheckedAt is not null && detResolved is not null
                    ? new FilmSourceDetection(
                        detResult,
                        detCheckedAt.Value,
                        detResolved.Value,
                        videoSteps.TryGetValue(key, out var steps) ? steps.ToArray() : Array.Empty<FilmSourceProbeStep>())
                    : null;
                return new FilmVideoSource(
                    key,
                    row.GetString(3),
                    row.GetString(4),
                    videoActions.TryGetValue(key, out var actions) ? actions.ToArray() : Array.Empty<string>(),
                    videoMethods.TryGetValue(key, out var methods) ? methods : new Dictionary<string, string>(StringComparer.Ordinal),
                    new FilmVideoOptions(row.GetBool(5), row.GetBool(6), row.GetBool(7), row.GetBool(8)),
                    row.GetInt32(2),
                    detection);
            }).ToArray();

        var deleted = db.Query("""
            SELECT installation_id,site_key
            FROM film_source_deletions
            ORDER BY position
            """,
            row => new FilmSourceKey(row.GetString(0), row.GetString(1))).ToArray();

        return (new StoredFilmSourceState(videos, deleted), revision);
    }

    internal static Task<(StoredFilmSourceState State, StorageRevision Revision)> ReadAsync(
        IStorageDatabase database, CancellationToken token) =>
        database.ReadSnapshotAsync(Read, token);

    internal static Task<StorageRevision> SaveAsync(
        IStorageDatabase database,
        StoredFilmSourceState previous,
        StoredFilmSourceState state,
        StorageRevision expected,
        CancellationToken token) =>
        database.WriteAsync(db =>
        {
            if (db.Revision(Owner) != expected)
                throw new StorageException(StorageError.Conflict);

            WriteVideos(db, previous.Videos, state.Videos);
            WriteDeletions(db, previous.Deleted, state.Deleted);

            return db.CommitRevision(Owner, expected);
        }, token);

    private static void WriteVideos(DatabaseSession db, IReadOnlyList<FilmVideoSource> previous, IReadOnlyList<FilmVideoSource> next)
    {
        var prevMap = previous.Select((v, i) => (v.Key, Pos: i, Video: v))
            .ToDictionary(x => x.Key, x => (x.Pos, x.Video));
        var nextKeys = next.Select(v => v.Key).ToHashSet();
        foreach (var removed in prevMap.Keys)
            if (!nextKeys.Contains(removed))
                db.Execute("DELETE FROM film_video_sources WHERE installation_id=$id AND site_key=$skey",
                    ("$id", removed.InstallationId), ("$skey", removed.SiteKey));

        // Clear aggregate_images before upserts if the unique aggregate-images owner is moving between rows.
        var prevAgg = previous.FirstOrDefault(v => v.Options.AggregateImages)?.Key;
        var nextAgg = next.FirstOrDefault(v => v.Options.AggregateImages)?.Key;
        if (prevAgg is { } oldAgg && oldAgg != nextAgg && nextKeys.Contains(oldAgg))
            db.Execute("UPDATE film_video_sources SET aggregate_images=0 WHERE installation_id=$id AND site_key=$skey",
                ("$id", oldAgg.InstallationId), ("$skey", oldAgg.SiteKey));

        for (int i = 0; i < next.Count; i++)
        {
            var video = next[i];
            bool hadOld = prevMap.TryGetValue(video.Key, out var old);
            if (hadOld && old.Pos == i && VideoEquals(old.Video, video)) continue;
            db.Execute("""
                INSERT INTO film_video_sources(
                    installation_id,site_key,position,sort_order,name,api,enabled,home_visible,search_enabled,aggregate_images,
                    detection_result,detection_checked_at_ms,detection_playback_resolved)
                VALUES($id,$skey,$pos,$ord,$name,$api,$en,$home,$search,$agg,$dres,$dchk,$dplay)
                ON CONFLICT(installation_id,site_key) DO UPDATE SET
                    position=excluded.position,
                    sort_order=excluded.sort_order,
                    name=excluded.name,
                    api=excluded.api,
                    enabled=excluded.enabled,
                    home_visible=excluded.home_visible,
                    search_enabled=excluded.search_enabled,
                    aggregate_images=excluded.aggregate_images,
                    detection_result=excluded.detection_result,
                    detection_checked_at_ms=excluded.detection_checked_at_ms,
                    detection_playback_resolved=excluded.detection_playback_resolved
                """,
                ("$id", video.Key.InstallationId), ("$skey", video.Key.SiteKey), ("$pos", i),
                ("$ord", video.Order), ("$name", video.Name), ("$api", video.Api),
                ("$en", video.Options.Enabled), ("$home", video.Options.HomeVisible),
                ("$search", video.Options.SearchEnabled), ("$agg", video.Options.AggregateImages),
                ("$dres", video.Detection?.Result), ("$dchk", video.Detection?.CheckedAt),
                ("$dplay", video.Detection?.PlaybackResolved));

            if (!hadOld || !old.Video.Actions.SequenceEqual(video.Actions, StringComparer.Ordinal))
            {
                db.Execute("DELETE FROM film_video_actions WHERE installation_id=$id AND site_key=$skey",
                    ("$id", video.Key.InstallationId), ("$skey", video.Key.SiteKey));
                for (int a = 0; a < video.Actions.Count; a++)
                    db.Execute("""
                        INSERT INTO film_video_actions(installation_id,site_key,position,action)
                        VALUES($id,$skey,$pos,$act)
                        """, ("$id", video.Key.InstallationId), ("$skey", video.Key.SiteKey), ("$pos", a), ("$act", video.Actions[a]));
            }

            if (!hadOld || !DictEquals(old.Video.Methods, video.Methods))
            {
                db.Execute("DELETE FROM film_video_methods WHERE installation_id=$id AND site_key=$skey",
                    ("$id", video.Key.InstallationId), ("$skey", video.Key.SiteKey));
                foreach (var (actionName, methodName) in video.Methods.OrderBy(p => p.Key, StringComparer.Ordinal))
                    db.Execute("""
                        INSERT INTO film_video_methods(installation_id,site_key,action,method)
                        VALUES($id,$skey,$act,$meth)
                        """, ("$id", video.Key.InstallationId), ("$skey", video.Key.SiteKey), ("$act", actionName), ("$meth", methodName));
            }

            if (!hadOld || !DetectionEquals(old.Video.Detection, video.Detection))
            {
                db.Execute("DELETE FROM film_video_probe_steps WHERE installation_id=$id AND site_key=$skey",
                    ("$id", video.Key.InstallationId), ("$skey", video.Key.SiteKey));
                if (video.Detection is { Steps: var steps })
                {
                    for (int st = 0; st < steps.Count; st++)
                    {
                        var step = steps[st];
                        db.Execute("""
                            INSERT INTO film_video_probe_steps(installation_id,site_key,position,operation,state,error)
                            VALUES($id,$skey,$pos,$op,$st,$err)
                            """,
                            ("$id", video.Key.InstallationId), ("$skey", video.Key.SiteKey), ("$pos", st),
                            ("$op", step.Operation), ("$st", step.State), ("$err", step.Error));
                    }
                }
            }
        }
    }

    private static void WriteDeletions(DatabaseSession db, IReadOnlyList<FilmSourceKey> previous, IReadOnlyList<FilmSourceKey> next)
    {
        var prevMap = previous.Select((k, i) => (Key: k, Pos: i)).ToDictionary(x => x.Key, x => x.Pos);
        var nextSet = next.ToHashSet();
        foreach (var removed in prevMap.Keys)
            if (!nextSet.Contains(removed))
                db.Execute("DELETE FROM film_source_deletions WHERE installation_id=$id AND site_key=$skey",
                    ("$id", removed.InstallationId), ("$skey", removed.SiteKey));

        for (int i = 0; i < next.Count; i++)
        {
            var key = next[i];
            if (prevMap.TryGetValue(key, out int oldPos) && oldPos == i) continue;
            db.Execute("""
                INSERT INTO film_source_deletions(installation_id,site_key,position)
                VALUES($id,$skey,$pos)
                ON CONFLICT(installation_id,site_key) DO UPDATE SET position=excluded.position
                """, ("$id", key.InstallationId), ("$skey", key.SiteKey), ("$pos", i));
        }
    }

    internal static bool StateEquals(StoredFilmSourceState left, StoredFilmSourceState right)
    {
        if (left.Videos.Count != right.Videos.Count ||
            left.Deleted.Count != right.Deleted.Count)
            return false;

        for (int i = 0; i < left.Deleted.Count; i++)
            if (left.Deleted[i] != right.Deleted[i]) return false;

        for (int i = 0; i < left.Videos.Count; i++)
            if (!VideoEquals(left.Videos[i], right.Videos[i])) return false;

        return true;
    }

    private static bool VideoEquals(FilmVideoSource a, FilmVideoSource b) =>
        a.Key == b.Key && a.Name == b.Name && a.Api == b.Api && a.Order == b.Order &&
        a.Options == b.Options &&
        a.Actions.SequenceEqual(b.Actions, StringComparer.Ordinal) &&
        DictEquals(a.Methods, b.Methods) &&
        DetectionEquals(a.Detection, b.Detection);

    private static bool DetectionEquals(FilmSourceDetection? a, FilmSourceDetection? b)
    {
        if (a is null && b is null) return true;
        if (a is null || b is null) return false;
        return a.Result == b.Result && a.CheckedAt == b.CheckedAt &&
            a.PlaybackResolved == b.PlaybackResolved && a.Steps.SequenceEqual(b.Steps);
    }

    private static bool DictEquals(IReadOnlyDictionary<string, string> a, IReadOnlyDictionary<string, string> b)
    {
        if (a.Count != b.Count) return false;
        foreach (var (k, v) in a)
            if (!b.TryGetValue(k, out var bv) || !string.Equals(v, bv, StringComparison.Ordinal))
                return false;
        return true;
    }

    private static Dictionary<TKey, List<TVal>> GroupLists<TRow, TKey, TVal>(
        IReadOnlyList<TRow> rows, Func<TRow, TKey> keySelector, Func<TRow, TVal> valSelector,
        IEqualityComparer<TKey>? comparer = null) where TKey : notnull
    {
        var map = new Dictionary<TKey, List<TVal>>(comparer);
        foreach (var row in rows)
        {
            var key = keySelector(row);
            if (!map.TryGetValue(key, out var list))
            {
                list = [];
                map[key] = list;
            }
            list.Add(valSelector(row));
        }
        return map;
    }

    private static Dictionary<TKey, Dictionary<string, string>> GroupDicts<TRow, TKey>(
        IReadOnlyList<TRow> rows, Func<TRow, TKey> keySelector,
        Func<TRow, string> nameSelector, Func<TRow, string> valSelector) where TKey : notnull
    {
        var map = new Dictionary<TKey, Dictionary<string, string>>();
        foreach (var row in rows)
        {
            var key = keySelector(row);
            if (!map.TryGetValue(key, out var dict))
            {
                dict = new Dictionary<string, string>(StringComparer.Ordinal);
                map[key] = dict;
            }
            dict[nameSelector(row)] = valSelector(row);
        }
        return map;
    }
}
