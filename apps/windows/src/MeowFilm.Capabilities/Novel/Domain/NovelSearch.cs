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
    private readonly NovelOperationLifetime operations = new();
    private readonly SemaphoreSlim batchGate = new(1, 1);
    private readonly int searchConcurrency;
    private readonly List<NovelSearchConsumer> holders = [];
    private NovelSearchSnapshot snapshot = new([], [], false, null);
    private CancellationTokenSource? admission;
    private Task currentBatch = Task.CompletedTask;
    private bool started;
    private bool retired;
    private int activeHolders;
    public string Query { get; }
    public IReadOnlyList<NovelSource> Sources { get; }
    public NovelSearchSnapshot Snapshot => snapshot;
    public event EventHandler? Changed;
    public event EventHandler? Drained;
    public int HolderCount => holders.Count;
    internal IReadOnlyList<NovelSearchConsumer> Holders => holders.ToArray();
    internal bool HasSameSources(IReadOnlyList<NovelSource> other, IReadOnlyList<NovelSearchCleanRule> cleanRules) =>
        fingerprint == Fingerprint(other, cleanRules);
    public bool IsDrained => holders.Count == 0 && !snapshot.Loading;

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

    internal void Attach(NovelSearchConsumer consumer) => holders.Add(consumer);
    internal void Detach(NovelSearchConsumer consumer) => holders.Remove(consumer);
    internal void SetActive(NovelSearchConsumer consumer, bool value)
    {
        if (retired) return;
        activeHolders += value ? 1 : -1;
        if (!value && activeHolders == 0) admission?.Cancel();
        else if (value && activeHolders == 1 && admission is { IsCancellationRequested: true } && currentBatch.IsCompleted)
        {
            admission.Dispose();
            admission = null;
        }
    }
    internal void ReleaseHolder(NovelSearchConsumer consumer, bool wasActive)
    {
        if (wasActive) SetActive(consumer, false);
        if (holders.Count == 0 && snapshot.Loading) admission?.Cancel();
        if (holders.Count == 0 && !snapshot.Loading) Drained?.Invoke(this, EventArgs.Empty);
    }
    internal void Retire()
    {
        retired = true;
        admission?.Cancel();
        if (holders.Count == 0 && !snapshot.Loading) Drained?.Invoke(this, EventArgs.Empty);
    }

    internal async Task StartAsync(NovelSearchConsumer consumer, CancellationToken token)
    {
        if (!consumer.IsActive || retired) return;
        if (!started)
        {
            try { await RunBatchAsync(first: true, token); started = true; }
            catch { if (snapshot.Loading || snapshot.States.Count > 0) started = true; throw; }
            return;
        }
        if (!currentBatch.IsCompleted) await currentBatch.WaitAsync(token);
        if (retired || !consumer.IsActive) return;
        var pending = snapshot.States.Where(state => state.Phase == NovelSearchSourcePhase.Cancelled && state.CanLoadMore).ToArray();
        if (pending.Length > 0) await RunBatchAsync(first: false, token, pending);
    }
    internal Task RequestRefreshAsync(NovelSearchConsumer consumer, CancellationToken token) =>
        consumer.IsActive && !retired ? refreshOwner(consumer, token) : Task.CompletedTask;
    internal bool HasPendingBatch => !currentBatch.IsCompleted;
    internal Task WaitForBatchAsync(CancellationToken token) => currentBatch.WaitAsync(token);

    internal async Task LoadMoreAsync(NovelSearchConsumer consumer, CancellationToken token)
    {
        if (!consumer.IsActive || retired) return;
        if (!currentBatch.IsCompleted) { await currentBatch.WaitAsync(token); return; }
        if (!consumer.CanLoadMore) return;
        var eligible = snapshot.States.Where(state => state.CanLoadMore && state.Phase == NovelSearchSourcePhase.Completed).ToArray();
        if (eligible.Length > 0) await RunBatchAsync(first: false, token, eligible);
    }

    private async Task RunBatchAsync(bool first, CancellationToken token, IReadOnlyList<NovelSearchSourceState>? selected = null)
    {
        Task batch;
        await batchGate.WaitAsync(token);
        try
        {
            if (retired) return;
            if (!currentBatch.IsCompleted) batch = currentBatch;
            else
            {
                if (!first)
                {
                    var requested = selected?.ToDictionary(state => state.Source.InstallationId, StringComparer.Ordinal) ?? [];
                    selected = snapshot.States.Where(state => requested.TryGetValue(state.Source.InstallationId, out var requestedState) &&
                        state.Page == requestedState.Page && state.CanLoadMore && state.Phase == requestedState.Phase).ToArray();
                    if (selected.Count == 0) return;
                }
                admission?.Dispose();
                admission = new CancellationTokenSource();
                await PublishAsync(current => current with { Loading = true, Error = null });
                currentBatch = operations.Run(ct => ExecuteBatchAsync(first, selected ?? [], admission.Token, ct), CancellationToken.None);
                batch = currentBatch;
            }
        }
        finally { batchGate.Release(); }
        await batch.WaitAsync(token);
    }

    private async Task<bool> ExecuteBatchAsync(bool first, IReadOnlyList<NovelSearchSourceState> selected,
        CancellationToken webAndAdmission, CancellationToken lifetime)
    {
        Exception? preparationError = null;
        try
        {
            if (first && !refresh && await RestoreAsync(lifetime))
            {
                selected = snapshot.States.Where(state => !state.IsSettled).ToArray();
                if (selected.Count == 0)
                {
                    await PublishAsync(current => current with { Loading = false });
                    if (holders.Count == 0) Drained?.Invoke(this, EventArgs.Empty);
                    return true;
                }
                first = false;
            }
            await sources.EnsureExecutionReadyAsync(lifetime);
        }
        catch (Exception error) { preparationError = error; }
        if (preparationError is not null)
        {
            await PublishAsync(current => current with { Loading = false, Error = preparationError });
            return true;
        }
        IReadOnlyList<NovelSearchSourceState> queued = [];
        await PublishAsync(current =>
        {
            var batchStates = first
                ? Sources.Select(source => new NovelSearchSourceState(source, NovelSearchSourcePhase.Queued, 0, true)).ToArray()
                : selected.Select(state => state with { Phase = NovelSearchSourcePhase.Queued, Failure = null }).ToArray();
            var byId = current.States.ToDictionary(state => state.Source.InstallationId, StringComparer.Ordinal);
            foreach (var next in batchStates) byId[next.Source.InstallationId] = next;
            queued = batchStates;
            var states = first ? batchStates : Sources.Where(source => byId.ContainsKey(source.InstallationId))
                .Select(source => byId[source.InstallationId]).ToArray();
            return current with { States = states, Loading = true, Error = null };
        });
        if (retired || webAndAdmission.IsCancellationRequested)
        {
            if (!retired)
            {
                await PublishAsync(current =>
                {
                    var cancelled = queued.Select(state => state with { Phase = NovelSearchSourcePhase.Cancelled });
                    return current with { States = ReplaceStates(current.States, cancelled), Loading = false };
                });
            }
            return true;
        }
        using var sourceConcurrency = new SemaphoreSlim(searchConcurrency);
        try
        {
            await Task.WhenAll(queued.Select(SearchSourceAsync));
        }
        finally
        {
            await PublishAsync(current => current with { Loading = false });
            if (holders.Count == 0) Drained?.Invoke(this, EventArgs.Empty);
        }
        return true;

        async Task SearchSourceAsync(NovelSearchSourceState state)
        {
            bool admitted = false;
            Task? save = null;
            try
            {
                await sourceConcurrency.WaitAsync(webAndAdmission);
                admitted = true;
                if (retired || activeHolders == 0 || webAndAdmission.IsCancellationRequested || !sources.IsCurrent(state.Source))
                {
                    await SetStateAsync(state with { Phase = NovelSearchSourcePhase.Cancelled });
                    return;
                }
                await SetStateAsync(state with { Phase = NovelSearchSourcePhase.Searching });
                var result = await sources.SearchPageAsync(state.Source, Query, state.Page + 1, webAndAdmission);
                var books = NovelBook.ReadList(result.GetProperty("books"), state.Source, "INVALID_SEARCH_BOOKS");
                if (retired || !sources.IsCurrent(state.Source)) return;
                await PublishAsync(current =>
                {
                    var known = current.Candidates.Select(book => book.SourceIdentity).ToHashSet(StringComparer.Ordinal);
                    var additions = books.Where(book => known.Add(book.SourceIdentity)).ToArray();
                    var candidates = additions.Length == 0 ? current.Candidates : current.Candidates.Concat(additions).ToArray();
                    var completed = state with
                    {
                        Phase = NovelSearchSourcePhase.Completed, Page = state.Page + 1,
                        CanLoadMore = additions.Length > 0, Failure = null
                    };
                    save = SavePageAsync(completed, candidates, lifetime);
                    return current with
                    {
                        Candidates = candidates,
                        States = ReplaceState(current.States, state.Source.InstallationId, completed)
                    };
                });
            }
            catch (OperationCanceledException) when (webAndAdmission.IsCancellationRequested)
            {
                if (!retired) await SetStateAsync(state with { Phase = NovelSearchSourcePhase.Cancelled });
            }
            catch (BridgeException error) when (error.Code == "CANCELLED")
            {
                if (!retired && sources.IsCurrent(state.Source)) await SetStateAsync(state with { Phase = NovelSearchSourcePhase.Cancelled, CanLoadMore = false });
            }
            catch (Exception error)
            {
                if (!retired && sources.IsCurrent(state.Source)) await SetStateAsync(state with
                {
                    Phase = NovelSearchSourcePhase.Failed, CanLoadMore = false,
                    Failure = new NovelSearchSourceFailure(error is BridgeException bridge ? bridge.Code : null, error)
                });
            }
            finally { if (admitted) sourceConcurrency.Release(); }
            if (save is not null) await save;
        }
    }

    private async Task SetStateAsync(NovelSearchSourceState next)
    {
        if (retired) return;
        await PublishAsync(current =>
        {
            var index = current.States.ToList().FindIndex(state => state.Source.InstallationId == next.Source.InstallationId && state.Source.Revision == next.Source.Revision);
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
            sources = Sources, cleanRules, rawMode, previousPosters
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
        retired = true;
        admission?.Cancel();
        await operations.PauseAsync();
    }
}
