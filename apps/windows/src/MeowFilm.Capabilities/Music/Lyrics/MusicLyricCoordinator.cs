using System.Collections.ObjectModel;
using System.Collections.Specialized;
using System.Collections.Concurrent;
using MeowFilm.Platform.Files;
using System.ComponentModel;
using MeowFilm.Capabilities.Library;
using MeowFilm.Desktop;
using MeowFilm.Threading;

namespace MeowFilm.Capabilities;

/// <summary>Current lyric presentation, local edits, preview and timing. The application owns online reads.</summary>
public sealed class MusicLyricCoordinator : MusicStateObject, IAsyncDisposable
{
    public sealed record LyricCandidate(string SongId, MusicLyricLookupResult Payload, bool IsCurrent)
    {
        public string Platform => Payload.Platform;
        public bool IsOfficial => Payload.IsOfficial;
        public bool HasTranslation => Payload.Lines.Any(line => !string.IsNullOrWhiteSpace(line.Translation));
        public bool HasRomanization => Payload.Lines.Any(line => !string.IsNullOrWhiteSpace(line.Romanization));
        public string Tags => (Payload.HasKaraoke ? "逐字" : "逐行") + (HasTranslation ? " · 翻译" : "") + (HasRomanization ? " · 音译" : "");
        public string Label => Payload.ProviderLabel ?? "本地歌词";
    }
    public LyricCandidate? CurrentCandidate { get; private set; }
    private sealed class LyricRowCollection : ObservableCollection<MusicLyricRow>
    {
        internal void ReplaceAll(IReadOnlyList<MusicLyricRow> rows)
        {
            Items.Clear(); foreach (var row in rows) Items.Add(row);
            OnPropertyChanged(new(nameof(Count))); OnPropertyChanged(new("Item[]"));
            OnCollectionChanged(new NotifyCollectionChangedEventArgs(NotifyCollectionChangedAction.Reset));
        }
    }
    private readonly MusicPlaybackCoordinator playback;
    private readonly MusicLyricApplication application;
    private readonly MusicLocalLyricsService local;
    private readonly MusicPreferencesService preferences;
    private readonly OwnerDispatcher dispatcher;
    private sealed record LyricRead(SongRow Song, string? Source, string? ProviderLabel, string Policy,
        string? ActiveSourceKey, string? ActivePlatform, bool AllowOnline);
    private LyricRead? selected;
    private readonly ConcurrentDictionary<Task, byte> reads = new();
    private MusicLyricSourceRow? selectedSource;
    private string? activeSourceKey;
    private string activeProviderLabel = "";
    private MusicLyricRow? preview;
    private Task? loading;
    private int restoringCount;
    private bool detailOpen, closed, hasLocal;
    private LyricTracks tracks = new();
    private MusicLyricRow[] desktopRows = [];
    private double offset;
    private double publishedLyricPosition = double.NaN;
    private int publishedActiveIndex = int.MinValue, publishedDisplayIndex = int.MinValue;
    private MusicLyricRow? publishedTopRow, publishedBottomRow;
    private string? publishedDesktopText, publishedDesktopTranslation;
    private bool? publishedCanAdjustOffset, publishedCanConfirmPreview;
    internal DesktopLyricsController? Desktop { get; set; }
    public Action<DesktopWindow>? RegisterTrustedWindow
    {
        get => Desktop?.RegisterTrustedWindow;
        set { if (Desktop is not null) Desktop.RegisterTrustedWindow = value; }
    }
    internal MusicLyricCoordinator(MusicPlaybackCoordinator playback, MusicLyricApplication application,
        MusicLocalLyricsService local, MusicPreferencesService preferences, OwnerDispatcher dispatcher)
    {
        this.playback = playback; this.application = application; this.local = local;
        this.preferences = preferences; this.dispatcher = dispatcher;
        playback.CurrentChanged += CurrentChanged; playback.Clock.PropertyChanged += ClockChanged; playback.PropertyChanged += PlaybackChanged;
        playback.Started += PlaybackStarted;
        preferences.MetadataPolicyChanged += PolicyChanged; preferences.OnlineSettingsChanged += OnlineChanged;
        preferences.TracksChanged += TracksChanged;
        local.LocalLyricsChanged += LocalChanged;
        Observe(LoadTracksAsync());
    }
    public event Action<Exception>? Failed;
    public event Action<string>? Notice;
    private readonly LyricRowCollection lyrics = [];
    public ObservableCollection<MusicLyricRow> Lyrics => lyrics;
    public ObservableCollection<MusicLyricSourceRow> LyricSources { get; } = [];
    public MusicLyricSourceRow? SelectedLyricSource
    {
        get => selectedSource;
        set { if (selectedSource == value) return; selectedSource = value; selected = null; Observe(RestoreLyricsAsync()); }
    }
    public Func<Microsoft.UI.Xaml.FrameworkElement?>? ImportOwner { get; set; }
    public bool LyricsEnabled { get; private set; } = true;
    public bool IsLyrics => detailOpen;
    public bool IsLoadingLyrics => (restoringCount > 0 || loading is { IsCompleted: false }) && Lyrics.Count == 0;
    public string LyricStatus => !LyricsEnabled ? "歌词已关闭" : IsLoadingLyrics ? "加载中" : Lyrics.Count > 0 ? "" : "暂无歌词";
    public bool CanImportLocalLyrics => !closed && playback.HasCurrent;
    public bool CanRemoveLocalLyrics => CanImportLocalLyrics && hasLocal;
    public bool ShowLyricTranslation => tracks.Translation;
    public bool ShowRomanization => tracks.Romanization;
    public bool ShowMainLyric => tracks.Main;
    public bool HasTranslation { get; private set; }
    public bool HasRomanization { get; private set; }
    public bool DisplayMain => tracks.Main || !HasTranslation || !HasRomanization;
    public double LyricOffsetSeconds => offset;
    public double LyricPositionSeconds => playback.PositionSeconds - offset;
    public bool CanAdjustLyricOffset => playback.CanSeek && Lyrics.Count > 0;
    public int ActiveLyricIndex
    {
        get { int low = 0, high = Lyrics.Count - 1, result = -1; double position = LyricPositionSeconds; while (low <= high) { int middle = low + (high - low) / 2; if (Lyrics[middle].Time <= position) { result = middle; low = middle + 1; } else high = middle - 1; } return result; }
    }
    public int LyricDisplayIndex => preview is null ? ActiveLyricIndex : Lyrics.IndexOf(preview);
    public bool HasLyricPreview => preview is not null;
    public bool CanConfirmLyricPreview => HasLyricPreview && playback.CanSeek;
    public string LyricPreviewTime => preview is null ? "" : MusicPlaybackClock.FormatClock(Math.Max(0, preview.Time + offset));
    public bool CanToggleDesktopLyrics => Desktop?.CanToggle == true;
    public async Task<IReadOnlyList<LyricCandidate>> GetCandidatesAsync(string keyword, Func<bool> active)
    {
        if (playback.CurrentSong is not { } song) return [];
        var candidates = await application.GetCandidatesAsync(song.Record, keyword,
            () => !closed && ReferenceEquals(playback.CurrentSong, song) && active());
        if (!ReferenceEquals(playback.CurrentSong, song)) return [];
        return candidates.Select(item => new LyricCandidate(song.Id, item,
            activeSourceKey == item.SourceKey && activeProviderLabel == item.ProviderLabel)).ToArray();
    }
    public bool IsDesktopLyricsOpen => Desktop?.IsOpen == true;
    public string DesktopLyricsLabel => IsDesktopLyricsOpen ? "关闭桌面歌词" : "打开桌面歌词";
    public string DesktopLyricText =>
        !playback.HasCurrent ? "未在播放" :
        !LyricsEnabled ? "歌词已关闭" :
        IsLoadingLyrics ? "加载中" :
        Lyrics.Count > 0 ? Lyrics[Math.Max(0, ActiveLyricIndex)].Text : "暂无歌词";
    public string DesktopLyricTranslation => DesktopLyricTopRow?.Translation ?? "";
    public MusicLyricRow? DesktopLyricTopRow => DesktopRow(false);
    public MusicLyricRow? DesktopLyricBottomRow => DesktopRow(true);
    private MusicLyricRow? DesktopRow(bool bottom)
    {
        if (!LyricsEnabled || Lyrics.Count == 0 || desktopRows.Length != Lyrics.Count) return null;
        int index = Math.Max(0, ActiveLyricIndex);
        if (Desktop?.DesktopLyricLayout != "double") return bottom ? null : desktopRows[index];
        int target = (index & 1) == (bottom ? 1 : 0) ? index : index + 1;
        return target < desktopRows.Length ? desktopRows[target] : null;
    }
    public void SetPlayerDetailOpen(bool value)
    {
        detailOpen = value;
        playback.SetHighFrequencyLyricsSampling(detailOpen || IsDesktopLyricsOpen);
        Publish();
        if (value) Observe(RestoreLyricsAsync());
    }
    public async Task RestoreLyricsAsync()
    {
        if (closed || !detailOpen && !IsDesktopLyricsOpen || playback.CurrentSong is not { } song) return;
        restoringCount++;
        Publish();
        try
        {
            var online = await preferences.GetOnlineSettingsAsync();
            var policy = await preferences.GetMetadataPolicyAsync();
            if (closed || !detailOpen && !IsDesktopLyricsOpen || !ReferenceEquals(playback.CurrentSong, song)) return;
            LyricsEnabled = online.LyricsEnabled;
            if (!LyricsEnabled) { selected = null; Lyrics.Clear(); Publish(); return; }
            bool allowOnline = !song.IsOnline || selectedSource is not null || playback.ActiveSourceKey is not null;
            var request = new LyricRead(song, selectedSource?.SourceKey, selectedSource?.ProviderLabel,
                string.Join("-", policy.LyricPriorityOrder), playback.ActiveSourceKey, playback.ActiveSourcePlatform, allowOnline);
            if (selected == request)
            {
                if (loading is { IsCompleted: false } existing) await existing;
                return;
            }
            selected = request;
            var task = LoadAsync(request); loading = task; reads.TryAdd(task, 0); Publish();
            try { await task; }
            finally { reads.TryRemove(task, out _); if (ReferenceEquals(selected, request)) { if (task.IsFaulted) selected = null; loading = null; Publish(); } }
        }
        finally
        {
            restoringCount--;
            Publish();
        }
    }
    public async Task SelectLyricCandidateAsync(LyricCandidate candidate)
    {
        if (closed || playback.CurrentSong is not { } song || song.Id != candidate.SongId) return;
        var result = candidate.Payload;
        selectedSource = new(result.SourceKey!, candidate.Label, candidate.Label);
        var request = new LyricRead(song, result.SourceKey, candidate.Label, "", playback.ActiveSourceKey, playback.ActiveSourcePlatform, true);
        selected = request;
        await application.SaveAsync(song.Id, result);
        if (ReferenceEquals(selected, request)) { Apply(song, result); Publish(); }
    }
    private async Task LoadAsync(LyricRead request)
    {
        await Task.Yield();
        var result = await application.LookupAsync(request.Song.Record, request.Source, request.ProviderLabel,
            request.ActiveSourceKey, request.ActivePlatform, request.Policy.Split('-'), () => !closed && ReferenceEquals(selected, request) &&
                (detailOpen || IsDesktopLyricsOpen), allowOnline: request.AllowOnline);
        if (closed || !ReferenceEquals(selected, request) || !ReferenceEquals(playback.CurrentSong, request.Song) ||
            !LyricsEnabled || result.State == "disabled") return;
        if (result.State == "none" && !detailOpen && !IsDesktopLyricsOpen) { selected = null; return; }
        Apply(request.Song, result);
    }
    private void Apply(SongRow song, MusicLyricLookupResult result)
    {
        CurrentCandidate = result.Lines.Length > 0 ? new(song.Id, result, true) : null;
        HasTranslation = CurrentCandidate?.HasTranslation == true;
        HasRomanization = CurrentCandidate?.HasRomanization == true;
        hasLocal = result.State == "local";
        activeSourceKey = result.SourceKey;
        activeProviderLabel = result.ProviderLabel ?? "";
        var rows = result.Lines.Select(line => new MusicLyricRow(line.TimeSec, line.Text, line.Translation ?? "", line.Romanization ?? "",
            line.Words.Select(word => new MusicLyricWord(word.Text, word.TimeSec, word.DurationSec)).ToArray())).ToArray();
        lyrics.ReplaceAll(rows);
        ProjectDesktopRows();
    }
    public Task RefreshLyricsAsync() { selected = null; return RestoreLyricsAsync(); }
    public async Task ImportLocalLyricsAsync()
    {
        if (playback.CurrentSong is not { } song || ImportOwner?.Invoke() is not { } owner) return;
        string? path = await CapabilityFilePicker.OpenAsync(owner, "导入歌词", ".lrc", ".qrc", ".yrc", ".txt");
        if (path is null) return;
        var snapshot = await SelectedLyricSnapshot.ReadAsync(path);
        await local.SaveLocalLyricsAsync(song.Record, snapshot.Text);
        if (ReferenceEquals(playback.CurrentSong, song)) { selected = null; await RestoreLyricsAsync(); }
    }
    public async Task ImportLocalLyricsAsync(string text)
    {
        if (playback.CurrentSong is not { } song) return;
        await local.SaveLocalLyricsAsync(song.Record, text);
        await RestoreLyricsAsync();
    }
    public async Task RemoveLocalLyricsAsync()
    {
        if (playback.CurrentSong is not { } song) return;
        await local.RemoveLocalLyricsAsync(song.Record); await RestoreLyricsAsync();
    }
    public void PreviewLyric(MusicLyricRow row)
    {
        if (ReferenceEquals(preview, row) || !lyrics.Contains(row)) return;
        bool hadPreview = preview is not null; preview = row;
        if (!hadPreview) RaisePropertyChanged(nameof(HasLyricPreview));
        RaisePropertyChanged(nameof(LyricPreviewTime)); RefreshTimingProperties();
    }
    public void CancelLyricPreview()
    {
        if (preview is null) return;
        preview = null; RaisePropertyChanged(nameof(HasLyricPreview)); RaisePropertyChanged(nameof(LyricPreviewTime)); RefreshTimingProperties();
    }
    public async Task SeekLyricAsync(MusicLyricRow row) { double target = Math.Max(0, row.Time + offset); if (playback.DurationSeconds > 0) target = Math.Min(target, playback.DurationSeconds); await playback.SeekAsync(target); CancelLyricPreview(); }
    public Task ConfirmLyricPreviewAsync() => preview is { } row ? SeekLyricAsync(row) : Task.CompletedTask;
    public void AdjustLyricOffset(double delta) { if (CanAdjustLyricOffset && double.IsFinite(delta)) { offset += delta; RaisePropertyChanged(nameof(LyricOffsetSeconds)); RaisePropertyChanged(nameof(LyricPreviewTime)); RefreshLyricPosition(); } }
    private void ProjectDesktopRows()
    {
        desktopRows = Lyrics.Select(row =>
        {
            var aux = new[] { tracks.Translation ? row.Translation : "", tracks.Romanization ? row.Romanization : "" }
                .Where(text => text.Length > 0).ToArray();
            return DisplayMain ? new MusicLyricRow(row.Time, row.Text, string.Join("  ", aux), Words: row.Words)
                : new MusicLyricRow(row.Time, aux.FirstOrDefault() ?? "", aux.ElementAtOrDefault(1) ?? "");
        }).ToArray();
    }
    public void ToggleLyricTranslation() => ChangeTracks(tracks with { Translation = !tracks.Translation });
    public void ToggleRomanization() => ChangeTracks(tracks with { Romanization = !tracks.Romanization });
    public void ToggleMainLyric() => ChangeTracks(tracks with { Main = !tracks.Main });
    private void ChangeTracks(LyricTracks value)
    {
        ApplyTracks(value);
        Observe(preferences.SaveTracksAsync(value));
    }
    private void ApplyTracks(LyricTracks value)
    {
        if (closed || value == tracks) return;
        tracks = value;
        ProjectDesktopRows();
        Publish();
    }
    private async Task LoadTracksAsync() => ApplyTracks(await preferences.GetTracksAsync());
    private void TracksChanged(LyricTracks value) => Observe(dispatcher.EnqueueAsync(() => { ApplyTracks(value); return Task.CompletedTask; }));
    public Task ToggleDesktopLyricsAsync() => Desktop?.ToggleAsync() ?? Task.CompletedTask;
    public void AttachDesktopLyricsOwner(Microsoft.UI.Xaml.Window window, Action? activate = null) => Desktop?.AttachOwner(window, activate);
    public void ActivateDesktopLyricsOwner() => Desktop?.ActivateOwner();
    public Task Notify(string message) { Notice?.Invoke(message); return Task.CompletedTask; }
    internal Task ExecuteMediaShortcutAsync(MediaShortcutAction action) => playback.ExecuteMediaShortcutAsync(action);
    internal void DesktopLyricsClosing()
    {
        playback.SetHighFrequencyLyricsSampling(detailOpen || IsDesktopLyricsOpen);
        Publish();
    }
    internal void RefreshDesktop()
    {
        playback.SetHighFrequencyLyricsSampling(detailOpen || IsDesktopLyricsOpen);
        Publish();
    }
    private void CurrentChanged()
    {
        CurrentCandidate = null; HasTranslation = HasRomanization = false; desktopRows = [];
        selected = null; selectedSource = null; activeSourceKey = null; activeProviderLabel = ""; preview = null; offset = 0; Lyrics.Clear(); LyricSources.Clear();
        if (playback.CurrentSong is { } song) foreach (var row in song.Record.Sources) LyricSources.Add(new(row.SourceKey, MusicSourceRow.PlatformName(row.Platform)));
        if (!closed && (detailOpen || IsDesktopLyricsOpen) && playback.CurrentSong is not null) Observe(RestoreLyricsAsync());
        else Publish();
    }
    private void PlaybackStarted(string entryId, double position, double duration, double rate, int mode)
    {
        if (playback.CurrentSong is { } song && song.EntryId == entryId)
        {
            Observe(application.TouchAsync(song.Id, DateTimeOffset.UtcNow.ToUnixTimeMilliseconds()));
        }
    }
    private void ClockChanged(object? sender, PropertyChangedEventArgs args) { if (args.PropertyName is null or "" or nameof(MusicPlaybackClock.PositionSeconds)) RefreshLyricPosition(); else if (args.PropertyName == nameof(MusicPlaybackClock.DurationSeconds)) RefreshTimingProperties(); }
    private void PlaybackChanged(object? sender, PropertyChangedEventArgs args)
    {
        if (args.PropertyName == nameof(MusicPlaybackCoordinator.ActiveSourceKey) &&
            playback.ActiveSourceKey is not null && selected?.ActiveSourceKey != playback.ActiveSourceKey)
            Observe(RestoreLyricsAsync());
        RefreshTimingProperties();
    }
    private void PolicyChanged(MusicMetadataPolicyRecord value) => Observe(dispatcher.EnqueueAsync(RestoreLyricsAsync));
    private void OnlineChanged(MusicOnlineSettingsRecord value) => Observe(dispatcher.EnqueueAsync(() => { LyricsEnabled = value.LyricsEnabled; selected = null; if (!LyricsEnabled) Lyrics.Clear(); Publish(); if (LyricsEnabled) Observe(RestoreLyricsAsync()); }));
    private void LocalChanged() => Observe(dispatcher.EnqueueAsync(() => { selectedSource = null; selected = null; return RestoreLyricsAsync(); }));
    private void RefreshLyricPosition() { double value = LyricPositionSeconds; if (value != publishedLyricPosition) { publishedLyricPosition = value; RaisePropertyChanged(nameof(LyricPositionSeconds)); } RefreshTimingProperties(); }
    private void RefreshTimingProperties()
    {
        int active = ActiveLyricIndex, display = LyricDisplayIndex; var top = DesktopLyricTopRow; var bottom = DesktopLyricBottomRow;
        string text = DesktopLyricText, translationText = DesktopLyricTranslation; bool canAdjust = CanAdjustLyricOffset, canConfirm = CanConfirmLyricPreview;
        if (active != publishedActiveIndex) { publishedActiveIndex = active; RaisePropertyChanged(nameof(ActiveLyricIndex)); }
        if (display != publishedDisplayIndex) { publishedDisplayIndex = display; RaisePropertyChanged(nameof(LyricDisplayIndex)); }
        if (!ReferenceEquals(top, publishedTopRow)) { publishedTopRow = top; RaisePropertyChanged(nameof(DesktopLyricTopRow)); }
        if (!ReferenceEquals(bottom, publishedBottomRow)) { publishedBottomRow = bottom; RaisePropertyChanged(nameof(DesktopLyricBottomRow)); }
        if (text != publishedDesktopText) { publishedDesktopText = text; RaisePropertyChanged(nameof(DesktopLyricText)); }
        if (translationText != publishedDesktopTranslation) { publishedDesktopTranslation = translationText; RaisePropertyChanged(nameof(DesktopLyricTranslation)); }
        if (publishedCanAdjustOffset != canAdjust) { publishedCanAdjustOffset = canAdjust; RaisePropertyChanged(nameof(CanAdjustLyricOffset)); }
        if (publishedCanConfirmPreview != canConfirm) { publishedCanConfirmPreview = canConfirm; RaisePropertyChanged(nameof(CanConfirmLyricPreview)); }
    }
    private void Publish()
    {
        publishedLyricPosition = double.NaN; publishedActiveIndex = int.MinValue; publishedDisplayIndex = int.MinValue;
        publishedTopRow = null; publishedBottomRow = null; publishedDesktopText = null; publishedDesktopTranslation = null;
        publishedCanAdjustOffset = null; publishedCanConfirmPreview = null;
        RaisePropertyChanged(nameof(LyricsEnabled)); RaisePropertyChanged(nameof(IsLyrics)); RaisePropertyChanged(nameof(IsLoadingLyrics));
        RaisePropertyChanged(nameof(LyricStatus)); RaisePropertyChanged(nameof(CanImportLocalLyrics)); RaisePropertyChanged(nameof(CanRemoveLocalLyrics));
        RaisePropertyChanged(nameof(ShowMainLyric)); RaisePropertyChanged(nameof(ShowRomanization));
        RaisePropertyChanged(nameof(DisplayMain)); RaisePropertyChanged(nameof(CurrentCandidate));
        RaisePropertyChanged(nameof(HasTranslation)); RaisePropertyChanged(nameof(HasRomanization));
        RaisePropertyChanged(nameof(ShowLyricTranslation)); RaisePropertyChanged(nameof(LyricOffsetSeconds)); RaisePropertyChanged(nameof(LyricPositionSeconds));
        RefreshTimingProperties();
    }
    private async void Observe(Task task) { try { await task; } catch (OperationCanceledException) { } catch (Exception error) { Failed?.Invoke(error); } }
    public async ValueTask DisposeAsync()
    {
        closed = true; playback.CurrentChanged -= CurrentChanged; playback.Clock.PropertyChanged -= ClockChanged; playback.PropertyChanged -= PlaybackChanged;
        playback.Started -= PlaybackStarted;
        preferences.MetadataPolicyChanged -= PolicyChanged; preferences.OnlineSettingsChanged -= OnlineChanged; preferences.TracksChanged -= TracksChanged; local.LocalLyricsChanged -= LocalChanged;
        playback.SetHighFrequencyLyricsSampling(false);
        await Task.WhenAll(reads.Keys);
    }
}
