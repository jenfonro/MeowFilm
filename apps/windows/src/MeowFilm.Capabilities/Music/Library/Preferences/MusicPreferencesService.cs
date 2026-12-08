using System.Globalization;
using System.Text.Json;
using System.Text.Json.Nodes;
using static MeowFilm.Core.SettingsTransferJson;
using MeowFilm.Capabilities.Feedback;
using MeowFilm.Platform.Storage;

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
    public event Action<MusicSearchHistoryRecord>? SearchHistoryChanged;
    public event Action<MusicFeedbackSettings>? FeedbackSettingsChanged;
    private Task<T> ReadAsync<T>(Func<DatabaseSession, T> read, CancellationToken token) => database.ReadSnapshotAsync(read, token);
    private async Task<T> WriteAsync<T>(Func<DatabaseSession, (T Result, bool Mutate)> write, CancellationToken token, Action? onCommitted = null)
    {
        var saved = await database.WriteAsync(write, token).ConfigureAwait(false);
        if (saved.Mutate)
        {
            onCommitted?.Invoke();
            if (saved.Result is MusicDeviceSettingsRecord device) DeviceSettingsChanged?.Invoke(device);
            if (saved.Result is MusicSearchHistoryRecord history) SearchHistoryChanged?.Invoke(history);
        }
        return saved.Result;
    }
    private static void InvokeSafe<T>(Action<T>? listeners, T value) => listeners?.Invoke(value);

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
    private static readonly MusicMetadataPolicyRecord DefaultMetadataPolicy =
        new(0, MetadataPlatforms, MetadataPlatforms);

    private static string[] MetadataOrder(MusicMetadataPolicyRecord policy) =>
        policy.Platforms.Concat(policy.Enabled.Except(policy.Platforms, StringComparer.Ordinal)).ToArray();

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
                checked(policy.Revision + 1),
                platforms.ToArray(),
                enabled.ToArray());
            ValidateMetadataPolicy(next);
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
    private static readonly MusicSearchHistoryRecord DefaultSearchHistory = new(0, []);

    private MusicSearchPolicyRecord SearchPolicy(DatabaseSession doc) =>
        MusicSettingsStore.ReadSearchPolicy(doc, scope) ?? DefaultSearchPolicy;

    private MusicSearchHistoryRecord SearchHistory(DatabaseSession doc) =>
        MusicSettingsStore.ReadSearchHistory(doc, scope) ?? DefaultSearchHistory;

    private static string ValidateSearchText(string raw)
    {
        string text = raw.Trim();
        MusicRules.Require(text.Length > 0 && !text.Any(char.IsControl));
        return text;
    }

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

    public Task<MusicSearchHistoryRecord> GetSearchHistoryAsync(CancellationToken cancellationToken = default) =>
        ReadAsync(SearchHistory, cancellationToken);

    public Task<MusicSearchHistoryRecord> RecordSearchHistoryAsync(
        string text,
        string kind,
        CancellationToken cancellationToken = default) =>
        WriteAsync(doc =>
        {
            var history = SearchHistory(doc);
            string normalized = ValidateSearchText(text);
            MusicRules.Require(kind is "local" or "songs" or "playlists");
            long now = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
            var nextItems = new List<MusicSearchHistoryItemRecord> { new(normalized, kind, now) };
            foreach (var old in history.Items)
                if (old.Text != normalized)
                    nextItems.Add(old);
            var nextHistory = new MusicSearchHistoryRecord(checked(history.Revision + 1), nextItems.ToArray());
            MusicSettingsStore.WriteSearchHistory(doc, scope, history, nextHistory);
            return (nextHistory, true);
        }, cancellationToken);

    public Task<MusicSearchHistoryRecord> ClearSearchHistoryAsync(
        long ifRevision,
        bool confirm,
        CancellationToken cancellationToken = default) =>
        WriteAsync(doc =>
        {
            var history = SearchHistory(doc);
            MusicRules.Require(ifRevision == history.Revision, "REVISION_CONFLICT");
            MusicRules.Require(confirm, "CONFIRMATION_REQUIRED");
            var nextHistory = new MusicSearchHistoryRecord(checked(history.Revision + 1), []);
            MusicSettingsStore.WriteSearchHistory(doc, scope, history, nextHistory);
            return (nextHistory, true);
        }, cancellationToken);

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
    public JsonObject ExportPlaybackPolicyTransferJson(MusicPreferencesSnapshot snapshot, int playbackMode, bool showTranslation)
    {
        var quality = snapshot.QualityPolicy; var official = snapshot.OfficialSources; var metadata = snapshot.MetadataPolicy;
        return new()
        {
            ["mode"] = playbackMode, ["showTranslation"] = showTranslation, ["qualityRequest"] = quality.Request,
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

    public async Task<bool> ImportGeneralTransferJsonAsync(JsonElement block, CancellationToken ct = default)
    {
        bool musicTouched = false;

        if (TryGetObject(block, "musicAppearance", out var appEl))
        {
            var current = await GetAppearanceAsync(ct);
            string pv = TryGetString(appEl, "playlistView", out var pvStr) && pvStr is "grid" or "list" ? pvStr : current.PlaylistView;
            string pt = TryGetString(appEl, "playerTheme", out var ptStr) && ptStr == "starlight" ? ptStr : current.PlayerTheme;
            string cm = TryGetString(appEl, "colorMode", out var cmStr) && cmStr is "song" or "fixed" ? cmStr : current.ColorMode;
            string cp = current.ColorPalette;
            if (TryGetString(appEl, "colorPalette", out var cpStr) && MusicAppearancePalette.IsValid(cpStr))
                cp = TryNormalizeHexColor(cpStr, out var c) ? c : cpStr;
            await SaveAppearanceAsync(current.Revision, pv, pt, cm, cp, ct);
            musicTouched = true;
        }

        if (TryGetString(block, "musicCatalogSource", out var catPlat) && catPlat is "wy" or "kg")
        {
            var current = await GetCatalogSourceAsync(ct);
            if (current.Platform != catPlat)
                await SaveCatalogSourceAsync(current.Revision, catPlat, ct);
            musicTouched = true;
        }

        if (TryGetObject(block, "playbackVolumes", out var volsEl))
        {
            if (TryGetDouble(volsEl, "music", out double mv) && mv is >= 0 and <= 1)
            {
                var current = await GetDeviceSettingsAsync(ct);
                int pct = Math.Clamp((int)Math.Round(mv * 100.0, MidpointRounding.AwayFromZero), 0, 100);
                await SaveDeviceSettingsAsync(current.Revision, pct, ct);
                musicTouched = true;
            }
        }
        return musicTouched;
    }
    public async Task ImportDesktopLyricsTransferJsonAsync(JsonElement block, CancellationToken ct = default)
    {
        var current = await GetDesktopLyricsAsync(ct);
        string layout = TryGetString(block, "layout", out var l) && l is "single" or "double" ? l : current.Layout;
        string normal = TryGetString(block, "normalColor", out var nc) && TryNormalizeHexColor(nc, out var pnc)
            ? pnc : current.NormalColor;
        string highlight = TryGetString(block, "highlightColor", out var hc) && TryNormalizeHexColor(hc, out var phc)
            ? phc : current.HighlightColor;
        bool includeGeometry = false;
        MusicDesktopLyricsGeometryRecord? geom = current.Geometry;
        if (block.TryGetProperty("geometry", out var geomEl))
        {
            if (geomEl.ValueKind == JsonValueKind.Null)
            {
                geom = null;
                includeGeometry = true;
            }
            else if (geomEl.ValueKind == JsonValueKind.Object &&
                     TryGetString(geomEl, "monitor", out var mon) && !string.IsNullOrWhiteSpace(mon) &&
                     TryGetDouble(geomEl, "x", out double x) &&
                     TryGetDouble(geomEl, "y", out double y) &&
                     TryGetDouble(geomEl, "width", out double w) && w > 0 &&
                     TryGetDouble(geomEl, "height", out double h) && h > 0)
            {
                geom = new MusicDesktopLyricsGeometryRecord(mon, x, y, w, h);
                includeGeometry = true;
            }
        }
        await SaveDesktopLyricsAsync(current.Revision, layout, normal, highlight, geom, includeGeometry, ct);
    }
    public async Task ImportMusicPreferencesTransferJsonAsync(JsonElement block, CancellationToken ct = default)
    {
        if (TryGetObject(block, "online", out var onlineEl) && TryGetBool(onlineEl, "lyricsEnabled", out bool lyricsEnabled))
        {
            var current = await GetOnlineSettingsAsync(ct);
            await SaveOnlineSettingsAsync(current.Revision, lyricsEnabled, ct);
        }
        if (TryGetObject(block, "playback", out var pbEl))
        {
            bool hasQuality = pbEl.TryGetProperty("qualityRequest", out _) ||
                              pbEl.TryGetProperty("qualityOrder", out _) ||
                              pbEl.TryGetProperty("qualityEnabled", out _) ||
                              pbEl.TryGetProperty("spatialOrder", out _) ||
                              pbEl.TryGetProperty("spatialEnabled", out _);
            if (hasQuality)
            {
                var current = (await GetQualityPolicyAsync(ct)).Settings;
                string req = TryGetString(pbEl, "qualityRequest", out var qr) && (qr == "auto" || MusicQualityPolicy.RequestTypes.Contains(qr, StringComparer.Ordinal))
                    ? qr : current.Request;
                string[] qOrder = NormalizeOrderedSubset(
                    TryGetStringArray(pbEl, "qualityOrder", out var qo) ? qo : current.QualityOrder,
                    MusicQualityPolicy.Categories, appendMissing: true);
                string[] qEnabled = NormalizeOrderedSubset(
                    TryGetStringArray(pbEl, "qualityEnabled", out var qe) ? qe : current.QualityEnabled,
                    qOrder, appendMissing: false);
                string[] sOrder = NormalizeOrderedSubset(
                    TryGetStringArray(pbEl, "spatialOrder", out var so) ? so : current.SpatialOrder,
                    MusicQualityPolicy.Spatial, appendMissing: true);
                string[] sEnabled = NormalizeOrderedSubset(
                    TryGetStringArray(pbEl, "spatialEnabled", out var se) ? se : current.SpatialEnabled,
                    sOrder, appendMissing: false);
                await SaveQualityPolicyAsync(current.Revision, req, qOrder, qEnabled, sOrder, sEnabled, ct);
            }

            if (TryGetStringArray(pbEl, "officialEnabled", out var offEn))
            {
                var current = await GetOfficialSourcesAsync(ct);
                string[] enabled = NormalizeOrderedSubset(offEn, OfficialSourcePlatforms, appendMissing: false);
                await SaveOfficialSourcesAsync(current.Revision, enabled, ct);
            }

            if (pbEl.TryGetProperty("metadataPlatforms", out _) || pbEl.TryGetProperty("metadataEnabled", out _))
            {
                var current = await GetMetadataPolicyAsync(ct);
                string[] mOrder = NormalizeOrderedSubset(
                    TryGetStringArray(pbEl, "metadataPlatforms", out var mp) ? mp : current.Platforms,
                    SearchPlatforms, appendMissing: true);
                string[] mEnabled = NormalizeOrderedSubset(
                    TryGetStringArray(pbEl, "metadataEnabled", out var me) ? me : current.Enabled,
                    mOrder, appendMissing: false);
                await SaveMetadataPolicyAsync(current.Revision, mOrder, mEnabled, ct);
            }
        }

        if (TryGetObject(block, "search", out var searchEl))
        {
            var current = await GetSearchPolicyAsync(null, ct);
            var songs = TryGetObject(searchEl, "songs", out var sEl) ? ParseSearchKind(sEl, current.Songs) : current.Songs;
            var playlists = TryGetObject(searchEl, "playlists", out var pEl) ? ParseSearchKind(pEl, current.Playlists) : current.Playlists;
            await SaveSearchPolicyAsync(current.Revision, songs, playlists, ct);
        }

        if (TryGetObject(block, "feedback", out var fbEl) && TryGetStringArray(fbEl, "enabled", out var fbEnabled))
        {
            var current = await GetFeedbackSettingsAsync(ct);
            string[] enabled = NormalizeOrderedSubset(fbEnabled, OfficialSourcePlatforms, appendMissing: false);
            await SaveFeedbackSettingsAsync(current.Revision, enabled, ct);
        }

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
