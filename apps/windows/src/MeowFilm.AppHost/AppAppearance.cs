using System.ComponentModel;
using System.Text.Json;
using MeowFilm.Core;
using MeowFilm.Desktop;
using MeowFilm.Platform.Storage;

namespace MeowFilm.AppHost;

public sealed class AppAppearance(IStorageDatabase database) : IDesktopAppearance, IAsyncDisposable
{
    public const string StorageOwner = "app.appearance.v1";
    private readonly AppSettingsQueue queue = new();
    private StorageRevision storageRevision = StorageRevision.Empty;
    private AppSettingsState state;
    public string ThemeColor { get; private set; } = AppearanceColors.DefaultColor;
    public bool HasLoadError { get; private set; }
    public bool CanEdit => state == AppSettingsState.Ready;
    public event PropertyChangedEventHandler? PropertyChanged;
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
            string? value = db.TryQuerySingle(
                "SELECT theme_color FROM windows_app_appearance WHERE singleton=1",
                row => row.GetString(0), out var rowColor)
                ? rowColor : null;
            return (value, db.Revision(StorageOwner));
        });
        storageRevision = revision;
        var previous = ThemeColor;
        ThemeColor = saved is not null && AppearanceColors.TryParse(saved, out var parsed)
            ? AppearanceColors.Hex(parsed)
            : AppearanceColors.DefaultColor;
        if (previous != ThemeColor) PropertyChanged?.Invoke(this, new(nameof(ThemeColor)));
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

    public Task SaveAsync(string color)
    {
        if (!CanEdit) return Task.CompletedTask;
        if (!AppearanceColors.TryParse(color, out var parsed)) throw new ArgumentException("Invalid color.", nameof(color));
        color = AppearanceColors.Hex(parsed);
        return queue.Enqueue(async () =>
        {
            if (!CanEdit || ThemeColor == color) return;
            SetState(AppSettingsState.Saving);
            try
            {
                var expected = storageRevision;
                storageRevision = await database.WriteAsync(db =>
                {
                    if (db.Revision(StorageOwner) != expected)
                        throw new StorageException(StorageError.Conflict);
                    db.Execute("""
                        INSERT INTO windows_app_appearance(singleton,theme_color) VALUES(1,$color)
                        ON CONFLICT(singleton) DO UPDATE SET theme_color=excluded.theme_color
                        """, ("$color", color));
                    return db.CommitRevision(StorageOwner, expected);
                });
                ThemeColor = color;
                PropertyChanged?.Invoke(this, new(nameof(ThemeColor)));
            }
            finally { SetState(AppSettingsState.Ready); }
        });
    }

    public async Task<string> ExportTransferThemeColorAsync()
    {
        if (!CanEdit) await LoadAsync();
        return ThemeColor;
    }
    public async Task ImportTransferJsonAsync(JsonElement block)
    {
        if (!SettingsTransferJson.TryGetString(block, "themeColor", out var value) || !AppearanceColors.TryParse(value, out var parsed)) return;
        if (!CanEdit) await LoadAsync();
        await SaveAsync(AppearanceColors.Hex(parsed));
    }

    public async ValueTask DisposeAsync()
    {
        await queue.CloseAsync();
        SetState(AppSettingsState.Closed);
    }
}
