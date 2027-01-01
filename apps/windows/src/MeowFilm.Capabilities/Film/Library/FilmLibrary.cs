using MeowFilm.Platform.Storage;

namespace MeowFilm.Capabilities;

/// <summary>Native favorite rows anchored on canonical work identity. The runtime owns history, manual matches and blocks.</summary>
public sealed class FilmLibrary(IStorageDatabase database, MeowFilm.Core.Runtime.IRuntimeClient runtime) : IAsyncDisposable
{
    public const string StorageOwner = "film.playback.library";
    private readonly FilmPlaybackSession.Transport transport = new(runtime);
    private readonly SemaphoreSlim gate = new(1, 1);
    private readonly object lifecycle = new();
    private readonly TaskCompletionSource drained = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private Task? disposal;
    private int active;
    private volatile bool closed;
    public event EventHandler? Changed;
    internal event EventHandler? FavoritesChanged;
    public void NotifyFavoritesReloaded()
    {
        Changed?.Invoke(this, EventArgs.Empty);
        FavoritesChanged?.Invoke(this, EventArgs.Empty);
    }

    public async Task<IReadOnlyList<FilmCardItem>> ReadAsync(CancellationToken token = default)
    {
        Enter();
        try
        {
            await gate.WaitAsync(token).ConfigureAwait(false);
            try
            {
                Check();
                var records = await database.ReadSnapshotAsync(FilmFavoritesStore.ReadAll, token).ConfigureAwait(false);
                return records.Select(FromRecord).ToArray();
            }
            catch (StorageException error) when (error.Error == StorageError.Corrupt) { throw Corrupt(); }
            finally { gate.Release(); }
        }
        finally { Exit(); }
    }

    public async Task<bool> ContainsAsync(string targetId, CancellationToken token = default)
    {
        Enter();
        try { return await database.ReadAsync(db => FilmFavoritesStore.Contains(db, targetId), token).ConfigureAwait(false); }
        catch (StorageException error) when (error.Error == StorageError.Corrupt) { throw Corrupt(); }
        finally { Exit(); }
    }

    public async Task SetFavoriteAsync(FilmCardItem item, bool favorite, CancellationToken token = default)
    {
        ArgumentNullException.ThrowIfNull(item);
        if (item.Entry is not { } entry) throw new FilmPlaybackException("INVALID_REQUEST");
        entry.Validate();
        var record = ToRecord(item, entry, DateTimeOffset.UtcNow.ToUnixTimeMilliseconds());
        Enter();
        bool changed;
        try
        {
            await gate.WaitAsync(token).ConfigureAwait(false);
            try
            {
                Check(); token.ThrowIfCancellationRequested();
                changed = await database.WriteAsync(
                    db => FilmFavoritesStore.SetFavorite(db, record, favorite),
                    CancellationToken.None).ConfigureAwait(false);
            }
            catch (StorageException error) when (error.Error == StorageError.Corrupt) { throw Corrupt(); }
            finally { gate.Release(); }
        }
        finally { Exit(); }
        if (changed)
        {
            SyncOutboxHelper.NotifyCommitted("film_favorite", record.TargetId);
            Changed?.Invoke(this, EventArgs.Empty);
            FavoritesChanged?.Invoke(this, EventArgs.Empty);
        }
    }

    public async Task ApplyRemoteFavoriteAsync(string targetId, System.Text.Json.JsonElement? payload, bool deleted, long afterSeq = 0, bool forceOverwrite = false, CancellationToken token = default)
    {
        Enter();
        bool changed;
        try
        {
            await gate.WaitAsync(token).ConfigureAwait(false);
            try
            {
                Check(); token.ThrowIfCancellationRequested();
                if (deleted || payload is not { ValueKind: System.Text.Json.JsonValueKind.Object } obj)
                {
                    var stub = new FilmFavoriteRecord(targetId, "", "", "", "", "", "", null, null, null, null, null, null, 0, null);
                    changed = await database.WriteAsync(db =>
                    {
                        if (!forceOverwrite && SyncOutboxHelper.HasNewerOutboxInTransaction(db, "film_favorite", targetId, afterSeq))
                            return false;
                        return FilmFavoritesStore.SetFavorite(db, stub, false);
                    }, CancellationToken.None).ConfigureAwait(false);
                }
                else
                {
                    string Str(string k, string fb = "") => obj.TryGetProperty(k, out var p) && p.ValueKind == System.Text.Json.JsonValueKind.String ? p.GetString()! : fb;
                    string? OptStr(string k) => obj.TryGetProperty(k, out var p) && p.ValueKind == System.Text.Json.JsonValueKind.String ? p.GetString() : null;
                    int? OptInt(string k) => obj.TryGetProperty(k, out var p) && p.ValueKind == System.Text.Json.JsonValueKind.Number && p.TryGetInt32(out int v) ? v : null;
                    long addedAt = obj.TryGetProperty("addedAtMs", out var ap) && ap.ValueKind == System.Text.Json.JsonValueKind.Number && ap.TryGetInt64(out long a)
                        ? a : DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
                    string? tmdbKind = null, doubanKind = null, doubanId = null;
                    int? tmdbId = null;
                    if (obj.TryGetProperty("tmdb", out var tm) && tm.ValueKind == System.Text.Json.JsonValueKind.Object)
                    {
                        tmdbKind = tm.TryGetProperty("kind", out var tk) && tk.ValueKind == System.Text.Json.JsonValueKind.String ? tk.GetString() : null;
                        tmdbId = tm.TryGetProperty("id", out var ti) && ti.ValueKind == System.Text.Json.JsonValueKind.Number && ti.TryGetInt32(out int tid) ? tid : null;
                    }
                    if (obj.TryGetProperty("douban", out var dbEl) && dbEl.ValueKind == System.Text.Json.JsonValueKind.Object)
                    {
                        doubanKind = dbEl.TryGetProperty("kind", out var dk) && dk.ValueKind == System.Text.Json.JsonValueKind.String ? dk.GetString() : null;
                        doubanId = dbEl.TryGetProperty("id", out var di) && di.ValueKind == System.Text.Json.JsonValueKind.String ? di.GetString() : null;
                    }
                    FilmSiteEntryRef? siteEntry = null;
                    if (obj.TryGetProperty("siteEntry", out var se) && se.ValueKind == System.Text.Json.JsonValueKind.Object)
                    {
                        string sSourceKey = se.TryGetProperty("sourceKey", out var sk) && sk.ValueKind == System.Text.Json.JsonValueKind.String ? sk.GetString()! : "";
                        string? sInstId = se.TryGetProperty("installationId", out var si) && si.ValueKind == System.Text.Json.JsonValueKind.String ? si.GetString() : null;
                        string? sSiteKey = se.TryGetProperty("siteKey", out var ssk) && ssk.ValueKind == System.Text.Json.JsonValueKind.String ? ssk.GetString() : null;
                        string sDetailKind = se.TryGetProperty("detailIdKind", out var sdk) && sdk.ValueKind == System.Text.Json.JsonValueKind.String ? sdk.GetString()! : "text";
                        string sDetailText = se.TryGetProperty("detailIdText", out var sdt) && sdt.ValueKind == System.Text.Json.JsonValueKind.String ? sdt.GetString()! : "";
                        string sRawTitle = se.TryGetProperty("rawTitle", out var srt) && srt.ValueKind == System.Text.Json.JsonValueKind.String ? srt.GetString()! : "";
                        string sRemark = se.TryGetProperty("remark", out var srm) && srm.ValueKind == System.Text.Json.JsonValueKind.String ? srm.GetString()! : "";
                        string sPoster = se.TryGetProperty("poster", out var sps) && sps.ValueKind == System.Text.Json.JsonValueKind.String ? sps.GetString()! : "";
                        if (sSourceKey.Length > 0 && sDetailText.Length > 0)
                        {
                            System.Text.Json.JsonElement detailIdEl = sDetailKind == "number" && long.TryParse(sDetailText, out long numId)
                                ? System.Text.Json.JsonSerializer.SerializeToElement(numId)
                                : System.Text.Json.JsonSerializer.SerializeToElement(sDetailText);
                            siteEntry = new FilmSiteEntryRef(sSourceKey, sInstId, sSiteKey, detailIdEl, sRawTitle, sRemark, sPoster);
                        }
                    }
                    var record = new FilmFavoriteRecord(
                        targetId,
                        Str("keyword", Str("title", targetId)),
                        Str("title", Str("keyword", targetId)),
                        Str("poster"),
                        Str("score"),
                        Str("textBadge"),
                        Str("subtitle"),
                        OptStr("contentKind"),
                        OptInt("year"),
                        tmdbKind, tmdbId, doubanKind, doubanId,
                        addedAt,
                        siteEntry);
                    changed = await database.WriteAsync(db =>
                    {
                        if (!forceOverwrite && SyncOutboxHelper.HasNewerOutboxInTransaction(db, "film_favorite", targetId, afterSeq))
                            return false;
                        return FilmFavoritesStore.SetFavorite(db, record, true);
                    }, CancellationToken.None).ConfigureAwait(false);
                }
            }
            finally { gate.Release(); }
        }
        finally { Exit(); }
        if (changed)
        {
            Changed?.Invoke(this, EventArgs.Empty);
            FavoritesChanged?.Invoke(this, EventArgs.Empty);
        }
    }

    public async Task PruneMissingRemoteFavoritesAsync(IReadOnlySet<string> keepIds, bool respectDirty = true, CancellationToken token = default)
    {
        Enter();
        bool changed;
        try
        {
            await gate.WaitAsync(token).ConfigureAwait(false);
            try
            {
                Check();
                changed = await database.WriteAsync(db =>
                {
                    var dirty = respectDirty
                        ? db.Query("SELECT DISTINCT entity_key FROM sync_outbox_events WHERE domain='film_favorite'", r => r.GetString(0)).ToHashSet(StringComparer.Ordinal)
                        : new HashSet<string>(StringComparer.Ordinal);
                    var all = db.Query("SELECT target_id FROM film_favorites", r => r.GetString(0));
                    bool any = false;
                    foreach (var id in all)
                    {
                        if (keepIds.Contains(id) || dirty.Contains(id)) continue;
                        if (db.Execute("DELETE FROM film_favorites WHERE target_id=$id", ("$id", id)) > 0) any = true;
                    }
                    if (any) db.CommitRevision(FilmFavoritesStore.Owner, db.Revision(FilmFavoritesStore.Owner));
                    return any;
                }, CancellationToken.None).ConfigureAwait(false);
            }
            finally { gate.Release(); }
        }
        finally { Exit(); }
        if (changed)
        {
            Changed?.Invoke(this, EventArgs.Empty);
            FavoritesChanged?.Invoke(this, EventArgs.Empty);
        }
    }

    private static FilmCardItem FromRecord(FilmFavoriteRecord record)
    {
        var tmdb = record.TmdbKind is not null && record.TmdbId is { } tid ? new FilmTmdbRef(record.TmdbKind, tid) : null;
        var douban = record.DoubanKind is not null && record.DoubanId is { } did ? new FilmDoubanRef(record.DoubanKind, did) : null;
        var entry = new FilmEntry(
            record.TargetId,
            record.Keyword,
            record.Title,
            record.Subtitle,
            record.Poster,
            "",
            record.Score,
            record.TextBadge,
            "",
            record.ContentKind,
            record.Year,
            Tmdb: tmdb,
            Douban: douban, SiteEntry: record.SiteEntry);

        return new FilmCardItem(record.TargetId, record.Title, record.Poster, record.Score)
        {
            TextBadge = record.TextBadge,
            Subtitle = record.Subtitle,
            Entry = entry
        };
    }

    private static FilmFavoriteRecord ToRecord(FilmCardItem item, FilmEntry entry, long addedAtMs) =>
        new(
            entry.TargetId,
            entry.Keyword,
            item.Title.Length > 0 ? item.Title : entry.Title,
            item.Poster,
            item.Score,
            item.TextBadge,
            item.Subtitle,
            entry.Kind,
            entry.Year,
            entry.Tmdb?.Kind,
            entry.Tmdb?.Id,
            entry.Douban?.Kind,
            entry.Douban?.Id,
            addedAtMs, entry.SiteEntry);

    private void Enter()
    {
        lock (lifecycle)
        {
            if (closed) throw new FilmPlaybackException("CLOSED");
            active++;
        }
    }

    private void Exit()
    {
        lock (lifecycle)
        {
            if (--active == 0 && closed) drained.TrySetResult();
        }
    }

    private void Check() { if (closed) throw new FilmPlaybackException("CLOSED"); }
    private static FilmPlaybackException Corrupt() => new("CORRUPT_STORAGE");
    public ValueTask DisposeAsync()
    {
        lock (lifecycle)
        {
            if (disposal is not null) return new(disposal);
            closed = true;
            if (active == 0) drained.TrySetResult();
            disposal = CloseAsync();
            return new(disposal);
        }

        async Task CloseAsync()
        {
            await drained.Task.ConfigureAwait(false);
            gate.Dispose();
            Changed = null;
            FavoritesChanged = null;
            HistoryInvalidated = null;
        }
    }
    internal event EventHandler? HistoryInvalidated;
    internal void InvalidateHistory() => HistoryInvalidated?.Invoke(this, EventArgs.Empty);
    internal async Task<(FilmCardItem[] Items, System.Text.Json.JsonElement? NextCursor)> ReadHistoryCardsAsync(
        int limit,
        System.Text.Json.JsonElement? historyAfter,
        CancellationToken cancellationToken)
    {
        Enter();
        try
        {
            var response = historyAfter is { ValueKind: System.Text.Json.JsonValueKind.Object } cursor
                ? await transport.CallAsync("history.get", new { limit, historyAfter = cursor }, cancellationToken).ConfigureAwait(false)
                : await transport.CallAsync("history.get", new { limit }, cancellationToken).ConfigureAwait(false);
            var historyValue = FilmJson.Member(response, "history");
            if (historyValue.ValueKind != System.Text.Json.JsonValueKind.Array)
                throw new FilmPlaybackException("INVALID_RESPONSE");
            var rows = historyValue.EnumerateArray().ToArray();
            var items = new List<FilmCardItem>(rows.Length);
            foreach (var row in rows)
            {
                if (FilmJson.Member(row, "errorCode") is { ValueKind: System.Text.Json.JsonValueKind.String } errorCode)
                    throw new FilmPlaybackException(errorCode.GetString()!);
                if (FilmJson.Member(row, "card") is not { ValueKind: System.Text.Json.JsonValueKind.Object } cardJson)
                    throw new FilmPlaybackException("INVALID_RESPONSE");
                var entry = FilmEntry.Read(cardJson);
                items.Add(new FilmCardItem(entry.TargetId, entry.Title, entry.Poster, entry.Score)
                {
                    TextBadge = entry.TextBadge,
                    Subtitle = entry.SiteLabel,
                    Entry = entry
                });
            }
            var cursorValue = FilmJson.Member(response, "historyAfter");
            if (cursorValue.ValueKind is not (System.Text.Json.JsonValueKind.Object or System.Text.Json.JsonValueKind.Null or System.Text.Json.JsonValueKind.Undefined))
                throw new FilmPlaybackException("INVALID_RESPONSE");
            System.Text.Json.JsonElement? nextCursor = cursorValue.ValueKind == System.Text.Json.JsonValueKind.Object
                ? cursorValue.Clone()
                : null;
            return (items.ToArray(), nextCursor);
        }
        finally { Exit(); }
    }

    internal async Task ClearHistoryAsync(CancellationToken cancellationToken)
    {
        Enter();
        try
        {
            var response = await transport.CallAsync("library.remove", new { kind = "history" }, cancellationToken).ConfigureAwait(false);
            if (FilmJson.Member(response, "removed").ValueKind != System.Text.Json.JsonValueKind.True)
                throw new FilmPlaybackException("INVALID_RESPONSE");
            HistoryInvalidated?.Invoke(this, EventArgs.Empty);
        }
        finally { Exit(); }
    }

}
