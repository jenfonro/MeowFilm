using System.Text.Json;
using MeowFilm.Core;
using MeowFilm.Desktop;
using MeowFilm.Desktop.Artwork;
using MeowFilm.Platform.Storage;

namespace MeowFilm.AppHost;

public sealed record AppCacheLimitSettings(int ImageCacheLimitMb, int FilmVideoCacheLimitMb, int? ExplicitFilmVideoMemoryBufferMb);

public sealed class AppCachePreferences(IStorageDatabase database) : AppSettingsOwner<AppCacheLimitSettings>, IDesktopCachePreferences
{
    public const string StorageOwner = "app.cache";
    public const int DefaultFilmVideoMemoryBufferMb = 512;
    public const int MinFilmVideoMemoryBufferMb = 32;
    public const int MaxFilmVideoMemoryBufferMb = 4096;
    private StorageRevision storageRevision = StorageRevision.Empty;
    private SQLiteArtworkDiskStore? diskStore;
    private ArtworkService? globalArtwork;
    private Func<int, Task>? updateFilmVideoLimit;
    private Func<CancellationToken, Task>? clearFilmVideoCache;
    private Action<bool, int>? updateBufferPolicy;
    private Task filmVideoCacheReady = Task.CompletedTask;

    public int ImageCacheLimitMb { get; private set; }
    public int FilmVideoCacheLimitMb { get; private set; } = 1024;
    public int FilmVideoMemoryBufferMb => ExplicitFilmVideoMemoryBufferMb ?? DefaultFilmVideoMemoryBufferMb;
    public int? ExplicitFilmVideoMemoryBufferMb { get; private set; }
    public long LimitBytes => ImageCacheLimitMb <= 0 ? 0L : ImageCacheLimitMb * 1024L * 1024L;
    public async Task LoadAsync()
    {
        await base.LoadAsync();
        updateBufferPolicy?.Invoke(FilmVideoCacheLimitMb > 0, FilmVideoMemoryBufferMb);
    }

    public void AttachStores(SQLiteArtworkDiskStore diskStore, ArtworkService globalArtwork)
    {
        ArgumentNullException.ThrowIfNull(diskStore);
        ArgumentNullException.ThrowIfNull(globalArtwork);
        this.diskStore = diskStore;
        this.globalArtwork = globalArtwork;
    }

    public void AttachFilmVideoCache(Func<int, Task> updateFilmVideoLimit, Func<CancellationToken, Task> clearFilmVideoCache)
    {
        ArgumentNullException.ThrowIfNull(updateFilmVideoLimit);
        ArgumentNullException.ThrowIfNull(clearFilmVideoCache);
        this.updateFilmVideoLimit = updateFilmVideoLimit;
        this.clearFilmVideoCache = clearFilmVideoCache;
        filmVideoCacheReady = updateFilmVideoLimit(FilmVideoCacheLimitMb);
    }

    protected override async Task<AppCacheLimitSettings> ReadAsync()
    {
        var (saved, revision) = await database.ReadSnapshotAsync(db =>
        {
            var values = db.TryQuerySingle(
                "SELECT image_cache_limit_mb,film_video_cache_limit_mb,film_video_memory_buffer_mb FROM app_cache_settings WHERE singleton=1",
                row => new AppCacheLimitSettings(row.GetInt32(0), row.GetInt32(1), row.GetNullableInt32(2)), out var rowValues)
                ? rowValues : null;
            return (values, db.Revision(StorageOwner));
        });
        storageRevision = revision;
        var value = saved ?? new AppCacheLimitSettings(0, 1024, null);
        if (value.ImageCacheLimitMb is < 0 or > 1048576 || value.FilmVideoCacheLimitMb is < 0 or > 1048576 || value.ExplicitFilmVideoMemoryBufferMb is int buffer && buffer is < MinFilmVideoMemoryBufferMb or > MaxFilmVideoMemoryBufferMb)
            throw new StorageException(StorageError.Corrupt);
        return value;
    }

    protected override void Apply(AppCacheLimitSettings value)
    {
        if (ImageCacheLimitMb != value.ImageCacheLimitMb)
        {
            ImageCacheLimitMb = value.ImageCacheLimitMb;
            Notify(nameof(ImageCacheLimitMb));
        }
        if (ExplicitFilmVideoMemoryBufferMb != value.ExplicitFilmVideoMemoryBufferMb)
        {
            ExplicitFilmVideoMemoryBufferMb = value.ExplicitFilmVideoMemoryBufferMb;
            Notify(nameof(FilmVideoMemoryBufferMb));
        }
        if (FilmVideoCacheLimitMb != value.FilmVideoCacheLimitMb)
        {
            FilmVideoCacheLimitMb = value.FilmVideoCacheLimitMb;
            Notify(nameof(FilmVideoCacheLimitMb));
        }
    }

    public Task SaveImageCacheLimitAsync(int limitMb) => SaveLimitAsync(limitMb, filmVideo: false);
    public Task SaveFilmVideoCacheLimitAsync(int limitMb) => SaveLimitAsync(limitMb, filmVideo: true);

    private Task SaveLimitAsync(int limitMb, bool filmVideo)
    {
        if (!CanEdit) return Task.CompletedTask;
        if (limitMb is < 0 or > 1048576) throw new ArgumentOutOfRangeException(nameof(limitMb));
        return queue.Enqueue(async () =>
        {
            if (!CanEdit || (filmVideo ? FilmVideoCacheLimitMb : ImageCacheLimitMb) == limitMb) return;
            SetState(AppSettingsState.Saving);
            try
            {
                var expected = storageRevision;
                storageRevision = await database.WriteAsync(db =>
                {
                    if (db.Revision(StorageOwner) != expected) throw new StorageException(StorageError.Conflict);
                    if (filmVideo)
                        db.Execute("INSERT INTO app_cache_settings(singleton,film_video_cache_limit_mb) VALUES(1,$limitMb) ON CONFLICT(singleton) DO UPDATE SET film_video_cache_limit_mb=excluded.film_video_cache_limit_mb", ("$limitMb", limitMb));
                    else
                        db.Execute("INSERT INTO app_cache_settings(singleton,image_cache_limit_mb) VALUES(1,$limitMb) ON CONFLICT(singleton) DO UPDATE SET image_cache_limit_mb=excluded.image_cache_limit_mb", ("$limitMb", limitMb));
                    return db.CommitRevision(StorageOwner, expected);
                });
                if (filmVideo)
                {
                    FilmVideoCacheLimitMb = limitMb;
                    Changed(new(nameof(FilmVideoCacheLimitMb)));
                    updateBufferPolicy?.Invoke(FilmVideoCacheLimitMb > 0, FilmVideoMemoryBufferMb);
                    if (updateFilmVideoLimit is not null)
                    {
                        filmVideoCacheReady = UpdateFilmVideoLimitAsync(limitMb);
                        await filmVideoCacheReady;
                    }
                }
                else
                {
                    ImageCacheLimitMb = limitMb;
                    Changed(new(nameof(ImageCacheLimitMb)));
                    if (diskStore is not null) await diskStore.SetLimitMegabytesAsync(limitMb);
                }
            }
            finally { SetState(AppSettingsState.Ready); }
        });
    }

    public Task SaveFilmVideoMemoryBufferAsync(int limitMb)
    {
        if (limitMb is < MinFilmVideoMemoryBufferMb or > MaxFilmVideoMemoryBufferMb) throw new ArgumentOutOfRangeException(nameof(limitMb));
        if (!CanEdit) return Task.CompletedTask;
        return queue.Enqueue(async () =>
        {
            if (!CanEdit || ExplicitFilmVideoMemoryBufferMb == limitMb) return;
            SetState(AppSettingsState.Saving);
            try
            {
                var expected = storageRevision;
                storageRevision = await database.WriteAsync(db =>
                {
                    if (db.Revision(StorageOwner) != expected) throw new StorageException(StorageError.Conflict);
                    db.Execute("INSERT INTO app_cache_settings(singleton,film_video_memory_buffer_mb) VALUES(1,$limitMb) ON CONFLICT(singleton) DO UPDATE SET film_video_memory_buffer_mb=excluded.film_video_memory_buffer_mb", ("$limitMb", limitMb));
                    return db.CommitRevision(StorageOwner, expected);
                });
                ExplicitFilmVideoMemoryBufferMb = limitMb;
                Changed(new(nameof(FilmVideoMemoryBufferMb)));
                updateBufferPolicy?.Invoke(FilmVideoCacheLimitMb > 0, FilmVideoMemoryBufferMb);
            }
            finally { SetState(AppSettingsState.Ready); }
        });
    }

    public void AttachFilmVideoBufferPolicy(Action<bool, int> update)
    {
        updateBufferPolicy = update;
        update(FilmVideoCacheLimitMb > 0, FilmVideoMemoryBufferMb);
    }

    public async Task<int?> ExportTransferFilmVideoMemoryBufferMbAsync()
    {
        if (!CanEdit) await LoadAsync();
        return ExplicitFilmVideoMemoryBufferMb;
    }

    public async Task ClearImageCacheAsync(CancellationToken token = default)
    {
        if (globalArtwork is not null) await globalArtwork.ClearDiskAsync(token);
    }
    public async Task ClearFilmVideoCacheAsync(CancellationToken token = default)
    {
        await filmVideoCacheReady;
        if (clearFilmVideoCache is not null) await clearFilmVideoCache(token);
    }

    private async Task UpdateFilmVideoLimitAsync(int limitMb)
    {
        if (updateFilmVideoLimit is not null) await updateFilmVideoLimit(limitMb);
    }

    public async Task<int> ExportTransferImageCacheLimitMbAsync()
    {
        if (!CanEdit) await LoadAsync();
        return ImageCacheLimitMb;
    }
    public async Task<int> ExportTransferFilmVideoCacheLimitMbAsync()
    {
        if (!CanEdit) await LoadAsync();
        return FilmVideoCacheLimitMb;
    }
    public async Task<SettingsTransferGroupResult> ImportTransferJsonAsync(JsonElement block)
    {
        var result = new SettingsTransferGroupResult("general", "cache");
        if (!CanEdit) await LoadAsync();
        if (block.TryGetProperty("imageCacheLimitMb", out var imageRaw))
            await ImportLimitAsync(imageRaw, ImageCacheLimitMb, false, result);
        if (block.TryGetProperty("filmVideoCacheLimitMb", out var filmRaw))
            await ImportLimitAsync(filmRaw, FilmVideoCacheLimitMb, true, result);
        if (block.TryGetProperty("filmVideoMemoryBufferMb", out var bufferRaw))
            await ImportMemoryBufferAsync(bufferRaw, result);
        return result;
    }

    private async Task ImportMemoryBufferAsync(JsonElement raw, SettingsTransferGroupResult result)
    {
        if (raw.ValueKind != JsonValueKind.Number || !raw.TryGetInt32(out int value) || value is < MinFilmVideoMemoryBufferMb or > MaxFilmVideoMemoryBufferMb)
        { result.AddUnadopted("invalid_value"); return; }
        if (FilmVideoMemoryBufferMb == value && ExplicitFilmVideoMemoryBufferMb == value) result.Unchanged++;
        else { await SaveFilmVideoMemoryBufferAsync(value); result.Applied++; }
    }

    private async Task ImportLimitAsync(JsonElement raw, int current, bool filmVideo, SettingsTransferGroupResult result)
    {
        if (raw.ValueKind != JsonValueKind.Number || !raw.TryGetInt32(out var value) || value is < 0 or > 1048576)
        { result.AddUnadopted("invalid_value"); return; }
        if (current == value) result.Unchanged++;
        else { if (filmVideo) await SaveFilmVideoCacheLimitAsync(value); else await SaveImageCacheLimitAsync(value); result.Applied++; }
    }
}
