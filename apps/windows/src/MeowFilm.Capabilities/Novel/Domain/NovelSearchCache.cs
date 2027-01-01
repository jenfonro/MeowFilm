using System.Text.Json;
using MeowFilm.Platform.Storage;

namespace MeowFilm.Capabilities;

public sealed partial class NovelSearch
{
    private readonly IStorageDatabase database;
    private readonly string fingerprint;
    private readonly bool refresh;
    private const string Match = "query_text=$q AND sources_fingerprint=$f";
    private const string Variables = "cached_novel_search_book_variables";
    private (string, object)[] BookKey(NovelBook book) =>
        [("query_text", Query), ("sources_fingerprint", fingerprint), ("installation_id", book.InstallationId), ("book_url", book.BookUrl)];
    private static string Fingerprint(IReadOnlyList<NovelSource> sources, IReadOnlyList<NovelSearchCleanRule> rules) =>
        NativeSearchCache.Fingerprint(new { sources = sources.Select(source => new { source.InstallationId, source.Revision, source.CanSearch }), rules });

    private async Task<bool> RestoreAsync(CancellationToken token)
    {
        var cached = await database.WriteAsync<NovelSearchSnapshot?>(db =>
        {
            NativeSearchCache.Novel.Expire(db);
            (string, object?)[] key = [("$q", Query), ("$f", fingerprint)];
            if (db.Execute($"UPDATE cached_novel_search_queries SET last_used_at_ms=$now WHERE {Match}",
                [.. key, ("$now", NativeSearchCache.Now)]) == 0) return null;
            var cursors = db.Query($"""
                SELECT installation_id,next_page,has_more,completed FROM cached_novel_search_sources WHERE {Match}
                """, r => (Id: r.GetString(0), Page: r.GetInt32(1) - 1, More: r.GetBool(2), Completed: r.GetBool(3)), key)
                .ToDictionary(cursor => cursor.Id, StringComparer.Ordinal);
            var books = db.Query($"""
                SELECT installation_id,source_revision,book_url,name,author,cover_url,intro,toc_url,latest_chapter_title,kind_text,word_count
                FROM cached_novel_search_books WHERE {Match} ORDER BY position
                """, r => new NovelBook(r.GetString(0), r.GetInt64(1), r.GetString(2), r.GetString(3), r.GetString(4),
                    r.GetString(5), r.GetString(6), r.GetString(7), r.GetString(8),
                    JsonSerializer.SerializeToElement(new { kind = r.GetString(9), wordCount = r.GetString(10) })), key)
                .Select(book => TypedValueNodes.ReadObject(db, Variables, BookKey(book)) is { } fields
                    ? book.WithVariable(StorageValueJson.ToJsonElement(fields).GetProperty("variable")) : book).ToArray();
            var states = Sources.Select(source =>
            {
                if (!cursors.TryGetValue(source.InstallationId, out var cursor))
                    return new NovelSearchSourceState(source, NovelSearchSourcePhase.Queued, 0, true);
                return new NovelSearchSourceState(source,
                    cursor.Completed ? NovelSearchSourcePhase.Completed : NovelSearchSourcePhase.Queued, cursor.Page, cursor.More);
            }).ToArray();
            return new(books, states, true, null);
        }, token);
        if (cached is null) return false;
        await PublishAsync(_ => cached);
        return true;
    }

    private Task SavePageAsync(NovelSearchSourceState state, IReadOnlyList<NovelBook> candidates, CancellationToken token)
    {
        return database.WriteAsync(db =>
        {
            NativeSearchCache.Novel.Expire(db);
            (string, object?)[] key = [("$q", Query), ("$f", fingerprint)];
            (string, object?)[] sourceKey = [.. key, ("$id", state.Source.InstallationId)];
            long now = NativeSearchCache.Now;
            db.Execute("""
                INSERT INTO cached_novel_search_queries VALUES($q,$f,$now,$now,$expires,0)
                ON CONFLICT(query_text,sources_fingerprint) DO UPDATE SET
                    updated_at_ms=excluded.updated_at_ms, last_used_at_ms=excluded.last_used_at_ms,
                    expires_at_ms=excluded.expires_at_ms
                """, [.. key, ("$now", now), ("$expires", now + 1800000)]);
            if (state.Page == 1)
                db.Execute($"DELETE FROM cached_novel_search_sources WHERE {Match} AND installation_id=$id", sourceKey);
            db.Execute("""
                INSERT INTO cached_novel_search_sources VALUES($q,$f,$id,$revision,$next,$more,1,NULL)
                ON CONFLICT(query_text,sources_fingerprint,installation_id) DO UPDATE SET
                    next_page=excluded.next_page, has_more=excluded.has_more, completed=1, error_code=NULL
                """, [.. sourceKey, ("$revision", state.Source.Revision), ("$next", state.Page + 1), ("$more", state.CanLoadMore)]);
            int persisted = db.Scalar<int>($"SELECT count(*) FROM cached_novel_search_books WHERE {Match} AND installation_id=$id", sourceKey);
            for (int position = 0; position < candidates.Count; position++)
            {
                var book = candidates[position];
                if (book.InstallationId != state.Source.InstallationId) continue;
                if (persisted > 0) { persisted--; continue; }
                string Field(string name) => book.Data.ValueKind == JsonValueKind.Object ? NovelJson.Text(book.Data, name) : "";
                db.Execute("""
                    INSERT INTO cached_novel_search_books VALUES(
                        $q,$f,$id,$url,$position,$revision,$name,$author,$cover,$intro,$toc,$latest,$kind,$words)
                    """, [.. sourceKey, ("$url", book.BookUrl), ("$position", position),
                        ("$revision", book.Revision), ("$name", book.Name), ("$author", book.Author), ("$cover", book.CoverUrl),
                        ("$intro", book.Intro), ("$toc", book.TocUrl), ("$latest", book.LatestChapterTitle),
                        ("$kind", Field("kind")), ("$words", Field("wordCount"))]);
                if (book.Variable is { } variable)
                    TypedValueNodes.Replace(db, Variables, BookKey(book),
                        StorageValue.FromObject([new("variable", StorageValueJson.FromJsonElement(variable))]));
            }
            db.Execute($"""
                UPDATE cached_novel_search_queries SET estimated_bytes=(
                    SELECT coalesce(sum(length(CAST(query_text || sources_fingerprint || installation_id AS BLOB))+48),0)
                    FROM cached_novel_search_sources WHERE {Match}
                )+(
                    SELECT coalesce(sum(length(CAST(query_text || sources_fingerprint || installation_id || book_url ||
                        name || author || cover_url || intro || toc_url || latest_chapter_title || kind_text || word_count AS BLOB))+16),0)
                    FROM cached_novel_search_books WHERE {Match}
                )+(
                    SELECT coalesce(sum(length(CAST(query_text || sources_fingerprint || installation_id || book_url ||
                        kind || coalesce(prop_key,'') || coalesce(text_value,'') AS BLOB))+48),0)
                    FROM {Variables} WHERE {Match}
                ) WHERE {Match}
                """, key);
            NativeSearchCache.Novel.Trim(db);
            return true;
        }, token);
    }
}
