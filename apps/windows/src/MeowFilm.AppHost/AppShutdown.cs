namespace MeowFilm.AppHost;

public sealed record ShutdownResource(Func<ValueTask> Release);

/// <summary>One-way retirement of an App generation. Stop executors and owners together;
/// release their borrowed resources only after all owners have stopped using them.</summary>
public sealed class AppShutdown
{
    private sealed class Release(Func<ValueTask> action)
    {
        private Task? work;
        internal Task Run() => work ??= InvokeAsync();
        private async Task InvokeAsync() => await action();
    }

    private readonly Release[] owners;
    private readonly Release[] resources;
    private readonly IAsyncDisposable[] allParticipants;
    private Task? closing;
    public bool IsReleased { get; private set; }

    public AppShutdown(IEnumerable<IAsyncDisposable> modules, IEnumerable<ShutdownResource> resources,
        IEnumerable<IAsyncDisposable>? sharedParticipants = null)
    {
        var domains = modules?.ToArray() ?? throw new ArgumentNullException(nameof(modules));
        var shared = sharedParticipants?.ToArray() ?? [];
        var all = shared.Concat(domains).ToArray();
        allParticipants = all;
        if (all.Any(item => item is null) || all.Distinct(ReferenceEqualityComparer.Instance).Count() != all.Length)
            throw new ArgumentException("Invalid shutdown participants", nameof(modules));
        owners = all.Select(item => new Release(item.DisposeAsync)).ToArray();
        this.resources = (resources ?? throw new ArgumentNullException(nameof(resources))).Select(item =>
        {
            if (item?.Release is null) throw new ArgumentException("Invalid release callback", nameof(resources));
            return new Release(item.Release);
        }).ToArray();
    }

    public Task CloseAsync()
    {
        if (closing is { IsCompletedSuccessfully: true } or { IsCompleted: false }) return closing;
        // Publish before invoking dispatcher-affine owners, which can reenter.
        var completion = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        closing = completion.Task;
        _ = CloseCoreAsync(completion);
        return closing;
    }

    private async Task CloseCoreAsync(TaskCompletionSource completion)
    {
        Exception? firstFailure = null;
        try
        {
            // Drain business modules and shared owners FIRST while Node runtime is still alive,
            // then release platform/runtime/database resources strictly in topological order.
            foreach (var participant in allParticipants)
                if (participant is IAppSettingsRetirable retirable) retirable.BeginRetire();
            // Owners are closed in parallel after their synchronous availability fence.
            var ownerTasks = owners.Select(owner => owner.Run()).ToArray();
            try { await Task.WhenAll(ownerTasks); } catch (Exception error) { firstFailure ??= error; }

            foreach (var resource in resources)
            {
                try { await resource.Run(); }
                catch (Exception error) { firstFailure ??= error; }
            }

            if (firstFailure is null) IsReleased = true;
            if (firstFailure is not null) completion.TrySetException(firstFailure);
            else completion.TrySetResult();
        }
        catch (Exception error) { completion.TrySetException(error); }
    }
}
