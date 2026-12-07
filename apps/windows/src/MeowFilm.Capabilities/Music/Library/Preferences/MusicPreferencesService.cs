using System.Globalization;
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

    /// <summary>Restores exported values through the same validated, confirmed setting writes used by the page.</summary>
    public async Task ImportAsync(MusicPreferencesSnapshot snapshot, CancellationToken token = default)
    {
        var current = await ExportAsync(token).ConfigureAwait(false);
        var appearance = snapshot.Appearance;
        await SaveAppearanceAsync(current.Appearance.Revision, appearance.PlaylistView, appearance.PlayerTheme,
            appearance.ColorMode, appearance.ColorPalette, token).ConfigureAwait(false);
        await SaveCatalogSourceAsync(current.CatalogSource.Revision, snapshot.CatalogSource.Platform, token).ConfigureAwait(false);
        await SaveDeviceSettingsAsync(current.DeviceSettings.Revision, checked((int)snapshot.DeviceSettings.Volume), token).ConfigureAwait(false);
        var lyrics = snapshot.DesktopLyrics;
        await SaveDesktopLyricsAsync(current.DesktopLyrics.Revision, lyrics.Layout, lyrics.NormalColor, lyrics.HighlightColor,
            lyrics.Geometry, lyrics.Geometry is not null, token).ConfigureAwait(false);
        var quality = snapshot.QualityPolicy;
        await SaveQualityPolicyAsync(current.QualityPolicy.Revision, quality.Request, quality.QualityOrder, quality.QualityEnabled,
            quality.SpatialOrder, quality.SpatialEnabled, token).ConfigureAwait(false);
        await SaveOfficialSourcesAsync(current.OfficialSources.Revision, snapshot.OfficialSources.Enabled, token).ConfigureAwait(false);
        await SaveMetadataPolicyAsync(current.MetadataPolicy.Revision, snapshot.MetadataPolicy.Platforms, snapshot.MetadataPolicy.Enabled, token).ConfigureAwait(false);
        await SaveSearchPolicyAsync(current.SearchPolicy.Revision, snapshot.SearchPolicy.Songs, snapshot.SearchPolicy.Playlists, token).ConfigureAwait(false);
        await SaveOnlineSettingsAsync(current.OnlineSettings.Revision, snapshot.OnlineSettings.LyricsEnabled, token).ConfigureAwait(false);
        await SaveFeedbackSettingsAsync(current.FeedbackSettings.Revision, snapshot.FeedbackSettings.Enabled, token).ConfigureAwait(false);
    }
}
