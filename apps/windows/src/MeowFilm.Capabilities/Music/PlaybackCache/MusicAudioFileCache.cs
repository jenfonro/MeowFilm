using System.IO;
using System.Text.Json.Serialization;
using Microsoft.Win32.SafeHandles;
using MeowFilm.Capabilities.Library;
using MeowFilm.Audio;
using MeowFilm.Core.Media;
using MeowFilm.Platform.Storage;

namespace MeowFilm.Capabilities.PlaybackCache;

internal sealed record AudioFileReceipt(
    bool Ok,
    string Url,
    IReadOnlyDictionary<string, string> Headers,
    long? ExpiresAt,
    AudioFileInfoRecord Info);

internal sealed record MusicAudioFileCacheStats(
    [property: JsonPropertyName("entryCount")] int EntryCount,
    [property: JsonPropertyName("totalDiskBytes")] long TotalDiskBytes,
    [property: JsonPropertyName("pendingDeleteCount")] int PendingDeleteCount,
    [property: JsonPropertyName("pendingDeleteBytes")] long PendingDeleteBytes,
    [property: JsonPropertyName("activeReadLeases")] int ActiveReadLeases,
    [property: JsonPropertyName("activeTemporaries")] int ActiveTemporaries,
    [property: JsonPropertyName("capacityBytes")] long CapacityBytes,
    [property: JsonPropertyName("closed")] bool Closed,
    [property: JsonPropertyName("rootPath")] string RootPath);

/// <summary>
/// Evictable local playback audio cache (2 GiB, 30-day TTL), aligned with iOS:
/// - Multi-dimensional key Hash(scope, song, signature) isolates distinct sources/qualities.
/// - Atomic .part -> .audio commit prevents truncated files on crash.
/// - Active read leases defer unlink until playback finishes.
/// - File opens verify size without scanning the cache directory.
/// </summary>
internal sealed partial class MusicAudioFileCache : IAsyncDisposable
{
    internal const string StorageOwner = "music.playback-files.v1";
    internal const long Capacity = 2L * 1024 * 1024 * 1024, Ttl = 30L * 86400000;

    internal static string ScriptSignature(string installation, string platform, string recording, string quality) =>
        MusicRules.CanonicalTupleHash(installation, platform, recording, quality);

    private readonly string root;
    private readonly IStorageDatabase database;
    private readonly CancellationTokenSource lifetime = new();
    private readonly object stateGate = new();
    private readonly Dictionary<string, int> activeReadLeases = new(StringComparer.Ordinal);
    private readonly Dictionary<string, long> pendingDeletes = new(StringComparer.Ordinal);
    private readonly HashSet<string> activeTemporaries = new(StringComparer.Ordinal);
    private readonly Dictionary<string, PreparedFile> activeByKey = new(StringComparer.Ordinal);
    private readonly Dictionary<PreparedFile, CancellationTokenSource> activeTransfers = new(ReferenceEqualityComparer.Instance);
    private readonly Dictionary<PreparedFile, long> reservedBytes = new(ReferenceEqualityComparer.Instance);
    private Task clearing = Task.CompletedTask;
    private bool closed, startupSwept;
    private int activeOperations;
    private TaskCompletionSource operationsDrained = CompletedOperations();
    private Task? disposal;

    private static TaskCompletionSource CompletedOperations()
    {
        var tcs = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        tcs.SetResult();
        return tcs;
    }

    private bool TryEnterOperation()
    {
        lock (stateGate)
        {
            if (closed) return false;
            if (activeOperations++ == 0)
                operationsDrained = new(TaskCreationOptions.RunContinuationsAsynchronously);
            return true;
        }
    }

    private void LeaveOperation()
    {
        lock (stateGate) if (--activeOperations == 0) operationsDrained.TrySetResult();
    }
    private sealed class Entry(string file, long size, string signature, long confirmedAt,
        AudioFileInfoRecord info)
    {
        internal string File { get; } = file;
        internal long Size { get; } = size;
        internal string Signature { get; } = signature;
        internal long ConfirmedAt { get; } = confirmedAt;
        internal AudioFileInfoRecord Info { get; } = info;
    }

    internal readonly record struct PlaybackConfirmation(long ConfirmedAt, AudioStreamInfo Stream, double DurationSeconds);

    internal sealed partial class PreparedFile : IDisposable
    {
        internal readonly string Scope, Song, Signature, ResourceKey;
        internal readonly AudioFileReceipt Receipt;
        internal readonly bool Speculative;
        internal readonly bool IsOfficial;
        internal readonly string? Platform;
        private readonly MusicAudioFileCache owner;

        internal PreparedFile(MusicAudioFileCache owner, string scope, string song, string signature,
            AudioFileReceipt receipt, CancellationToken token, CancellationToken ownerToken, bool speculative)
        {
            this.owner = owner;
            Scope = scope; Song = song; Signature = signature;
            ResourceKey = Key(scope, song, signature);
            Receipt = receipt; Speculative = speculative;
            IsOfficial = receipt.Info.Kind == "official";
            Platform = receipt.Info.Platform;
            Cancellation = ownerToken.CanBeCanceled
                ? CancellationTokenSource.CreateLinkedTokenSource(token, ownerToken)
                : CancellationTokenSource.CreateLinkedTokenSource(token);
            SourceToken = Cancellation.Token;
        }

        internal AudioFileInfoRecord? VerifiedReceipt { get; private set; }
        internal void AcceptReceipt(AudioFileInfoRecord value) => VerifiedReceipt = value;
        internal readonly CancellationTokenSource Cancellation;
        internal readonly CancellationToken SourceToken;
        internal readonly TaskCompletionSource<PlaybackConfirmation?> Played = new(TaskCreationOptions.RunContinuationsAsynchronously);
        internal readonly TaskCompletionSource Completion = new(TaskCreationOptions.RunContinuationsAsynchronously);
        internal Task Work => Completion.Task;
        private int disposed;
        private bool releaseRequested;
        private TaskCompletionSource releaseSignal = new(TaskCreationOptions.RunContinuationsAsynchronously);

        internal bool Attach()
        {
            lock (bytesGate)
            {
                if (disposed != 0 || resourcesDisposed || workFinished || committing || published ||
                    Played.Task.IsCompletedSuccessfully && Played.Task.Result is null) return false;
                releaseRequested = false;
                releaseSignal = new(TaskCreationOptions.RunContinuationsAsynchronously);
                return true;
            }
        }

        internal async Task<PlaybackConfirmation?> WaitForPlaybackConfirmationAsync(CancellationToken token)
        {
            while (true)
            {
                Task<PlaybackConfirmation?> played;
                Task? release = null;
                lock (bytesGate)
                {
                    played = Played.Task;
                    if (!played.IsCompleted)
                    {
                        if (releaseRequested)
                        {
                            Played.TrySetResult(null);
                            played = Played.Task;
                        }
                        else release = releaseSignal.Task;
                    }
                }
                if (played.IsCompleted) return await played.ConfigureAwait(false);
                await Task.WhenAny(played, release!).WaitAsync(token).ConfigureAwait(false);
            }
        }

        internal void ConfirmPlayed(long timestamp, AudioStreamInfo? stream, double durationSeconds)
        {
            if (timestamp <= 0 || stream is not { } s || string.IsNullOrEmpty(s.Codec) ||
                s.SampleRate <= 0 || s.Channels <= 0 ||
                !double.IsFinite(durationSeconds) || durationSeconds <= 0)
                return;
            lock (bytesGate) Played.TrySetResult(new PlaybackConfirmation(timestamp, s, durationSeconds));
        }

        internal void CancelPlaybackConfirmation()
        {
            lock (bytesGate) Played.TrySetResult(null);
        }

        internal bool Matches(string scope, string song, string signature) =>
            !Cancellation.IsCancellationRequested && Scope == scope && Song == song && Signature == signature;

        internal void MovePartToFinal(string sourcePath, string destinationPath)
        {
            lock (bytesGate)
            {
                File.Move(sourcePath, destinationPath, overwrite: false);
                path = destinationPath;
                committing = true;
            }
        }

        internal async Task<INativeMediaReadLease?> OpenAsync(CancellationToken token)
        {
            var source = await Available.Task.WaitAsync(token).ConfigureAwait(false);
            if (source is null) { CheckSource(); return null; }
            token.ThrowIfCancellationRequested();
            FileStream? stream = null;
            string? lateLease = null;
            bool readerAcquired = false;
            bool handedOff = false;
            try
            {
                lock (bytesGate)
                {
                    if (resourcesDisposed || path is null)
                        return null;
                    stream = new FileStream(path, FileMode.Open, FileAccess.Read,
                        FileShare.ReadWrite | FileShare.Delete, 0, FileOptions.RandomAccess);
                    readers++;
                    readerAcquired = true;
                    if (published && publishedName is not null && leasedFinalName is null)
                        lateLease = publishedName;
                }
                if (lateLease is not null)
                {
                    owner.AcquireReadLease(lateLease);
                    bool keepLease = false;
                    lock (bytesGate)
                    {
                        if (readers > 0 && leasedFinalName is null)
                        {
                            leasedFinalName = lateLease;
                            keepLease = true;
                        }
                    }
                    if (!keepLease) owner.ReleaseReadLease(lateLease);
                }
                token.ThrowIfCancellationRequested();
                var lease = new GrowingReadLease(this, stream, source.Value.Length, owner.lifetime.Token);
                stream = null;
                handedOff = true;
                return lease;
            }
            catch (OperationCanceledException) { throw; }
            catch (Exception e) when (OptionalFileFailure(e)) { return null; }
            finally
            {
                if (stream is not null) await stream.DisposeAsync().ConfigureAwait(false);
                if (readerAcquired && !handedOff)
                {
                    lock (bytesGate) readers--;
                    CleanupRetiredFile();
                }
            }
        }

        public void Dispose()
        {
            lock (bytesGate)
            {
                if (!Speculative && !workFinished && !owner.closed)
                {
                    releaseRequested = true;
                    releaseSignal.TrySetResult();
                    return;
                }
                if (Interlocked.Exchange(ref disposed, 1) != 0) return;
                if (Speculative) Cancellation.Cancel();
            }
            if (Speculative) Played.TrySetResult(null);
            Pulse();
            CleanupRetiredFile();
        }
    }

    internal PreparedFile Prepare(string scope, string song, string signature, AudioFileReceipt receipt,
        Func<bool> isCurrent, CancellationToken token, bool speculative = true)
    {
        var key = Key(scope, song, signature);
        PreparedFile? previousToCancel = null;
        PreparedFile prepared;
        Task clearDrain;
        lock (stateGate)
        {
            if (closed)
            {
                prepared = new PreparedFile(this, scope, song, signature, receipt, token, CancellationToken.None, speculative);
                prepared.Cancellation.Cancel();
                prepared.FinishWork();
                prepared.Completion.TrySetResult();
                return prepared;
            }
            if (activeByKey.TryGetValue(key, out var existing))
            {
                if (speculative && !existing.Cancellation.IsCancellationRequested)
                {
                    // Avoid duplicate speculative work for a key already in flight.
                    prepared = new PreparedFile(this, scope, song, signature, receipt, token, CancellationToken.None, speculative);
                    prepared.Cancellation.Cancel();
                    prepared.FinishWork();
                    prepared.Completion.TrySetResult();
                    return prepared;
                }
                if (!speculative && !existing.Speculative && !existing.Cancellation.IsCancellationRequested && existing.Attach())
                    return existing;
                if (!speculative) previousToCancel = existing;
            }
            clearDrain = clearing;
            prepared = new PreparedFile(this, scope, song, signature, receipt, token, lifetime.Token, speculative);
            activeByKey[key] = prepared;
            if (activeOperations++ == 0)
                operationsDrained = new(TaskCreationOptions.RunContinuationsAsynchronously);
        }
        previousToCancel?.Dispose();
        _ = StoreAsync(scope, song, signature, receipt, isCurrent, prepared.SourceToken, prepared,
            clearDrain, previousToCancel?.Work ?? Task.CompletedTask);
        return prepared;
    }

    internal MusicAudioFileCache(string root, IStorageDatabase database)
    {
        this.root = Path.GetFullPath(root);
        this.database = database;
    }

    private static long Now => DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
    private static string Key(string scope, string song, string signature) =>
        MusicRules.CanonicalTupleHash(scope, song, signature);

    private static bool LowerHex32(string value) =>
        value.Length == 32 && value.All(c => c is >= '0' and <= '9' or >= 'a' and <= 'f');

    private static bool ValidCommittedName(string name) =>
        name.Length == 38 && name.EndsWith(".audio", StringComparison.Ordinal) && LowerHex32(name[..32]);

    private static bool ValidPartName(string name) =>
        name.Length == 37 && name.EndsWith(".part", StringComparison.Ordinal) && LowerHex32(name[..32]);

    private void EnsureRoot() => Directory.CreateDirectory(root);

    private string FilePath(string name)
    {
        if (!ValidCommittedName(name) && !ValidPartName(name))
            throw new IOException("CACHE_INVALID_NAME");
        EnsureRoot();
        return Path.Combine(root, name);
    }

    private void AcquireReadLease(string fileName)
    {
        lock (stateGate)
            activeReadLeases[fileName] = activeReadLeases.GetValueOrDefault(fileName) + 1;
    }

    private void ReleaseReadLease(string fileName)
    {
        bool shouldDelete = false;
        lock (stateGate)
        {
            if (!activeReadLeases.TryGetValue(fileName, out int count)) return;
            if (count <= 1)
            {
                activeReadLeases.Remove(fileName);
                shouldDelete = pendingDeletes.Remove(fileName);
            }
            else
            {
                activeReadLeases[fileName] = count - 1;
            }
        }
        if (shouldDelete) TryDeleteFile(fileName);
    }

    private void DeleteOrDefer(string fileName, long fileSize)
    {
        if (!ValidCommittedName(fileName) && !ValidPartName(fileName)) return;
        bool deferred = false;
        lock (stateGate)
        {
            if (activeReadLeases.GetValueOrDefault(fileName) > 0)
            {
                pendingDeletes[fileName] = Math.Max(pendingDeletes.GetValueOrDefault(fileName), fileSize);
                deferred = true;
            }
            else
            {
                pendingDeletes.Remove(fileName);
            }
        }
        if (!deferred) TryDeleteFile(fileName);
    }

    private void RegisterTemporary(string fileName)
    {
        lock (stateGate) activeTemporaries.Add(fileName);
    }

    private void UnregisterTemporary(string fileName)
    {
        lock (stateGate) activeTemporaries.Remove(fileName);
    }

    private void ReleaseReservation(PreparedFile prepared)
    {
        lock (stateGate) reservedBytes.Remove(prepared);
    }

    private bool IsProtectedFile(string fileName)
    {
        lock (stateGate)
            return activeReadLeases.ContainsKey(fileName) || pendingDeletes.ContainsKey(fileName) ||
                   activeTemporaries.Contains(fileName);
    }

    private long DeferredDeleteBytes()
    {
        lock (stateGate)
        {
            long sum = 0;
            foreach (var v in pendingDeletes.Values) sum += v;
            return sum;
        }
    }

    private static bool Accepted(Entry entry, string signature, long now)
    {
        if (entry.Signature != signature || entry.ConfirmedAt <= 0) return false;
        long ttl = entry.ConfirmedAt > long.MaxValue - Ttl ? long.MaxValue : entry.ConfirmedAt + Ttl;
        return ttl > now;
    }

    private async Task<Dictionary<string, Entry>> Read(CancellationToken token, string? key = null, string? song = null)
    {
        return await database.ReadSnapshotAsync(db =>
        {
            var entries = new Dictionary<string, Entry>(StringComparer.Ordinal);
            IReadOnlyList<AudioFileCacheRecord> rows;
            if (key is not null) rows = AudioFileCacheStore.ReadOne(db, key) is { } one ? [one] : [];
            else if (song is not null) rows = AudioFileCacheStore.ReadBySong(db, song);
            else rows = [];
            foreach (var record in rows)
            {
                if (!ValidCommittedName(record.FileName) ||
                    record.FileSize is <= 0 or > Capacity || record.ConfirmedAt <= 0 ||
                    record.Duration is not { } duration || !double.IsFinite(duration) || duration <= 0)
                    continue;
                entries[record.ResourceKey] = new Entry(record.FileName, record.FileSize,
                    record.Signature, record.ConfirmedAt, record.Info);
            }
            return entries;
        }, token).ConfigureAwait(false);

    }

    internal async Task<ReadLease?> OpenAsync(string scope, string song, string signature, CancellationToken token)
    {
        if (string.IsNullOrEmpty(scope) || string.IsNullOrEmpty(song) || string.IsNullOrEmpty(signature) || !TryEnterOperation()) return null;
        FileStream? file = null;
        string? leasedFile = null;
        try
        {
            string key = Key(scope, song, signature);
            var entries = await Read(token, key: key).ConfigureAwait(false);
            if (!entries.TryGetValue(key, out var entry) || !Accepted(entry, signature, Now)) return null;
            AcquireReadLease(entry.File);
            leasedFile = entry.File;
            string path = FilePath(entry.File);
            if (!File.Exists(path))
            {
                ReleaseReadLease(leasedFile); leasedFile = null;
                await EraseCoreAsync(scope, song, signature, entry.File, token).ConfigureAwait(false);
                return null;
            }
            file = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read | FileShare.Delete, 65536, FileOptions.RandomAccess);
            if (file.Length != entry.Size || file.Length is <= 0 or > Capacity)
            {
                await file.DisposeAsync(); file = null;
                ReleaseReadLease(leasedFile); leasedFile = null;
                await EraseCoreAsync(scope, song, signature, entry.File, token).ConfigureAwait(false);
                return null;
            }
            var lease = new ReadLease(this, leasedFile, file, lifetime.Token);
            file = null;
            leasedFile = null;
            return lease;
        }
        catch (OperationCanceledException) { throw; }
        catch (Exception e) when (OptionalFileFailure(e))
        { token.ThrowIfCancellationRequested(); return null; }
        finally
        {
            if (file is not null) await file.DisposeAsync();
            if (leasedFile is not null) ReleaseReadLease(leasedFile);
            LeaveOperation();
        }
    }

    internal sealed record SongCacheHit(INativeMediaReadLease Lease, AudioFileInfoRecord Info,
        string Scope, string Signature, string? FileName, PreparedFile? Prepared = null);

    private static string EffectiveQuality(AudioFileInfoRecord info) =>
        info.ActualQuality is { Length: > 0 } actual ? actual
        : info.Quality is { Length: > 0 } quality ? quality
        : info.RequestedQuality ?? "";

    internal async Task<SongCacheHit?> TryOpenBestForSongAsync(string song, MusicQualityPolicyRecord policy,
        Func<AudioFileInfoRecord, Task<bool>> isAuthorized, CancellationToken token)
    {
        if (string.IsNullOrEmpty(song) || !TryEnterOperation()) return null;
        try
        {
            PreparedFile[] pending;
            lock (stateGate)
                pending = activeByKey.Values
                    .Where(item => item.Song == song && !item.Speculative && !item.Cancellation.IsCancellationRequested && !item.Detached)
                    .ToArray();
            var candidates = pending
                .Select(item => (Item: item, Info: item.VerifiedReceipt ?? item.Receipt.Info))
                .Select(x => (x.Item, x.Info, Quality: EffectiveQuality(x.Info)))
                .OrderBy(x => MusicQualityPolicy.CachePriority(x.Quality, policy))
                .ToArray();
            foreach (var candidate in candidates)
            {
                var item = candidate.Item;
                if (!await isAuthorized(candidate.Info).ConfigureAwait(false)) continue;
                if (item.IsCommitting)
                {
                    try { await item.Work.WaitAsync(token).ConfigureAwait(false); }
                    catch (Exception) when (!token.IsCancellationRequested) { }
                    continue;
                }
                if (!item.Attach())
                {
                    if (item.IsCommitting)
                    {
                        try { await item.Work.WaitAsync(token).ConfigureAwait(false); }
                        catch (Exception) when (!token.IsCancellationRequested) { }
                    }
                    continue;
                }
                INativeMediaReadLease? lease;
                try
                {
                    lease = await item.OpenAsync(token).ConfigureAwait(false);
                }
                catch
                {
                    item.Dispose();
                    throw;
                }
                if (lease is not null)
                    return new(lease, item.VerifiedReceipt ?? candidate.Info, item.Scope, item.Signature, null, item);
                item.Dispose();
                if (item.IsCommitting)
                {
                    try { await item.Work.WaitAsync(token).ConfigureAwait(false); }
                    catch (Exception) when (!token.IsCancellationRequested) { }
                }
            }
            var rows = await database.ReadSnapshotAsync(db => AudioFileCacheStore.ReadBySong(db, song), token).ConfigureAwait(false);
            foreach (var candidate in rows
                         .Select(row => (Row: row, Quality: EffectiveQuality(row.Info)))
                         .OrderBy(x => MusicQualityPolicy.CachePriority(x.Quality, policy))
                         .ThenByDescending(x => x.Row.ConfirmedAt))
            {
                var row = candidate.Row;
                if (row.Info.Scope is not { Length: > 0 } scope) continue;
                if (!await isAuthorized(row.Info).ConfigureAwait(false)) continue;
                var opened = await OpenAsync(scope, song, row.Signature, token).ConfigureAwait(false);
                if (opened is not null) return new(opened, row.Info, scope, row.Signature, opened.FileName, null);
            }
            return null;
        }
        finally { LeaveOperation(); }
    }

    internal async Task<string?> ReadLatestVerifiedQualityAsync(string song, MusicQualityPolicyRecord policy,
        Func<AudioFileInfoRecord, Task<bool>> isAuthorized, CancellationToken token)
    {
        if (string.IsNullOrEmpty(song) || !TryEnterOperation()) return null;
        try
        {
            var entries = await Read(token, song: song).ConfigureAwait(false);
            long now = Now;
            foreach (var entry in entries.Values
                         .Where(entry => Accepted(entry, entry.Signature, now) &&
                             entry.Info.QualityVerified == true &&
                             entry.Info.ActualQuality is { Length: > 0 })
                         .OrderBy(entry => MusicQualityPolicy.CachePriority(entry.Info.ActualQuality!, policy))
                         .ThenByDescending(entry => entry.ConfirmedAt))
            {
                token.ThrowIfCancellationRequested();
                string filePath = FilePath(entry.File);
                if (!File.Exists(filePath)) continue;
                long actualLength;
                try { actualLength = new FileInfo(filePath).Length; }
                catch (Exception e) when (OptionalFileFailure(e)) { continue; }
                if (actualLength != entry.Size || actualLength is <= 0 or > Capacity) continue;
                if (!await isAuthorized(entry.Info).ConfigureAwait(false)) continue;
                return entry.Info.ActualQuality;
            }
            return null;
        }
        catch (OperationCanceledException) { throw; }
        catch (Exception e) when (OptionalFileFailure(e))
        {
            token.ThrowIfCancellationRequested();
            return null;
        }
        finally { LeaveOperation(); }
    }

    internal async Task<AudioFileInfoRecord[]> ReadScriptHistoryAsync(string song, CancellationToken token)
    {
        if (string.IsNullOrEmpty(song) || !TryEnterOperation()) return [];
        try
        {
            var entries = await Read(token, song: song).ConfigureAwait(false);
            return entries.Values.Where(entry => entry.Info.Kind == "script" &&
                entry.Info.SongId == song && Accepted(entry, entry.Signature, Now) &&
                File.Exists(FilePath(entry.File))).OrderByDescending(entry => entry.ConfirmedAt)
                .Select(entry => entry.Info).ToArray();
        }
        catch (OperationCanceledException) { throw; }
        catch (Exception e) when (OptionalFileFailure(e))
        { token.ThrowIfCancellationRequested(); return []; }
        finally { LeaveOperation(); }
    }

    internal async Task TouchAsync(string scope, string song, string signature, CancellationToken token)
    {
        if (string.IsNullOrEmpty(scope) || string.IsNullOrEmpty(song) || string.IsNullOrEmpty(signature) || !TryEnterOperation()) return;
        try
        {
            try
            {
                string key = Key(scope, song, signature);
                long now = Now;
                long expired = now - Ttl;
                await database.WriteAsync(db =>
                {
                    int changed = db.Execute("""
                        UPDATE windows_music_audio_files
                        SET confirmed_at_ms=$now
                        WHERE resource_key=$key AND signature=$sig AND confirmed_at_ms>$expired AND confirmed_at_ms<$now
                        """, ("$now", now), ("$key", key), ("$sig", signature), ("$expired", expired));
                    if (changed > 0) db.CommitRevision(StorageOwner, db.Revision(StorageOwner));
                    db.Execute("UPDATE cached_music_lyrics SET updated_at_ms=$now WHERE song_id=$song AND updated_at_ms<$now",
                        ("$now", now), ("$song", song));
                    return changed;
                }, token).ConfigureAwait(false);
            }
            catch (OperationCanceledException) { throw; }
        }
        finally { LeaveOperation(); }
    }

    internal async Task EraseFailedAsync(string scope, string song, string signature, string fileName)
    {
        if (!TryEnterOperation()) return;
        try { await EraseCoreAsync(scope, song, signature, fileName, CancellationToken.None).ConfigureAwait(false); }
        finally { LeaveOperation(); }
    }

    private async Task EraseCoreAsync(string scope, string song, string signature, string? expectedFileName, CancellationToken token)
    {
        string key = Key(scope, song, signature);
        var removed = await database.WriteAsync(db =>
        {
            string where = "resource_key=$key AND signature=$sig";
            (string Name, object? Value)[] parameters = [("$key", key), ("$sig", signature)];
            if (expectedFileName is not null)
            {
                where += " AND file_name=$file";
                parameters = [.. parameters, ("$file", expectedFileName)];
            }
            var rows = db.Query($"SELECT file_name,file_size FROM windows_music_audio_files WHERE {where}",
                row => (File: row.GetString(0), Size: row.GetInt64(1)), parameters);
            if (db.Execute($"DELETE FROM windows_music_audio_files WHERE {where}", parameters) > 0)
            {
                if (!db.Query("SELECT 1 FROM windows_music_audio_files WHERE info_song_id=$song LIMIT 1", row => row.GetInt32(0), ("$song", song)).Any())
                    db.Execute("DELETE FROM cached_music_lyrics WHERE song_id=$song", ("$song", song));
                db.CommitRevision(StorageOwner, db.Revision(StorageOwner));
            }
            return rows;
        }, token).ConfigureAwait(false);
        foreach (var item in removed) DeleteOrDefer(item.File, item.Size);
    }

    private async Task StoreAsync(string scope, string song, string signature, AudioFileReceipt receipt,
        Func<bool> isCurrent, CancellationToken token, PreparedFile prepared, Task clearDrain, Task previousDrain)
    {
        Exception? failure = null;
        try
        {
            await clearDrain.ConfigureAwait(false);
            await previousDrain.ConfigureAwait(false);
            token.ThrowIfCancellationRequested();
            await StoreCoreAsync(scope, song, signature, receipt, isCurrent, token, prepared).ConfigureAwait(false);
        }
        catch (OperationCanceledException) { prepared.SourceFailed(new OperationCanceledException(token)); }
        catch (Exception error) { failure = error; prepared.SourceFailed(error); }
        finally
        {
            lock (stateGate)
            {
                if (activeByKey.TryGetValue(prepared.ResourceKey, out var current) && ReferenceEquals(current, prepared))
                    activeByKey.Remove(prepared.ResourceKey);
            }
            prepared.FinishWork();
            if (failure is null) prepared.Completion.TrySetResult();
            else prepared.Completion.TrySetException(failure);
            LeaveOperation();
        }
    }

    private async Task StoreCoreAsync(string scope, string song, string signature, AudioFileReceipt receipt,
        Func<bool> isCurrent, CancellationToken token, PreparedFile prepared)
    {
        if (string.IsNullOrEmpty(scope) || string.IsNullOrEmpty(song) || string.IsNullOrEmpty(signature) ||
            !Uri.TryCreate(receipt.Url, UriKind.Absolute, out var mediaUri) || mediaUri.Scheme is not ("http" or "https"))
            return;
        var info = receipt.Info;
        long expectedSize = info.Size is >= 0 ? info.Size.Value : 0;
        bool full = info.Full != false;
        if (expectedSize > Capacity || receipt.ExpiresAt is { } urlExpiry && urlExpiry <= Now)
            return;

        string? fileId = null;
        string? partFileName = null;
        string? partPath = null;
        string? committedFileName = null;
        long committedFileSize = 0;
        SafeFileHandle? partHandle = null;
        using var deadline = CancellationTokenSource.CreateLinkedTokenSource(token);
        try
        {
            lock (stateGate)
            {
                if (closed) return;
                activeTransfers[prepared] = deadline;
            }
            long confirmed = Now;
            var ct = deadline.Token;
            ct.ThrowIfCancellationRequested();
            deadline.CancelAfter(TimeSpan.FromMinutes(30));
            if (prepared.Speculative && !isCurrent()) return;

            EnsureRoot();
            long maximum = await PruneAsync(expectedSize > 0 ? expectedSize : Capacity / 16, prepared, ct).ConfigureAwait(false);
            if (maximum <= 0 || expectedSize > maximum) return;
            // Stage downloads to a .part file so crashes never leave truncated .audio files.
            fileId = Guid.NewGuid().ToString("N");
            partFileName = fileId + ".part";
            string localPartPath = FilePath(partFileName);
            partPath = localPartPath;
            RegisterTemporary(partFileName);
            var headers = receipt.Headers.Count > 0
                ? new Dictionary<string, string>(receipt.Headers, StringComparer.OrdinalIgnoreCase)
                : new Dictionary<string, string>();
            var handle = File.OpenHandle(localPartPath, FileMode.Create, FileAccess.ReadWrite,
                FileShare.ReadWrite | FileShare.Delete, FileOptions.Asynchronous | FileOptions.RandomAccess);
            partHandle = handle;
            prepared.BeginTransfer();
            long size;
            await using (var output = new PartWriteStream(handle))
            {
                size = await NativeHttpMediaTransfer.CopyCompleteAsync(mediaUri,
                    headers, output, maximum, null, ct,
                    prepared.ReceivedBytes,
                    metadata => prepared.BeginFile(localPartPath, handle, mediaUri, headers, metadata)).ConfigureAwait(false);
            }
            await prepared.StopRangesAsync().ConfigureAwait(false);
            handle.Dispose();
            partHandle = null;
            prepared.CompleteBody(size);

            if (!full || partPath is null || fileId is null || partFileName is null) return;
            if ((prepared.Speculative && !isCurrent()) || prepared.Detached) return;

            if (!prepared.IsComplete) throw new PlaybackException(PlaybackError.HttpTruncated);
            long length = prepared.TotalLength;

            deadline.CancelAfter(prepared.Speculative ? TimeSpan.FromSeconds(120) : Timeout.InfiniteTimeSpan);
            var confirmation = await prepared.WaitForPlaybackConfirmationAsync(ct).ConfigureAwait(false);
            if (confirmation is not { ConfirmedAt: > 0 } played) return;
            confirmed = played.ConfirmedAt;
            double duration = played.DurationSeconds;
            if (!double.IsFinite(duration) || duration <= 0) return;
            ct.ThrowIfCancellationRequested();
            if ((prepared.Speculative && !isCurrent()) || prepared.Detached) return;

            var storedInfo = SafeInfo(MeowFilm.Capabilities.MusicAudioQualityClassifier.ApplyMeasured(
                info with { Duration = duration, Size = length }, played.Stream, length, duration, "decoded_stream"));
            prepared.AcceptReceipt(storedInfo);


            {
                ct.ThrowIfCancellationRequested();
                if ((prepared.Speculative && !isCurrent()) || prepared.Detached)
                    return;

                // Atomically commit .part -> .audio before publishing index row.
                string finalName = fileId + ".audio";
                string finalPath = FilePath(finalName);
                RegisterTemporary(finalName);
                bool movedToFinal = false;
                try
                {
                    prepared.MovePartToFinal(partPath, finalPath);
                    movedToFinal = true;
                }
                finally
                {
                    if (!movedToFinal) UnregisterTemporary(finalName);
                }
                committedFileName = finalName;
                committedFileSize = length;
                UnregisterTemporary(partFileName);
                partFileName = null;

                string key = Key(scope, song, signature);
                var row = new AudioFileCacheRecord(key, finalName, length, signature, confirmed, duration, storedInfo);

                var previous = await database.WriteAsync(db =>
                {
                    var expectedRev = db.Revision(StorageOwner);
                    (string File, long Size)? prev = db.TryQuerySingle(
                        "SELECT file_name,file_size FROM windows_music_audio_files WHERE resource_key=$key",
                        r => (r.GetString(0), r.GetInt64(1)), out var existingRow, ("$key", key))
                        ? existingRow : null;
                    AudioFileCacheStore.Save(db, key, row);
                    db.CommitRevision(StorageOwner, expectedRev);
                    return prev;
                }, ct, commit: commit =>
                {
                    if (ct.IsCancellationRequested || (prepared.Speculative && !isCurrent()) || prepared.Detached)
                        throw new OperationCanceledException(ct);
                    commit();
                }).ConfigureAwait(false);

                committedFileName = null;
                committedFileSize = 0;
                prepared.Published(finalPath, finalName);
                UnregisterTemporary(finalName);
                if (previous is { } old) DeleteOrDefer(old.File, old.Size);
            }
        }
        catch (OperationCanceledException) { prepared.SourceFailed(new OperationCanceledException(token)); }
        catch (Exception e) when (OptionalFileFailure(e) || e is PlaybackException or
            InvalidOperationException or FormatException or OverflowException or KeyNotFoundException)
        { prepared.SourceFailed(e); }
        finally
        {
            await prepared.StopRangesAsync().ConfigureAwait(false);
            if (partHandle is not null)
            {
                partHandle.Dispose();
                partHandle = null;
            }
            if (partFileName is not null && !prepared.KeepsFile)
            {
                UnregisterTemporary(partFileName);
                TryDeleteFile(partFileName);
            }
            bool deferCommittedCleanup = false;
            if (committedFileName is not null)
            {
                if (prepared.HasReaders || !prepared.TryClaimUnpublishedPath(out _))
                {
                    deferCommittedCleanup = true;
                }
                else
                {
                    UnregisterTemporary(committedFileName);
                    DeleteOrDefer(committedFileName, committedFileSize);
                }
            }
            lock (stateGate)
            {
                if ((partFileName is null || !prepared.KeepsFile) && !deferCommittedCleanup)
                    reservedBytes.Remove(prepared);
                if (activeTransfers.TryGetValue(prepared, out var currentDeadline) && ReferenceEquals(currentDeadline, deadline))
                    activeTransfers.Remove(prepared);
            }
        }
    }

    /// <summary>Clears cached audio after cancelling and draining progressive transfers.</summary>
    internal Task ClearAsync(CancellationToken token) => ClearFilesAsync(false, null, token);

    internal Task ClearOfficialAsync(string? platform, CancellationToken token) => ClearFilesAsync(true, platform, token);

    private async Task ClearFilesAsync(bool officialOnly, string? platform, CancellationToken token)
    {
        token.ThrowIfCancellationRequested();
        if (!TryEnterOperation()) return;
        PreparedFile[] transfers;
        Task previousClear;
        var done = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        lock (stateGate)
        {
            previousClear = clearing;
            transfers = activeByKey.Values.Concat(activeTransfers.Keys).Distinct()
                .Where(prepared => !officialOnly || (prepared.IsOfficial &&
                    (platform is null || string.Equals(prepared.Platform, platform, StringComparison.Ordinal))))
                .ToArray();
            clearing = done.Task;
        }
        try
        {
            foreach (var transfer in transfers)
            {
                if (transfer.Speculative) transfer.Dispose();
                else
                {
                    transfer.Detached = true;
                    lock (stateGate)
                        if (activeByKey.TryGetValue(transfer.ResourceKey, out var current) && ReferenceEquals(current, transfer))
                            activeByKey.Remove(transfer.ResourceKey);
                    transfer.CancelPlaybackConfirmation();
                    transfer.Pulse();
                }
            }
            await previousClear.ConfigureAwait(false);
            await Task.WhenAll(transfers.Where(transfer => transfer.Speculative).Select(transfer => transfer.Work)).ConfigureAwait(false);
            var rows = await database.WriteAsync(db =>
            {
                IReadOnlyList<(string FileName, long FileSize)> items = officialOnly
                    ? (platform is null
                        ? AudioFileCacheStore.ReadOfficialFiles(db)
                        : db.Query("SELECT file_name,file_size FROM windows_music_audio_files WHERE info_kind='official' AND info_platform=$platform",
                            row => (FileName: row.GetString(0), FileSize: row.GetInt64(1)),
                            ("$platform", platform)))
                    : db.Query("SELECT file_name,file_size FROM windows_music_audio_files",
                        row => (FileName: row.GetString(0), FileSize: row.GetInt64(1)));
                if (officialOnly)
                {
                    if (platform is null) AudioFileCacheStore.DeleteOfficial(db);
                    else db.Execute("DELETE FROM windows_music_audio_files WHERE info_kind='official' AND info_platform=$platform", ("$platform", platform));
                }
                else
                {
                    db.Execute("DELETE FROM windows_music_audio_files");
                    db.Execute("DELETE FROM cached_music_lyrics");
                }
                db.CommitRevision(StorageOwner, db.Revision(StorageOwner));
                return items;
            }, token).ConfigureAwait(false);
            foreach (var item in rows) DeleteOrDefer(item.FileName, item.FileSize);
            if (!officialOnly && Directory.Exists(root))
                foreach (var entry in Directory.EnumerateFileSystemEntries(root))
                {
                    token.ThrowIfCancellationRequested();
                    if (IsProtectedFile(Path.GetFileName(entry))) continue;
                    if (Directory.Exists(entry)) TryDeleteDirectory(entry);
                    else TryDeletePath(entry);
                }
        }
        finally { done.TrySetResult(); LeaveOperation(); }
    }

    internal async Task<MusicAudioFileCacheStats> GetStatsAsync(CancellationToken token = default)
    {
        if (!TryEnterOperation())
            return new MusicAudioFileCacheStats(0, 0, 0, 0, 0, 0, Capacity, true, root);
        try
        {
            int leaseCount, pendingCount, tempCount;
            long pendingBytes;
            lock (stateGate)
            {
                leaseCount = activeReadLeases.Values.Sum();
                pendingCount = pendingDeletes.Count;
                pendingBytes = pendingDeletes.Values.Sum();
                tempCount = activeTemporaries.Count;
            }
            var stats = await database.ReadSnapshotAsync(AudioFileCacheStore.ReadStats, token).ConfigureAwait(false);
            int count = stats.Count;
            long totalDiskBytes = 0;
            if (Directory.Exists(root))
            {
                try
                {
                    foreach (var path in Directory.EnumerateFiles(root))
                    {
                        try { totalDiskBytes += new FileInfo(path).Length; }
                        catch (IOException) { }
                        catch (UnauthorizedAccessException) { }
                    }
                }
                catch (IOException) { }
                catch (UnauthorizedAccessException) { }
            }
            return new MusicAudioFileCacheStats(
                EntryCount: count,
                TotalDiskBytes: totalDiskBytes,
                PendingDeleteCount: pendingCount,
                PendingDeleteBytes: pendingBytes,
                ActiveReadLeases: leaseCount,
                ActiveTemporaries: tempCount,
                CapacityBytes: Capacity,
                Closed: false,
                RootPath: root);
        }
        finally { LeaveOperation(); }
    }

    private static AudioFileInfoRecord SafeInfo(AudioFileInfoRecord info) =>
        info.Kind == "script"
            ? info with { Generation = null, QualityPolicySignature = null, Delivery = null }
            : info with { InstallationId = null, ProviderName = null };

    private async Task<long> PruneAsync(long requiredBytes, PreparedFile prepared, CancellationToken token)
    {
        long now = Now;
        long deferredBytes = DeferredDeleteBytes();
        var (deletedRows, available, retainedFiles) = await database.WriteAsync(db =>
        {
            var summaries = AudioFileCacheStore.ReadSummaries(db);
            var alive = new List<(string Key, string FileName, long FileSize)>(summaries.Count);
            var toDelete = new List<(string Key, string FileName, long FileSize)>();
            long reservations;
            lock (stateGate) reservations = reservedBytes.Values.Sum();
            long used = deferredBytes + reservations;
            foreach (var item in summaries)
            {
                bool valid = item.ConfirmedAtMs > 0 &&
                    (item.ConfirmedAtMs > long.MaxValue - Ttl ? long.MaxValue : item.ConfirmedAtMs + Ttl) > now &&
                    item.FileSize is > 0 and <= Capacity;
                if (!valid && !IsProtectedFile(item.FileName))
                {
                    toDelete.Add((item.Key, item.FileName, item.FileSize));
                    continue;
                }
                alive.Add((item.Key, item.FileName, item.FileSize));
                used += item.FileSize;
            }
            var retained = new HashSet<string>(StringComparer.Ordinal);
            long retainedSize = 0;
            foreach (var item in alive)
            {
                if (used > Capacity - requiredBytes && !IsProtectedFile(item.FileName))
                {
                    used -= item.FileSize;
                    toDelete.Add(item);
                }
                else
                {
                    retained.Add(item.FileName);
                    retainedSize += item.FileSize;
                }
            }
            if (toDelete.Count > 0)
            {
                var affectedSongs = toDelete.SelectMany(item => db.Query("SELECT DISTINCT info_song_id FROM windows_music_audio_files WHERE resource_key=$key",
                    row => row.GetString(0), ("$key", item.Key))).Distinct(StringComparer.Ordinal).ToArray();
                foreach (var item in toDelete)
                    db.Execute("DELETE FROM windows_music_audio_files WHERE resource_key=$key", ("$key", item.Key));
                foreach (var songId in affectedSongs)
                    if (!db.Query("SELECT 1 FROM windows_music_audio_files WHERE info_song_id=$song LIMIT 1", row => row.GetInt32(0), ("$song", songId)).Any())
                        db.Execute("DELETE FROM cached_music_lyrics WHERE song_id=$song", ("$song", songId));
                db.CommitRevision(StorageOwner, db.Revision(StorageOwner));
            }
            long budget = Capacity - retainedSize - deferredBytes - reservations;
            if (budget > 0 && requiredBytes <= budget)
            {
                long reserved = prepared.Receipt.Info.Size is > 0 ? requiredBytes : budget;
                lock (stateGate) reservedBytes[prepared] = reserved;
                budget = reserved;
            }
            else budget = 0;
            return (toDelete, budget, retained);
        }, token, commit: commit =>
        {
            token.ThrowIfCancellationRequested();
            commit();
        }).ConfigureAwait(false);

        foreach (var item in deletedRows)
            DeleteOrDefer(item.FileName, item.FileSize);
        bool sweep;
        lock (stateGate) { sweep = !startupSwept; if (sweep) startupSwept = true; }
        if (sweep && Directory.Exists(root))
            foreach (var path in Directory.EnumerateFiles(root))
            {
                token.ThrowIfCancellationRequested();
                string name = Path.GetFileName(path);
                if (!IsProtectedFile(name) && !retainedFiles.Contains(name)) TryDeletePath(path);
            }

        return available;
    }

    private void TryDeleteFile(string fileName) => TryDeletePath(Path.Combine(root, fileName));

    private static void TryDeletePath(string path)
    {
        try { if (File.Exists(path)) File.Delete(path); }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { }
    }

    private static void TryDeleteDirectory(string path)
    {
        try { if (Directory.Exists(path)) Directory.Delete(path, recursive: true); }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { }
    }

    private static bool OptionalFileFailure(Exception e) => e is IOException or UnauthorizedAccessException;

    private sealed class PartWriteStream(SafeFileHandle handle) : Stream
    {
        private long position;
        public override bool CanRead => false;
        public override bool CanSeek => false;
        public override bool CanWrite => true;
        public override long Length => position;
        public override long Position { get => position; set => throw new NotSupportedException(); }
        public override void Flush() { }
        public override Task FlushAsync(CancellationToken cancellationToken) => Task.CompletedTask;
        public override int Read(byte[] buffer, int offset, int count) => throw new NotSupportedException();
        public override long Seek(long offset, SeekOrigin origin) => throw new NotSupportedException();
        public override void SetLength(long value) => throw new NotSupportedException();
        public override void Write(byte[] buffer, int offset, int count) =>
            WriteAsync(buffer.AsMemory(offset, count), CancellationToken.None).AsTask().GetAwaiter().GetResult();
        public override async ValueTask WriteAsync(ReadOnlyMemory<byte> buffer, CancellationToken cancellationToken = default)
        {
            if (buffer.IsEmpty) return;
            await RandomAccess.WriteAsync(handle, buffer, position, cancellationToken).ConfigureAwait(false);
            position += buffer.Length;
        }
    }

    public ValueTask DisposeAsync()
    {
        lock (stateGate)
        {
            closed = true;
            var waitOps = operationsDrained.Task;
            return new(disposal ??= DisposeCoreAsync(waitOps));
        }
    }

    private async Task DisposeCoreAsync(Task waitOps)
    {
        try { lifetime.Cancel(); } catch (ObjectDisposedException) { }
        CancellationTokenSource[] activeCts;
        CancellationTokenSource[] queuedCts;
        lock (stateGate)
        {
            activeCts = activeTransfers.Values.ToArray();
            queuedCts = activeByKey.Values.Select(p => p.Cancellation).ToArray();
        }
        foreach (var cts in activeCts)
            try { cts.Cancel(); } catch (ObjectDisposedException) { }
        foreach (var cts in queuedCts)
            try { cts.Cancel(); } catch (ObjectDisposedException) { }

        await waitOps.ConfigureAwait(false);
        lock (stateGate)
        {
            activeTransfers.Clear();
            reservedBytes.Clear();
            activeByKey.Clear();
            activeReadLeases.Clear();
            pendingDeletes.Clear();
            activeTemporaries.Clear();
        }
        lifetime.Dispose();
    }

    internal sealed class ReadLease(MusicAudioFileCache owner, string fileName, FileStream file,
        CancellationToken revoked) : INativeMediaReadLease
    {
        private int released;
        internal string FileName => fileName;
        public Stream Content => file;
        public long Length => file.Length;
        public CancellationToken Revoked => revoked;
        public async ValueTask DisposeAsync()
        {
            if (Interlocked.Exchange(ref released, 1) != 0) return;
            try { await file.DisposeAsync().ConfigureAwait(false); }
            finally { owner.ReleaseReadLease(fileName); }
        }
    }
}
