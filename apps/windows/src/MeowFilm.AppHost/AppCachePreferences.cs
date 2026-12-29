using System.Text.Json;
using MeowFilm.Core;
using MeowFilm.Desktop;
using MeowFilm.Desktop.Artwork;
using MeowFilm.Platform.Storage;

namespace MeowFilm.AppHost;

public sealed class AppCachePreferences(IStorageDatabase database) : AppSettingsOwner<int>, IDesktopCachePreferences
{
    public const string StorageOwner = "app.cache";
    private StorageRevision storageRevision = StorageRevision.Empty;
    private SQLiteArtworkDiskStore? diskStore;
    private ArtworkService? globalArtwork;

    public int ImageCacheLimitMb { get; private set; }
    public long LimitBytes => ImageCacheLimitMb <= 0 ? 0L : ImageCacheLimitMb * 1024L * 1024L;
    public Task LoadAsync() => base.LoadAsync();

    public void AttachStores(SQLiteArtworkDiskStore diskStore, ArtworkService globalArtwork)
    {
        ArgumentNullException.ThrowIfNull(diskStore);
        ArgumentNullException.ThrowIfNull(globalArtwork);
        this.diskStore = diskStore;
        this.globalArtwork = globalArtwork;
    }

    protected override async Task<int> ReadAsync()
    {
        var (saved, revision) = await database.ReadSnapshotAsync(db =>
        {
            int? value = db.TryQuerySingle(
                "SELECT image_cache_limit_mb FROM app_cache_settings WHERE singleton=1",
                row => row.GetInt32(0), out var rowLimit)
                ? rowLimit : null;
            return (value, db.Revision(StorageOwner));
        });
        storageRevision = revision;
        if (saved is null) return 0;
        if (saved is < 0 or > 1048576) throw new StorageException(StorageError.Corrupt);
        return saved.Value;
    }
    protected override void Apply(int value) { if (ImageCacheLimitMb != value) { ImageCacheLimitMb = value; Notify(nameof(ImageCacheLimitMb)); } }
    public Task SaveImageCacheLimitAsync(int limitMb)
    {
        if (!CanEdit) return Task.CompletedTask;
        if (limitMb is < 0 or > 1048576)
            throw new ArgumentOutOfRangeException(nameof(limitMb));
        return queue.Enqueue(async () =>
        {
            if (!CanEdit || ImageCacheLimitMb == limitMb) return;
            SetState(AppSettingsState.Saving);
            try
            {
                var expected = storageRevision;
                storageRevision = await database.WriteAsync(db =>
                {
                    if (db.Revision(StorageOwner) != expected)
                        throw new StorageException(StorageError.Conflict);
                    db.Execute("""
                        INSERT INTO app_cache_settings(singleton,image_cache_limit_mb) VALUES(1,$limitMb)
                        ON CONFLICT(singleton) DO UPDATE SET image_cache_limit_mb=excluded.image_cache_limit_mb
                        """, ("$limitMb", limitMb));
                    return db.CommitRevision(StorageOwner, expected);
                });
                ImageCacheLimitMb = limitMb;
                Changed(new(nameof(ImageCacheLimitMb)));
                if (diskStore is not null)
                    await diskStore.SetLimitMegabytesAsync(limitMb);
            }
            finally { SetState(AppSettingsState.Ready); }
        });
    }

    public async Task ClearImageCacheAsync(CancellationToken cancellationToken = default)
    {
        if (globalArtwork is not null)
            await globalArtwork.ClearDiskAsync(cancellationToken);
    }

    public async Task<int> ExportTransferImageCacheLimitMbAsync()
    {
        if (!CanEdit) await LoadAsync();
        return ImageCacheLimitMb;
    }
    public async Task<SettingsTransferGroupResult> ImportTransferJsonAsync(JsonElement block)
    {
        var result = new SettingsTransferGroupResult("general", "cache");
        if (!block.TryGetProperty("imageCacheLimitMb", out var raw)) return result;
        if (raw.ValueKind != JsonValueKind.Number || !raw.TryGetInt32(out var value) || value is < 0 or > 1048576) return result.AddUnadopted("invalid_value");
        if (!CanEdit) await LoadAsync();
        if (ImageCacheLimitMb == value) result.Unchanged++;
        else { await SaveImageCacheLimitAsync(value); result.Applied++; }
        return result;
    }

}
