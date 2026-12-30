using MeowFilm.Platform.Storage;

namespace MeowFilm.Capabilities.Film.PlaybackCache;

internal sealed record FilmVideoCacheEntity(string EntityId, long TotalBytes, int BlockSizeBytes,
    string HeadSha256, string TailSha256, string ContentType, long StoredBytes,
    long CreatedAtMs, long LastAccessedAtMs);
internal sealed record FilmVideoCacheBlock(string EntityId, long BlockIndex, string Filename,
    long ByteLength, bool Pinned, long LastAccessedAtMs);
internal sealed record FilmVideoCacheStats(long EntityCount, long BlockCount, long StoredBytes, long LimitBytes);

/// <summary>Typed persistence for the v1 range-block cache tables.</summary>
internal sealed class FilmVideoCacheStore(IStorageDatabase database)
{
    internal Task<FilmVideoCacheEntity?> ReadEntityAsync(string entityId, CancellationToken token = default) =>
        database.ReadAsync(db => db.TryQuerySingle("SELECT entity_id,total_bytes,block_size_bytes,head_sha256,tail_sha256,content_type,stored_bytes,created_at_ms,last_accessed_at_ms FROM film_video_cache_entities WHERE entity_id=$id",
            ReadEntity, out var value, ("$id", entityId)) ? value : null, token);

    internal Task<IReadOnlyList<FilmVideoCacheBlock>> ReadBlocksAsync(string entityId, CancellationToken token = default) =>
        database.ReadAsync(db => db.Query("SELECT entity_id,block_index,filename,byte_length,pinned,last_accessed_at_ms FROM film_video_cache_blocks WHERE entity_id=$id ORDER BY block_index",
            ReadBlock, ("$id", entityId)), token);

    internal Task SaveEntityAsync(FilmVideoCacheEntity entity, CancellationToken token = default) => database.WriteAsync(db =>
    {
        db.Execute("INSERT INTO film_video_cache_entities(entity_id,total_bytes,block_size_bytes,head_sha256,tail_sha256,content_type,stored_bytes,created_at_ms,last_accessed_at_ms) VALUES($id,$total,$block,$head,$tail,$type,$stored,$created,$access) ON CONFLICT(entity_id) DO UPDATE SET total_bytes=excluded.total_bytes,block_size_bytes=excluded.block_size_bytes,head_sha256=excluded.head_sha256,tail_sha256=excluded.tail_sha256,content_type=excluded.content_type,last_accessed_at_ms=excluded.last_accessed_at_ms",
            ("$id", entity.EntityId), ("$total", entity.TotalBytes), ("$block", entity.BlockSizeBytes), ("$head", entity.HeadSha256), ("$tail", entity.TailSha256), ("$type", entity.ContentType), ("$stored", entity.StoredBytes), ("$created", entity.CreatedAtMs), ("$access", entity.LastAccessedAtMs));
        return true;
    }, token);

    internal Task SaveBlockAsync(FilmVideoCacheBlock block, CancellationToken token = default) => database.WriteAsync(db =>
    {
        db.Execute("INSERT INTO film_video_cache_blocks(entity_id,block_index,filename,byte_length,pinned,last_accessed_at_ms) VALUES($id,$index,$file,$length,$pinned,$access) ON CONFLICT(entity_id,block_index) DO UPDATE SET filename=excluded.filename,byte_length=excluded.byte_length,pinned=excluded.pinned,last_accessed_at_ms=excluded.last_accessed_at_ms",
            ("$id", block.EntityId), ("$index", block.BlockIndex), ("$file", block.Filename), ("$length", block.ByteLength), ("$pinned", block.Pinned), ("$access", block.LastAccessedAtMs));
        db.Execute("UPDATE film_video_cache_entities SET stored_bytes=(SELECT coalesce(sum(byte_length),0) FROM film_video_cache_blocks WHERE entity_id=$id),last_accessed_at_ms=$access WHERE entity_id=$id", ("$id", block.EntityId), ("$access", block.LastAccessedAtMs));
        return true;
    }, token);

    internal Task TouchAsync(string entityId, long blockIndex, long now, CancellationToken token = default) => database.WriteAsync(db =>
    {
        db.Execute("UPDATE film_video_cache_blocks SET last_accessed_at_ms=$now WHERE entity_id=$id AND block_index=$index", ("$now", now), ("$id", entityId), ("$index", blockIndex));
        db.Execute("UPDATE film_video_cache_entities SET last_accessed_at_ms=$now WHERE entity_id=$id", ("$now", now), ("$id", entityId));
        return true;
    }, token);

    internal Task<IReadOnlyList<FilmVideoCacheBlock>> ReadEvictionCandidatesAsync(CancellationToken token = default) =>
        database.ReadAsync(db => db.Query("SELECT entity_id,block_index,filename,byte_length,pinned,last_accessed_at_ms FROM film_video_cache_blocks WHERE pinned=0 ORDER BY last_accessed_at_ms,entity_id,block_index", ReadBlock), token);

    internal Task SetWindowPinsAsync(string entityId, long firstIndex, long lastIndex, long lastBlock,
        CancellationToken token = default) => database.WriteAsync(db =>
    {
        db.Execute("UPDATE film_video_cache_blocks SET pinned=0 WHERE pinned!=0 AND entity_id!=$id", ("$id", entityId));
        db.Execute("UPDATE film_video_cache_blocks SET pinned=CASE WHEN block_index=0 OR block_index=$tail OR (block_index BETWEEN $first AND $last) THEN 1 ELSE 0 END WHERE entity_id=$id",
            ("$id", entityId), ("$tail", lastBlock), ("$first", firstIndex), ("$last", lastIndex));
        return true;
    }, token);

    internal Task ReleasePinsAsync() => database.WriteAsync(db =>
    {
        db.Execute("UPDATE film_video_cache_blocks SET pinned=0 WHERE pinned!=0");
        return true;
    }, CancellationToken.None);

    internal Task DeleteBlockAsync(FilmVideoCacheBlock block, CancellationToken token = default) => database.WriteAsync(db =>
    {
        db.Execute("DELETE FROM film_video_cache_blocks WHERE entity_id=$id AND block_index=$index", ("$id", block.EntityId), ("$index", block.BlockIndex));
        db.Execute("UPDATE film_video_cache_entities SET stored_bytes=(SELECT coalesce(sum(byte_length),0) FROM film_video_cache_blocks WHERE entity_id=$id) WHERE entity_id=$id", ("$id", block.EntityId));
        db.Execute("DELETE FROM film_video_cache_entities WHERE entity_id=$id AND stored_bytes=0 AND NOT EXISTS(SELECT 1 FROM film_video_cache_blocks WHERE entity_id=$id)", ("$id", block.EntityId));
        return true;
    }, token);

    internal Task ClearAsync(CancellationToken token = default) => database.WriteAsync(db => { db.Execute("DELETE FROM film_video_cache_entities"); return true; }, token);

    internal Task<FilmVideoCacheStats> ReadStatsAsync(long limitBytes, CancellationToken token = default) => database.ReadAsync(db =>
        db.Query("SELECT count(*),(SELECT count(*) FROM film_video_cache_blocks),coalesce(sum(stored_bytes),0) FROM film_video_cache_entities", r => new FilmVideoCacheStats(r.GetInt64(0), r.GetInt64(1), r.GetInt64(2), limitBytes))[0], token);

    internal Task SaveRouteEntityAsync(string routeKey, string entityId, CancellationToken token = default) => database.WriteAsync(db =>
    {
        db.Execute("INSERT INTO film_video_route_entities(route_key,entity_id,updated_at_ms) VALUES($route,$entity,$now) ON CONFLICT(route_key) DO UPDATE SET entity_id=excluded.entity_id,updated_at_ms=excluded.updated_at_ms", ("$route", routeKey), ("$entity", entityId), ("$now", DateTimeOffset.UtcNow.ToUnixTimeMilliseconds()));
        return true;
    }, token);

    private static FilmVideoCacheEntity ReadEntity(Microsoft.Data.Sqlite.SqliteDataReader r) => new(r.GetString(0), r.GetInt64(1), checked((int)r.GetInt64(2)), r.GetString(3), r.GetString(4), r.GetString(5), r.GetInt64(6), r.GetInt64(7), r.GetInt64(8));
    private static FilmVideoCacheBlock ReadBlock(Microsoft.Data.Sqlite.SqliteDataReader r) => new(r.GetString(0), r.GetInt64(1), r.GetString(2), r.GetInt64(3), r.GetBool(4), r.GetInt64(5));
}
