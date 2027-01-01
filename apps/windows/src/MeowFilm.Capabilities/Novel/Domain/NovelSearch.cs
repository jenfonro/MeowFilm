using MeowFilm.Platform.Storage;
using System.Text.Json;
using MeowFilm.Core.Runtime;
using Microsoft.UI.Dispatching;

namespace MeowFilm.Capabilities;

public enum NovelSearchSourcePhase { Queued, Searching, Completed, Failed, Cancelled }

public sealed record NovelSearchSourceFailure(string? Code, Exception Cause);

public sealed record NovelSearchSourceState(NovelSource Source, NovelSearchSourcePhase Phase, int Page, bool CanLoadMore, NovelSearchSourceFailure? Failure = null)
{
    public bool IsSettled => Phase is NovelSearchSourcePhase.Completed or NovelSearchSourcePhase.Failed or NovelSearchSourcePhase.Cancelled;
    public string? ErrorCode => Failure?.Code;
}

public sealed record NovelSearchSnapshot(IReadOnlyList<NovelBook> Candidates, IReadOnlyList<NovelSearchSourceState> States, bool Loading, Exception? Error);

public sealed record NovelSearchCardProjection(IReadOnlyList<NovelSearchDisplay> Cards, IReadOnlyDictionary<string, string> LockedPosters);

public sealed class NovelSearchConsumer : IDisposable
{
    private NovelSearch session;
    private bool active;
    private bool disposed;
    internal NovelSearchConsumer(NovelSearch session)
    {
        this.session = session;
        session.Attach(this);
        session.Changed += SessionChanged;
    }
    public NovelSearch Session => session;
    public NovelSearchSnapshot Snapshot => session.Snapshot;
    public bool CanLoadMore => active && !Snapshot.Loading && Snapshot.States.Any(state => state.Page > 0 && state.CanLoadMore);
    public event EventHandler? Changed;
    public void SetActive(bool value)
    {
        if (disposed || active == value) return;
        active = value;
        session.SetActive(this, value);
        Changed?.Invoke(this, EventArgs.Empty);
    }
    public Task StartAsync(CancellationToken token = default) => session.StartAsync(this, token);
    public Task RefreshAsync(CancellationToken token = default) => session.RequestRefreshAsync(this, token);
    public Task LoadMoreAsync(CancellationToken token = default) => session.LoadMoreAsync(this, token);
    internal bool IsActive => active && !disposed;
    internal void Rebind(NovelSearch next)
    {
        bool wasActive = active;
        session.Changed -= SessionChanged;
        if (wasActive) session.SetActive(this, false);
        session.Detach(this);
        session = next;
        session.Attach(this);
        session.Changed += SessionChanged;
        if (wasActive) session.SetActive(this, true);
        Changed?.Invoke(this, EventArgs.Empty);
    }
    private void SessionChanged(object? sender, EventArgs e) => Changed?.Invoke(this, e);
    public void Dispose()
    {
        if (disposed) return;
        disposed = true;
        session.Changed -= SessionChanged;
        session.Detach(this);
        session.ReleaseHolder(this, active);
        active = false;
        Changed = null;
    }
}

public sealed partial class NovelSearch
{
    private readonly NovelSourceService sources;
    private readonly NovelRuleProgram rules;
    private readonly Func<NovelSearchConsumer, CancellationToken, Task> refreshOwner;
    private readonly DispatcherQueue? dispatcher = DispatcherQueue.GetForCurrentThread();
    private readonly int searchConcurrency;
    private readonly List<NovelSearchConsumer> holders = [];
    private readonly object gate = new();
    private readonly Queue<NovelSearchSourceState> pendingQueue = new();
    private readonly HashSet<string> queuedIds = new(StringComparer.Ordinal);
    private readonly HashSet<string> knownSourceIdentities = new(StringComparer.Ordinal);
    private readonly HashSet<Task> inFlightTasks = [];
    private NovelSearchSnapshot snapshot = new([], [], false, null);
    private CancellationTokenSource? webCts;
    private Task? preparationTask;
    private TaskCompletionSource waveSignal = NewSignal();
    private bool waveInitialized;
    private bool retired;
    private bool preparing;
    private bool drainedNotified;
    private int activeHolders;
    private int activeRequestCount;
    public string Query { get; }
    public IReadOnlyList<NovelSource> Sources { get; }
    public NovelSearchSnapshot Snapshot => snapshot;
    public event EventHandler? Changed;
    public event EventHandler? Drained;
    public int HolderCount => holders.Count;
    internal IReadOnlyList<NovelSearchConsumer> Holders => holders.ToArray();
    internal bool HasSameSources(IReadOnlyList<NovelSource> other, IReadOnlyList<NovelSearchCleanRule> cleanRules) =>
        fingerprint == Fingerprint(other, cleanRules);
    public bool IsWaveExhausted
    {
        get { lock (gate) return waveInitialized && !preparing && pendingQueue.Count == 0 && activeRequestCount == 0; }
    }
    public bool IsDrained
    {
        get { lock (gate) return holders.Count == 0 && activeRequestCount == 0 && !preparing; }
    }

    internal NovelSearch(NovelSourceService sources, NovelRuleProgram rules, string query, IReadOnlyList<NovelSource> sourceSnapshot,
        Func<NovelSearchConsumer, CancellationToken, Task> refreshOwner, int searchConcurrency,
        IStorageDatabase database, IReadOnlyList<NovelSearchCleanRule> cleanRules, bool refresh = false)
    {
        this.sources = sources;
        this.rules = rules;
        this.refreshOwner = refreshOwner;
        this.searchConcurrency = searchConcurrency;
        Query = query;
        Sources = sourceSnapshot.ToArray();
        this.database = database;
        this.refresh = refresh;
        fingerprint = Fingerprint(Sources, cleanRules);
    }

    internal void Attach(NovelSearchConsumer consumer)
    {
        lock (gate) { holders.Add(consumer); drainedNotified = false; }
    }
    internal void Detach(NovelSearchConsumer consumer)
    {
        lock (gate) holders.Remove(consumer);
        NotifyDrainedIfReady();
    }
    internal void SetActive(NovelSearchConsumer consumer, bool value)
    {
        bool prepare = false;
        bool pump = false;
        bool paused = false;
        CancellationTokenSource? release = null;
        lock (gate)
        {
            if (retired) return;
            activeHolders += value ? 1 : -1;
            if (!value && activeHolders == 0)
            {
                paused = true;
                waveSignal.TrySetResult();
                release = webCts;
                webCts = null;
            }
            else if (value && activeHolders == 1)
            {
                if (waveSignal.Task.IsCompleted) waveSignal = NewSignal();
                if (!waveInitialized) prepare = true;
                else pump = true;
            }
        }
        release?.Cancel();
        release?.Dispose();
        if (paused)
        {
            _ = PublishAsync(current => current with { Loading = false });
            NotifyDrainedIfReady();
            return;
        }
        if (prepare) _ = EnsurePreparedAsync();
        if (pump) PumpPending();
    }

    internal void ReleaseHolder(NovelSearchConsumer consumer, bool wasActive)
    {
        if (wasActive) SetActive(consumer, false);
        NotifyDrainedIfReady();
    }
    internal void Retire()
    {
        CancellationTokenSource? release;
        lock (gate)
        {
            retired = true;
            waveSignal.TrySetResult();
            pendingQueue.Clear();
            queuedIds.Clear();
            release = webCts;
            webCts = null;
        }
        release?.Cancel();
        release?.Dispose();
        NotifyDrainedIfReady();
    }

    internal async Task StartAsync(NovelSearchConsumer consumer, CancellationToken token)
    {
        if (!consumer.IsActive) return;
        Task prepare = EnsurePreparedAsync();
        Task stopSignal;
        lock (gate) stopSignal = waveSignal.Task;
        await Task.WhenAny(prepare, stopSignal, Task.Delay(Timeout.Infinite, token));
        token.ThrowIfCancellationRequested();
        if (retired || !consumer.IsActive) return;
        lock (gate) stopSignal = waveSignal.Task;
        await stopSignal.WaitAsync(token);
    }

    private static TaskCompletionSource NewSignal() => new(TaskCreationOptions.RunContinuationsAsynchronously);

    private Task EnsurePreparedAsync()
    {
        lock (gate)
        {
            if (waveInitialized || retired) return Task.CompletedTask;
            if (preparationTask is not null) return preparationTask;
            preparing = true;
            preparationTask = PrepareAsync();
            return preparationTask;
        }
    }

    private async Task PrepareAsync()
    {
        try
        {
            if (!refresh && await RestoreAsync(CancellationToken.None)) { }
            else
                await PublishAsync(current => current with
                {
                    States = Sources.Select(source => new NovelSearchSourceState(source, NovelSearchSourcePhase.Queued, 0, true)).ToArray(),
                    Error = null
                });
            await sources.EnsureExecutionReadyAsync(CancellationToken.None);
            lock (gate)
            {
                foreach (var state in snapshot.States.Where(state => state.Phase == NovelSearchSourcePhase.Queued)) EnqueueTailLocked(state);
                waveInitialized = true;
            }
        }
        catch (Exception error)
        {
            await PublishAsync(current => current with { Error = error, Loading = false });
            lock (gate) waveInitialized = true;
        }
        finally
        {
            lock (gate) preparing = false;
            if (activeHolders > 0 && !retired) PumpPending();
            else
            {
                _ = PublishAsync(current => current with { Loading = false });
                SignalIfExhausted();
            }
            NotifyDrainedIfReady();
        }
    }

    internal Task RequestRefreshAsync(NovelSearchConsumer consumer, CancellationToken token) =>
        consumer.IsActive && !retired ? refreshOwner(consumer, token) : Task.CompletedTask;
    internal bool HasPendingBatch => !IsWaveExhausted;
    internal Task WaitForBatchAsync(CancellationToken token) => WaitForCurrentWaveAsync(token);

    private async Task WaitForCurrentWaveAsync(CancellationToken token)
    {
        Task signal;
        lock (gate) signal = waveSignal.Task;
        await signal.WaitAsync(token);
    }

    internal async Task LoadMoreAsync(NovelSearchConsumer consumer, CancellationToken token)
    {
        if (!consumer.IsActive || retired) return;
        if (!waveInitialized)
        {
            Task prepare = EnsurePreparedAsync();
            Task signal;
            lock (gate) signal = waveSignal.Task;
            await Task.WhenAny(prepare, signal, Task.Delay(Timeout.Infinite, token));
            token.ThrowIfCancellationRequested();
            if (!consumer.IsActive || retired) return;
            await prepare;
        }
        if (!consumer.IsActive || retired) return;
        if (!IsWaveExhausted) { await WaitForCurrentWaveAsync(token); if (!consumer.IsActive || retired) return; }
        var eligible = snapshot.States.Where(state => state.CanLoadMore && state.Phase == NovelSearchSourcePhase.Completed).ToArray();
        if (eligible.Length == 0) return;
        await PublishAsync(current => current with { Loading = true, Error = null,
            States = ReplaceStates(current.States, eligible.Select(state => state with { Phase = NovelSearchSourcePhase.Queued, Failure = null })) });
        lock (gate)
        {
            if (waveSignal.Task.IsCompleted) waveSignal = NewSignal();
            foreach (var state in eligible) EnqueueTailLocked(state with { Phase = NovelSearchSourcePhase.Queued, Failure = null });
            webCts ??= new CancellationTokenSource();
        }
        PumpPending();
        await WaitForCurrentWaveAsync(token);
    }

    private void EnqueueTailLocked(NovelSearchSourceState state)
    {
        if (!queuedIds.Add(state.Source.InstallationId)) return;
        pendingQueue.Enqueue(state);
    }

    private void EnqueueHeadLocked(NovelSearchSourceState state)
    {
        if (!queuedIds.Add(state.Source.InstallationId)) return;
        var pending = pendingQueue.ToArray();
        pendingQueue.Clear();
        pendingQueue.Enqueue(state);
        foreach (var queued in pending) pendingQueue.Enqueue(queued);
    }

    private void PumpPending()
    {
        List<(NovelSearchSourceState State, CancellationToken WebToken, TaskCompletionSource Completion)> launches = [];
        bool exhausted;
        bool loading;
        lock (gate)
        {
            if (retired || activeHolders == 0 || preparing) return;
            if (pendingQueue.Count > 0 && (webCts is null || webCts.IsCancellationRequested)) webCts = new CancellationTokenSource();
            while (pendingQueue.Count > 0 && activeRequestCount < searchConcurrency)
            {
                var state = pendingQueue.Dequeue();
                queuedIds.Remove(state.Source.InstallationId);
                activeRequestCount++;
                var completion = NewSignal();
                inFlightTasks.Add(completion.Task);
                launches.Add((state, webCts!.Token, completion));
            }
            exhausted = pendingQueue.Count == 0 && activeRequestCount == 0 && !preparing;
            loading = launches.Count > 0 || activeRequestCount > 0;
        }
        if (loading) _ = PublishAsync(current => current with { Loading = true, Error = null });
        foreach (var launch in launches) LaunchSource(launch.State, launch.WebToken, launch.Completion);
        if (exhausted)
        {
            _ = PublishAsync(current => current with { Loading = false });
            SignalIfExhausted();
        }
    }

    private void LaunchSource(NovelSearchSourceState state, CancellationToken webToken, TaskCompletionSource completion)
    {
        _ = TrackSourceTaskAsync(SearchOneSourceAsync(state, webToken), completion);
    }

    private async Task TrackSourceTaskAsync(Task task, TaskCompletionSource completion)
    {
        try { await task; } catch (Exception error) { await PublishAsync(current => current with { Error = error }); }
        finally
        {
            completion.TrySetResult();
            lock (gate) inFlightTasks.Remove(completion.Task);
        }
    }

    private async Task SearchOneSourceAsync(NovelSearchSourceState state, CancellationToken webToken)
    {
        Task? save = null;
        bool requeued = false;
        try
        {
            await SetStateAsync(state with { Phase = NovelSearchSourcePhase.Searching, Failure = null });
            var result = await sources.SearchPageAsync(state.Source, Query, state.Page + 1, webToken);
            var books = NovelBook.ReadList(result.GetProperty("books"), state.Source, "INVALID_SEARCH_BOOKS");
            if (!retired && sources.IsCurrent(state.Source))
            {
                await PublishAsync(current =>
                {
                    var additions = books.Where(book => knownSourceIdentities.Add(book.SourceIdentity)).ToArray();
                    var candidates = additions.Length == 0 ? current.Candidates : current.Candidates.Concat(additions).ToArray();
                    var completed = state with { Phase = NovelSearchSourcePhase.Completed, Page = state.Page + 1,
                        CanLoadMore = additions.Length > 0, Failure = null };
                    save = SavePageAsync(completed, additions, CancellationToken.None);
                    return current with { Candidates = candidates, States = ReplaceState(current.States, state.Source.InstallationId, completed) };
                });
                if (save is not null) await save;
            }
        }
        catch (BridgeException error) when (error.Code == "CANCELLED" && webToken.IsCancellationRequested)
        {
            if (!retired && sources.IsCurrent(state.Source))
            {
                requeued = true;
                await SetStateAsync(state with { Phase = NovelSearchSourcePhase.Queued, CanLoadMore = true, Failure = null });
            }
            else if (!retired) await SetStateAsync(state with { Phase = NovelSearchSourcePhase.Failed, CanLoadMore = false,
                Failure = new NovelSearchSourceFailure(error.Code, error) });
        }
        catch (OperationCanceledException) when (webToken.IsCancellationRequested)
        {
            if (!retired && sources.IsCurrent(state.Source))
            {
                requeued = true;
                await SetStateAsync(state with { Phase = NovelSearchSourcePhase.Queued, CanLoadMore = true, Failure = null });
            }
        }
        catch (Exception error)
        {
            if (!retired && sources.IsCurrent(state.Source)) await SetStateAsync(state with
            {
                Phase = NovelSearchSourcePhase.Failed, CanLoadMore = false,
                Failure = new NovelSearchSourceFailure(error is BridgeException bridge ? bridge.Code : null, error)
            });
        }
        finally
        {
            bool pump;
            bool exhausted;
            lock (gate)
            {
                activeRequestCount--;
                var currentState = snapshot.States.FirstOrDefault(item => item.Source.InstallationId == state.Source.InstallationId);
                if (requeued && !retired && currentState is not null) EnqueueHeadLocked(currentState);
                pump = activeHolders > 0 && !retired;
                exhausted = pendingQueue.Count == 0 && activeRequestCount == 0 && !preparing;
            }
            if (pump) PumpPending();
            if (exhausted) SignalIfExhausted();
            NotifyDrainedIfReady();
        }
    }

    private void SignalIfExhausted()
    {
        lock (gate)
        {
            if (pendingQueue.Count == 0 && activeRequestCount == 0 && !preparing) waveSignal.TrySetResult();
        }
    }

    private void NotifyDrainedIfReady()
    {
        bool notify;
        lock (gate)
        {
            notify = !drainedNotified && holders.Count == 0 && activeRequestCount == 0 && !preparing;
            if (notify) drainedNotified = true;
        }
        if (notify) Drained?.Invoke(this, EventArgs.Empty);
    }

    private async Task SetStateAsync(NovelSearchSourceState next)
    {
        if (retired) return;
        await PublishAsync(current =>
        {
            int index = -1;
            for (int i = 0; i < current.States.Count; i++)
            {
                var state = current.States[i];
                if (state.Source.InstallationId == next.Source.InstallationId && state.Source.Revision == next.Source.Revision)
                {
                    index = i;
                    break;
                }
            }
            if (index < 0) return current;
            var states = current.States.ToArray();
            states[index] = next;
            return current with { States = states };
        });
    }

    public async Task<NovelSearchCardProjection> ProjectCardsAsync(
        IReadOnlyList<NovelBook> candidates,
        IReadOnlyList<NovelSearchCleanRule> cleanRules,
        bool rawMode,
        IReadOnlyDictionary<string, string> previousPosters,
        CancellationToken token = default)
    {
        var result = await rules.InvokeAsync(new
        {
            operation = "searchDisplay", query = Query, books = candidates.Select(book => book.Json()).ToArray(),
            sources = Sources.Select(s => new { installationId = s.InstallationId }).ToArray(), cleanRules, rawMode, previousPosters
        }, token);
        var map = Sources.ToDictionary(source => source.InstallationId, StringComparer.Ordinal);
        NovelBook? Read(JsonElement element) => map.TryGetValue(NovelJson.Text(element, "installationId"), out var source) ? NovelBook.From(element, source) : null;
        var cards = new List<NovelSearchDisplay>();
        foreach (var card in result.GetProperty("cards").EnumerateArray())
        {
            var cardBooks = card.GetProperty("candidates").EnumerateArray().Select(Read).OfType<NovelBook>().ToArray();
            if (cardBooks.Length == 0) continue;
            var primary = Read(card.GetProperty("primaryBook")) ?? cardBooks[0];
            string rawPoster = card.GetProperty("poster").GetString()!;
            var posterOwner = cardBooks.FirstOrDefault(book => book.CoverUrl == rawPoster) ?? primary;
            string poster = NovelSourceService.BuildCoverAddress(posterOwner.InstallationId, posterOwner.Revision, rawPoster, posterOwner.BookUrl);
            cards.Add(new NovelSearchDisplay(card.GetProperty("displayKey").GetString()!, card.GetProperty("title").GetString()!,
                card.GetProperty("author").GetString()!, poster, card.GetProperty("badge").GetString()!, card.GetProperty("subtitle").GetString()!,
                card.GetProperty("sourceCount").GetInt32(), primary, cardBooks));
        }
        var locked = result.GetProperty("lockedPosters").EnumerateObject().ToDictionary(property => property.Name, property => property.Value.GetString()!, StringComparer.Ordinal);
        return new(cards, locked);
    }

    private async Task PublishAsync(Func<NovelSearchSnapshot, NovelSearchSnapshot> update)
    {
        await OnUiAsync(() =>
        {
            var next = update(snapshot);
            if (ReferenceEquals(next, snapshot)) return;
            snapshot = next;
            Changed?.Invoke(this, EventArgs.Empty);
        });
    }
    private Task OnUiAsync(Action action)
    {
        if (dispatcher is null || dispatcher.HasThreadAccess) { action(); return Task.CompletedTask; }
        var completion = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        if (!dispatcher.TryEnqueue(() => { try { action(); completion.SetResult(); } catch (Exception error) { completion.SetException(error); } }))
            completion.SetException(new InvalidOperationException("OWNER_QUEUE_CLOSED"));
        return completion.Task;
    }
    private static NovelSearchSourceState[] ReplaceState(IReadOnlyList<NovelSearchSourceState> states, string id, NovelSearchSourceState next) =>
        states.Select(state => state.Source.InstallationId == id ? next : state).ToArray();
    private static NovelSearchSourceState[] ReplaceStates(IReadOnlyList<NovelSearchSourceState> states, IEnumerable<NovelSearchSourceState> replacements)
    {
        var byId = replacements.ToDictionary(state => state.Source.InstallationId, StringComparer.Ordinal);
        return states.Select(state => byId.TryGetValue(state.Source.InstallationId, out var next) ? next : state).ToArray();
    }

    internal async Task PrepareShutdownAsync()
    {
        CancellationTokenSource? release;
        Task? prepare;
        Task[] running;
        lock (gate)
        {
            retired = true;
            waveSignal.TrySetResult();
            pendingQueue.Clear();
            queuedIds.Clear();
            release = webCts;
            webCts = null;
            prepare = preparationTask;
            running = inFlightTasks.ToArray();
        }
        release?.Cancel();
        release?.Dispose();
        if (prepare is not null) await prepare;
        if (running.Length > 0) await Task.WhenAll(running);
        NotifyDrainedIfReady();
    }
}
