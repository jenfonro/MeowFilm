using System.Collections.ObjectModel;
using System.Text.Json;
using MeowFilm.Core.Runtime;
using Microsoft.UI.Dispatching;

namespace MeowFilm.Capabilities;

public sealed record NovelSearchSourceState(NovelSource Source, string Status, int Page, bool Ended, string? ErrorCode = null);

public sealed class NovelSearch(NovelSourceService sources, NovelRuleProgram rules, NovelBook? matchingBook = null)
{
    private readonly DispatcherQueue? dispatcher = DispatcherQueue.GetForCurrentThread();
    private readonly NovelOperationLifetime operations = new();
    private readonly SemaphoreSlim merging = new(1, 1);
    private readonly Dictionary<string, NovelBook> raw = new(StringComparer.Ordinal);
    private CancellationTokenSource? request;
    private bool closed;
    public string Query { get; private set; } = "";
    public ObservableCollection<NovelBook> Books { get; } = [];
    public ObservableCollection<NovelSearchSourceState> States { get; } = [];
    public IReadOnlyList<JsonElement> Groups { get; private set; } = [];
    public string? Error { get; private set; }
    public bool Loading { get; private set; }
    public bool CanLoadMore => !Loading && States.Any(s => !s.Ended);
    public string Status => Loading ? "搜索中…" : Error ?? (Query.Length == 0 ? "" :
        States.Count == 0 ? "无可用书源" : Books.Count == 0 ? "无搜索结果" : "");
    public event EventHandler? Changed;
    public Task CurrentTask { get; private set; } = Task.CompletedTask;

    public Task StartAsync(string query, CancellationToken token = default, bool restart = false)
    {
        query = query.Trim();
        if (!restart && Query == query && States.Count > 0 &&
            States.Count == sources.Sources.Count(s => s.Enabled && s.Actions.Contains("search", StringComparer.Ordinal)) &&
            States.All(s => sources.IsCurrent(s.Source))) return CurrentTask;
        if (!restart && Query == query && States.Count > 0 &&
            (States.Count != sources.Sources.Count(s => s.Enabled && s.Actions.Contains("search", StringComparer.Ordinal)) ||
             States.Any(s => !sources.IsCurrent(s.Source)))) restart = true;
        Cancel();
        request?.Dispose();
        request = CancellationTokenSource.CreateLinkedTokenSource(token);
        Query = query; raw.Clear(); Books.Clear(); States.Clear(); Groups = []; Error = null;
        if (query.Length == 0) { Changed?.Invoke(this, EventArgs.Empty); return Task.CompletedTask; }
        return CurrentTask = RunBatchAsync(request, initialize: true);
    }
    public void SourcesChanged()
    {
        if (!closed && !(Loading && States.Count == 0) && request is { IsCancellationRequested: false } && Query.Length > 0 &&
            (States.Count != sources.Sources.Count(s => s.Enabled && s.Actions.Contains("search", StringComparer.Ordinal)) ||
             States.Any(s => !sources.IsCurrent(s.Source))))
            _ = StartAsync(Query, restart: true);
    }
    public Task LoadMoreAsync(CancellationToken token = default)
    {
        token.ThrowIfCancellationRequested();
        if (Loading || closed || Query.Length == 0 || States.All(s => s.Ended)) return CurrentTask;
        if (request is null || request.IsCancellationRequested)
        { request?.Dispose(); request = CancellationTokenSource.CreateLinkedTokenSource(token); }
        return CurrentTask = RunBatchAsync(request, initialize: false);
    }
    private Task RunBatchAsync(CancellationTokenSource owner, bool initialize) => operations.Run(async ct =>
    {
        string query = Query;
        using var concurrency = new SemaphoreSlim(6, 6);
        Loading = true; Error = null; Changed?.Invoke(this, EventArgs.Empty);
        try
        {
            await sources.EnsureExecutionReadyAsync(ct);
            ct.ThrowIfCancellationRequested();
            if (initialize)
                foreach (var source in sources.Sources.Where(s => s.Enabled && s.Actions.Contains("search", StringComparer.Ordinal)))
                    States.Add(new(source, "等待", 0, false));
            await Task.WhenAll(States.Where(s => !s.Ended).ToArray().Select(SearchSourceAsync));
        }
        catch (OperationCanceledException) when (ct.IsCancellationRequested) { }
        catch (Exception error)
        {
            if (ReferenceEquals(owner, request)) Error = error is BridgeException bridge ? bridge.Code : error.Message;
        }
        finally
        {
            if (ReferenceEquals(owner, request)) { Loading = false; Changed?.Invoke(this, EventArgs.Empty); }
        }
        return true;

        async Task SearchSourceAsync(NovelSearchSourceState state)
        {
            await concurrency.WaitAsync(ct);
            try
            {
            if (ct.IsCancellationRequested) return;
            Update(state with { Status = "搜索中" });
            try
            {
                var result = await sources.InvokeAsync(state.Source, "search", new { keyword = query, page = state.Page + 1 }, ct);
                var books = NovelBook.ReadList(result.GetProperty("books"), state.Source, "INVALID_SEARCH_BOOKS");
                if (ct.IsCancellationRequested || !ReferenceEquals(owner, request)) return;
                bool added = false;
                foreach (var book in books) added |= raw.TryAdd(book.SourceIdentity, book);
                Update(state with { Status = "完成", Page = state.Page + 1, Ended = !added });
                await merging.WaitAsync(ct);
                try
                {
                    var snapshot = raw.Values.ToArray();
                    var merged = await rules.InvokeAsync(new { operation = "merge", books = snapshot.Select(b => b.Json()).ToArray() }, ct);
                    ct.ThrowIfCancellationRequested();
                    var groups = merged.GetProperty("books").EnumerateArray().Select(b => b.Clone()).ToArray();
                    if (matchingBook is not null && groups.Length > 0)
                    {
                        var matched = await rules.SourceCandidatesAsync(snapshot, matchingBook, ct);
                        ct.ThrowIfCancellationRequested();
                        groups = FilterGroups(groups, matched.Candidates.Where(c => c.SameBook)
                            .Select(c => c.InstallationId + "\n" + c.BookUrl).ToHashSet(StringComparer.Ordinal));
                    }
                    var sourceMap = sources.Sources.ToDictionary(s => s.InstallationId, StringComparer.Ordinal);
                    var desired = groups.Select(g => NovelBook.From(g, sourceMap[NovelJson.Text(g, "installationId")])).ToList();
                    await OnUiAsync(() =>
                    {
                        if (!ReferenceEquals(owner, request) || ct.IsCancellationRequested) return;
                        Groups = groups; ReconcileBooks(desired); Changed?.Invoke(this, EventArgs.Empty);
                    });
                }
                finally { merging.Release(); }
            }
            catch (OperationCanceledException) when (ct.IsCancellationRequested) { }
            catch (Exception error) { Update(state with { Status = "失败", Ended = true, ErrorCode = error is BridgeException bridge ? bridge.Code : error.Message }); }
            }
            finally { concurrency.Release(); }
        }
        void Update(NovelSearchSourceState next)
        {
            if (!ReferenceEquals(owner, request) || ct.IsCancellationRequested) return;
            int index = States.ToList().FindIndex(s => s.Source.InstallationId == next.Source.InstallationId);
            if (index >= 0) States[index] = next;
            Changed?.Invoke(this, EventArgs.Empty);
        }
    }, owner.Token);

    private Task OnUiAsync(Action action)
    {
        if (dispatcher is null || dispatcher.HasThreadAccess) { action(); return Task.CompletedTask; }
        var completion = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        if (!dispatcher.TryEnqueue(() => { try { action(); completion.SetResult(); } catch (Exception error) { completion.SetException(error); } }))
            completion.SetException(new InvalidOperationException("OWNER_QUEUE_CLOSED"));
        return completion.Task;
    }
    private static JsonElement[] FilterGroups(JsonElement[] groups, HashSet<string> matchedKeys)
    {
        var result = new List<JsonElement>(groups.Length);
        foreach (var group in groups)
        {
            if (!group.TryGetProperty("candidates", out var candidates) || candidates.ValueKind != JsonValueKind.Array) continue;
            var kept = new List<JsonElement>();
            foreach (var candidate in candidates.EnumerateArray())
            {
                string key = NovelJson.Text(candidate, "installationId") + "\n" + NovelJson.Text(candidate, "bookUrl");
                if (matchedKeys.Contains(key)) kept.Add(candidate.Clone());
            }
            if (kept.Count == 0) continue;
            var obj = System.Text.Json.Nodes.JsonNode.Parse(kept[0].GetRawText())!.AsObject();
            obj["groupKey"] = NovelJson.Text(group, "groupKey");
            var arr = new System.Text.Json.Nodes.JsonArray();
            foreach (var item in kept) arr.Add(System.Text.Json.Nodes.JsonNode.Parse(item.GetRawText()));
            obj["candidates"] = arr;
            result.Add(JsonSerializer.SerializeToElement(obj, NovelJson.Options));
        }
        return result.ToArray();
    }

    private void ReconcileBooks(List<NovelBook> desired)
    {
        var desiredKeys = desired.Select(b => b.SourceIdentity).ToHashSet(StringComparer.Ordinal);
        for (int i = Books.Count - 1; i >= 0; i--)
        {
            if (!desiredKeys.Contains(Books[i].SourceIdentity)) Books.RemoveAt(i);
        }
        for (int i = 0; i < desired.Count; i++)
        {
            var book = desired[i];
            int existing = i;
            while (existing < Books.Count && Books[existing].SourceIdentity != book.SourceIdentity) existing++;
            if (existing == Books.Count)
            {
                Books.Insert(i, book);
            }
            else
            {
                if (existing != i) Books.Move(existing, i);
                if (!Books[i].ContentEquals(book)) Books[i] = book;
            }
        }
    }

    public void Cancel()
    {
        request?.Cancel(); Loading = false;
        for (int i = 0; i < States.Count; i++)
            if (States[i].Status is "等待" or "搜索中") States[i] = States[i] with { Status = "已取消" };
        Changed?.Invoke(this, EventArgs.Empty);
    }
    public async Task PrepareShutdownAsync() { closed = true; Cancel(); await operations.PauseAsync(); }
}
