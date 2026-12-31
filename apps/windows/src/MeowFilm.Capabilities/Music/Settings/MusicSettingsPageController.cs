using MeowFilm.Core.Runtime;
using System.Collections.ObjectModel;
using System.ComponentModel;
using MeowFilm.Capabilities.Library;
using MeowFilm.Capabilities.Scripting;
using MeowFilm.Threading;
using MeowFilm.Core.Debug;
using MeowFilm.Platform.Storage;
using Microsoft.UI.Xaml.Media;

namespace MeowFilm.Capabilities;

/// <summary>Settings commands borrow domain services; page lifetime never owns a dispatched save.</summary>
public sealed class MusicSettingsPageController : INotifyPropertyChanged, IDisposable
{
    private readonly MusicPreferencesService preferences;
    private readonly MusicExclusionService exclusions;
    private readonly MusicQueueService queue;
    private readonly MusicSongService songs;
    private readonly Func<Task> clearPlaybackCache;
    private MusicPreferencesSnapshot? snapshot;
    private long? exclusionsRevision;
    private readonly OwnerDispatcher dispatcher;
    private bool disposed;
    private Task? sourceLoad;
    public MusicSourcesSettingsController Sources { get; }
    public MusicSettingsPageController(MusicPreferencesService preferences, MusicExclusionService exclusions,
        MusicQueueService queue, MusicSongService songs, MusicScriptOwner scripts,
        Func<string, Task> revokeSource, Func<Task> clearPlaybackCache,
        Func<string, Task<MusicOfficialCheckResult>> checkOfficialSource, OwnerDispatcher dispatcher,
        IRuntimeRecovery? runtimeRecovery)
    {
        this.preferences = preferences; this.exclusions = exclusions; this.queue = queue; this.songs = songs;
        this.clearPlaybackCache = clearPlaybackCache; this.dispatcher = dispatcher;
        Sources = new(preferences, scripts, revokeSource, checkOfficialSource, runtimeRecovery);
        preferences.AppearanceChanged += OnAppearanceChanged; preferences.CatalogSourceChanged += OnCatalogSourceChanged;
        preferences.DesktopLyricsChanged += OnDesktopLyricsChanged; preferences.QualityPolicyChanged += OnQualityPolicyChanged;
        preferences.MetadataPolicyChanged += OnMetadataPolicyChanged; preferences.SearchPolicyChanged += OnSearchPolicyChanged;
        preferences.OnlineSettingsChanged += OnOnlineSettingsChanged;
        exclusions.SourceExclusionsChanged += OnSourceExclusionsChanged;
    }
    public event PropertyChangedEventHandler? PropertyChanged;
    public MusicSearchKindSettings SongSearch { get; } = new("songs");
    public MusicSearchKindSettings PlaylistSearch { get; } = new("playlists");
    public ObservableCollection<MusicPlatformPriorityRow> LyricOrder { get; } = [];
    public ObservableCollection<MusicPlatformPriorityRow> MetadataPlatforms { get; } = [];
    public ObservableCollection<MusicQualityRow> QualityCategories { get; } = [];
    public ObservableCollection<MusicQualityRow> SpatialQualities { get; } = [];
    public ObservableCollection<MusicSourceExclusionRow> SourceExclusions { get; } = [];
    public ObservableCollection<MusicExclusionOption> ExclusionSongs { get; } = [];
    public ObservableCollection<MusicExclusionOption> ExclusionProviders { get; } = [];
    public IReadOnlyList<MusicExclusionOption> ExclusionPlatforms { get; } = MusicSourceRow.AllPlatforms.Select(p => new MusicExclusionOption(p, MusicSourceRow.PlatformName(p))).ToArray();
    public string[] PlaybackQualityOptions { get; } = ["auto", "128k", "192k", "320k", "flac", "flac24bit", "master"];
    public MusicCatalogChoice[] CatalogSourceChoices { get; } = [new("wy", "网易云"), new("kg", "酷狗")];
    public MusicCatalogChoice[] ColorModes { get; } = [new("song", "跟随歌曲"), new("fixed", "固定配色")];
    public MusicCatalogChoice[] PlaylistViews { get; } = [new("grid", "封面网格"), new("list", "封面列表")];
    public MusicCatalogChoice[] DesktopLayouts { get; } = [new("single", "单行"), new("double", "双行")];
    public bool CanEdit => snapshot is not null;
    public bool HasSourceExclusions => SourceExclusions.Count > 0;
    public bool CanClearPlaybackCache => true;
    public string CatalogSourcePlatform => snapshot?.CatalogSource.Platform ?? "wy";
    public string PlaybackQualityRequest => snapshot?.QualityPolicy.Request ?? "auto";
    public string AppearanceColorMode => snapshot?.Appearance.ColorMode ?? "song";
    public string AppearanceColorPalette => snapshot?.Appearance.ColorPalette ?? "lilac";
    public string AppearancePlaylistView => snapshot?.Appearance.PlaylistView ?? "grid";
    public bool PlaylistListView => AppearancePlaylistView == "list";
    public string DesktopLyricLayout => snapshot?.DesktopLyrics.Layout ?? "single";
    public string DesktopLyricNormalColor => snapshot?.DesktopLyrics.NormalColor ?? "#FFB5C5";
    public string DesktopLyricHighlightColor => snapshot?.DesktopLyrics.HighlightColor ?? "#FFF2A8";
    public bool OnlineLyricsEnabled => snapshot?.OnlineSettings.LyricsEnabled == true;
    public bool CanEditFixedAppearance => CanEdit && AppearanceColorMode == "fixed";
    internal Brush PlayerPalette(Brush cover) => AppearanceColorMode == "fixed" ? MusicAppearancePalette.Brush(AppearanceColorPalette) : cover;

    internal async Task PreloadLocalAsync(CancellationToken token = default)
    {
        if (snapshot is null) await ReadPreferencesAsync();
        token.ThrowIfCancellationRequested();
        if (exclusionsRevision is null) await ReloadExclusionsAsync();
    }
    public async Task ActivateSettingsAsync()
    {
        await PreloadLocalAsync();
        sourceLoad ??= LoadSourcesInBackgroundAsync();
    }
    private async Task LoadSourcesInBackgroundAsync()
    {
        try { await Sources.EnsureLoadedAsync(); }
        catch (OperationCanceledException) { }
        catch (Exception error) { DebugLog.Warn(DebugCategories.MusicPlayback, "settings", "sources.background_load_failed", error: error); }
    }
    internal async Task RefreshExclusionOptionsAsync()
    {
        await Sources.EnsureLoadedAsync();
        var currentQueue = await queue.ReadQueueAsync();
        var songRecords = await songs.ReadSongsAsync(currentQueue.Entries.Select(e => e.SongId).Distinct().ToArray());
        Reconcile(ExclusionSongs, songRecords.Values.Select(s => new MusicExclusionOption(s.SongId, s.Title, s.Artist)).ToArray(), r => r.Key);
        Reconcile(ExclusionProviders, new[] { new MusicExclusionOption("official", "官方音源") }.Concat(Sources.Items.Where(s => s.IsScript).Select(s => new MusicExclusionOption(s.InstallationId!, s.Name))).ToArray(), r => r.Key);
    }
    public async Task ReadPreferencesAsync() { snapshot = await preferences.ExportAsync(); Apply(); }
    public Task DeactivateSettingsAsync() => Task.CompletedTask;
    private void Apply()
    {
        var value = snapshot!;
        SongSearch.Apply(value.SearchPolicy.Songs); PlaylistSearch.Apply(value.SearchPolicy.Playlists);
        ReconcilePriorityRows(LyricOrder, value.MetadataPolicy.LyricPriorityOrder, r => r.Platform, key => new(key, true), (_, _) => { });
        ReconcilePriorityRows(MetadataPlatforms, value.MetadataPolicy.Platforms.Concat(MusicPreferencesService.MetadataPlatforms.Except(value.MetadataPolicy.Platforms)).ToArray(), r => r.Platform, key => new(key, value.MetadataPolicy.Enabled.Contains(key)), (r, key) => r.Apply(value.MetadataPolicy.Enabled.Contains(key)));
        QualityRows(QualityCategories, value.QualityPolicy.QualityOrder.Concat(MusicQualityPolicy.Categories.Except(value.QualityPolicy.QualityOrder)).ToArray(), value.QualityPolicy.QualityEnabled);
        QualityRows(SpatialQualities, value.QualityPolicy.SpatialOrder.Concat(MusicQualityPolicy.Spatial.Except(value.QualityPolicy.SpatialOrder)).ToArray(), value.QualityPolicy.SpatialEnabled);
        foreach (var name in new[] { nameof(CanEdit), nameof(CatalogSourcePlatform), nameof(PlaybackQualityRequest), nameof(AppearanceColorMode), nameof(AppearanceColorPalette), nameof(AppearancePlaylistView), nameof(PlaylistListView), nameof(DesktopLyricLayout), nameof(DesktopLyricNormalColor), nameof(DesktopLyricHighlightColor), nameof(OnlineLyricsEnabled), nameof(CanEditFixedAppearance) })
            PropertyChanged?.Invoke(this, new(name));
    }
    private static void QualityRows(ObservableCollection<MusicQualityRow> rows, string[] order, string[] enabled) =>
        ReconcilePriorityRows(rows, order, r => r.Key, key => new(key, enabled.Contains(key)), (r, key) => r.Apply(enabled.Contains(key)));
    internal static void ReconcilePriorityRows<T>(ObservableCollection<T> rows, IReadOnlyList<string> keys, Func<T, string> keyOf, Func<string, T> create, Action<T, string> apply)
    {
        var next = keys.Select(key => { var row = rows.FirstOrDefault(r => keyOf(r) == key); if (row is null) return create(key); apply(row, key); return row; }).ToArray();
        Reconcile(rows, next, keyOf);
    }
    internal static void Reconcile<T, TKey>(ObservableCollection<T> rows, IReadOnlyList<T> next, Func<T, TKey> keyOf)
    {
        for (int i = 0; i < next.Count; i++)
        {
            var match = rows.FirstOrDefault(r => EqualityComparer<TKey>.Default.Equals(keyOf(r), keyOf(next[i])));
            int old = match is null ? -1 : rows.IndexOf(match);
            if (old < 0) rows.Insert(i, next[i]);
            else { if (old != i) rows.Move(old, i); if (!Equals(rows[i], next[i])) rows[i] = next[i]; }
        }
        while (rows.Count > next.Count) rows.RemoveAt(rows.Count - 1);
    }
    private static bool IsRevisionConflict(Exception error) =>
        error is MusicLibraryException { Code: "REVISION_CONFLICT" } || error is StorageException { Error: StorageError.Conflict };
    private async Task MutateAsync(Func<Task> operation)
    {
        try { await operation(); }
        catch (Exception error) when (IsRevisionConflict(error)) { snapshot = await preferences.ExportAsync(); Apply(); throw; }
    }
    private async Task<T> MutateResultAsync<T>(Func<Task<T>> operation)
    {
        try { return await operation(); }
        catch (Exception error) when (IsRevisionConflict(error)) { snapshot = await preferences.ExportAsync(); Apply(); throw; }
    }

    public async Task SetCatalogSourceAsync(string value) => await MutateAsync(async () => { var saved = await preferences.SaveCatalogSourceAsync(snapshot!.CatalogSource.Revision, value, CancellationToken.None); snapshot = snapshot! with { CatalogSource = saved }; Apply(); });
    public async Task SetAppearanceAsync(string setting, string value) => await MutateAsync(async () =>
    {
        var old = snapshot!.Appearance;
        var saved = await preferences.SaveAppearanceAsync(old.Revision, setting == "playlistView" ? value : old.PlaylistView, old.PlayerTheme, setting == "colorMode" ? value : old.ColorMode, setting == "colorPalette" ? value : old.ColorPalette, CancellationToken.None);
        snapshot = snapshot! with { Appearance = saved }; Apply();
    });
    public async Task SetDesktopLyricsAsync(string setting, string value) => await MutateAsync(async () =>
    {
        var old = snapshot!.DesktopLyrics;
        var saved = await preferences.SaveDesktopLyricsAsync(old.Revision, setting == "layout" ? value : old.Layout, setting == "normalColor" ? value : old.NormalColor, setting == "highlightColor" ? value : old.HighlightColor, cancellationToken: CancellationToken.None);
        snapshot = snapshot! with { DesktopLyrics = saved }; Apply();
    });
    public async Task SetOnlineLyricsAsync(bool enabled) => await MutateAsync(async () => { var saved = await preferences.SaveOnlineSettingsAsync(snapshot!.OnlineSettings.Revision, enabled, CancellationToken.None); snapshot = snapshot! with { OnlineSettings = saved }; Apply(); });
    public async Task SetPlaybackQualityRequestAsync(string request) => await SaveQualityAsync(snapshot!.QualityPolicy with { Request = request });
    private async Task SaveQualityAsync(MusicQualityPolicyRecord value)
    {
        var result = await MutateResultAsync(() => preferences.SaveQualityPolicyAsync(value.Revision, value.Request, value.QualityOrder, value.QualityEnabled, value.SpatialOrder, value.SpatialEnabled, CancellationToken.None));
        snapshot = snapshot! with { QualityPolicy = result.Settings }; Apply();
    }
    public async Task ChangePriorityAsync(string section, string key, string? target = null, bool? enabled = null)
    {
        static string[] Move(string[] order, string key, string? target) { var result = order.ToList(); if (target is null) return order; if (!result.Contains(key)) result.Add(key); if (!result.Contains(target)) result.Add(target); int from = result.IndexOf(key), to = result.IndexOf(target); result.RemoveAt(from); result.Insert(to, key); return result.ToArray(); }
        static string[] Toggle(string[] values, string key, bool? enabled) => enabled is null ? values : enabled.Value ? values.Contains(key) ? values : [.. values, key] : values.Where(v => v != key).ToArray();
        if (section is "quality" or "spatial")
        {
            var old = snapshot!.QualityPolicy;
            await SaveQualityAsync(section == "quality" ? old with { QualityOrder = Move(old.QualityOrder, key, target), QualityEnabled = Toggle(old.QualityEnabled, key, enabled) } : old with { SpatialOrder = Move(old.SpatialOrder, key, target), SpatialEnabled = Toggle(old.SpatialEnabled, key, enabled) });
        }
        else if (section is "metadata" or "lyrics")
        {
            var old = snapshot!.MetadataPolicy;
            var saved = await MutateResultAsync(() => preferences.SaveMetadataPolicyAsync(old.Revision,
                section == "lyrics" ? Move(old.LyricPriorityOrder, key, target) : old.LyricPriorityOrder,
                section == "metadata" ? Move(old.Platforms, key, target) : old.Platforms, section == "metadata" ? Toggle(old.Enabled, key, enabled) : old.Enabled, CancellationToken.None));
            snapshot = snapshot! with { MetadataPolicy = saved }; Apply();
        }
        else
        {
            var policy = snapshot!.SearchPolicy;
            var old = section == "songs" ? policy.Songs : policy.Playlists;
            var value = old with { Order = Move(old.Order, key, target), Enabled = Toggle(old.Enabled, key, enabled) };
            await SaveSearchAsync(section, value);
        }
    }
    private async Task SaveSearchAsync(string kind, MusicSearchKindRecord value)
    {
        var old = snapshot!.SearchPolicy;
        var saved = await MutateResultAsync(() => preferences.SaveSearchPolicyAsync(old.Revision, kind == "songs" ? value : old.Songs, kind == "playlists" ? value : old.Playlists, CancellationToken.None));
        snapshot = snapshot! with { SearchPolicy = saved }; Apply();
    }
    public Task SaveSearchAdvancedAsync(string kind, int pages, int concurrency, int cacheMinutes)
    {
        var old = kind == "songs" ? snapshot!.SearchPolicy.Songs : snapshot!.SearchPolicy.Playlists;
        return SaveSearchAsync(kind, old with { Pages = pages, Concurrency = concurrency, CacheMinutes = cacheMinutes });
    }
    public Task ClearPlaybackCacheAsync() => clearPlaybackCache();
    public async Task ReloadExclusionsAsync()
    {
        var result = await exclusions.ListSourceExclusionsAsync();
        exclusionsRevision = result.Revision;
        Reconcile(SourceExclusions, result.Items.Select(r => new MusicSourceExclusionRow(r.SongId, r.Provider, r.Platform, r.Title, r.Artist, r.ProviderName, r.SourceKey is null ? MusicSourceExclusionTier.ProviderPlatform : MusicSourceExclusionTier.Recording, recordingSourceKey: r.SourceKey)).ToArray(), r => (r.SongId, r.Provider, r.Platform, r.RecordingSourceKey));
        PropertyChanged?.Invoke(this, new(nameof(HasSourceExclusions)));
    }
    public async Task AddExclusionAsync(MusicExclusionOption song, MusicExclusionOption provider, MusicExclusionOption platform)
    {
        await exclusions.AddSourceExclusionAsync(song.Key, provider.Key, platform.Key, provider.Name, song.Name, song.Detail, CancellationToken.None); await ReloadExclusionsAsync();
    }
    public async Task RestoreExclusionAsync(MusicSourceExclusionRow row)
    {
        if (row.RecordingSourceKey is { } key) await exclusions.RemoveRecordingExclusionAsync(row.SongId, row.Provider, key, row.Platform, CancellationToken.None);
        else await exclusions.RemoveSourceExclusionAsync(row.SongId, row.Provider, row.Platform, CancellationToken.None);
        await ReloadExclusionsAsync();
    }
    private void OnAppearanceChanged(MusicAppearanceRecord value) => Queue(() => { if (snapshot is not null) { snapshot = snapshot with { Appearance = value }; Apply(); } });
    private void OnCatalogSourceChanged(MusicCatalogSourceRecord value) => Queue(() => { if (snapshot is not null) { snapshot = snapshot with { CatalogSource = value }; Apply(); } });
    private void OnDesktopLyricsChanged(MusicDesktopLyricsRecord value) => Queue(() => { if (snapshot is not null) { snapshot = snapshot with { DesktopLyrics = value }; Apply(); } });
    private void OnQualityPolicyChanged(MusicQualitySettingsResult value) => Queue(() => { if (snapshot is not null) { snapshot = snapshot with { QualityPolicy = value.Settings }; Apply(); } });
    private void OnMetadataPolicyChanged(MusicMetadataPolicyRecord value) => Queue(() => { if (snapshot is not null) { snapshot = snapshot with { MetadataPolicy = value }; Apply(); } });
    private void OnSearchPolicyChanged(MusicSearchPolicyRecord value) => Queue(() => { if (snapshot is not null) { snapshot = snapshot with { SearchPolicy = value }; Apply(); } });
    private void OnOnlineSettingsChanged(MusicOnlineSettingsRecord value) => Queue(() => { if (snapshot is not null) { snapshot = snapshot with { OnlineSettings = value }; Apply(); } });
    private void OnSourceExclusionsChanged()
    {
        if (!disposed && !dispatcher.IsClosing) _ = dispatcher.Queue.TryEnqueue(async () =>
        {
            if (disposed) return;
            if (exclusionsRevision is not null)
            {
                try { await ReloadExclusionsAsync(); }
                catch (Exception error) { DebugLog.Warn(DebugCategories.Storage, "music.settings", "exclusions.reload.failed", error: error); }
            }
        });
    }
    private void Queue(Action action)
    {
        if (!disposed && !dispatcher.IsClosing) _ = dispatcher.Queue.TryEnqueue(() =>
        {
            if (disposed) return;
            action();
        });
    }
    public void Dispose()
    {
        disposed = true;
        preferences.AppearanceChanged -= OnAppearanceChanged; preferences.CatalogSourceChanged -= OnCatalogSourceChanged;
        preferences.DesktopLyricsChanged -= OnDesktopLyricsChanged; preferences.QualityPolicyChanged -= OnQualityPolicyChanged;
        preferences.MetadataPolicyChanged -= OnMetadataPolicyChanged; preferences.SearchPolicyChanged -= OnSearchPolicyChanged;
        preferences.OnlineSettingsChanged -= OnOnlineSettingsChanged;
        exclusions.SourceExclusionsChanged -= OnSourceExclusionsChanged;
    }

}
