using System.Globalization;
using System.Text.Json;
using System.Text.Json.Nodes;
using static MeowFilm.Core.SettingsTransferJson;
using MeowFilm.Capabilities.Feedback;
using MeowFilm.Platform.Storage;
using MeowFilm.Core;

namespace MeowFilm.Capabilities.Library;

public sealed record MusicPreferencesSnapshot(
    MusicAppearanceRecord Appearance,
    MusicCatalogSourceRecord CatalogSource,
    MusicDeviceSettingsRecord DeviceSettings,
    MusicDesktopLyricsRecord DesktopLyrics,
    MusicQualityPolicyRecord QualityPolicy,
    MusicOfficialSourcesRecord OfficialSources,
    MusicMetadataPolicyRecord MetadataPolicy,
    MusicSearchPolicyRecord SearchPolicy,
    MusicOnlineSettingsRecord OnlineSettings,
    MusicFeedbackSettings FeedbackSettings);

public sealed class MusicPreferencesService(IStorageDatabase database)
{
    private const string scope = "local";
    public event Action<MusicAppearanceRecord>? AppearanceChanged;
    public event Action<MusicCatalogSourceRecord>? CatalogSourceChanged;
    public event Action<MusicDesktopLyricsRecord>? DesktopLyricsChanged;
    public event Action<MusicMetadataPolicyRecord>? MetadataPolicyChanged;
    public event Action<MusicOfficialSourcesRecord>? OfficialSourcesChanged;
    public event Action<MusicQualitySettingsResult>? QualityPolicyChanged;
    public event Action<MusicSearchPolicyRecord>? SearchPolicyChanged;
    public event Action<MusicDeviceSettingsRecord>? DeviceSettingsChanged;
    public event Action<MusicOnlineSettingsRecord>? OnlineSettingsChanged;
    public event Action<MusicFeedbackSettings>? FeedbackSettingsChanged;
    public event Action<LyricTracks>? TracksChanged;
    private Task<T> ReadAsync<T>(Func<DatabaseSession, T> read, CancellationToken token) => database.ReadSnapshotAsync(read, token);
    private async Task<T> WriteAsync<T>(Func<DatabaseSession, (T Result, bool Mutate)> write, CancellationToken token, Action? onCommitted = null)
    {
        var saved = await database.WriteAsync(db =>
        {
            var res = write(db);
            if (res.Mutate && res.Result is not MusicDeviceSettingsRecord)
                SyncOutboxHelper.EnqueueInTransaction(db, "music_settings", "singleton", "upsert");
            return res;
        }, token).ConfigureAwait(false);
        if (saved.Mutate)
        {
            onCommitted?.Invoke();
            if (saved.Result is MusicDeviceSettingsRecord device) DeviceSettingsChanged?.Invoke(device);
            else SyncOutboxHelper.NotifyCommitted("music_settings", "singleton");
        }
        return saved.Result;
    }
    private static void InvokeSafe<T>(Action<T>? listeners, T value) => listeners?.Invoke(value);

    public Task<LyricTracks> GetTracksAsync(CancellationToken cancellationToken = default) =>
        ReadAsync(doc => MusicSettingsStore.ReadTracks(doc, scope), cancellationToken);

    public async Task<LyricTracks> SaveTracksAsync(LyricTracks value, CancellationToken cancellationToken = default)
    {
        bool mutated = false;
        var changed = await WriteAsync(doc =>
        {
            var current = MusicSettingsStore.ReadTracks(doc, scope);
            if (current == value) return (current, false);
            MusicSettingsStore.WriteTracks(doc, scope, value);
            mutated = true;
            return (value, true);
        }, cancellationToken).ConfigureAwait(false);
        if (mutated) TracksChanged?.Invoke(value);
        return changed;
    }

    private static readonly MusicAppearanceRecord DefaultAppearance =
        new(0, "grid", "starlight", "song", "lilac");

    private MusicAppearanceRecord Appearance(DatabaseSession doc) =>
        MusicSettingsStore.ReadAppearance(doc, scope) ?? DefaultAppearance;

    private static void ValidateAppearance(MusicAppearanceRecord value)
    {
        MusicRules.Require(value.Revision is >= 0 and <= MusicRules.MaxInteger);
        MusicRules.Require(value.PlaylistView is "grid" or "list" &&
            value.PlayerTheme == "starlight" &&
            value.ColorMode is "song" or "fixed" &&
            MusicAppearancePalette.IsValid(value.ColorPalette));
    }

    public Task<MusicAppearanceRecord> GetAppearanceAsync(CancellationToken cancellationToken = default) =>
        ReadAsync(Appearance, cancellationToken);

    public async Task<MusicAppearanceRecord> SaveAppearanceAsync(
        long ifRevision,
        string playlistView,
        string playerTheme,
        string colorMode,
        string colorPalette,
        CancellationToken cancellationToken = default)
    {
        bool mutated = false;
        var saved = await WriteAsync(doc =>
        {
            var current = Appearance(doc);
            MusicRules.Require(ifRevision == current.Revision, "REVISION_CONFLICT");
            var next = new MusicAppearanceRecord(
                checked(current.Revision + 1),
                playlistView,
                playerTheme,
                colorMode,
                colorPalette);
            ValidateAppearance(next);
            MusicSettingsStore.WriteAppearance(doc, scope, next);
            return (next, true);
        }, cancellationToken, onCommitted: () => mutated = true).ConfigureAwait(false);
        if (mutated) InvokeSafe(AppearanceChanged, saved);
        return saved;
    }

    private static readonly MusicCatalogSourceRecord DefaultCatalogSource = new(0, "wy");

    private MusicCatalogSourceRecord CatalogSource(DatabaseSession doc) =>
        MusicSettingsStore.ReadCatalogSource(doc, scope) ?? DefaultCatalogSource;

    public Task<MusicCatalogSourceRecord> GetCatalogSourceAsync(CancellationToken cancellationToken = default) =>
        ReadAsync(CatalogSource, cancellationToken);

    public async Task<MusicCatalogSourceRecord> SaveCatalogSourceAsync(
        long ifRevision,
        string platform,
        CancellationToken cancellationToken = default)
    {
        bool mutated = false;
        var saved = await WriteAsync(doc =>
        {
            var settings = CatalogSource(doc);
            MusicRules.Require(platform is "wy" or "kg");
            MusicRules.Require(ifRevision == settings.Revision, "REVISION_CONFLICT");
            if (settings.Platform == platform) return (settings, false);
            var next = new MusicCatalogSourceRecord(checked(settings.Revision + 1), platform);
            MusicSettingsStore.WriteCatalogSource(doc, scope, next);
            return (next, true);
        }, cancellationToken, onCommitted: () => mutated = true).ConfigureAwait(false);
        if (mutated) InvokeSafe(CatalogSourceChanged, saved);
        return saved;
    }

    private static readonly MusicDesktopLyricsRecord DefaultDesktopLyrics =
        new(0, "single", "#FFB5C5", "#FFF2A8", null);

    private static bool TryNormalizeHexColor(string? value, out string normalized)
    {
        normalized = "";
        if (value is not { Length: 7 } || value[0] != '#' ||
            !uint.TryParse(value.AsSpan(1), NumberStyles.AllowHexSpecifier, CultureInfo.InvariantCulture, out uint rgb))
            return false;
        normalized = $"#{rgb:X6}";
        return true;
    }

    private MusicDesktopLyricsRecord DesktopLyricSettings(DatabaseSession doc) =>
        MusicSettingsStore.ReadDesktopLyrics(doc, scope) ?? DefaultDesktopLyrics;

    private static void ValidateDesktopLyricSettings(MusicDesktopLyricsRecord value)
    {
        MusicRules.Require(value.Revision is >= 0 and <= MusicRules.MaxInteger);
        MusicRules.Require(value.Layout is "single" or "double" &&
            TryNormalizeHexColor(value.NormalColor, out _) &&
            TryNormalizeHexColor(value.HighlightColor, out _));
        if (value.Geometry is { } geometry)
        {
            MusicRules.Require(MusicRules.IsValidId(geometry.Monitor, 32));
            MusicRules.Require(double.IsFinite(geometry.X) && double.IsFinite(geometry.Y) &&
                double.IsFinite(geometry.Width) && geometry.Width > 0 &&
                double.IsFinite(geometry.Height) && geometry.Height > 0);
        }
    }

    public Task<MusicDesktopLyricsRecord> GetDesktopLyricsAsync(CancellationToken cancellationToken = default) =>
        ReadAsync(DesktopLyricSettings, cancellationToken);

    public async Task<MusicDesktopLyricsRecord> SaveDesktopLyricsAsync(
        long ifRevision,
        string layout,
        string normalColor,
        string highlightColor,
        MusicDesktopLyricsGeometryRecord? geometry = null,
        bool includeGeometry = false,
        CancellationToken cancellationToken = default)
    {
        bool mutated = false;
        var result = await WriteAsync(doc =>
        {
            var saved = DesktopLyricSettings(doc);
            MusicRules.Require(ifRevision == saved.Revision, "REVISION_CONFLICT");

            if (layout is not ("single" or "double") ||
                !TryNormalizeHexColor(normalColor, out string normalHex) ||
                !TryNormalizeHexColor(highlightColor, out string highlightHex))
                throw new MusicLibraryException("INVALID_REQUEST");

            MusicDesktopLyricsGeometryRecord? nextGeometry = saved.Geometry;
            if (includeGeometry) nextGeometry = geometry;

            if (saved.Layout == layout &&
                saved.NormalColor == normalHex &&
                saved.HighlightColor == highlightHex &&
                Equals(saved.Geometry, nextGeometry))
            {
                return (saved with { NormalColor = normalHex, HighlightColor = highlightHex }, false);
            }

            var next = new MusicDesktopLyricsRecord(
                checked(saved.Revision + 1), layout, normalHex, highlightHex, nextGeometry);
            ValidateDesktopLyricSettings(next);
            MusicSettingsStore.WriteDesktopLyrics(doc, scope, next);
            return (next, true);
        }, cancellationToken, onCommitted: () => mutated = true).ConfigureAwait(false);
        if (mutated) InvokeSafe(DesktopLyricsChanged, result);
        return result;
    }

    private static readonly MusicDeviceSettingsRecord DefaultDeviceSettings = new(0, 100);

    private MusicDeviceSettingsRecord DeviceSettings(DatabaseSession doc) =>
        MusicSettingsStore.ReadDeviceSettings(doc, scope) ?? DefaultDeviceSettings;

    public Task<MusicDeviceSettingsRecord> GetDeviceSettingsAsync(CancellationToken cancellationToken = default) =>
        ReadAsync(DeviceSettings, cancellationToken);

    public Task<MusicDeviceSettingsRecord> SaveDeviceSettingsAsync(
        long ifRevision,
        int volume,
        CancellationToken cancellationToken = default) =>
        WriteAsync(doc =>
        {
            var saved = DeviceSettings(doc);
            MusicRules.Require(ifRevision == saved.Revision, "REVISION_CONFLICT");
            MusicRules.Require(volume is >= 0 and <= 100);
            if (saved.Volume == volume) return (saved, false);
            var next = new MusicDeviceSettingsRecord(checked(saved.Revision + 1), volume);
            MusicSettingsStore.WriteDeviceSettings(doc, scope, next);
            return (next, true);
        }, cancellationToken);

    public static readonly string[] MetadataPlatforms = ["wy", "tx", "kg", "kw", "mg"];
    public static readonly string[] LyricCriteria = ["karaoke", "translation", "romanization", "origin"];
    private static readonly MusicMetadataPolicyRecord DefaultMetadataPolicy =
        new(0, LyricCriteria, MetadataPlatforms, MetadataPlatforms);

    private MusicMetadataPolicyRecord MetadataPolicy(DatabaseSession doc) =>
        MusicSettingsStore.ReadMetadataPolicy(doc, scope) ?? DefaultMetadataPolicy;

    private static void ValidateMetadataPolicy(MusicMetadataPolicyRecord policy)
    {
        MusicRules.Require(policy.Revision is >= 0 and <= MusicRules.MaxInteger);
        MusicRules.Require(policy.Platforms.Distinct(StringComparer.Ordinal).Count() == policy.Platforms.Length &&
            policy.Platforms.All(MetadataPlatforms.Contains));
        MusicRules.Require(policy.Enabled.Distinct(StringComparer.Ordinal).Count() == policy.Enabled.Length &&
            policy.Enabled.All(MetadataPlatforms.Contains));
    }

    public Task<MusicMetadataPolicyRecord> GetMetadataPolicyAsync(CancellationToken cancellationToken = default) =>
        ReadAsync(MetadataPolicy, cancellationToken);

    public async Task<MusicMetadataPolicyRecord> SaveMetadataPolicyAsync(
        long ifRevision,
        string[] lyricOrder,
        string[] platforms,
        string[] enabled,
        CancellationToken cancellationToken = default)
    {
        bool mutated = false;
        var saved = await WriteAsync(doc =>
        {
            var stored = MusicSettingsStore.ReadMetadataPolicy(doc, scope);
            var policy = stored ?? DefaultMetadataPolicy;
            MusicRules.Require(ifRevision == policy.Revision, "REVISION_CONFLICT");
            var next = new MusicMetadataPolicyRecord(
                checked(policy.Revision + 1), lyricOrder.ToArray(),
                platforms.ToArray(),
                enabled.ToArray());
            ValidateMetadataPolicy(next);
            MusicRules.Require(next.LyricPriorityOrder.Order().SequenceEqual(LyricCriteria.Order()));
            MusicSettingsStore.WriteMetadataPolicy(doc, scope, stored, next);
            return (next, true);
        }, cancellationToken, onCommitted: () => mutated = true).ConfigureAwait(false);
        if (mutated) InvokeSafe(MetadataPolicyChanged, saved);
        return saved;
    }

    public static readonly string[] SearchPlatforms = ["wy", "tx", "kw", "kg", "mg"];
    private static readonly MusicSearchKindRecord DefaultSearchKind =
        new(SearchPlatforms, SearchPlatforms, 1, 1, 60);
    private static readonly MusicSearchPolicyRecord DefaultSearchPolicy =
        new(0, DefaultSearchKind, DefaultSearchKind);

    private MusicSearchPolicyRecord SearchPolicy(DatabaseSession doc) =>
        MusicSettingsStore.ReadSearchPolicy(doc, scope) ?? DefaultSearchPolicy;

    private static void ValidateSearchKind(MusicSearchKindRecord value)
    {
        MusicRules.Require(value.Pages is >= 1 and <= int.MaxValue &&
            value.Concurrency is >= 1 and <= int.MaxValue &&
            value.CacheMinutes is >= 1 and <= 1440);
        MusicRules.Require(value.Order.Distinct(StringComparer.Ordinal).Count() == value.Order.Length &&
            value.Order.All(SearchPlatforms.Contains) &&
            value.Enabled.Distinct(StringComparer.Ordinal).Count() == value.Enabled.Length &&
            value.Enabled.All(SearchPlatforms.Contains));
    }

    private static void ValidateSearchPolicy(MusicSearchPolicyRecord value)
    {
        MusicRules.Require(value.Revision is >= 0 and <= MusicRules.MaxInteger);
        ValidateSearchKind(value.Songs);
        ValidateSearchKind(value.Playlists);
    }

    public Task<MusicSearchPolicyRecord> GetSearchPolicyAsync(string? kind = null, CancellationToken cancellationToken = default) =>
        ReadAsync(doc =>
        {
            MusicRules.Require(kind is null or "songs" or "playlists");
            return SearchPolicy(doc);
        }, cancellationToken);

    public async Task<MusicSearchPolicyRecord> SaveSearchPolicyAsync(
        long ifRevision,
        MusicSearchKindRecord songs,
        MusicSearchKindRecord playlists,
        CancellationToken cancellationToken = default)
    {
        bool mutated = false;
        var saved = await WriteAsync(doc =>
        {
            var stored = MusicSettingsStore.ReadSearchPolicy(doc, scope);
            var policy = stored ?? DefaultSearchPolicy;
            MusicRules.Require(ifRevision == policy.Revision, "REVISION_CONFLICT");
            var next = new MusicSearchPolicyRecord(checked(policy.Revision + 1), songs, playlists);
            ValidateSearchPolicy(next);
            MusicSettingsStore.WriteSearchPolicy(doc, scope, stored, next);
            return (next, true);
        }, cancellationToken, onCommitted: () => mutated = true).ConfigureAwait(false);
        if (mutated) InvokeSafe(SearchPolicyChanged, saved);
        return saved;
    }

    public static readonly string[] OfficialSourcePlatforms = ["wy", "tx", "kg"];
    private static readonly MusicOfficialSourcesRecord DefaultOfficialSources =
        new(0, OfficialSourcePlatforms, OfficialSourcePlatforms);

    private MusicOfficialSourcesRecord OfficialSources(DatabaseSession doc) =>
        MusicSettingsStore.ReadOfficialSources(doc, scope) ?? DefaultOfficialSources;

    private static void ValidateOfficialSourceSet(string[] enabled)
    {
        MusicRules.Require(enabled.Distinct(StringComparer.Ordinal).Count() == enabled.Length &&
            enabled.All(OfficialSourcePlatforms.Contains));
    }

    public Task<MusicOfficialSourcesRecord> GetOfficialSourcesAsync(CancellationToken cancellationToken = default) =>
        ReadAsync(doc =>
        {
            var settings = OfficialSources(doc);
            return settings;
        }, cancellationToken);

    public async Task<MusicOfficialSourcesRecord> SaveOfficialSourcesAsync(
        long ifRevision,
        string[] enabled,
        CancellationToken cancellationToken = default)
    {
        bool mutated = false;
        var saved = await WriteAsync(doc =>
        {
            var stored = MusicSettingsStore.ReadOfficialSources(doc, scope);
            var settings = stored ?? DefaultOfficialSources;
            var nextEnabled = enabled.ToArray();
            ValidateOfficialSourceSet(nextEnabled);
            MusicRules.Require(ifRevision == settings.Revision, "REVISION_CONFLICT");
            var next = new MusicOfficialSourcesRecord(checked(settings.Revision + 1), OfficialSourcePlatforms, nextEnabled);
            cancellationToken.ThrowIfCancellationRequested();
            MusicSettingsStore.WriteOfficialSources(doc, scope, stored, next);
            return (next, true);
        }, cancellationToken, onCommitted: () => mutated = true).ConfigureAwait(false);
        if (mutated) InvokeSafe(OfficialSourcesChanged, saved);
        return saved;
    }

    private static readonly MusicOnlineSettingsRecord DefaultOnlineSettings = new(0, true);

    private MusicOnlineSettingsRecord Settings(DatabaseSession doc) =>
        MusicSettingsStore.ReadOnlineSettings(doc, scope) ?? DefaultOnlineSettings;

    public Task<MusicOnlineSettingsRecord> GetOnlineSettingsAsync(CancellationToken cancellationToken = default) =>
        ReadAsync(Settings, cancellationToken);

    private MusicQualityPolicyRecord QualityPolicy(DatabaseSession doc) =>
        MusicSettingsStore.ReadQualityPolicy(doc, scope) ?? MusicQualityPolicy.Default();

    private static string QualitySignature(MusicQualityPolicyRecord policy) =>
        policy.Revision.ToString(CultureInfo.InvariantCulture);

    public Task<MusicQualitySettingsResult> GetQualityPolicyAsync(CancellationToken cancellationToken = default) =>
        ReadAsync(doc =>
        {
            var current = QualityPolicy(doc);
            return new MusicQualitySettingsResult(current, QualitySignature(current));
        }, cancellationToken);

    public async Task<MusicQualitySettingsResult> SaveQualityPolicyAsync(
        long ifRevision,
        string request,
        string[] qualityOrder,
        string[] qualityEnabled,
        string[] spatialOrder,
        string[] spatialEnabled,
        CancellationToken cancellationToken = default)
    {
        bool mutated = false;
        var saved = await WriteAsync(doc =>
        {
            var stored = MusicSettingsStore.ReadQualityPolicy(doc, scope);
            var current = stored ?? MusicQualityPolicy.Default();
            MusicRules.Require(ifRevision == current.Revision, "REVISION_CONFLICT");
            var next = new MusicQualityPolicyRecord(
                checked(current.Revision + 1),
                request,
                qualityOrder.ToArray(),
                qualityEnabled.ToArray(),
                spatialOrder.ToArray(),
                spatialEnabled.ToArray());
            MusicQualityPolicy.Validate(next);
            cancellationToken.ThrowIfCancellationRequested();
            MusicSettingsStore.WriteQualityPolicy(doc, scope, stored, next);
            return (new MusicQualitySettingsResult(next, QualitySignature(next)), true);
        }, cancellationToken, onCommitted: () => mutated = true).ConfigureAwait(false);
        if (mutated) InvokeSafe(QualityPolicyChanged, saved);
        return saved;
    }

    public async Task<MusicOnlineSettingsRecord> SaveOnlineSettingsAsync(long ifRevision, bool lyricsEnabled,
        CancellationToken cancellationToken = default)
    {
        var saved = await database.WriteAsync(db =>
        {
            var current = Settings(db);
            MusicRules.Require(current.Revision == ifRevision, "REVISION_CONFLICT");
            var next = new MusicOnlineSettingsRecord(checked(current.Revision + 1), lyricsEnabled);
            db.Execute("INSERT INTO music_playback_settings(scope,lyrics_enabled) VALUES($scope,$enabled) ON CONFLICT(scope) DO UPDATE SET lyrics_enabled=excluded.lyrics_enabled",
                ("$scope", scope), ("$enabled", lyricsEnabled));
            db.Execute("INSERT INTO windows_music_policy_revisions(scope,policy_area,revision) VALUES($scope,'online',$rev) ON CONFLICT(scope,policy_area) DO UPDATE SET revision=excluded.revision",
                ("$scope", scope), ("$rev", next.Revision));
            return next;
        }, cancellationToken).ConfigureAwait(false);
        OnlineSettingsChanged?.Invoke(saved);
        return saved;
    }

    public async Task<MusicFeedbackSettings> GetFeedbackSettingsAsync(CancellationToken cancellationToken = default)
    {
        var (settings, _) = await MusicFeedbackSettingsStore.ReadAsync(database, cancellationToken).ConfigureAwait(false);
        return settings;
    }

    public async Task<bool> IsFeedbackEnabledAsync(string platform, CancellationToken cancellationToken = default) =>
        (await GetFeedbackSettingsAsync(cancellationToken).ConfigureAwait(false)).Enabled.Contains(platform);

    public async Task<MusicFeedbackSettings> SaveFeedbackSettingsAsync(long ifRevision, IReadOnlyList<string> enabled,
        CancellationToken cancellationToken = default)
    {
        MusicRules.Require(enabled.Distinct(StringComparer.Ordinal).Count() == enabled.Count &&
            enabled.All(OfficialSourcePlatforms.Contains));
        var next = new MusicFeedbackSettings(checked(ifRevision + 1), Array.AsReadOnly(enabled.ToArray()));
        await MusicFeedbackSettingsStore.SaveAsync(database, next, new StorageRevision(ifRevision), cancellationToken).ConfigureAwait(false);
        FeedbackSettingsChanged?.Invoke(next);
        return next;
    }

    public Task<MusicPreferencesSnapshot> ExportAsync(CancellationToken token = default) => database.ReadSnapshotAsync(db =>
        new MusicPreferencesSnapshot(Appearance(db), CatalogSource(db), DeviceSettings(db), DesktopLyricSettings(db),
            QualityPolicy(db), OfficialSources(db), MetadataPolicy(db), SearchPolicy(db), Settings(db),
            new MusicFeedbackSettings(db.Revision(MusicFeedbackSettingsStore.Owner).Revision,
                db.Query("SELECT platform FROM music_feedback_platforms WHERE scope='device' AND enabled=1 ORDER BY position",
                    row => row.GetString(0)).ToArray())), token);

    public JsonObject ExportAppearanceTransferJson(MusicAppearanceRecord appearance) => new()
    {
        ["playlistView"] = appearance.PlaylistView, ["playerTheme"] = appearance.PlayerTheme,
        ["colorMode"] = appearance.ColorMode, ["colorPalette"] = appearance.ColorPalette
    };
    public JsonObject ExportDesktopLyricsTransferJson(MusicDesktopLyricsRecord lyrics) => new()
    {
        ["layout"] = lyrics.Layout, ["normalColor"] = lyrics.NormalColor, ["highlightColor"] = lyrics.HighlightColor,
        ["geometry"] = lyrics.Geometry is { } geometry ? new JsonObject
        {
            ["monitor"] = geometry.Monitor, ["x"] = geometry.X, ["y"] = geometry.Y,
            ["width"] = geometry.Width, ["height"] = geometry.Height
        } : null
    };
    public JsonObject ExportPlaybackPolicyTransferJson(MusicPreferencesSnapshot snapshot, int playbackMode, LyricTracks tracks)
    {
        var quality = snapshot.QualityPolicy; var official = snapshot.OfficialSources; var metadata = snapshot.MetadataPolicy;
        return new()
        {
            ["mode"] = playbackMode, ["showTranslation"] = tracks.Translation,
            ["showMainLyric"] = tracks.Main, ["showRomanization"] = tracks.Romanization,
            ["lyricPriorityOrder"] = ToJsonArray(metadata.LyricPriorityOrder), ["qualityRequest"] = quality.Request,
            ["qualityOrder"] = ToJsonArray(quality.QualityOrder), ["qualityEnabled"] = ToJsonArray(quality.QualityEnabled),
            ["spatialOrder"] = ToJsonArray(quality.SpatialOrder), ["spatialEnabled"] = ToJsonArray(quality.SpatialEnabled),
            ["officialPlatforms"] = ToJsonArray(official.Platforms), ["officialEnabled"] = ToJsonArray(official.Enabled),
            ["metadataPlatforms"] = ToJsonArray(metadata.Platforms), ["metadataEnabled"] = ToJsonArray(metadata.Enabled)
        };
    }
    public JsonObject ExportSearchTransferJson(MusicSearchPolicyRecord policy) => new()
    {
        ["songs"] = ToSearchKindObject(policy.Songs), ["playlists"] = ToSearchKindObject(policy.Playlists)
    };
    public JsonObject ExportFeedbackTransferJson(MusicFeedbackSettings settings) => new() { ["enabled"] = ToJsonArray(settings.Enabled) };
    public JsonObject ExportOnlineTransferJson(MusicOnlineSettingsRecord online) => new() { ["lyricsEnabled"] = online.LyricsEnabled };
    public double ExportPlaybackVolumeTransfer(MusicDeviceSettingsRecord device) => Math.Clamp(device.Volume / 100.0, 0.0, 1.0);

    public async Task<SettingsTransferGroupResult> ImportGeneralTransferJsonAsync(JsonElement block, CancellationToken ct = default)
    {
        var result = new SettingsTransferGroupResult("general", "music");
        bool supplied = false;
        if (TryGetObject(block, "musicAppearance", out var appEl))
        {
            var current = await GetAppearanceAsync(ct);
            string pv = current.PlaylistView, pt = current.PlayerTheme, cm = current.ColorMode, cp = current.ColorPalette;
            if (appEl.TryGetProperty("playlistView", out var pvRaw))
            { supplied = true; if (TryGetString(appEl, "playlistView", out var value) && value is "grid" or "list") pv = value; else result.AddUnadopted("invalid_playlistView"); }
            if (appEl.TryGetProperty("playerTheme", out var ptRaw))
            { supplied = true; if (TryGetString(appEl, "playerTheme", out var value) && value == "starlight") pt = value; else result.AddUnadopted("invalid_playerTheme"); }
            if (appEl.TryGetProperty("colorMode", out var cmRaw))
            { supplied = true; if (TryGetString(appEl, "colorMode", out var value) && value is "song" or "fixed") cm = value; else result.AddUnadopted("invalid_colorMode"); }
            if (appEl.TryGetProperty("colorPalette", out var cpRaw))
            { supplied = true; if (TryGetString(appEl, "colorPalette", out var value) && MusicAppearancePalette.IsValid(value)) cp = TryNormalizeHexColor(value, out var normalized) ? normalized : value; else result.AddUnadopted("invalid_colorPalette"); }
            if (current.PlaylistView != pv || current.PlayerTheme != pt || current.ColorMode != cm || current.ColorPalette != cp)
            { await SaveAppearanceAsync(current.Revision, pv, pt, cm, cp, ct); result.Applied++; }
            else if (supplied && result.Unadopted == 0) result.Unchanged++;
        }
        else if (block.TryGetProperty("musicAppearance", out var badAppearance) && badAppearance.ValueKind is not JsonValueKind.Null)
            result.AddUnadopted("invalid_musicAppearance");

        if (block.TryGetProperty("musicCatalogSource", out var catalogRaw))
        {
            supplied = true;
            if (TryGetString(block, "musicCatalogSource", out var platform) && platform is "wy" or "kg")
            {
                var current = await GetCatalogSourceAsync(ct);
                if (current.Platform != platform) { await SaveCatalogSourceAsync(current.Revision, platform, ct); result.Applied++; }
                else if (result.Unadopted == 0) result.Unchanged++;
            }
            else result.AddUnadopted("invalid_musicCatalogSource");
        }
        if (TryGetObject(block, "playbackVolumes", out var volumes) && volumes.TryGetProperty("music", out var musicVolume))
        {
            if (musicVolume.ValueKind == JsonValueKind.Number && musicVolume.TryGetDouble(out double value) && double.IsFinite(value) && value is >= 0 and <= 1)
            {
                var current = await GetDeviceSettingsAsync(ct);
                int pct = Math.Clamp((int)Math.Round(value * 100.0, MidpointRounding.AwayFromZero), 0, 100);
                if (current.Volume != pct) { await SaveDeviceSettingsAsync(current.Revision, pct, ct); result.Applied++; }
                else if (result.Unadopted == 0) result.Unchanged++;
            }
            // AppSettingsTransfer owns invalid playbackVolumes.music accounting.
        }
        if (supplied && result.Applied == 0 && result.Unchanged == 0 && result.Unadopted == 0) result.Unchanged++;
        return result;
    }
    public async Task<SettingsTransferGroupResult> ImportDesktopLyricsTransferJsonAsync(JsonElement block, CancellationToken ct = default)
    {
        var result = new SettingsTransferGroupResult("windows", "desktopLyrics");
        var current = await GetDesktopLyricsAsync(ct);
        string layout = current.Layout, normal = current.NormalColor, highlight = current.HighlightColor;
        bool includeGeometry = false, supplied = false;
        MusicDesktopLyricsGeometryRecord? geom = current.Geometry;
        if (block.TryGetProperty("layout", out _))
        { supplied = true; if (TryGetString(block, "layout", out var value) && value is "single" or "double") layout = value; else result.AddUnadopted("invalid_layout"); }
        if (block.TryGetProperty("normalColor", out _))
        { supplied = true; if (TryGetString(block, "normalColor", out var value) && TryNormalizeHexColor(value, out var normalized)) normal = normalized; else result.AddUnadopted("invalid_normalColor"); }
        if (block.TryGetProperty("highlightColor", out _))
        { supplied = true; if (TryGetString(block, "highlightColor", out var value) && TryNormalizeHexColor(value, out var normalized)) highlight = normalized; else result.AddUnadopted("invalid_highlightColor"); }
        if (block.TryGetProperty("geometry", out var geomEl))
        {
            supplied = true;
            if (geomEl.ValueKind == JsonValueKind.Null) { geom = null; includeGeometry = true; }
            else if (geomEl.ValueKind == JsonValueKind.Object &&
                     TryGetString(geomEl, "monitor", out var mon) && !string.IsNullOrWhiteSpace(mon) && !mon.Any(char.IsControl) &&
                     TryGetDouble(geomEl, "x", out double x) && double.IsFinite(x) &&
                     TryGetDouble(geomEl, "y", out double y) && double.IsFinite(y) &&
                     TryGetDouble(geomEl, "width", out double w) && double.IsFinite(w) && w > 0 &&
                     TryGetDouble(geomEl, "height", out double h) && double.IsFinite(h) && h > 0)
            { geom = new MusicDesktopLyricsGeometryRecord(mon, x, y, w, h); includeGeometry = true; }
            else result.AddUnadopted("invalid_geometry");
        }
        bool changed = current.Layout != layout || current.NormalColor != normal || current.HighlightColor != highlight || current.Geometry != geom;
        if (changed) { await SaveDesktopLyricsAsync(current.Revision, layout, normal, highlight, geom, includeGeometry, ct); result.Applied = 1; }
        else if (supplied && result.Unadopted == 0) result.Unchanged = 1;
        return result;
    }
    public async Task<SettingsTransferGroupResult> ImportMusicPreferencesTransferJsonAsync(JsonElement block, CancellationToken ct = default)
    {
        var result = new SettingsTransferGroupResult("music", "preferences");
        static bool SameKind(MusicSearchKindRecord left, MusicSearchKindRecord right) =>
            left.Pages == right.Pages && left.Concurrency == right.Concurrency && left.CacheMinutes == right.CacheMinutes &&
            left.Order.SequenceEqual(right.Order) && left.Enabled.SequenceEqual(right.Enabled);

        if (block.TryGetProperty("online", out var onlineRaw))
        {
            if (onlineRaw.ValueKind == JsonValueKind.Object)
            {
                if (onlineRaw.TryGetProperty("lyricsEnabled", out _))
                {
                    if (TryGetBool(onlineRaw, "lyricsEnabled", out bool lyricsEnabled))
                    {
                        var current = await GetOnlineSettingsAsync(ct);
                        if (current.LyricsEnabled != lyricsEnabled) { await SaveOnlineSettingsAsync(current.Revision, lyricsEnabled, ct); result.Applied++; }
                        else result.Unchanged++;
                    }
                    else result.AddUnadopted("invalid_lyricsEnabled");
                }
            }
            else if (onlineRaw.ValueKind is not JsonValueKind.Null) result.AddUnadopted("invalid_online");
        }
        if (block.TryGetProperty("playback", out var playbackRaw))
        {
            if (playbackRaw.ValueKind != JsonValueKind.Object) { if (playbackRaw.ValueKind is not JsonValueKind.Null) result.AddUnadopted("invalid_playback"); }
            else
            {
                var current = (await GetQualityPolicyAsync(ct)).Settings;
                string request = current.Request;
                string[] qualityOrder = current.QualityOrder, qualityEnabled = current.QualityEnabled;
                string[] spatialOrder = current.SpatialOrder, spatialEnabled = current.SpatialEnabled;
                bool hasQuality = false;
                if (playbackRaw.TryGetProperty("qualityRequest", out var requestRaw))
                { hasQuality = true; if (TryGetString(playbackRaw, "qualityRequest", out var value) && (value == "auto" || MusicQualityPolicy.RequestTypes.Contains(value, StringComparer.Ordinal))) request = value; else result.AddUnadopted("invalid_qualityRequest"); }
                foreach (var (key, allowed, assign) in new (string, string[], Action<string[]> )[]
                {
                    ("qualityOrder", MusicQualityPolicy.Categories, value => qualityOrder = value),
                    ("qualityEnabled", MusicQualityPolicy.Categories, value => qualityEnabled = value),
                    ("spatialOrder", MusicQualityPolicy.Spatial, value => spatialOrder = value),
                    ("spatialEnabled", MusicQualityPolicy.Spatial, value => spatialEnabled = value)
                })
                {
                    if (!playbackRaw.TryGetProperty(key, out var raw)) continue;
                    hasQuality = true;
                    if (!TryGetStringArray(playbackRaw, key, out var values) || values.Distinct(StringComparer.Ordinal).Count() != values.Length || values.Any(value => !allowed.Contains(value, StringComparer.Ordinal)))
                    { result.AddUnadopted("invalid_" + key); continue; }
                    assign(values);
                }
                if (hasQuality)
                {
                    qualityOrder = NormalizeOrderedSubset(qualityOrder, MusicQualityPolicy.Categories, appendMissing: true);
                    qualityEnabled = NormalizeOrderedSubset(qualityEnabled, qualityOrder, appendMissing: false);
                    spatialOrder = NormalizeOrderedSubset(spatialOrder, MusicQualityPolicy.Spatial, appendMissing: true);
                    spatialEnabled = NormalizeOrderedSubset(spatialEnabled, spatialOrder, appendMissing: false);
                    if (request != current.Request || !qualityOrder.SequenceEqual(current.QualityOrder) || !qualityEnabled.SequenceEqual(current.QualityEnabled) || !spatialOrder.SequenceEqual(current.SpatialOrder) || !spatialEnabled.SequenceEqual(current.SpatialEnabled))
                    { await SaveQualityPolicyAsync(current.Revision, request, qualityOrder, qualityEnabled, spatialOrder, spatialEnabled, ct); result.Applied++; }
                    else if (result.Unadopted == 0) result.Unchanged++;
                }

                if (playbackRaw.TryGetProperty("officialEnabled", out var officialRaw))
                {
                    if (!TryGetStringArray(playbackRaw, "officialEnabled", out var imported) || imported.Distinct(StringComparer.Ordinal).Count() != imported.Length || imported.Any(value => !OfficialSourcePlatforms.Contains(value))) result.AddUnadopted("invalid_officialEnabled");
                    else
                    {
                        var currentOfficial = await GetOfficialSourcesAsync(ct);
                        var values = NormalizeOrderedSubset(imported, OfficialSourcePlatforms, appendMissing: false);
                        if (!values.SequenceEqual(currentOfficial.Enabled)) { await SaveOfficialSourcesAsync(currentOfficial.Revision, values, ct); result.Applied++; }
                        else if (result.Unadopted == 0) result.Unchanged++;
                    }
                }

                if (playbackRaw.TryGetProperty("metadataPlatforms", out var metadataPlatformsRaw) || playbackRaw.TryGetProperty("metadataEnabled", out _) || playbackRaw.TryGetProperty("lyricPriorityOrder", out _))
                {
                    var currentMetadata = await GetMetadataPolicyAsync(ct);
                    var lyrics = currentMetadata.LyricPriorityOrder;
                    if (playbackRaw.TryGetProperty("lyricPriorityOrder", out _))
                    {
                        if (TryGetStringArray(playbackRaw, "lyricPriorityOrder", out var items) && items.Order().SequenceEqual(LyricCriteria.Order())) lyrics = items;
                        else result.AddUnadopted("invalid_lyricPriorityOrder");
                    }
                    string[] order = currentMetadata.Platforms, enabled = currentMetadata.Enabled;
                    bool valid = true;
                    if (playbackRaw.TryGetProperty("metadataPlatforms", out _))
                    {
                        if (TryGetStringArray(playbackRaw, "metadataPlatforms", out var values) && values.Distinct(StringComparer.Ordinal).Count() == values.Length && values.All(MetadataPlatforms.Contains)) order = values;
                        else { result.AddUnadopted("invalid_metadataPlatforms"); valid = false; }
                    }
                    if (playbackRaw.TryGetProperty("metadataEnabled", out _))
                    {
                        if (TryGetStringArray(playbackRaw, "metadataEnabled", out var values) && values.Distinct(StringComparer.Ordinal).Count() == values.Length && values.All(MetadataPlatforms.Contains)) enabled = values;
                        else { result.AddUnadopted("invalid_metadataEnabled"); valid = false; }
                    }
                    if (valid)
                    {
                        order = NormalizeOrderedSubset(order, MetadataPlatforms, appendMissing: true);
                        enabled = NormalizeOrderedSubset(enabled, order, appendMissing: false);
                        if (!lyrics.SequenceEqual(currentMetadata.LyricPriorityOrder) || !order.SequenceEqual(currentMetadata.Platforms) || !enabled.SequenceEqual(currentMetadata.Enabled)) { await SaveMetadataPolicyAsync(currentMetadata.Revision, lyrics, order, enabled, ct); result.Applied++; }
                        else if (result.Unadopted == 0) result.Unchanged++;
                    }
                }
            }
        }
        if (block.TryGetProperty("search", out var searchRaw))
        {
            if (searchRaw.ValueKind != JsonValueKind.Object) { if (searchRaw.ValueKind is not JsonValueKind.Null) result.AddUnadopted("invalid_search"); }
            else
            {
                var current = await GetSearchPolicyAsync(null, ct);
                var songs = current.Songs; var playlists = current.Playlists;
                bool any = false;
                if (searchRaw.TryGetProperty("songs", out var songsRaw))
                {
                    if (songsRaw.ValueKind == JsonValueKind.Object) songs = ParseSearchKind(songsRaw, current.Songs); else result.AddUnadopted("invalid_songs");
                    any = true;
                }
                if (searchRaw.TryGetProperty("playlists", out var playlistsRaw))
                {
                    if (playlistsRaw.ValueKind == JsonValueKind.Object) playlists = ParseSearchKind(playlistsRaw, current.Playlists); else result.AddUnadopted("invalid_playlists");
                    any = true;
                }
                if (any)
                {
                    if (!SameKind(songs, current.Songs) || !SameKind(playlists, current.Playlists)) { await SaveSearchPolicyAsync(current.Revision, songs, playlists, ct); result.Applied++; }
                    else if (result.Unadopted == 0) result.Unchanged++;
                }
            }
        }
        if (block.TryGetProperty("feedback", out var feedbackRaw))
        {
            if (feedbackRaw.ValueKind == JsonValueKind.Object)
            {
                if (feedbackRaw.TryGetProperty("enabled", out _))
                {
                    if (TryGetStringArray(feedbackRaw, "enabled", out var feedbackValues) && feedbackValues.Distinct(StringComparer.Ordinal).Count() == feedbackValues.Length && feedbackValues.All(OfficialSourcePlatforms.Contains))
                    {
                        var current = await GetFeedbackSettingsAsync(ct);
                        var enabled = NormalizeOrderedSubset(feedbackValues, OfficialSourcePlatforms, appendMissing: false);
                        if (!enabled.SequenceEqual(current.Enabled)) { await SaveFeedbackSettingsAsync(current.Revision, enabled, ct); result.Applied++; }
                        else if (result.Unadopted == 0) result.Unchanged++;
                    }
                    else result.AddUnadopted("invalid_feedback_enabled");
                }
            }
            else if (feedbackRaw.ValueKind is not JsonValueKind.Null) result.AddUnadopted("invalid_feedback");
        }
        return result;
    }
    private static MusicSearchKindRecord ParseSearchKind(JsonElement el, MusicSearchKindRecord fallback)
    {
        string[] order = NormalizeOrderedSubset(
            TryGetStringArray(el, "order", out var o) ? o : fallback.Order,
            SearchPlatforms, appendMissing: true);
        string[] enabled = NormalizeOrderedSubset(
            TryGetStringArray(el, "enabled", out var en) ? en : fallback.Enabled,
            order, appendMissing: false);
        long pages = TryGetInt64(el, "pages", out long p) && p is >= 1 and <= int.MaxValue ? p : fallback.Pages;
        long conc = TryGetInt64(el, "concurrency", out long c) && cmBound(c) ? c : fallback.Concurrency;
        long cache = TryGetInt64(el, "cacheMinutes", out long cm) && cm is >= 1 and <= 1440 ? cm : fallback.CacheMinutes;
        return new MusicSearchKindRecord(order, enabled, pages, conc, cache);

        static bool cmBound(long v) => v is >= 1 and <= int.MaxValue;
    }
    private static JsonObject ToSearchKindObject(MusicSearchKindRecord rec) => new()
    {
        ["order"] = ToJsonArray(rec.Order),
        ["enabled"] = ToJsonArray(rec.Enabled),
        ["pages"] = rec.Pages,
        ["concurrency"] = rec.Concurrency,
        ["cacheMinutes"] = rec.CacheMinutes
    };
}
