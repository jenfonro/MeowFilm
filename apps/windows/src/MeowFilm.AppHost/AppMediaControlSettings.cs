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

public sealed class AppMediaControlSettings(IStorageDatabase database) : AppSettingsOwner<MediaControlPreferences>, IDesktopMediaControlSettings
{
    public const string StorageOwner = "app.media-controls.v1";
    private StorageRevision storageRevision = StorageRevision.Empty;
    private static readonly PropertyChangedEventArgs PreferencesChangedArgs = new(nameof(Preferences));
    private static readonly PropertyChangedEventArgs IsRecordingChangedArgs = new(nameof(IsRecording));
    private static readonly PropertyChangedEventArgs GlobalErrorsChangedArgs = new(nameof(GlobalErrors));
    public MediaControlPreferences Preferences { get; private set; } = MediaControlDefaults.Preferences;
    public bool IsRecording { get; private set; }
    public IReadOnlyDictionary<MediaShortcutAction, string> GlobalErrors { get; private set; } =
        new ReadOnlyDictionary<MediaShortcutAction, string>(new Dictionary<MediaShortcutAction, string>());
    public event EventHandler? RegistrationRefreshRequested;
    public Task LoadAsync() => base.LoadAsync();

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

    protected override async Task<MediaControlPreferences> ReadAsync()
    {
        var (preferences, revision) = await database.ReadSnapshotAsync(db =>
        {
            var loadedPrefs = ReadFromDb(db) ?? MediaControlDefaults.Preferences;
            return (loadedPrefs, db.Revision(StorageOwner));
        });
        storageRevision = revision;
        return preferences;
    }
    protected override void Apply(MediaControlPreferences value) => Publish(value);
    protected override void OnUnavailable() => SetRecording(false);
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

    public async Task<SettingsTransferGroupResult> ImportTransferJsonAsync(JsonElement mediaEl)
    {
        var result = new SettingsTransferGroupResult("windows", "mediaControls");
        if (!CanEdit) await LoadAsync();
        var current = Preferences;
        bool globalEnabled = current.GlobalEnabled;
        bool systemEnabled = current.SystemMediaEnabled;
        if (mediaEl.TryGetProperty("globalEnabled", out var globalValue))
            if (globalValue.ValueKind is JsonValueKind.True or JsonValueKind.False) globalEnabled = globalValue.GetBoolean(); else result.AddUnadopted("invalid_global_enabled");
        if (mediaEl.TryGetProperty("systemMediaEnabled", out var systemValue))
            if (systemValue.ValueKind is JsonValueKind.True or JsonValueKind.False) systemEnabled = systemValue.GetBoolean(); else result.AddUnadopted("invalid_system_media_enabled");
        var bindingsByAction = current.Bindings.ToDictionary(b => b.Action);
        if (mediaEl.TryGetProperty("bindings", out var rawBindings))
        {
            if (rawBindings.ValueKind != JsonValueKind.Array) result.AddUnadopted("invalid_bindings");
            else
            {
            var bindingsEl = rawBindings;
            var imported = new Dictionary<MediaShortcutAction, MediaShortcutBinding>();
            foreach (var item in bindingsEl.EnumerateArray())
            {
                if (item.ValueKind != JsonValueKind.Object ||
                    !TryGetString(item, "action", out var actionStr) ||
                    !Enum.TryParse<MediaShortcutAction>(actionStr, ignoreCase: true, out var action) ||
                    !Enum.IsDefined(action))
                { result.AddUnadopted("invalid_binding"); continue; }
                MediaShortcutGesture? local = bindingsByAction.GetValueOrDefault(action)?.Local;
                MediaShortcutGesture? global = bindingsByAction.GetValueOrDefault(action)?.Global;
                if (item.TryGetProperty("local", out var localEl))
                {
                    local = TryParseGesture(localEl, local, out bool localValid);
                    if (!localValid) result.AddUnadopted("invalid_local_gesture");
                }
                if (item.TryGetProperty("global", out var globalEl))
                {
                    global = TryParseGesture(globalEl, global, out bool globalValid);
                    if (!globalValid) result.AddUnadopted("invalid_global_gesture");
                }
                imported[action] = new MediaShortcutBinding(action, local, global);
            }
            foreach (var pair in imported) bindingsByAction[pair.Key] = pair.Value;
            }
        }
        var finalCandidate = new MediaControlPreferences(globalEnabled, systemEnabled, bindingsByAction.Values.OrderBy(b => b.Action).ToArray());
        if (MediaShortcutGestures.ValidationError(finalCandidate) is { }) return result.AddUnadopted("conflicting_shortcuts");
        if (Equal(current, finalCandidate)) result.Unchanged++;
        else { await SaveAsync(finalCandidate); result.Applied++; }
        return result;
    }

    private static MediaShortcutGesture? TryParseGesture(JsonElement el, MediaShortcutGesture? fallback, out bool valid)
    {
        valid = true;
        if (el.ValueKind == JsonValueKind.Null) return null;
        if (el.ValueKind != JsonValueKind.Object) { valid = false; return fallback; }
        if (!TryGetString(el, "key", out var keyText) || !Enum.TryParse<Key>(keyText, ignoreCase: true, out var key))
            { valid = false; return fallback; }
        int mods = TryGetInt32(el, "modifiers", out int m) ? m : 0;
        var gesture = new MediaShortcutGesture(key, (ModifierKeys)mods);
        valid = MediaShortcutGestures.IsValid(gesture);
        return valid ? gesture : fallback;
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
