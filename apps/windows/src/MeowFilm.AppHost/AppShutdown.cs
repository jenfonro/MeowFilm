namespace MeowFilm.AppHost;

public sealed record ShutdownResource(Func<ValueTask> Release, bool Retryable = false);

public sealed class ShutdownFailedException(Exception inner, bool retryable, bool physicallyReleased)
    : Exception("Application shutdown did not complete.", inner)
{
    public bool Retryable { get; } = retryable;
    public bool PhysicallyReleased { get; } = physicallyReleased;
}

/// <summary>One-way retirement of an App generation, retaining completed steps and retrying only reusable resources.</summary>
public sealed class AppShutdown
{
    internal enum StepState { Pending, Running, Completed, RetryableFailed, TerminalFailed }
    private sealed class Step(Func<ValueTask> action, bool retryable)
    {
        private Task? work;
        internal StepState State { get; private set; }
        internal Task Run()
        {
            if (State == StepState.Completed) return Task.CompletedTask;
            if (State == StepState.TerminalFailed) return work!;
            if (State == StepState.Running) return work!;
            work = InvokeAsync();
            return work;
        }
        private async Task InvokeAsync()
        {
            State = StepState.Running;
            try { await action(); State = StepState.Completed; }
            catch { State = retryable ? StepState.RetryableFailed : StepState.TerminalFailed; throw; }
        }
    }

    private readonly Step[] owners;
    private readonly Step[] resources;
    private readonly IAsyncDisposable[] allParticipants;
    private Task? closing;
    public bool IsReleased { get; private set; }
    public bool PhysicallyReleased { get; private set; }
    public bool RequiresColdRestart { get; private set; }
    public Exception? LastFailure { get; private set; }

    public AppShutdown(IEnumerable<IAsyncDisposable> modules, IEnumerable<ShutdownResource> resources,
        IEnumerable<IAsyncDisposable>? sharedParticipants = null)
    {
        var domains = modules?.ToArray() ?? throw new ArgumentNullException(nameof(modules));
        var shared = sharedParticipants?.ToArray() ?? [];
        var all = shared.Concat(domains).ToArray();
        allParticipants = all;
        if (all.Any(item => item is null) || all.Distinct(ReferenceEqualityComparer.Instance).Count() != all.Length)
            throw new ArgumentException("Invalid shutdown participants", nameof(modules));
        owners = all.Select(item => new Step(() => item.DisposeAsync(), false)).ToArray();
        this.resources = (resources ?? throw new ArgumentNullException(nameof(resources))).Select(item =>
        {
            if (item?.Release is null) throw new ArgumentException("Invalid release callback", nameof(resources));
            return new Step(item.Release, item.Retryable);
        }).ToArray();
    }

    public Task CloseAsync()
    {
        if (closing is { IsCompletedSuccessfully: true } or { IsCompleted: false }) return closing;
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
            foreach (var participant in allParticipants)
                if (participant is IAppSettingsRetirable retirable) retirable.BeginRetire();
            try { await Task.WhenAll(owners.Select(owner => owner.Run())); }
            catch (Exception error) { firstFailure ??= error; }
            foreach (var resource in resources)
                try { await resource.Run(); } catch (Exception error) { firstFailure ??= error; }
            PhysicallyReleased = resources.All(step => step.State == StepState.Completed);
            RequiresColdRestart = owners.Any(step => step.State == StepState.TerminalFailed) || resources.Any(step => step.State == StepState.TerminalFailed);
            LastFailure = firstFailure;
            IsReleased = firstFailure is null;
            if (firstFailure is not null) completion.TrySetException(new ShutdownFailedException(firstFailure, !RequiresColdRestart, PhysicallyReleased));
            else completion.TrySetResult();
        }
        catch (Exception error) { LastFailure = error; completion.TrySetException(error); }
    }
}
