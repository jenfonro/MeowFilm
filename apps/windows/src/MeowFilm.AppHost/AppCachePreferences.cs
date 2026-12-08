using System.ComponentModel;
using System.Text.Json;
using MeowFilm.Core;
using MeowFilm.Desktop;
using MeowFilm.Desktop.Artwork;
using MeowFilm.Platform.Storage;

namespace MeowFilm.AppHost;

public sealed class AppCachePreferences(IStorageDatabase database) : IDesktopCachePreferences, IAsyncDisposable
{
    public const string StorageOwner = "app.cache";
    private readonly AppSettingsQueue queue = new();
    private StorageRevision storageRevision = StorageRevision.Empty;
    private AppSettingsState state;
    private SQLiteArtworkDiskStore? diskStore;
    private ArtworkService? globalArtwork;

    public int ImageCacheLimitMb { get; private set; }
    public long LimitBytes => ImageCacheLimitMb <= 0 ? 0L : ImageCacheLimitMb * 1024L * 1024L;
    public bool CanEdit => state == AppSettingsState.Ready;
    public bool HasLoadError { get; private set; }
    public event PropertyChangedEventHandler? PropertyChanged;

    public void AttachStores(SQLiteArtworkDiskStore diskStore, ArtworkService globalArtwork)
    {
        ArgumentNullException.ThrowIfNull(diskStore);
        ArgumentNullException.ThrowIfNull(globalArtwork);
        this.diskStore = diskStore;
        this.globalArtwork = globalArtwork;
    }

    private void SetState(AppSettingsState value)
    {
        bool before = CanEdit;
        state = value;
        if (before != CanEdit) PropertyChanged?.Invoke(this, new(nameof(CanEdit)));
    }

    private void SetHasLoadError(bool value)
    {
        if (HasLoadError == value) return;
        HasLoadError = value;
        PropertyChanged?.Invoke(this, new(nameof(HasLoadError)));
    }

    private async Task Read()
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
        int next = saved is >= 0 and <= 1048576 ? saved.Value : 0;
        if (ImageCacheLimitMb != next)
        {
            ImageCacheLimitMb = next;
            PropertyChanged?.Invoke(this, new(nameof(ImageCacheLimitMb)));
        }
    }

    public Task LoadAsync() => queue.Enqueue(async () =>
    {
        SetState(AppSettingsState.Loading);
        try
        {
            await Read();
            SetHasLoadError(false);
            SetState(AppSettingsState.Ready);
        }
        catch
        {
            SetState(AppSettingsState.Unloaded);
            SetHasLoadError(true);
            throw;
        }
    });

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
                PropertyChanged?.Invoke(this, new(nameof(ImageCacheLimitMb)));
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
    public async Task ImportTransferJsonAsync(JsonElement block)
    {
        if (!SettingsTransferJson.TryGetInt32(block, "imageCacheLimitMb", out var value) || value is < 0 or > 1048576) return;
        if (!CanEdit) await LoadAsync();
        await SaveImageCacheLimitAsync(value);
    }

    public async ValueTask DisposeAsync()
    {
        await queue.CloseAsync();
        SetState(AppSettingsState.Closed);
    }
}
