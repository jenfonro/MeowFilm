using System.Text.Json;
using MeowFilm.Core;
using MeowFilm.Desktop;
using MeowFilm.Platform.Storage;

namespace MeowFilm.AppHost;

public sealed class AppClosePreferences(IStorageDatabase database) : AppSettingsOwner<WindowCloseBehavior>, IDesktopClosePreferences
{
    public const string StorageOwner = "app.window.v1";
    private StorageRevision storageRevision = StorageRevision.Empty;
    public WindowCloseBehavior Behavior { get; private set; } = WindowCloseBehavior.Ask;
    public Task LoadAsync() => base.LoadAsync();
    protected override async Task<WindowCloseBehavior> ReadAsync()
    {
        var (saved, revision) = await database.ReadSnapshotAsync(db =>
        {
            string? value = db.TryQuerySingle(
                "SELECT close_behavior FROM windows_app_window WHERE singleton=1",
                row => row.GetString(0), out var rowValue)
                ? rowValue : null;
            return (value, db.Revision(StorageOwner));
        });
        storageRevision = revision;
        if (saved is null or "ask") return WindowCloseBehavior.Ask;
        return saved switch { "minimizeToTray" => WindowCloseBehavior.MinimizeToTray, "exit" => WindowCloseBehavior.Exit, _ => throw new StorageException(StorageError.Corrupt) };
    }
    protected override void Apply(WindowCloseBehavior value) { if (Behavior != value) { Behavior = value; Notify(nameof(Behavior)); } }
    public Task SaveAsync(WindowCloseBehavior behavior)
    {
        if (!CanEdit) return Task.CompletedTask;
        if (!Enum.IsDefined(behavior)) throw new ArgumentOutOfRangeException(nameof(behavior));
        return queue.Enqueue(async () =>
        {
            if (!CanEdit || Behavior == behavior) return;
            SetState(AppSettingsState.Saving);
            string saved = behavior switch
            {
                WindowCloseBehavior.Ask => "ask",
                WindowCloseBehavior.MinimizeToTray => "minimizeToTray",
                WindowCloseBehavior.Exit => "exit",
                _ => throw new ArgumentOutOfRangeException(nameof(behavior))
            };
            try
            {
                var expected = storageRevision;
                storageRevision = await database.WriteAsync(db =>
                {
                    if (db.Revision(StorageOwner) != expected)
                        throw new StorageException(StorageError.Conflict);
                    db.Execute("""
                        INSERT INTO windows_app_window(singleton,close_behavior) VALUES(1,$behavior)
                        ON CONFLICT(singleton) DO UPDATE SET close_behavior=excluded.close_behavior
                        """, ("$behavior", saved));
                    return db.CommitRevision(StorageOwner, expected);
                });
                Behavior = behavior;
                Changed(new(nameof(Behavior)));
            }
            finally { SetState(AppSettingsState.Ready); }
        });
    }

    public async Task<string> ExportTransferCloseBehaviorAsync()
    {
        if (!CanEdit) await LoadAsync();
        return Behavior switch
        {
            WindowCloseBehavior.MinimizeToTray => "minimizeToTray",
            WindowCloseBehavior.Exit => "exit",
            _ => "ask"
        };
    }
    public async Task<SettingsTransferGroupResult> ImportTransferJsonAsync(JsonElement block)
    {
        var result = new SettingsTransferGroupResult("windows", "closeBehavior");
        if (!block.TryGetProperty("closeBehavior", out var raw)) return result;
        if (raw.ValueKind != JsonValueKind.String) return result.AddUnadopted("invalid_value");
        var value = raw.GetString();
        var behavior = value switch { "minimizeToTray" => WindowCloseBehavior.MinimizeToTray, "exit" => WindowCloseBehavior.Exit, "ask" => WindowCloseBehavior.Ask, _ => (WindowCloseBehavior?)null };
        if (behavior is null) return result.AddUnadopted("invalid_value");
        if (!CanEdit) await LoadAsync();
        if (Behavior == behavior.Value) result.Unchanged++;
        else { await SaveAsync(behavior.Value); result.Applied++; }
        return result;
    }

}
