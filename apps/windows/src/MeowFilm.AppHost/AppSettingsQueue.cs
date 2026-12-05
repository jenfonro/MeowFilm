namespace MeowFilm.AppHost;

internal enum AppSettingsState { Unloaded, Loading, Ready, Saving, Closed }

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
