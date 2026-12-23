namespace MeowFilm.Capabilities;

/// <summary>Tracks physical completion without revoking an admitted operation.</summary>
internal sealed class NovelOperationLifetime
{
    private readonly object gate = new();
    private readonly HashSet<Task> operations = [];
    private bool paused;

    internal Task<T> Run<T>(Func<CancellationToken, Task<T>> action, CancellationToken token = default)
    {
        var completion = new TaskCompletionSource<T>(TaskCreationOptions.RunContinuationsAsynchronously);
        _ = completion.Task.ContinueWith(static done => _ = done.Exception,
            CancellationToken.None,
            TaskContinuationOptions.OnlyOnFaulted | TaskContinuationOptions.ExecuteSynchronously,
            TaskScheduler.Default);
        var drained = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        lock (gate)
        {
            if (paused) throw new InvalidOperationException("SHUTTING_DOWN");
            token.ThrowIfCancellationRequested();
            operations.Add(drained.Task);
        }
        _ = ExecuteAsync();
        return completion.Task;

        async Task ExecuteAsync()
        {
            try { completion.TrySetResult(await action(token)); }
            catch (OperationCanceledException error)
            {
                completion.TrySetCanceled(error.CancellationToken.IsCancellationRequested ? error.CancellationToken : default);
            }
            catch (Exception error) { completion.TrySetException(error); }
            finally { lock (gate) { operations.Remove(drained.Task); drained.SetResult(); } }
        }
    }

    internal Task PauseAsync()
    {
        lock (gate) { paused = true; return Task.WhenAll(operations.ToArray()); }
    }

    internal void Resume() { lock (gate) paused = false; }
}
