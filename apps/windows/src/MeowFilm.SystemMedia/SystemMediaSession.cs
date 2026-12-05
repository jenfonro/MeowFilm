using System.ComponentModel;
using MeowFilm.Core.Debug;
using MeowFilm.Threading;

namespace MeowFilm.SystemMedia;

/// <summary>
/// One window attachment per App. It neither chooses a source nor owns a
/// player. Transport commands share one serialized, cancellable operation lane.
/// Dispatcher-affine updates; errors never expose provider/OS messages.
/// </summary>
public sealed class SystemMediaSession : IAsyncDisposable
{
    private readonly OwnerDispatcher dispatcher;
    private readonly ISystemPlayback playback;
    private readonly WindowsSystemMediaBackend backend;
    private readonly Dictionary<string, SystemPlaybackOwner> owners;
    private readonly CancellationTokenSource lifetime = new();
    private readonly SemaphoreSlim commands = new(1, 1);
    private bool enabled;
    private bool stopped;
    private CancellationTokenSource? activeCommandCts;
    private string LogCategory => playback.State.Kind == SystemPlaybackKind.Video
        ? DebugCategories.FilmPlayback : DebugCategories.MusicPlayback;
    public string? LastErrorCode { get; private set; }

    public SystemMediaSession(ISystemPlayback playback, WindowsSystemMediaBackend backend,
        IEnumerable<SystemPlaybackOwner> owners, OwnerDispatcher? dispatcher = null, bool enabled = true)
    {
        this.dispatcher = dispatcher ?? OwnerDispatcher.Current;
        this.dispatcher.VerifyAccess();
        this.playback = playback ?? throw new ArgumentNullException(nameof(playback));
        this.backend = backend ?? throw new ArgumentNullException(nameof(backend));
        this.enabled = enabled;
        this.owners = owners.ToDictionary(item => item.Id, StringComparer.Ordinal);
        if (this.owners.Count == 0 || this.owners.Keys.Any(string.IsNullOrWhiteSpace))
            throw new ArgumentException("SYSTEM_MEDIA_OWNERS");
        playback.PropertyChanged += Changed;
        backend.Requested += Requested;
        try
        {
            if (enabled) Publish();
            else backend.Disable();
        }
        catch
        {
            playback.PropertyChanged -= Changed;
            backend.Requested -= Requested;
            lifetime.Dispose();
            throw;
        }
    }

    /// <summary>Call on the owning dispatcher; this does not stop playback or resume a suspended session.</summary>
    public void SetEnabled(bool enabled)
    {
        dispatcher.VerifyAccess();
        if (stopped || this.enabled == enabled) return;
        this.enabled = enabled;
        if (enabled) PublishSafely();
        else
        {
            try { backend.Disable(); }
            catch (Exception error)
            {
                LastErrorCode = "SYSTEM_MEDIA_DISABLE_FAILED";
                if (DebugLog.IsEnabled)
                    DebugLog.Warn(LogCategory, "system.media", "disable.failed", error: error);
            }
        }
    }

    private void Changed(object? sender, PropertyChangedEventArgs args)
    {
        if (stopped) return;
        if (dispatcher.HasThreadAccess) PublishSafely();
        else if (!dispatcher.IsClosing)
        {
            _ = PublishOnOwnerAsync();
        }
    }

    private async Task PublishOnOwnerAsync()
    {
        try { await dispatcher.EnqueueAsync(PublishSafely).ConfigureAwait(false); }
        catch (OperationCanceledException) { /* Owner shutdown retires this update. */ }
        catch (InvalidOperationException) when (dispatcher.IsClosing) { }
    }

    private void PublishSafely()
    {
        if (stopped || !enabled) return;
        try { Publish(); }
        catch (Exception error)
        {
            LastErrorCode = "SYSTEM_MEDIA_UPDATE_FAILED";
            if (DebugLog.IsEnabled)
                DebugLog.Warn(LogCategory, "system.media", "update.failed", error: error);
        }
    }

    private void Publish()
    {
        var state = playback.State;
        bool available = state.HasMedia && state.OwnerId is not null && owners.ContainsKey(state.OwnerId);
        var registered = available ? owners[state.OwnerId!] : null;
        backend.Update(state with
        {
            HasMedia = available, IsPlaying = available && state.IsPlaying,
            CanNext = registered?.Next is not null, CanPrevious = registered?.Previous is not null,
            Kind = registered?.Kind ?? SystemPlaybackKind.Audio
        });
    }

    private void Requested(object? sender, SystemPlaybackRequest request)
    {
        _ = DispatchAsync(request);
    }

    private async Task DispatchAsync(SystemPlaybackRequest request)
    {
        try { await dispatcher.EnqueueAsync(() => Execute(request)).ConfigureAwait(false); }
        catch (OperationCanceledException) when (lifetime.IsCancellationRequested) { }
        catch (Exception error)
        {
            LastErrorCode = "SYSTEM_MEDIA_COMMAND_FAILED";
            DebugLog.Warn(LogCategory, "system.media", "dispatch.failed", error: error);
        }
    }

    private async Task Execute(SystemPlaybackRequest request)
    {
        if (stopped || !enabled) return;
        activeCommandCts?.Cancel();
        using var command = CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token);
        activeCommandCts = command;
        bool entered = false;
        try
        {
            await commands.WaitAsync(command.Token);
            entered = true;
            var state = playback.State;
            if (stopped || !enabled || !state.HasMedia || state.OwnerId is null ||
                !owners.TryGetValue(state.OwnerId, out var registered)) return;
            switch (request.Command)
            {
                case SystemPlaybackCommand.Play:
                    if (registered.Play is { } play) await play(command.Token);
                    else await playback.PlayAsync();
                    break;
                case SystemPlaybackCommand.Pause: await playback.PauseAsync(); break;
                case SystemPlaybackCommand.Stop: await playback.StopAsync(); break;
                case SystemPlaybackCommand.Next when registered.Next is not null:
                    await registered.Next(command.Token); break;
                case SystemPlaybackCommand.Previous when registered.Previous is not null:
                    await registered.Previous(command.Token); break;
                case SystemPlaybackCommand.Seek when state.CanSeek && double.IsFinite(request.PositionSeconds) &&
                    request.PositionSeconds >= 0 && state.DurationSeconds > 0 &&
                    request.PositionSeconds <= state.DurationSeconds:
                    await playback.SeekAsync(request.PositionSeconds); break;
            }
            if (DebugLog.IsEnabled)
                DebugLog.Debug(LogCategory, "system.media", "command.handled",
                    new { command = request.Command.ToString(), owner = state.OwnerId, identity = state.Identity });
        }
        catch (OperationCanceledException) when (command.IsCancellationRequested) { }
        catch (Exception error)
        {
            LastErrorCode = "SYSTEM_MEDIA_COMMAND_FAILED";
            if (DebugLog.IsEnabled)
                DebugLog.Warn(LogCategory, "system.media", "command.failed",
                    new { command = request.Command.ToString(), owner = playback.State.OwnerId }, error: error);
        }
        finally
        {
            if (ReferenceEquals(activeCommandCts, command)) activeCommandCts = null;
            if (entered) commands.Release();
        }
    }

    /// <summary>Permanently suspend on Closed or Dispose; use SetEnabled(false) for reversible shutdown preparation.</summary>
    public void Suspend()
    {
        dispatcher.VerifyAccess();
        if (stopped) return;
        stopped = true;
        playback.PropertyChanged -= Changed;
        backend.Requested -= Requested;
        activeCommandCts?.Cancel();
        lifetime.Cancel();
        lifetime.Dispose();
        backend.Dispose();
        LastErrorCode = backend.LastErrorCode;
    }

    public ValueTask DisposeAsync()
    {
        dispatcher.VerifyAccess();
        Suspend();
        return ValueTask.CompletedTask;
    }
}
