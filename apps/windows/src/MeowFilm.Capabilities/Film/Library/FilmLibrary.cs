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
