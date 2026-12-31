using System.Security.Cryptography;
using System.Text.Json;
using MeowFilm.Platform.Storage;

namespace MeowFilm.Capabilities;

internal sealed class NativeSearchCache(string table, int entries, long bytes)
{
    internal static readonly NativeSearchCache Music = new("cached_music_search_queries", 64, 16L << 20);
    internal static readonly NativeSearchCache Novel = new("cached_novel_search_queries", 48, 12L << 20);
    internal static long Now => DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
    internal static string Fingerprint<T>(T value) => Convert.ToHexString(SHA256.HashData(JsonSerializer.SerializeToUtf8Bytes(value)));

    internal Task OpenAsync(IStorageDatabase database, CancellationToken token) =>
        database.WriteAsync(db => { Trim(db); return true; }, token);

    internal void Expire(DatabaseSession db) =>
        db.Execute($"DELETE FROM {table} WHERE expires_at_ms <= $now", ("$now", Now));

    internal void Trim(DatabaseSession db)
    {
        Expire(db);
        db.Execute($"""
            DELETE FROM {table} WHERE rowid IN (
                SELECT id FROM (
                    SELECT rowid AS id, row_number() OVER recent AS ordinal, sum(estimated_bytes) OVER recent AS total
                    FROM {table} WINDOW recent AS (ORDER BY last_used_at_ms DESC, rowid DESC)
                ) WHERE ordinal > $entries OR total > $bytes)
            """, ("$entries", entries), ("$bytes", bytes));
    }
}
