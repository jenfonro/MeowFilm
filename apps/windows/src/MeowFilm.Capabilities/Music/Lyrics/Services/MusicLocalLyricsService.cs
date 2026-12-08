using MeowFilm.Platform.Storage;

namespace MeowFilm.Capabilities.Library;

public sealed class MusicLocalLyricsService(IStorageDatabase database, MusicSongService songs, MusicQueueService queue)
{
    private const string scope = "local";
    public event Action? LocalLyricsChanged;
    private Task<T> ReadAsync<T>(Func<DatabaseSession, T> read, CancellationToken token) => database.ReadSnapshotAsync(read, token);
    private async Task<T> WriteAsync<T>(Func<DatabaseSession, (T Result, bool Mutate)> write, CancellationToken token, Action? onCommitted = null, Action<Action>? commit = null)
    {
        var saved = await database.WriteAsync(write, token, commit).ConfigureAwait(false);
        if (saved.Mutate) onCommitted?.Invoke();
        return saved.Result;
    }
    private static void InvokeSafe(Action? listeners) => listeners?.Invoke();

    private static bool LocalLyricsEqual(MusicLyricLineRecord[] a, MusicLyricLineRecord[] b)
    {
        if (a.Length != b.Length) return false;
        for (int i = 0; i < a.Length; i++)
        {
            var la = a[i]; var lb = b[i];
            if (BitConverter.DoubleToInt64Bits(la.TimeSec) != BitConverter.DoubleToInt64Bits(lb.TimeSec) ||
                la.Text != lb.Text ||
                la.Translation != lb.Translation ||
                la.Romanization != lb.Romanization ||
                !MusicStorageModelHelpers.NullableDoubleEqual(la.EndSec, lb.EndSec) ||
                la.Words.Length != lb.Words.Length)
                return false;
            for (int j = 0; j < la.Words.Length; j++)
            {
                var wa = la.Words[j]; var wb = lb.Words[j];
                if (BitConverter.DoubleToInt64Bits(wa.TimeSec) != BitConverter.DoubleToInt64Bits(wb.TimeSec) ||
                    wa.Text != wb.Text ||
                    BitConverter.DoubleToInt64Bits(wa.DurationSec) != BitConverter.DoubleToInt64Bits(wb.DurationSec) ||
                    !MusicStorageModelHelpers.NullableDoubleEqual(wa.OffsetSec, wb.OffsetSec))
                    return false;
            }
        }
        return true;
    }

    public Task<MusicLyricLookupResult> GetLocalLyricsAsync(MusicSongRecord song, CancellationToken cancellationToken = default) =>
        ReadAsync(doc =>
        {
            string key = song.SongId;
            var existingSummary = MusicSettingsStore.ReadLocalLyricSummaries(doc, scope, key);
            if (!(MusicSettingsStore.ReadOnlineSettings(doc, scope)?.LyricsEnabled ?? true))
                return new MusicLyricLookupResult("disabled", [], Available: existingSummary.Count > 0);
            if (existingSummary.Count == 0)
                return new MusicLyricLookupResult("none", [], Available: false);
            var selected = MusicSettingsStore.ReadLocalLyric(doc, scope, key);
            return selected is null
                ? new MusicLyricLookupResult("none", [], Available: false)
                : new MusicLyricLookupResult("local", selected.Lines, Available: true);
        }, cancellationToken);

    public async Task<bool> SaveLocalLyricsAsync(MusicSongRecord song, string text, CancellationToken cancellationToken = default)
    {
        await RequireCurrentLyricSong(song.SongId, cancellationToken).ConfigureAwait(false);
        Action rollback = static () => { };
        return await WriteAsync(doc =>
        {
            try
            {
                string key = song.SongId;
                var adopted = songs.AdoptInTransaction(doc, [song], durable: true);
                rollback = adopted.Rollback;
                MusicRules.Require(text is { Length: > 0 } && !text.Any(c => c < 32 && c is not ('\r' or '\n' or '\t')),
                    "INVALID_LYRIC_RESPONSE");
                var lines = MusicLyricTiming.ParseLinesRecord(text, duration: song.Duration ?? 0);
                MusicRules.Require(lines.Length > 0, "INVALID_LYRIC_RESPONSE");
                string contentHash = MusicRules.HashText(text);
                var existing = MusicSettingsStore.ReadLocalLyric(doc, scope, key);
                if (existing is not null && existing.ContentHash == contentHash && LocalLyricsEqual(existing.Lines, lines))
                    return (true, false);

                int ordinal = existing?.Ordinal ?? NextLocalLyricOrdinal(doc);
                var next = new MusicLocalLyricRecord(key, ordinal, contentHash, lines);
                MusicSettingsStore.ApplyLocalLyricMutation(doc, scope, new MusicLocalLyricMutation(key, next, ordinal));
                return (true, true);
            }
            catch { rollback(); throw; }
        }, cancellationToken, onCommitted: () => InvokeSafe(LocalLyricsChanged), commit: commit =>
        {
            try { commit(); }
            catch { rollback(); throw; }
        }).ConfigureAwait(false);
    }

    public Task<bool> RemoveLocalLyricsAsync(MusicSongRecord song, CancellationToken cancellationToken = default) =>
        WriteAsync(doc =>
        {
            string key = song.SongId;
            var existingSummary = MusicSettingsStore.ReadLocalLyricSummaries(doc, scope, key);
            if (existingSummary.Count == 0)
                return (false, false);
            MusicSettingsStore.ApplyLocalLyricMutation(doc, scope, new MusicLocalLyricMutation(key, null, existingSummary[0].Ordinal));
            return (true, true);
        }, cancellationToken, onCommitted: () => InvokeSafe(LocalLyricsChanged));

    private static int NextLocalLyricOrdinal(DatabaseSession doc)
    {
        var all = MusicSettingsStore.ReadLocalLyricSummaries(doc, scope);
        return all.Count == 0 ? 0 : all.Max(r => r.Ordinal) + 1;
    }

    private async Task RequireCurrentLyricSong(string key, CancellationToken cancellationToken)
    {
        var current = await queue.ReadQueueAsync(cancellationToken).ConfigureAwait(false);
        var entry = current.Entries.FirstOrDefault(row => row.EntryId == current.CurrentId);
        MusicRules.Require(entry is not null && entry.SongId == key, "TARGET_CHANGED");
    }
}
