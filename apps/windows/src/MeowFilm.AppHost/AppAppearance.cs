using System.Text.Json;
using MeowFilm.Core;
using MeowFilm.Desktop;
using MeowFilm.Platform.Storage;

namespace MeowFilm.AppHost;

public sealed class AppAppearance(IStorageDatabase database) : AppSettingsOwner<string>, IDesktopAppearance
{
    public const string StorageOwner = "app.appearance.v1";
    private StorageRevision storageRevision = StorageRevision.Empty;
    public string ThemeColor { get; private set; } = AppearanceColors.DefaultColor;
    public Task LoadAsync() => base.LoadAsync();
    protected override async Task<string> ReadAsync()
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
        if (saved is null) return AppearanceColors.DefaultColor;
        if (!AppearanceColors.TryParse(saved, out var parsed)) throw new StorageException(StorageError.Corrupt);
        return AppearanceColors.Hex(parsed);
    }
    protected override void Apply(string value) { if (ThemeColor != value) { ThemeColor = value; Notify(nameof(ThemeColor)); } }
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
                Changed(new(nameof(ThemeColor)));
            }
            finally { SetState(AppSettingsState.Ready); }
        });
    }

    public async Task<string> ExportTransferThemeColorAsync()
    {
        if (!CanEdit) await LoadAsync();
        return ThemeColor;
    }
    public async Task<SettingsTransferGroupResult> ImportTransferJsonAsync(JsonElement block)
    {
        var result = new SettingsTransferGroupResult("windows", "appearance");
        if (!block.TryGetProperty("themeColor", out var raw)) return result;
        if (raw.ValueKind != JsonValueKind.String || !AppearanceColors.TryParse(raw.GetString(), out var parsed)) return result.AddUnadopted("invalid_value");
        if (!CanEdit) await LoadAsync();
        var color = AppearanceColors.Hex(parsed);
        if (ThemeColor == color) result.Unchanged++;
        else { await SaveAsync(color); result.Applied++; }
        return result;
    }

}
