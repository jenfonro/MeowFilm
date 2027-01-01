using System.Text;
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
    private const int CacheMaxEntries = 48;
    private const long CacheMaxBytes = 12L << 20;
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
            var groupedVariables = new Dictionary<(string Inst, string Url), List<TypedValueNodes.NodeRow>>();
            foreach (var (inst, url, row) in db.Query($"""
                SELECT installation_id,book_url,node_id,parent_id,prop_key,item_index,kind,bool_value,int_value,real_value,text_value
                FROM {Variables} WHERE {Match} ORDER BY installation_id, book_url, node_id
                """, r => (Inst: r.GetString(0), Url: r.GetString(1), Row: TypedValueNodes.ReadRow(r, 2)), key))
            {
                var bookKey = (inst, url);
                if (!groupedVariables.TryGetValue(bookKey, out var list))
                {
                    list = [];
                    groupedVariables[bookKey] = list;
                }
                list.Add(row);
            }
            var variableByBook = new Dictionary<(string Inst, string Url), JsonElement>(groupedVariables.Count);
            foreach (var (bookKey, list) in groupedVariables)
            {
                var decoded = TypedValueNodes.Decode(list);
                if (decoded is null || decoded.Kind != StorageValueKind.Object)
                    throw new StorageException(StorageError.Corrupt);
                variableByBook[bookKey] = StorageValueJson.ToJsonElement(decoded).GetProperty("variable");
            }
            var books = db.Query($"""
                SELECT installation_id,source_revision,book_url,name,author,cover_url,intro,toc_url,latest_chapter_title,kind_text,word_count
                FROM cached_novel_search_books WHERE {Match} ORDER BY position
                """, r =>
                {
                    string inst = r.GetString(0);
                    string url = r.GetString(2);
                    var book = new NovelBook(inst, r.GetInt64(1), url, r.GetString(3), r.GetString(4),
                        r.GetString(5), r.GetString(6), r.GetString(7), r.GetString(8),
                        JsonSerializer.SerializeToElement(new { kind = r.GetString(9), wordCount = r.GetString(10) }));
                    return variableByBook.TryGetValue((inst, url), out var variable) ? book.WithVariable(variable) : book;
                }, key).ToArray();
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
        await PublishAsync(_ =>
        {
            knownSourceIdentities.Clear();
            foreach (var book in cached.Candidates)
                knownSourceIdentities.Add(book.SourceIdentity);
            return cached;
        });
        return true;
    }

    private Task SavePageAsync(NovelSearchSourceState state, IReadOnlyList<NovelBook> additions, CancellationToken token)
    {
        return database.WriteAsync(db =>
        {
            (string, object?)[] key = [("$q", Query), ("$f", fingerprint)];
            (string, object?)[] sourceKey = [.. key, ("$id", state.Source.InstallationId)];
            long now = NativeSearchCache.Now;
            long expires = now + 1800000;
            bool isNewQuery = db.Execute($"""
                UPDATE cached_novel_search_queries
                SET updated_at_ms=$now, last_used_at_ms=$now, expires_at_ms=$expires
                WHERE {Match}
                """, [.. key, ("$now", now), ("$expires", expires)]) == 0;
            if (isNewQuery)
            {
                db.Execute("INSERT INTO cached_novel_search_queries VALUES($q,$f,$now,$now,$expires,0)",
                    [.. key, ("$now", now), ("$expires", expires)]);
            }

            bool clearedOldSource = false;
            if (state.Page == 1)
                clearedOldSource = db.Execute($"DELETE FROM cached_novel_search_sources WHERE {Match} AND installation_id=$id", sourceKey) > 0;

            bool insertedSource = db.Execute($"""
                UPDATE cached_novel_search_sources
                SET next_page=$next, has_more=$more, completed=1, error_code=NULL
                WHERE {Match} AND installation_id=$id
                """, [.. sourceKey, ("$next", state.Page + 1), ("$more", state.CanLoadMore)]) == 0;
            if (insertedSource)
            {
                db.Execute("INSERT INTO cached_novel_search_sources VALUES($q,$f,$id,$revision,$next,$more,1,NULL)",
                    [.. sourceKey, ("$revision", state.Source.Revision), ("$next", state.Page + 1), ("$more", state.CanLoadMore)]);
            }

            int keyPrefixBytes = Encoding.UTF8.GetByteCount(Query)
                + Encoding.UTF8.GetByteCount(fingerprint)
                + Encoding.UTF8.GetByteCount(state.Source.InstallationId);
            long deltaBytes = insertedSource ? keyPrefixBytes + 48 : 0;

            int position = db.Scalar<int>($"SELECT count(*) FROM cached_novel_search_books WHERE {Match} AND installation_id=$id", sourceKey);
            foreach (var book in additions)
            {
                string Field(string name) => book.Data.ValueKind == JsonValueKind.Object ? NovelJson.Text(book.Data, name) : "";
                string kind = Field("kind");
                string wordCount = Field("wordCount");
                db.Execute("""
                    INSERT INTO cached_novel_search_books VALUES(
                        $q,$f,$id,$url,$position,$revision,$name,$author,$cover,$intro,$toc,$latest,$kind,$words)
                    """, [.. sourceKey, ("$url", book.BookUrl), ("$position", position++),
                        ("$revision", book.Revision), ("$name", book.Name), ("$author", book.Author), ("$cover", book.CoverUrl),
                        ("$intro", book.Intro), ("$toc", book.TocUrl), ("$latest", book.LatestChapterTitle),
                        ("$kind", kind), ("$words", wordCount)]);
                deltaBytes += keyPrefixBytes
                    + Encoding.UTF8.GetByteCount(book.BookUrl)
                    + Encoding.UTF8.GetByteCount(book.Name)
                    + Encoding.UTF8.GetByteCount(book.Author)
                    + Encoding.UTF8.GetByteCount(book.CoverUrl)
                    + Encoding.UTF8.GetByteCount(book.Intro)
                    + Encoding.UTF8.GetByteCount(book.TocUrl)
                    + Encoding.UTF8.GetByteCount(book.LatestChapterTitle)
                    + Encoding.UTF8.GetByteCount(kind)
                    + Encoding.UTF8.GetByteCount(wordCount)
                    + 16;
                if (book.Variable is { } variable)
                {
                    var storageValue = StorageValue.FromObject([new("variable", StorageValueJson.FromJsonElement(variable))]);
                    TypedValueNodes.Replace(db, Variables, BookKey(book), storageValue);
                    deltaBytes += keyPrefixBytes + Encoding.UTF8.GetByteCount(book.BookUrl) + storageValue.EstimateBytes() + 48;
                }
            }

            if (clearedOldSource)
            {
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
            }
            else if (deltaBytes > 0)
            {
                db.Execute($"UPDATE cached_novel_search_queries SET estimated_bytes = estimated_bytes + $delta WHERE {Match}",
                    [.. key, ("$delta", deltaBytes)]);
            }

            bool needsTrim = isNewQuery;
            if (!needsTrim && (deltaBytes > 0 || clearedOldSource))
            {
                var stats = db.TryQuerySingle(
                    "SELECT count(*), coalesce(sum(estimated_bytes), 0) FROM cached_novel_search_queries",
                    r => (Count: r.GetInt32(0), Bytes: r.GetInt64(1)), out var s)
                    ? s : (Count: 0, Bytes: 0L);
                needsTrim = stats.Count > CacheMaxEntries || stats.Bytes > CacheMaxBytes;
            }
            if (needsTrim)
                NativeSearchCache.Novel.Trim(db);
            return true;
        }, token);
    }
}
