using System.ComponentModel;
using System.Runtime.CompilerServices;

namespace MeowFilm.AppHost;

internal enum AppSettingsState { Unloaded, Loading, Ready, Saving, Closed }
internal interface IAppSettingsRetirable { void BeginRetire(); }

/// <summary>Owner-thread settings operations, drained before their database is released.</summary>
internal sealed class AppSettingsQueue
{
    private Task? tail = Task.CompletedTask;
    private Task? closing;

    internal Task Enqueue(Func<Task> operation) => Enqueue(async () => { await operation(); return true; });

    internal Task<T> Enqueue<T>(Func<Task<T>> operation)
    {
        var previous = tail ?? throw new ObjectDisposedException(nameof(AppSettingsQueue));
        var settled = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        tail = settled.Task;
        return RunAsync();
        async Task<T> RunAsync()
        {
            try { await previous; return await operation(); }
            finally { settled.SetResult(); }
        }
    }

    internal Task CloseAsync()
    {
        closing ??= tail!;
        tail = null;
        return closing;
    }

}

/// <summary>Lifecycle shared by owner-thread persisted settings.</summary>
public abstract class AppSettingsOwner<TSnapshot> : INotifyPropertyChanged, IAsyncDisposable, IAppSettingsRetirable
{
    private AppSettingsState state;
    private protected readonly AppSettingsQueue queue = new();
    public bool HasLoadError { get; private set; }
    public bool IsAvailable => state is AppSettingsState.Ready or AppSettingsState.Saving;
    public bool CanEdit => state == AppSettingsState.Ready;
    public event PropertyChangedEventHandler? PropertyChanged;
    protected void Changed(PropertyChangedEventArgs args) => PropertyChanged?.Invoke(this, args);
    protected void Notify([CallerMemberName] string? name = null) => Changed(new(name));
    private protected void SetState(AppSettingsState value)
    {
        bool available = IsAvailable, editable = CanEdit;
        state = value;
        if (available != IsAvailable) Notify(nameof(IsAvailable));
        if (editable != CanEdit) Notify(nameof(CanEdit));
    }
    protected abstract Task<TSnapshot> ReadAsync();
    protected abstract void Apply(TSnapshot snapshot);
    protected virtual void OnUnavailable() { }
    public Task LoadAsync(CancellationToken cancellationToken = default) => queue.Enqueue(async () =>
    {
        cancellationToken.ThrowIfCancellationRequested();
        SetState(AppSettingsState.Loading);
        try { Apply(await ReadAsync()); HasLoadError = false; SetState(AppSettingsState.Ready); }
        catch { SetState(AppSettingsState.Unloaded); HasLoadError = true; OnUnavailable(); throw; }
        finally { Notify(nameof(HasLoadError)); }
    });
    public void BeginRetire()
    {
        if (state == AppSettingsState.Closed) return;
        SetState(AppSettingsState.Closed);
        OnUnavailable();
    }
    public async Task RetireAsync()
    {
        BeginRetire();
        await queue.CloseAsync();
    }
    public ValueTask DisposeAsync() => new(RetireAsync());
}
