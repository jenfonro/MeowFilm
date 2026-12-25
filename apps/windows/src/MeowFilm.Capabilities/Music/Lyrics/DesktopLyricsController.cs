using MeowFilm.Capabilities.Library;
using Microsoft.UI.Xaml;
using MeowFilm.Desktop;
using MeowFilm.Threading;

namespace MeowFilm.Capabilities;

/// <summary>Owns the desktop window and confirmed desktop preferences.</summary>
public sealed class DesktopLyricsController : MusicStateObject, IAsyncDisposable
{
    private readonly MusicPreferencesService preferences;
    private readonly MusicPlaybackCoordinator playback;
    private readonly MusicLyricCoordinator lyrics;
    private readonly OwnerDispatcher dispatcher;
    private Task saves = Task.CompletedTask;
    private bool closed;
    private MusicDesktopLyricsRecord? settings;
    private Window? owner;
    private Action? activate;
    private MusicDesktopLyricsWindow? window;
    private bool opening;
    public DesktopLyricsController(MusicPreferencesService preferences, MusicPlaybackCoordinator playback, MusicLyricCoordinator lyrics, OwnerDispatcher dispatcher)
    {
        this.preferences = preferences; this.playback = playback; this.lyrics = lyrics; this.dispatcher = dispatcher;
        lyrics.Desktop = this; preferences.DesktopLyricsChanged += PreferencesChanged;
    }
    public event Action<Exception>? Failed;
    private async void PreferencesChanged(MusicDesktopLyricsRecord value)
    {
        try { await dispatcher.EnqueueAsync(() => { if (closed || settings is { } current && value.Revision < current.Revision) return; settings = value; RaisePropertyChanged(""); lyrics.RefreshDesktop(); }); }
        catch (OperationCanceledException) { }
        catch (Exception error) { Failed?.Invoke(error); }
    }
    internal static readonly (string Name, string Color)[] Presets =
        [("浅粉", "#FFB5C5"), ("浅金", "#FFF2A8"), ("纯白", "#FFFFFF"), ("晴蓝", "#B9E7FF"), ("浅绿", "#C5F3CD")];
    public bool CanToggle => owner is not null;
    public bool IsOpen => window is { IsClosePending: false };
    public bool DesktopLyricSettingsLoaded => settings is not null;
    public bool CanEditDesktopLyricSettings => settings is not null;
    public string DesktopLyricLayout => settings?.Layout ?? "single";
    public string DesktopLyricNormalColor => settings?.NormalColor ?? "#FFFFFF";
    public string DesktopLyricHighlightColor => settings?.HighlightColor ?? "#FFB5C5";
    public MusicDesktopLyricsGeometryRecord? Geometry => settings?.Geometry;
    internal MusicDesktopLyricsWindow? Window => window;
    internal Action<DesktopWindow>? RegisterTrustedWindow { get; set; }
    public void AttachOwner(Window value, Action? activation = null) { owner = value; activate = activation; lyrics.RefreshDesktop(); }
    public void ActivateOwner() { activate?.Invoke(); owner?.Activate(); }
    public async Task EnsureDesktopLyricSettingsAsync() { settings = await preferences.GetDesktopLyricsAsync(); RaisePropertyChanged(""); }
    public async Task ToggleAsync()
    {
        if (window is { } active) { await active.CloseAsync(); return; }
        if (opening || owner is null) return;
        opening = true;
        try
        {
            await EnsureDesktopLyricSettingsAsync();
            var created = new MusicDesktopLyricsWindow(lyrics, playback, this, owner, Geometry);
            window = created;
            // MusicDesktopLyricsWindow is a non-activating overlay Window (WS_EX_NOACTIVATE), not a DesktopWindow.
            created.Closed += (_, _) => { if (ReferenceEquals(window, created)) { window = null; playback.SetDesktopLyricsVisible(false); lyrics.RefreshDesktop(); } };
            created.Show(); playback.SetDesktopLyricsVisible(true); lyrics.RefreshDesktop(); await lyrics.RestoreLyricsAsync();
        }
        finally { opening = false; }
    }
    public Task SetDesktopLyricLayoutAsync(string layout) => SaveAsync(layout: layout);
    public Task SetDesktopLyricColorAsync(string role, string color) => role == "normal" ? SaveAsync(normal: color) : SaveAsync(highlight: color);
    public Task SaveDesktopLyricGeometryAsync(MusicDesktopLyricsGeometryRecord geometry) => SaveAsync(geometry: geometry);
    private Task SaveAsync(string? layout = null, string? normal = null, string? highlight = null, MusicDesktopLyricsGeometryRecord? geometry = null)
    {
        var previous = saves;
        return saves = SaveCoreAsync(previous, layout, normal, highlight, geometry);
    }
    private async Task SaveCoreAsync(Task previous, string? layout, string? normal, string? highlight, MusicDesktopLyricsGeometryRecord? geometry)
    {
        await previous.ConfigureAwait(ConfigureAwaitOptions.SuppressThrowing | ConfigureAwaitOptions.ContinueOnCapturedContext);
        var current = settings ?? await preferences.GetDesktopLyricsAsync();
        settings = await preferences.SaveDesktopLyricsAsync(current.Revision, layout ?? current.Layout, normal ?? current.NormalColor,
            highlight ?? current.HighlightColor, geometry, geometry is not null);
        RaisePropertyChanged(""); lyrics.RefreshDesktop();
    }
    public async Task ChooseCustomColorAsync(string role)
    {
        if (owner is not { } anchor) return;
        ActivateOwner();
        if (await ColorPickerDialog.ShowAsync((anchor.Content as FrameworkElement)!, role == "normal" ? "普通颜色" : "逐字高亮颜色",
            role == "normal" ? DesktopLyricNormalColor : DesktopLyricHighlightColor) is { } color) await SetDesktopLyricColorAsync(role, color);
    }
    public async ValueTask DisposeAsync()
    {
        if (window is { } active)
        {
            if (settings is not null && active.TryCaptureGeometry(out var geometry)) _ = SaveDesktopLyricGeometryAsync(geometry);
            active.CloseForShutdown();
        }
        closed = true;
        try { await saves; }
        finally { preferences.DesktopLyricsChanged -= PreferencesChanged; owner = null; lyrics.Desktop = null; }
    }
}
