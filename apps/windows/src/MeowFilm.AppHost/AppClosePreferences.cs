using System.ComponentModel;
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
    public string Status { get; private set; } = "";
    public bool CanEdit => state == AppSettingsState.Ready;
    public event PropertyChangedEventHandler? PropertyChanged;
    private void SetState(AppSettingsState value)
    {
        bool before = CanEdit;
        state = value;
        if (before != CanEdit) PropertyChanged?.Invoke(this, new(nameof(CanEdit)));
    }
    private void SetStatus(string value)
    {
        if (Status == value) return;
        Status = value;
        PropertyChanged?.Invoke(this, new(nameof(Status)));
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
            SetStatus("");
            SetState(AppSettingsState.Ready);
        }
        catch
        {
            SetState(AppSettingsState.Unloaded);
            SetStatus("窗口行为读取失败");
            throw;
        }
    });

    public Task<bool> SaveAsync(WindowCloseBehavior behavior)
    {
        if (!CanEdit) return Task.FromResult(false);
        if (!Enum.IsDefined(behavior)) throw new ArgumentOutOfRangeException(nameof(behavior));
        return queue.Enqueue(async () =>
        {
            if (!CanEdit) return false;
            if (Behavior == behavior) { SetStatus(""); return true; }
            SetState(AppSettingsState.Saving);
            SetStatus("");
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
                return true;
            }
            catch
            {
                SetStatus("窗口行为保存失败");
                return false;
            }
            finally { SetState(AppSettingsState.Ready); }
        });
    }

    public async ValueTask DisposeAsync()
    {
        await queue.CloseAsync();
        SetState(AppSettingsState.Closed);
    }
}
