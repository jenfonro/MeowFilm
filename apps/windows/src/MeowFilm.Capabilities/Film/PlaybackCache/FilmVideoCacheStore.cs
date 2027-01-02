using MeowFilm.Platform.Storage;

namespace MeowFilm.Capabilities.Film.PlaybackCache;

internal sealed record FilmVideoCacheEntity(string EntityId, long TotalBytes, int BlockSizeBytes,
    string HeadSha256, string TailSha256, string ContentType, long StoredBytes,
    long CreatedAtMs, long LastAccessedAtMs);
internal sealed record FilmVideoCacheBlock(string EntityId, long BlockIndex, string Filename,
    long ByteLength, bool Pinned, long LastAccessedAtMs);
internal sealed record FilmVideoCacheStats(long EntityCount, long BlockCount, long StoredBytes, long LimitBytes);
internal sealed record FilmVideoEpisodeEntityRecord(string TargetId, string EpisodeScope, string EntityId,
    string ContentKind, int Season, int Episode, int GlobalEpisode, string CandidateId, string RouteKey,
    string QualityKey, string PanProvider, string SourceKey, string SourceLabel, string SiteLabel,
    string LineLabel, string FilePath, string FileName, string DisplayUrl, double DurationSec, long UpdatedAtMs);

/// <summary>Typed persistence for the v1 range-block cache tables.</summary>
internal sealed class FilmVideoCacheStore(IStorageDatabase database)
{
    internal Task<FilmVideoCacheEntity?> ReadEntityAsync(string entityId, CancellationToken token = default) =>
        database.ReadAsync(db => db.TryQuerySingle("SELECT entity_id,total_bytes,block_size_bytes,head_sha256,tail_sha256,content_type,stored_bytes,created_at_ms,last_accessed_at_ms FROM film_video_cache_entities WHERE entity_id=$id",
            ReadEntity, out var value, ("$id", entityId)) ? value : null, token);

    internal Task<IReadOnlyList<FilmVideoCacheBlock>> ReadBlocksAsync(string entityId, CancellationToken token = default) =>
        database.ReadAsync(db => db.Query("SELECT entity_id,block_index,filename,byte_length,pinned,last_accessed_at_ms FROM film_video_cache_blocks WHERE entity_id=$id ORDER BY block_index",
            ReadBlock, ("$id", entityId)), token);

    internal Task<FilmVideoCacheBlock?> ReadBlockAsync(string entityId, long blockIndex, CancellationToken token = default) =>
        database.ReadAsync(db => db.TryQuerySingle("SELECT entity_id,block_index,filename,byte_length,pinned,last_accessed_at_ms FROM film_video_cache_blocks WHERE entity_id=$id AND block_index=$index",
            ReadBlock, out var value, ("$id", entityId), ("$index", blockIndex)) ? value : null, token);

    internal Task SaveEntityAsync(FilmVideoCacheEntity entity, CancellationToken token = default) => database.WriteAsync(db =>
    {
        db.Execute("INSERT INTO film_video_cache_entities(entity_id,total_bytes,block_size_bytes,head_sha256,tail_sha256,content_type,stored_bytes,created_at_ms,last_accessed_at_ms) VALUES($id,$total,$block,$head,$tail,$type,$stored,$created,$access) ON CONFLICT(entity_id) DO UPDATE SET total_bytes=excluded.total_bytes,head_sha256=excluded.head_sha256,tail_sha256=excluded.tail_sha256,content_type=excluded.content_type,last_accessed_at_ms=excluded.last_accessed_at_ms",
            ("$id", entity.EntityId), ("$total", entity.TotalBytes), ("$block", entity.BlockSizeBytes), ("$head", entity.HeadSha256), ("$tail", entity.TailSha256), ("$type", entity.ContentType), ("$stored", entity.StoredBytes), ("$created", entity.CreatedAtMs), ("$access", entity.LastAccessedAtMs));
        return true;
    }, token);

    internal Task<long> SaveBlockAsync(FilmVideoCacheBlock block, CancellationToken token = default) => database.WriteAsync(db =>
    {
        long previous = db.TryQuerySingle("SELECT byte_length FROM film_video_cache_blocks WHERE entity_id=$id AND block_index=$index",
            r => r.GetInt64(0), out var existing, ("$id", block.EntityId), ("$index", block.BlockIndex)) ? existing : 0;
        db.Execute("INSERT INTO film_video_cache_blocks(entity_id,block_index,filename,byte_length,pinned,last_accessed_at_ms) VALUES($id,$index,$file,$length,$pinned,$access) ON CONFLICT(entity_id,block_index) DO UPDATE SET filename=excluded.filename,byte_length=excluded.byte_length,pinned=excluded.pinned,last_accessed_at_ms=excluded.last_accessed_at_ms",
            ("$id", block.EntityId), ("$index", block.BlockIndex), ("$file", block.Filename), ("$length", block.ByteLength), ("$pinned", block.Pinned), ("$access", block.LastAccessedAtMs));
        long delta = block.ByteLength - previous;
        db.Execute("UPDATE film_video_cache_entities SET stored_bytes=max(0,stored_bytes+$delta),last_accessed_at_ms=$access WHERE entity_id=$id",
            ("$delta", delta), ("$access", block.LastAccessedAtMs), ("$id", block.EntityId));
        return delta;
    }, token);

    internal Task TouchAsync(string entityId, long blockIndex, long now, CancellationToken token = default) => database.WriteAsync(db =>
    {
        db.Execute("UPDATE film_video_cache_blocks SET last_accessed_at_ms=$now WHERE entity_id=$id AND block_index=$index", ("$now", now), ("$id", entityId), ("$index", blockIndex));
        db.Execute("UPDATE film_video_cache_entities SET last_accessed_at_ms=$now WHERE entity_id=$id", ("$now", now), ("$id", entityId));
        return true;
    }, token);

    internal Task<IReadOnlyList<FilmVideoCacheBlock>> ReadEvictionCandidatesPageAsync(FilmVideoCacheBlock? cursor, int limit,
        CancellationToken token = default) => database.ReadAsync(db =>
    {
        if (cursor is null)
            return db.Query("SELECT entity_id,block_index,filename,byte_length,pinned,last_accessed_at_ms FROM film_video_cache_blocks WHERE pinned=0 ORDER BY last_accessed_at_ms,entity_id,block_index LIMIT $limit",
                ReadBlock, ("$limit", limit));
        return db.Query("SELECT entity_id,block_index,filename,byte_length,pinned,last_accessed_at_ms FROM film_video_cache_blocks WHERE pinned=0 AND (last_accessed_at_ms,entity_id,block_index)>($time,$entity,$block) ORDER BY last_accessed_at_ms,entity_id,block_index LIMIT $limit",
            ReadBlock, ("$time", cursor.LastAccessedAtMs), ("$entity", cursor.EntityId), ("$block", cursor.BlockIndex), ("$limit", limit));
    }, token);

    internal Task<IReadOnlyList<(string EntityId, int Season, int Episode, int GlobalEpisode)>> ListSeriesEntitiesAsync(
        string targetId, CancellationToken token) => database.ReadAsync(db => db.Query(
            "SELECT entity_id,season,episode,global_episode FROM film_video_episode_entities WHERE target_id=$target ORDER BY updated_at_ms",
            r => (r.GetString(0), checked((int)r.GetInt64(1)), checked((int)r.GetInt64(2)), checked((int)r.GetInt64(3))), ("$target", targetId)), token);

    internal Task<IReadOnlyList<FilmVideoCacheBlock>> ReadOtherSeriesEvictionPageAsync(IReadOnlyCollection<string> protectedIds,
        FilmVideoCacheBlock? cursor, CancellationToken token) => database.ReadAsync(db =>
    {
        var parameters = new List<(string, object?)>();
        string where = "pinned=0";
        if (cursor is not null)
        {
            where += " AND (last_accessed_at_ms,entity_id,block_index)>($time,$entity,$block)";
            parameters.AddRange([("$time", cursor.LastAccessedAtMs), ("$entity", cursor.EntityId), ("$block", cursor.BlockIndex)]);
        }
        if (protectedIds.Count is > 0 and <= 500)
        {
            foreach (var id in protectedIds) parameters.Add(($"$protected{parameters.Count}", id));
            where += $" AND entity_id NOT IN ({string.Join(",", parameters.Where(p => p.Item1.StartsWith("$protected", StringComparison.Ordinal)).Select(p => p.Item1))})";
        }
        return db.Query($"SELECT entity_id,block_index,filename,byte_length,pinned,last_accessed_at_ms FROM film_video_cache_blocks WHERE {where} ORDER BY last_accessed_at_ms,entity_id,block_index LIMIT 64", ReadBlock, parameters.ToArray());
    }, token);

    internal Task SetWindowPinsAsync(string entityId, long firstIndex, long lastIndex, long lastBlock,
        CancellationToken token = default) => database.WriteAsync(db =>
    {
        db.Execute("UPDATE film_video_cache_blocks SET pinned=0 WHERE pinned=1 AND (entity_id!=$id OR (block_index!=0 AND block_index!=$tail AND NOT (block_index BETWEEN $first AND $last)))",
            ("$id", entityId), ("$tail", lastBlock), ("$first", firstIndex), ("$last", lastIndex));
        db.Execute("UPDATE film_video_cache_blocks SET pinned=1 WHERE entity_id=$id AND +pinned=0 AND (block_index=0 OR block_index=$tail OR (block_index BETWEEN $first AND $last))",
            ("$id", entityId), ("$tail", lastBlock), ("$first", firstIndex), ("$last", lastIndex));
        return true;
    }, token);

    internal Task ReleasePinsAsync() => database.WriteAsync(db =>
    {
        db.Execute("UPDATE film_video_cache_blocks SET pinned=0 WHERE pinned=1");
        return true;
    }, CancellationToken.None);

    internal Task<(long RemovedBytes, IReadOnlyList<string> RemovedEntities)> DeleteBlocksAsync(
        IReadOnlyList<FilmVideoCacheBlock> blocks, CancellationToken token = default)
    {
        if (blocks.Count == 0)
            return Task.FromResult<(long RemovedBytes, IReadOnlyList<string> RemovedEntities)>((0L, Array.Empty<string>()));
        return database.WriteAsync(db =>
        {
            var removedByEntity = new Dictionary<string, long>(StringComparer.Ordinal);
            long totalRemoved = 0;
            foreach (var block in blocks)
            {
                if (!db.TryQuerySingle("DELETE FROM film_video_cache_blocks WHERE entity_id=$id AND block_index=$index RETURNING byte_length",
                    r => r.GetInt64(0), out long removedBytes, ("$id", block.EntityId), ("$index", block.BlockIndex)))
                    continue;
                totalRemoved += removedBytes;
                removedByEntity[block.EntityId] = removedByEntity.TryGetValue(block.EntityId, out long prev)
                    ? prev + removedBytes
                    : removedBytes;
            }
            var removedEntities = new List<string>();
            foreach (var (entityId, delta) in removedByEntity)
            {
                db.Execute("UPDATE film_video_cache_entities SET stored_bytes=max(0,stored_bytes-$delta) WHERE entity_id=$id",
                    ("$delta", delta), ("$id", entityId));
                int entityDeleted = db.Execute("DELETE FROM film_video_cache_entities WHERE entity_id=$id AND stored_bytes=0 AND NOT EXISTS(SELECT 1 FROM film_video_cache_blocks WHERE entity_id=$id)",
                    ("$id", entityId));
                if (entityDeleted > 0) removedEntities.Add(entityId);
            }
            return (RemovedBytes: totalRemoved, RemovedEntities: (IReadOnlyList<string>)removedEntities);
        }, token);
    }

    internal Task ClearAsync(CancellationToken token = default) => database.WriteAsync(db => { db.Execute("DELETE FROM film_video_cache_entities"); return true; }, token);

    internal Task<FilmVideoCacheStats> ReadStatsAsync(long limitBytes, CancellationToken token = default) => database.ReadAsync(db =>
        db.Query("SELECT count(*),(SELECT count(*) FROM film_video_cache_blocks),coalesce(sum(stored_bytes),0) FROM film_video_cache_entities", r => new FilmVideoCacheStats(r.GetInt64(0), r.GetInt64(1), r.GetInt64(2), limitBytes))[0], token);

    internal Task UpsertEpisodeEntity(FilmVideoEpisodeEntityRecord value, CancellationToken token = default) => database.WriteAsync(db =>
    {
        db.Execute("INSERT INTO film_video_episode_entities(target_id,episode_scope,entity_id,content_kind,season,episode,global_episode,candidate_id,route_key,quality_key,pan_provider,source_key,source_label,site_label,line_label,file_path,file_name,display_url,duration_sec,updated_at_ms) VALUES($target,$scope,$entity,$kind,$season,$episode,$global,$candidate,$route,$quality,$provider,$source,$sourceLabel,$site,$line,$path,$file,$url,$duration,$updated) ON CONFLICT(target_id,episode_scope,entity_id) DO UPDATE SET content_kind=excluded.content_kind,season=excluded.season,episode=excluded.episode,global_episode=excluded.global_episode,candidate_id=excluded.candidate_id,route_key=excluded.route_key,quality_key=excluded.quality_key,pan_provider=excluded.pan_provider,source_key=excluded.source_key,source_label=excluded.source_label,site_label=excluded.site_label,line_label=excluded.line_label,file_path=excluded.file_path,file_name=excluded.file_name,display_url=excluded.display_url,duration_sec=excluded.duration_sec,updated_at_ms=excluded.updated_at_ms",
            ("$target", value.TargetId), ("$scope", value.EpisodeScope), ("$entity", value.EntityId), ("$kind", value.ContentKind), ("$season", value.Season), ("$episode", value.Episode), ("$global", value.GlobalEpisode), ("$candidate", value.CandidateId), ("$route", value.RouteKey), ("$quality", value.QualityKey), ("$provider", value.PanProvider), ("$source", value.SourceKey), ("$sourceLabel", value.SourceLabel), ("$site", value.SiteLabel), ("$line", value.LineLabel), ("$path", value.FilePath), ("$file", value.FileName), ("$url", value.DisplayUrl), ("$duration", value.DurationSec), ("$updated", value.UpdatedAtMs));
        return true;
    }, token);

    internal Task<IReadOnlyList<FilmVideoEpisodeEntityRecord>> ListEpisodeEntities(string targetId, string contentKind,
        int season, int episode, int globalEpisode, string? directCandidateId, CancellationToken token = default) =>
        database.ReadAsync(db => db.Query("SELECT target_id,episode_scope,entity_id,content_kind,season,episode,global_episode,candidate_id,route_key,quality_key,pan_provider,source_key,source_label,site_label,line_label,file_path,file_name,display_url,duration_sec,updated_at_ms FROM film_video_episode_entities WHERE target_id=$target AND content_kind=$kind AND season=$season AND episode=$episode AND ($global=0 OR global_episode=0 OR global_episode=$global) AND ($candidate IS NULL OR (candidate_id=$candidate AND episode_scope=('direct:' || $candidate))) ORDER BY updated_at_ms DESC", r => new FilmVideoEpisodeEntityRecord(r.GetString(0), r.GetString(1), r.GetString(2), r.GetString(3), checked((int)r.GetInt64(4)), checked((int)r.GetInt64(5)), checked((int)r.GetInt64(6)), r.GetString(7), r.GetString(8), r.GetString(9), r.GetString(10), r.GetString(11), r.GetString(12), r.GetString(13), r.GetString(14), r.GetString(15), r.GetString(16), r.GetString(17), r.GetDouble(18), r.GetInt64(19)), ("$target", targetId), ("$kind", contentKind), ("$season", season), ("$episode", episode), ("$global", globalEpisode), ("$candidate", directCandidateId)), token);

    internal Task UpdateEpisodeDisplayUrlAsync(string entityId, string routeKey, string displayUrl, CancellationToken token = default) => database.WriteAsync(db =>
    {
        db.Execute("UPDATE film_video_episode_entities SET route_key=$route,display_url=$url,updated_at_ms=$now WHERE entity_id=$entity", ("$route", routeKey), ("$url", displayUrl), ("$now", DateTimeOffset.UtcNow.ToUnixTimeMilliseconds()), ("$entity", entityId));
        return true;
    }, token);

    internal Task DeleteEntityCascade(string entityId, CancellationToken token = default) => database.WriteAsync(db =>
    {
        db.Execute("DELETE FROM film_video_cache_entities WHERE entity_id=$id", ("$id", entityId));
        return true;
    }, token);

    internal Task SaveRouteEntityAsync(string routeKey, string entityId, CancellationToken token = default) => database.WriteAsync(db =>
    {
        db.Execute("INSERT INTO film_video_route_entities(route_key,entity_id,updated_at_ms) VALUES($route,$entity,$now) ON CONFLICT(route_key) DO UPDATE SET entity_id=excluded.entity_id,updated_at_ms=excluded.updated_at_ms", ("$route", routeKey), ("$entity", entityId), ("$now", DateTimeOffset.UtcNow.ToUnixTimeMilliseconds()));
        return true;
    }, token);

    private static FilmVideoCacheEntity ReadEntity(Microsoft.Data.Sqlite.SqliteDataReader r) => new(r.GetString(0), r.GetInt64(1), checked((int)r.GetInt64(2)), r.GetString(3), r.GetString(4), r.GetString(5), r.GetInt64(6), r.GetInt64(7), r.GetInt64(8));
    private static FilmVideoCacheBlock ReadBlock(Microsoft.Data.Sqlite.SqliteDataReader r) => new(r.GetString(0), r.GetInt64(1), r.GetString(2), r.GetInt64(3), r.GetBool(4), r.GetInt64(5));
}
