using System.ComponentModel;
using System.Text.Json;
using MeowFilm.Core;
using MeowFilm.Desktop;
using MeowFilm.Platform.Storage;

namespace MeowFilm.AppHost;

public sealed class AppClosePreferences(IStorageDatabase database) : IDesktopClosePreferences, IAsyncDisposable
{
    public const string StorageOwner = "app.window.v1";
    private readonly AppSettingsQueue queue = new();
    private StorageRevision storageRevision = StorageRevision.Empty;
    private AppSettingsState state;
    public WindowCloseBehavior Behavior { get; private set; } = WindowCloseBehavior.Ask;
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
                "SELECT close_behavior FROM windows_app_window WHERE singleton=1",
                row => row.GetString(0), out var rowValue)
                ? rowValue : null;
            return (value, db.Revision(StorageOwner));
        });
        storageRevision = revision;
        var previous = Behavior;
        Behavior = saved switch
        {
            "minimizeToTray" => WindowCloseBehavior.MinimizeToTray,
            "exit" => WindowCloseBehavior.Exit,
            _ => WindowCloseBehavior.Ask
        };
        if (previous != Behavior) PropertyChanged?.Invoke(this, new(nameof(Behavior)));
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
                PropertyChanged?.Invoke(this, new(nameof(Behavior)));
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
    public async Task ImportTransferJsonAsync(JsonElement block)
    {
        if (!SettingsTransferJson.TryGetString(block, "closeBehavior", out var value)) return;
        var behavior = value switch { "minimizeToTray" => WindowCloseBehavior.MinimizeToTray, "exit" => WindowCloseBehavior.Exit, "ask" => WindowCloseBehavior.Ask, _ => (WindowCloseBehavior?)null };
        if (behavior is null) return;
        if (!CanEdit) await LoadAsync();
        await SaveAsync(behavior.Value);
    }

    public async ValueTask DisposeAsync()
    {
        await queue.CloseAsync();
        SetState(AppSettingsState.Closed);
    }
}
