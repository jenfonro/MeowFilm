using System.Collections.ObjectModel;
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
    private readonly MusicPlaybackCoordinator playback;
    private readonly MusicLyricApplication application;
    private readonly MusicLocalLyricsService local;
    private readonly MusicPreferencesService preferences;
    private readonly OwnerDispatcher dispatcher;
    private sealed record LyricRead(SongRow Song, string? Source, string Policy);
    private LyricRead? selected;
    private readonly ConcurrentDictionary<Task, byte> reads = new();
    private MusicLyricSourceRow? selectedSource;
    private MusicLyricRow? preview;
    private Task? loading;
    private bool detailOpen, closed, hasLocal, translation = true;
    private double offset;
    internal DesktopLyricsController? Desktop { get; set; }
    internal MusicLyricCoordinator(MusicPlaybackCoordinator playback, MusicLyricApplication application,
        MusicLocalLyricsService local, MusicPreferencesService preferences, OwnerDispatcher dispatcher)
    {
        this.playback = playback; this.application = application; this.local = local;
        this.preferences = preferences; this.dispatcher = dispatcher;
        playback.CurrentChanged += CurrentChanged; playback.Clock.PropertyChanged += ClockChanged;
        preferences.MetadataPolicyChanged += PolicyChanged; preferences.OnlineSettingsChanged += OnlineChanged;
        local.LocalLyricsChanged += LocalChanged;
    }
    public event Action<Exception>? Failed;
    public event Action<string>? Notice;
    public ObservableCollection<MusicLyricRow> Lyrics { get; } = [];
    public ObservableCollection<MusicLyricSourceRow> LyricSources { get; } = [];
    public MusicLyricSourceRow? SelectedLyricSource
    {
        get => selectedSource;
        set { if (selectedSource == value) return; selectedSource = value; selected = null; Observe(RestoreLyricsAsync()); }
    }
    public Func<Microsoft.UI.Xaml.FrameworkElement?>? ImportOwner { get; set; }
    public bool LyricsEnabled { get; private set; } = true;
    public bool IsLyrics => detailOpen;
    public bool IsLoadingLyrics => loading is { IsCompleted: false } && Lyrics.Count == 0;
    public string LyricStatus => LyricsEnabled ? IsLoadingLyrics || Lyrics.Count > 0 ? "" : "暂无歌词" : "歌词已关闭";
    public bool CanImportLocalLyrics => !closed && playback.HasCurrent;
    public bool CanRemoveLocalLyrics => CanImportLocalLyrics && hasLocal;
    public bool ShowLyricTranslation => translation;
    public double LyricOffsetSeconds => offset;
    public double LyricPositionSeconds => playback.PositionSeconds - offset;
    public bool CanAdjustLyricOffset => playback.CanSeek && Lyrics.Count > 0;
    public int ActiveLyricIndex
    {
        get { int index = -1; double position = LyricPositionSeconds; for (int i = 0; i < Lyrics.Count && Lyrics[i].Time <= position; i++) index = i; return index; }
    }
    public int LyricDisplayIndex => preview is null ? ActiveLyricIndex : Lyrics.IndexOf(preview);
    public bool HasLyricPreview => preview is not null;
    public bool CanConfirmLyricPreview => HasLyricPreview && playback.CanSeek;
    public string LyricPreviewTime => preview is null ? "" : MusicPlaybackClock.FormatClock(Math.Max(0, preview.Time + offset));
    public bool CanToggleDesktopLyrics => Desktop?.CanToggle == true;
    public bool IsDesktopLyricsOpen => Desktop?.IsOpen == true;
    public string DesktopLyricsLabel => IsDesktopLyricsOpen ? "关闭桌面歌词" : "打开桌面歌词";
    public string DesktopLyricText => !playback.HasCurrent ? "未在播放" : ActiveLyricIndex is >= 0 and var index ? Lyrics[index].Text : IsLoadingLyrics ? "" : Lyrics.Count > 0 ? "前奏" : "暂无歌词";
    public string DesktopLyricTranslation => translation && ActiveLyricIndex is >= 0 and var index ? Lyrics[index].Translation : "";
    public MusicLyricRow? DesktopLyricTopRow => DesktopRow(false);
    public MusicLyricRow? DesktopLyricBottomRow => DesktopRow(true);
    private MusicLyricRow? DesktopRow(bool bottom)
    {
        int index = ActiveLyricIndex;
        if (index < 0) return null;
        if (Desktop?.DesktopLyricLayout != "double") return bottom ? null : Lyrics[index];
        int target = (index & 1) == (bottom ? 1 : 0) ? index : index + 1;
        return target < Lyrics.Count ? Lyrics[target] : null;
    }
    public void SetPlayerDetailOpen(bool value) { detailOpen = value; Publish(); if (value) Observe(RestoreLyricsAsync()); }
    public async Task RestoreLyricsAsync()
    {
        if (closed || !detailOpen && !IsDesktopLyricsOpen || playback.CurrentSong is not { } song) return;
        var online = await preferences.GetOnlineSettingsAsync();
        var policy = await preferences.GetMetadataPolicyAsync();
        if (closed || !detailOpen && !IsDesktopLyricsOpen || !ReferenceEquals(playback.CurrentSong, song)) return;
        LyricsEnabled = online.LyricsEnabled;
        if (!LyricsEnabled) { selected = null; Lyrics.Clear(); Publish(); return; }
        var request = new LyricRead(song, selectedSource?.SourceKey,
            MusicRules.CanonicalArray(MusicRules.CanonicalArray(policy.Platforms), MusicRules.CanonicalArray(policy.Enabled)));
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
    private async Task LoadAsync(LyricRead request)
    {
        await Task.Yield();
        var result = await application.LookupAsync(request.Song.Record, request.Source);
        if (closed || !ReferenceEquals(selected, request) || !ReferenceEquals(playback.CurrentSong, request.Song)) return;
        hasLocal = result.State == "local";
        var rows = result.Lines.Select(line => new MusicLyricRow(line.TimeSec, line.Text, line.Translation ?? "", line.Romanization ?? "",
            line.Words.Select(word => new MusicLyricWord(word.Text, word.TimeSec, word.DurationSec)).ToArray())).ToArray();
        for (int index = Lyrics.Count - 1; index >= 0; index--) if (index >= rows.Length) Lyrics.RemoveAt(index);
        for (int index = 0; index < rows.Length; index++) if (index >= Lyrics.Count) Lyrics.Add(rows[index]); else if (Lyrics[index] != rows[index]) Lyrics[index] = rows[index];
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
    public void PreviewLyric(MusicLyricRow row) { preview = row; Publish(); }
    public void CancelLyricPreview() { preview = null; Publish(); }
    public async Task SeekLyricAsync(MusicLyricRow row) { await playback.SeekAsync(Math.Max(0, row.Time + offset)); CancelLyricPreview(); }
    public Task ConfirmLyricPreviewAsync() => preview is { } row ? SeekLyricAsync(row) : Task.CompletedTask;
    public void AdjustLyricOffset(double delta) { if (CanAdjustLyricOffset) { offset += delta; Publish(); } }
    public void ToggleLyricTranslation() { translation = !translation; RaisePropertyChanged(nameof(ShowLyricTranslation)); Publish(); }
    public Task ToggleDesktopLyricsAsync() => Desktop?.ToggleAsync() ?? Task.CompletedTask;
    public void AttachDesktopLyricsOwner(Microsoft.UI.Xaml.Window window, Action? activate = null) => Desktop?.AttachOwner(window, activate);
    public void ActivateDesktopLyricsOwner() => Desktop?.ActivateOwner();
    public Task Notify(string message) { Notice?.Invoke(message); return Task.CompletedTask; }
    internal Task ExecuteMediaShortcutAsync(MediaShortcutAction action) => playback.ExecuteMediaShortcutAsync(action);
    internal void DesktopLyricsClosing() => Publish();
    internal void RefreshDesktop() => Publish();
    private void CurrentChanged()
    {
        selected = null; selectedSource = null; preview = null; offset = 0; Lyrics.Clear(); LyricSources.Clear();
        if (playback.CurrentSong is { } song) foreach (var row in song.Record.Sources) LyricSources.Add(new(row.SourceKey, MusicSourceRow.PlatformName(row.Platform)));
        Publish(); Observe(RestoreLyricsAsync());
    }
    private void ClockChanged(object? sender, PropertyChangedEventArgs args) => Publish();
    private void PolicyChanged(MusicMetadataPolicyRecord value) => Observe(dispatcher.EnqueueAsync(() => { selected = null; return RestoreLyricsAsync(); }));
    private void OnlineChanged(MusicOnlineSettingsRecord value) => Observe(dispatcher.EnqueueAsync(() => { LyricsEnabled = value.LyricsEnabled; selected = null; if (!LyricsEnabled) Lyrics.Clear(); Publish(); if (LyricsEnabled) Observe(RestoreLyricsAsync()); }));
    private void LocalChanged() => Observe(dispatcher.EnqueueAsync(() => { selected = null; return RestoreLyricsAsync(); }));
    private void Publish() => RaisePropertyChanged("");
    private async void Observe(Task task) { try { await task; } catch (Exception error) { Failed?.Invoke(error); } }
    public async ValueTask DisposeAsync()
    {
        closed = true; playback.CurrentChanged -= CurrentChanged; playback.Clock.PropertyChanged -= ClockChanged;
        preferences.MetadataPolicyChanged -= PolicyChanged; preferences.OnlineSettingsChanged -= OnlineChanged; local.LocalLyricsChanged -= LocalChanged;
        await Task.WhenAll(reads.Keys);
    }
}
