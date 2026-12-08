using static MeowFilm.Core.SettingsTransferJson;
using System.Collections.ObjectModel;
using System.ComponentModel;
using System.Text.Json;
using System.Text.Json.Nodes;
using MeowFilm.Core;
using Key = Windows.System.VirtualKey;
using ModifierKeys = Windows.System.VirtualKeyModifiers;
using MeowFilm.Desktop;
using MeowFilm.Platform.Storage;

namespace MeowFilm.AppHost;

public sealed class AppMediaControlSettings(IStorageDatabase database) : IDesktopMediaControlSettings, IAsyncDisposable
{
    public const string StorageOwner = "app.media-controls.v1";
    private readonly AppSettingsQueue queue = new();
    private StorageRevision storageRevision = StorageRevision.Empty;
    private static readonly PropertyChangedEventArgs PreferencesChangedArgs = new(nameof(Preferences));
    private static readonly PropertyChangedEventArgs IsRecordingChangedArgs = new(nameof(IsRecording));
    private static readonly PropertyChangedEventArgs GlobalErrorsChangedArgs = new(nameof(GlobalErrors));
    private AppSettingsState state;
    public MediaControlPreferences Preferences { get; private set; } = MediaControlDefaults.Preferences;
    public bool IsAvailable => state is AppSettingsState.Ready or AppSettingsState.Saving;
    public bool CanEdit => state == AppSettingsState.Ready;
    public bool HasLoadError { get; private set; }
    public bool IsRecording { get; private set; }
    public IReadOnlyDictionary<MediaShortcutAction, string> GlobalErrors { get; private set; } =
        new ReadOnlyDictionary<MediaShortcutAction, string>(new Dictionary<MediaShortcutAction, string>());
    public event PropertyChangedEventHandler? PropertyChanged;
    public event EventHandler? RegistrationRefreshRequested;

    private void Changed(PropertyChangedEventArgs args) => PropertyChanged?.Invoke(this, args);
    private void SetState(AppSettingsState value)
    {
        bool available = IsAvailable, editable = CanEdit;
        state = value;
        if (available != IsAvailable) Changed(new(nameof(IsAvailable)));
        if (editable != CanEdit) Changed(new(nameof(CanEdit)));
    }
    private void SetHasLoadError(bool value)
    {
        if (HasLoadError == value) return;
        HasLoadError = value;
        Changed(new(nameof(HasLoadError)));
    }
    private static MediaControlPreferences Snapshot(MediaControlPreferences value) =>
        new(value.GlobalEnabled, value.SystemMediaEnabled, Array.AsReadOnly(value.Bindings.OrderBy(binding => binding.Action).ToArray()));
    private static bool Equal(MediaControlPreferences first, MediaControlPreferences second) =>
        first.GlobalEnabled == second.GlobalEnabled && first.SystemMediaEnabled == second.SystemMediaEnabled &&
        first.Bindings.SequenceEqual(second.Bindings);
    private void Publish(MediaControlPreferences value)
    {
        if (Equal(Preferences, value)) return;
        Preferences = value;
        Changed(PreferencesChangedArgs);
    }

    private async Task Read()
    {
        var (preferences, revision) = await database.ReadSnapshotAsync(db =>
        {
            var loadedPrefs = ReadFromDb(db) ?? MediaControlDefaults.Preferences;
            return (loadedPrefs, db.Revision(StorageOwner));
        });
        storageRevision = revision;
        Publish(preferences);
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
            SetRecording(false);
            SetHasLoadError(true);
            throw;
        }
    });

    public Task SaveAsync(MediaControlPreferences preferences)
    {
        if (!CanEdit) return Task.CompletedTask;
        ArgumentNullException.ThrowIfNull(preferences);
        if (MediaShortcutGestures.ValidationError(preferences) is { } error)
            throw new ArgumentException(error, nameof(preferences));
        var draft = Snapshot(preferences);
        return queue.Enqueue(async () =>
        {
            if (!CanEdit || Equal(Preferences, draft)) return;
            SetState(AppSettingsState.Saving);
            try
            {
                var expected = storageRevision;
                var previous = Preferences;
                storageRevision = await database.WriteAsync(db =>
                {
                    if (db.Revision(StorageOwner) != expected)
                        throw new StorageException(StorageError.Conflict);
                    db.Execute("""
                        INSERT INTO windows_app_media_controls(singleton,global_enabled,system_media_enabled)
                        VALUES(1,$global,$system)
                        ON CONFLICT(singleton) DO UPDATE SET global_enabled=excluded.global_enabled,system_media_enabled=excluded.system_media_enabled
                        """, ("$global", draft.GlobalEnabled), ("$system", draft.SystemMediaEnabled));
                    var nextActions = draft.Bindings.Select(b => b.Action).ToHashSet();
                    foreach (var old in previous.Bindings)
                        if (!nextActions.Contains(old.Action))
                            db.Execute("DELETE FROM windows_app_media_bindings WHERE action=$action", ("$action", old.Action.ToString()));
                    for (int i = 0; i < draft.Bindings.Count; i++)
                    {
                        var binding = draft.Bindings[i];
                        db.Execute("""
                            INSERT INTO windows_app_media_bindings(action,position,local_key,local_modifiers,global_key,global_modifiers)
                            VALUES($action,$pos,$lk,$lm,$gk,$gm)
                            ON CONFLICT(action) DO UPDATE SET
                                position=excluded.position,
                                local_key=excluded.local_key,
                                local_modifiers=excluded.local_modifiers,
                                global_key=excluded.global_key,
                                global_modifiers=excluded.global_modifiers
                            """,
                            ("$action", binding.Action.ToString()),
                            ("$pos", i),
                            ("$lk", binding.Local?.Key.ToString()),
                            ("$lm", binding.Local is { } l ? (long)(int)l.Modifiers : null),
                            ("$gk", binding.Global?.Key.ToString()),
                            ("$gm", binding.Global is { } g ? (long)(int)g.Modifiers : null));
                    }
                    return db.CommitRevision(StorageOwner, expected);
                });
                Publish(draft);
            }
            finally { SetState(AppSettingsState.Ready); }
        });
    }

    public void SetRecording(bool recording)
    {
        recording = recording && IsAvailable;
        if (IsRecording == recording) return;
        IsRecording = recording;
        Changed(IsRecordingChangedArgs);
    }
    public void SetGlobalErrors(IReadOnlyDictionary<MediaShortcutAction, string> errors)
    {
        ArgumentNullException.ThrowIfNull(errors);
        if (GlobalErrors.Count == errors.Count && errors.All(item =>
            GlobalErrors.TryGetValue(item.Key, out var value) && value == item.Value)) return;
        GlobalErrors = new ReadOnlyDictionary<MediaShortcutAction, string>(new Dictionary<MediaShortcutAction, string>(errors));
        Changed(GlobalErrorsChangedArgs);
    }
    public void RequestRegistrationRefresh()
    {
        if (IsAvailable && Preferences.GlobalEnabled && !IsRecording)
            RegistrationRefreshRequested?.Invoke(this, EventArgs.Empty);
    }

    public async Task<JsonObject> ExportTransferJsonAsync()
    {
        if (!CanEdit) await LoadAsync();
        var bindings = new JsonArray();
        foreach (var b in Preferences.Bindings)
            bindings.Add(new JsonObject { ["action"] = b.Action.ToString(), ["local"] = b.Local is { } l ? new JsonObject { ["key"] = l.Key.ToString(), ["modifiers"] = (int)l.Modifiers } : null, ["global"] = b.Global is { } g ? new JsonObject { ["key"] = g.Key.ToString(), ["modifiers"] = (int)g.Modifiers } : null });
        return new JsonObject { ["globalEnabled"] = Preferences.GlobalEnabled, ["systemMediaEnabled"] = Preferences.SystemMediaEnabled, ["bindings"] = bindings };
    }

    public async Task ImportTransferJsonAsync(JsonElement mediaEl)
    {
        if (!CanEdit) await LoadAsync();
        var current = Preferences;
        bool globalEnabled = TryGetBool(mediaEl, "globalEnabled", out bool ge) ? ge : current.GlobalEnabled;
        bool systemEnabled = TryGetBool(mediaEl, "systemMediaEnabled", out bool se) ? se : current.SystemMediaEnabled;
        var bindingsByAction = current.Bindings.ToDictionary(b => b.Action);
        if (TryGetArray(mediaEl, "bindings", out var bindingsEl))
        {
            foreach (var item in bindingsEl.EnumerateArray())
            {
                if (item.ValueKind != JsonValueKind.Object ||
                    !TryGetString(item, "action", out var actionStr) ||
                    !Enum.TryParse<MediaShortcutAction>(actionStr, ignoreCase: true, out var action) ||
                    !Enum.IsDefined(action))
                    continue;
                MediaShortcutGesture? local = bindingsByAction.GetValueOrDefault(action)?.Local;
                MediaShortcutGesture? global = bindingsByAction.GetValueOrDefault(action)?.Global;
                if (item.TryGetProperty("local", out var localEl))
                    local = TryParseGesture(localEl, local);
                if (item.TryGetProperty("global", out var globalEl))
                    global = TryParseGesture(globalEl, global);
                var candidateBinding = new MediaShortcutBinding(action, local, global);
                var trialMap = new Dictionary<MediaShortcutAction, MediaShortcutBinding>(bindingsByAction)
                {
                    [action] = candidateBinding
                };
                var trial = new MediaControlPreferences(globalEnabled, systemEnabled, trialMap.Values.OrderBy(b => b.Action).ToArray());
                if (MediaShortcutGestures.ValidationError(trial) is null)
                    bindingsByAction[action] = candidateBinding;
            }
        }
        var finalCandidate = new MediaControlPreferences(globalEnabled, systemEnabled, bindingsByAction.Values.OrderBy(b => b.Action).ToArray());
        if (MediaShortcutGestures.ValidationError(finalCandidate) is null)
        {
            await SaveAsync(finalCandidate);
        }
    }

    private static MediaShortcutGesture? TryParseGesture(JsonElement el, MediaShortcutGesture? fallback)
    {
        if (el.ValueKind == JsonValueKind.Null) return null;
        if (el.ValueKind != JsonValueKind.Object) return fallback;
        if (!TryGetString(el, "key", out var keyText) || !Enum.TryParse<Key>(keyText, ignoreCase: true, out var key))
            return fallback;
        int mods = TryGetInt32(el, "modifiers", out int m) ? m : 0;
        var gesture = new MediaShortcutGesture(key, (ModifierKeys)mods);
        return MediaShortcutGestures.IsValid(gesture) ? gesture : fallback;
    }

    public async ValueTask DisposeAsync()
    {
        await queue.CloseAsync();
        SetState(AppSettingsState.Closed);
        SetRecording(false);
    }

    private static MediaControlPreferences? ReadFromDb(DatabaseSession db)
    {
        if (!db.TryQuerySingle(
            "SELECT global_enabled,system_media_enabled FROM windows_app_media_controls WHERE singleton=1",
            row => (Global: row.GetBool(0), System: row.GetBool(1)), out var head))
            return null;

        var bindings = db.Query(
            "SELECT action,local_key,local_modifiers,global_key,global_modifiers FROM windows_app_media_bindings ORDER BY position,action",
            row => new MediaShortcutBinding(
                Enum.Parse<MediaShortcutAction>(row.GetString(0)),
                DecodeGesture(row.GetNullableString(1), row.GetNullableInt32(2)),
                DecodeGesture(row.GetNullableString(3), row.GetNullableInt32(4))));

        return Snapshot(new MediaControlPreferences(head.Global, head.System, bindings));

        static MediaShortcutGesture? DecodeGesture(string? keyText, int? modifiers) =>
            keyText is not null && modifiers is not null && Enum.TryParse<Key>(keyText, out var key)
                ? new MediaShortcutGesture(key, (ModifierKeys)modifiers.Value)
                : null;
    }
}
