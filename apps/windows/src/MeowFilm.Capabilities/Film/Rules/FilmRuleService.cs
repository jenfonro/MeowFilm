using System.Text.Json.Nodes;
using static MeowFilm.Core.SettingsTransferJson;
using System;
using System.Linq;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Threading;
using System.Threading.Tasks;
using MeowFilm.Core.Runtime;
using MeowFilm.Core;
using MeowFilm.Platform.Storage;

namespace MeowFilm.Capabilities.Film.Rules;

/// <summary>Native rule configuration and durable drafts. Only execution and previews belong to Node.</summary>
public sealed class FilmRuleService : IAsyncDisposable
{
    internal static readonly JsonSerializerOptions Json = CreateJson();
    private readonly FilmPlaybackSession.Transport client;
    private readonly IStorageDatabase database;
    private StorageRevision storageRevision = StorageRevision.Empty;
    private readonly IRuntimeSettingsNotifications? notifications;
    private readonly SemaphoreSlim serial = new(1, 1);
    private readonly object lifecycle = new();
    private CancellationTokenSource pending = new();
    private FilmRuleSet? saved;
    public string Revision { get; private set; } = "";
    private TaskCompletionSource? drained;
    private Task? preparation;
    private Task? disposal;
    private int active;
    private int closed;

    public FilmRuleService(IRuntimeClient runtime, IStorageDatabase database)
    {
        client = new(runtime ?? throw new ArgumentNullException(nameof(runtime)));
        this.database = database ?? throw new ArgumentNullException(nameof(database));
        notifications = runtime as IRuntimeSettingsNotifications;
    }

    public Task InitializeAsync(CancellationToken cancellationToken = default) =>
        RunAsync(async token =>
        {
            var (rules, revision) = await FilmRulesStore.ReadAsync(database, token).ConfigureAwait(false);
            storageRevision = revision;
            AcceptLocal(rules ?? Defaults());
            return true;
        }, cancellationToken);

    public bool HasSnapshot => Volatile.Read(ref saved) is not null;
    public FilmRuleSet? TryGetSavedSnapshot() => Volatile.Read(ref saved) is { } value ? Copy(value) : null;

    public FilmRuleSet GetSavedSnapshot()
    {
        ObjectDisposedException.ThrowIf(Volatile.Read(ref closed) != 0, this);
        return Copy(Volatile.Read(ref saved) ??
            throw new InvalidOperationException("Film rules have not been initialized."));
    }

    public Task<FilmRuleSet> SaveAsync(FilmRuleSet rules, CancellationToken cancellationToken = default)
    {
        var owned = Copy(rules);
        return RunAsync(token => PersistAsync(owned, token), cancellationToken);
    }

    /// <summary>Restores the selected section, then saves the entire supplied panel draft.</summary>
    public Task<FilmRuleSet> RestoreDefaultsAsync(FilmRuleSection section, FilmRuleSet draft,
        CancellationToken cancellationToken = default)
    {
        _ = SectionKey(section);
        var owned = Copy(draft);
        return RunAsync(token =>
        {
            var defaults = Defaults();
            var next = section switch
            {
                FilmRuleSection.Episode => owned with { EpisodeCleanRegexRules = defaults.EpisodeCleanRegexRules, EpisodeRules = defaults.EpisodeRules },
                FilmRuleSection.Movie => owned with { MovieRules = defaults.MovieRules },
                FilmRuleSection.Season => owned with { SeasonRules = defaults.SeasonRules },
                _ => owned with { AggregateRegexRules = defaults.AggregateRegexRules }
            };
            return PersistAsync(next, token);
        }, cancellationToken);
    }

    private async Task<FilmRuleSet> PersistAsync(FilmRuleSet candidate, CancellationToken token)
    {
        Validate(candidate);
        var normalized = FilterNonempty(candidate);
        if (storageRevision != StorageRevision.Empty && saved is { } current && SameRules(current, normalized))
            return Copy(current);
        var before = saved is null ? null : Copy(saved);
        storageRevision = await FilmRulesStore.SaveAsync(database, normalized, storageRevision, token).ConfigureAwait(false);
        var committed = AcceptLocal(normalized);
        var previousGroups = before?.Groups().ToDictionary(group => group.Name, group => group.Rules);
        var changedGroups = committed.Groups()
            .Where(group => previousGroups is null || !previousGroups[group.Name].SequenceEqual(group.Rules))
            .Select(group => group.Name).ToArray();
        if (changedGroups.Length > 0) notifications?.NotifySettingsChanged(RuntimeSettingsChange.FilmRules(changedGroups));
        return committed;
    }

    public Task<FilmRuleResult> ProcessAsync(FilmRuleRequest request, FilmRuleSet rules,
        CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(request);
        string key = SectionKey(request.Section);
        var owned = Copy(rules);
        return RunAsync(async token =>
        {
            var previewRequest = new Dictionary<string, object?>
            {
                ["section"] = key, ["text"] = request.Text
            };
            if (request.Query is not null) previewRequest["query"] = request.Query;
            var input = new Dictionary<string, object?>
            {
                ["request"] = previewRequest,
                ["rules"] = owned
            };
            var result = await CallAsync("preview", input, token).ConfigureAwait(false);
            return result.Deserialize<FilmRuleResult>(Json) ??
                throw new InvalidOperationException("Film rule result is missing.");
        }, cancellationToken);
    }

    private FilmRuleSet AcceptLocal(FilmRuleSet rules)
    {
        var next = Copy(rules);
        Revision = Convert.ToHexStringLower(System.Security.Cryptography.SHA256.HashData(JsonSerializer.SerializeToUtf8Bytes(next, Json)));
        Volatile.Write(ref saved, next);
        return Copy(next);
    }

    private static FilmRuleSet FilterNonempty(FilmRuleSet rules)
    {
        static string[] Clean(IEnumerable<string> rows) => rows.Where(value => value.Trim(FilmJson.InputWhitespace).Length > 0).ToArray();
        static FilmMatchRule[] Matches(IEnumerable<FilmMatchRule> rows) => rows.Where(row => row.Pattern.Trim(FilmJson.InputWhitespace).Length > 0).ToArray();
        return new()
        {
            EpisodeCleanRegexRules = Clean(rules.EpisodeCleanRegexRules), EpisodeRules = Matches(rules.EpisodeRules),
            MovieRules = Matches(rules.MovieRules), AggregateRegexRules = Clean(rules.AggregateRegexRules),
            SeasonRules = Matches(rules.SeasonRules)
        };
    }

    private static bool SameRules(FilmRuleSet left, FilmRuleSet right) =>
        left.Groups().Zip(right.Groups()).All(pair => pair.First.Rules.SequenceEqual(pair.Second.Rules));

    private static FilmRuleSet Defaults()
    {
        using var stream = typeof(FilmRuleService).Assembly.GetManifestResourceStream("MeowFilm.FilmRuleDefaults.json")!;
        using var json = JsonDocument.Parse(stream);
        return Copy(json.RootElement.Deserialize<FilmRuleSet>(Json)!);
    }

    internal static void Validate(FilmRuleSet rules)
    {
        static bool Valid(string value)
        {
            for (int i = 0; i < value.Length; i++)
            {
                if (char.IsHighSurrogate(value[i]))
                { if (++i == value.Length || !char.IsLowSurrogate(value[i])) return false; }
                else if (char.IsLowSurrogate(value[i])) return false;
            }
            return true;
        }
        if (rules.Groups().SelectMany(group => group.Rules).Any(row => !Valid(row.Pattern) || !Valid(row.Replace) || !Valid(row.Flags)))
            throw new FilmPlaybackException("INVALID_RULES");
    }

    private Task<JsonElement> CallAsync(string operation, object input, CancellationToken token) =>
        client.CallAsync("rules." + operation, JsonSerializer.SerializeToElement(input, Json), token);

    private static FilmRuleSet Copy(FilmRuleSet rules)
    {
        ArgumentNullException.ThrowIfNull(rules);
        return new FilmRuleSet
        {
            EpisodeCleanRegexRules = Array.AsReadOnly(rules.EpisodeCleanRegexRules.ToArray()),
            EpisodeRules = Array.AsReadOnly(rules.EpisodeRules.ToArray()),
            MovieRules = Array.AsReadOnly(rules.MovieRules.ToArray()),
            AggregateRegexRules = Array.AsReadOnly(rules.AggregateRegexRules.ToArray()),
            SeasonRules = Array.AsReadOnly(rules.SeasonRules.ToArray())
        };
    }

    private static string SectionKey(FilmRuleSection section) => section switch
    {
        FilmRuleSection.Episode => "episode",
        FilmRuleSection.Movie => "movie",
        FilmRuleSection.Search => "search",
        FilmRuleSection.Season => "season",
        _ => throw new ArgumentOutOfRangeException(nameof(section))
    };

    private Task<T> RunAsync<T>(Func<CancellationToken, Task<T>> operation, CancellationToken cancellationToken)
    {
        CancellationTokenSource linked;
        lock (lifecycle)
        {
            ObjectDisposedException.ThrowIf(closed != 0, this);
            if (preparation is not null) throw new InvalidOperationException("SHUTTING_DOWN");
            cancellationToken.ThrowIfCancellationRequested();
            linked = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken, pending.Token);
            // Register before waiting for serial so preparation also owns callers
            // that have been admitted but have not entered the semaphore yet.
            active++;
        }
        return ExecuteAsync();

        async Task<T> ExecuteAsync()
        {
            bool entered = false;
            try
            {
                await serial.WaitAsync(linked.Token).ConfigureAwait(false);
                entered = true;
                linked.Token.ThrowIfCancellationRequested();
                return await operation(linked.Token).ConfigureAwait(false);
            }
            finally
            {
                if (entered) serial.Release();
                linked.Dispose();
                lock (lifecycle)
                {
                    if (--active == 0) drained?.TrySetResult();
                }
            }
        }
    }

    /// <summary>
    /// Pauses admission and cancels/drains admitted work, including serial waiters
    /// and accepted RPCs. Cancellation stops only this caller's wait.
    /// </summary>
    public Task PrepareShutdownAsync(CancellationToken cancellationToken = default)
    {
        lock (lifecycle)
        {
            var prepare = PrepareLocked();
            return cancellationToken.CanBeCanceled ? prepare.WaitAsync(cancellationToken) : prepare;
        }
    }

    private Task PrepareLocked()
    {
        if (preparation is not null) return preparation;
        drained = new(TaskCreationOptions.RunContinuationsAsynchronously);
        if (active == 0) drained.TrySetResult();
        // CancelAsync marks the token immediately and runs callbacks outside this
        // lock. The shared preparation also waits for those callbacks to finish.
        return preparation = DrainAsync(pending.CancelAsync(), drained.Task);
    }

    private static async Task DrainAsync(Task cancellation, Task work)
    {
        try { await cancellation.ConfigureAwait(false); }
        catch (AggregateException) { /* Callback errors must not skip physical drain. */ }
        await work.ConfigureAwait(false);
    }


    public ValueTask DisposeAsync()
    {
        lock (lifecycle)
        {
            if (disposal is not null) return new(disposal);
            Volatile.Write(ref closed, 1);
            return new(disposal = CloseAsync(PrepareLocked()));
        }
    }

    private async Task CloseAsync(Task prepare)
    {
        await Task.Yield();
        await prepare.ConfigureAwait(false);
        serial.Dispose();
        pending.Dispose();
    }

    private static JsonSerializerOptions CreateJson()
    {
        var options = new JsonSerializerOptions(JsonSerializerDefaults.Web);
        options.Converters.Add(new RuleTextConverter());
        return options;
    }

    // FilmRuleText's wire representation: valid Unicode remains text; isolated
    // UTF16 code units use UInt16 arrays, including in nested errors and previews.
    private sealed class RuleTextConverter : JsonConverter<string>
    {
        public override string Read(ref Utf8JsonReader reader, Type type, JsonSerializerOptions options)
        {
            if (reader.TokenType == JsonTokenType.String) return reader.GetString()!;
            if (reader.TokenType != JsonTokenType.StartArray) throw new JsonException("Invalid rule text.");
            var units = new List<char>();
            while (reader.Read() && reader.TokenType != JsonTokenType.EndArray) units.Add((char)reader.GetUInt16());
            if (reader.TokenType != JsonTokenType.EndArray) throw new JsonException("Invalid rule text.");
            return new string(units.ToArray());
        }
        public override void Write(Utf8JsonWriter writer, string value, JsonSerializerOptions options)
        {
            bool isolated = false;
            for (int index = 0; index < value.Length; index++)
            {
                char unit = value[index];
                if (!char.IsSurrogate(unit)) continue;
                if (char.IsHighSurrogate(unit) && index + 1 < value.Length && char.IsLowSurrogate(value[index + 1])) index++;
                else { isolated = true; break; }
            }
            if (!isolated) { writer.WriteStringValue(value); return; }
            writer.WriteStartArray();
            foreach (char unit in value) writer.WriteNumberValue(unit);
            writer.WriteEndArray();
        }
    }
    public async Task<JsonObject> ExportTransferJsonAsync(CancellationToken token = default)
    {
        await InitializeAsync(token);
        var s = GetSavedSnapshot();
        return new JsonObject
        {
            ["episodeCleanRegexRules"] = ToJsonArray(s.EpisodeCleanRegexRules),
            ["episodeRules"] = ToMatchRulesArray(s.EpisodeRules),
            ["movieRules"] = ToMatchRulesArray(s.MovieRules),
            ["aggregateRegexRules"] = ToJsonArray(s.AggregateRegexRules),
            ["seasonRules"] = ToMatchRulesArray(s.SeasonRules)
        };
    }
    public async Task<SettingsTransferReceipt> ImportTransferJsonAsync(JsonElement rulesEl, CancellationToken ct = default)
    {
        await InitializeAsync(ct);
        var current = GetSavedSnapshot();
        var receipt = new SettingsTransferReceipt();
        string[] CleanStrings(string key, IReadOnlyList<string> old)
        {
            if (!rulesEl.TryGetProperty(key, out var raw)) return old.ToArray();
            var valid = new List<string>(); int invalid = 0;
            if (raw.ValueKind == JsonValueKind.Array) foreach (var item in raw.EnumerateArray()) { if (item.ValueKind == JsonValueKind.String && item.GetString() is { } text && text.Trim(FilmJson.InputWhitespace).Length > 0) valid.Add(text); else invalid++; }
            else if (raw.ValueKind != JsonValueKind.Null) invalid++;
            var unique = valid.Distinct(StringComparer.Ordinal).ToArray(); invalid += valid.Count - unique.Length; valid = unique.ToList();
            var oldUnique = old.Distinct(StringComparer.Ordinal).ToArray();
            var existing = oldUnique.ToDictionary(item => item, StringComparer.Ordinal);
            var plan = SettingsTransferListPlanner.Plan(raw.ValueKind == JsonValueKind.Array && raw.GetArrayLength() == 0, valid, invalid, existing, item => item, (a,b) => a == b);
            var group = new SettingsTransferGroupResult("film", key) { Applied = plan.Applied, Removed = plan.Removed, Unchanged = plan.Unchanged, Unadopted = plan.Unadopted, ExplicitlyCleared = plan.ExplicitlyCleared };
            receipt.Add(group);
            return plan.Mode switch
            {
                SettingsTransferListMode.ClearTransferable => [],
                SettingsTransferListMode.RejectAllInvalid => old.ToArray(),
                SettingsTransferListMode.ReplaceTransferable => valid.ToArray(),
                _ => old.Concat(plan.Added).ToArray()
            };
        }
        FilmMatchRule[] Match(string key, IReadOnlyList<FilmMatchRule> old)
        {
            if (!rulesEl.TryGetProperty(key, out var raw)) return old.ToArray();
            var valid = new List<FilmMatchRule>(); int invalid = 0;
            if (raw.ValueKind == JsonValueKind.Array) foreach (var item in raw.EnumerateArray())
            {
                if (item.ValueKind == JsonValueKind.Object && TryGetString(item, "pattern", out var pattern) && !string.IsNullOrWhiteSpace(pattern)) valid.Add(new(pattern, TryGetString(item,"replace",out var replace) ? replace : "", TryGetString(item,"flags",out var flags) ? flags : "")); else invalid++;
            }
            else if (raw.ValueKind != JsonValueKind.Null) invalid++;
            string Key(FilmMatchRule r) => r.Pattern + "\0" + r.Flags;
            var unique = valid.GroupBy(Key, StringComparer.Ordinal).Select(group => group.First()).ToArray(); invalid += valid.Count - unique.Length; valid = unique.ToList();
            var oldUnique = old.GroupBy(Key, StringComparer.Ordinal).Select(group => group.First()).ToArray();
            var plan = SettingsTransferListPlanner.Plan(raw.ValueKind == JsonValueKind.Array && raw.GetArrayLength() == 0, valid, invalid, oldUnique.ToDictionary(Key), Key, (a,b) => a == b);
            receipt.Add(new SettingsTransferGroupResult("film", key) { Applied = plan.Applied, Removed = plan.Removed, Unchanged = plan.Unchanged, Unadopted = plan.Unadopted, ExplicitlyCleared = plan.ExplicitlyCleared });
            return plan.Mode switch
            {
                SettingsTransferListMode.ClearTransferable => [],
                SettingsTransferListMode.RejectAllInvalid => old.ToArray(),
                SettingsTransferListMode.ReplaceTransferable => valid.ToArray(),
                _ => old.Select(rule => plan.Updated.FirstOrDefault(updated => Key(updated) == Key(rule)) ?? rule)
                    .Concat(plan.Added).ToArray()
            };
        }
        var next = new FilmRuleSet
        {
            EpisodeCleanRegexRules = CleanStrings("episodeCleanRegexRules", current.EpisodeCleanRegexRules),
            EpisodeRules = Match("episodeRules", current.EpisodeRules),
            MovieRules = Match("movieRules", current.MovieRules),
            AggregateRegexRules = CleanStrings("aggregateRegexRules", current.AggregateRegexRules),
            SeasonRules = Match("seasonRules", current.SeasonRules)
        };
        if (!JsonSerializer.Serialize(current, Json).Equals(JsonSerializer.Serialize(next, Json), StringComparison.Ordinal)) await SaveAsync(next, ct);
        return receipt;
    }
    private static JsonArray ToMatchRulesArray(IEnumerable<FilmMatchRule> rules)
    {
        var arr = new JsonArray();
        foreach (var r in rules)
            arr.Add(new JsonObject { ["pattern"] = r.Pattern, ["replace"] = r.Replace, ["flags"] = r.Flags });
        return arr;
    }

    private static bool TryParseMatchRules(JsonElement obj, string prop, out FilmMatchRule[] rules)
    {
        rules = [];
        if (!TryGetArray(obj, prop, out var arr)) return false;
        var list = new List<FilmMatchRule>();
        foreach (var item in arr.EnumerateArray())
        {
            if (item.ValueKind != JsonValueKind.Object || !TryGetString(item, "pattern", out var pat) || string.IsNullOrWhiteSpace(pat))
                continue;
            string rep = TryGetString(item, "replace", out var r) ? r : "";
            string flags = TryGetString(item, "flags", out var f) ? f : "";
            list.Add(new FilmMatchRule(pat, rep, flags));
        }
        rules = list.ToArray();
        return true;
    }


}
