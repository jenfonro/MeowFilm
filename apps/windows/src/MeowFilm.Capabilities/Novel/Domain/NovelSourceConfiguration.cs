using System.Globalization;
using System.IO;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.RegularExpressions;
using MeowFilm.Capabilities.Library;
using MeowFilm.Core;
using static MeowFilm.Core.SettingsTransferJson;
using MeowFilm.Core.Debug;
using MeowFilm.Core.Runtime;
using MeowFilm.Platform.Storage;

namespace MeowFilm.Capabilities;

internal sealed record NovelSourceDefinition(string InstallationId, long Revision, string Name, string SourceUrl,
    string Group, double Order, bool Enabled, bool EnabledExplore, bool EnabledSearch, string Protocol, string? Definition, NovelSource? Projection = null, NovelSourceDetection? Detection = null)
{
    internal NovelSource Source() => new(InstallationId, Revision, Name, SourceUrl, Group, Order,
        Enabled, EnabledExplore, EnabledSearch, Protocol, Projection?.Actions ?? [], Weight: Projection?.Weight ?? 0,
        LastUpdateTime: Projection?.LastUpdateTime ?? 0, RespondTime: Projection?.RespondTime ?? 180000,
        HasExplore: Projection?.HasExplore ?? EnabledExplore, Detection: Detection);

    internal NovelSource SourceFromDefinition()
    {
        // Imports and edits already own a definition; list loads use SQL projections.
        var raw = JsonSerializer.Deserialize<JsonElement>(Definition!);
        if (raw.ValueKind != JsonValueKind.Object)
            throw new StorageException(StorageError.Corrupt);
        JsonElement Member(string key) => raw.TryGetProperty(key, out var value) ? value : default;
        bool Has(string key)
        {
            var value = Member(key);
            return value.ValueKind switch
            {
                JsonValueKind.Undefined or JsonValueKind.Null => false,
                JsonValueKind.String => value.GetString()!.Length > 0,
                JsonValueKind.Object => value.EnumerateObject().Any(),
                _ => true
            };
        }
        var actions = new List<string> { "image", "loginStatus" };
        if (Protocol == "qysg") actions.AddRange(["search", "exploreKinds", "explore", "bookInfo", "toc", "content", "login"]);
        else
        {
            if (Has("searchUrl")) actions.Add("search");
            if (Has("exploreUrl")) actions.AddRange(["exploreKinds", "explore"]);
            if (Has("ruleBookInfo")) actions.Add("bookInfo");
            if (Has("ruleToc")) actions.Add("toc");
            if (Has("ruleContent"))
            {
                actions.Add("content");
                var content = Member("ruleContent");
                if (content.ValueKind == JsonValueKind.Object && content.TryGetProperty("payAction", out var pay) &&
                    pay.ValueKind == JsonValueKind.String && pay.GetString()!.Length > 0) actions.Add("payAction");
            }
            if (Has("loginUrl") || Has("loginUi") || Has("bookSourceUrl")) actions.Add("login");
        }
        double Number(string key, double fallback = 0) => double.TryParse(Member(key).ToString(),
            NumberStyles.Float, CultureInfo.InvariantCulture, out double value) &&
            double.IsFinite(value) ? value : fallback;
        return new(InstallationId, Revision, Name, SourceUrl, Group, Order, Enabled, EnabledExplore, EnabledSearch, Protocol,
            actions.ToArray(), Weight: Number("weight"), LastUpdateTime: Number("lastUpdateTime"),
            RespondTime: Number("respondTime", 180000), HasExplore: Protocol == "qysg" || Has("exploreUrl"), Detection: Detection);
    }
}

/// <summary>The native configuration owner. Execution and private source state never enter this store.</summary>
internal sealed class NovelSourceConfiguration(IStorageDatabase database)
{
    internal const string StorageOwner = "novel.sources";
    private const long MaximumRevision = 9007199254740991;
    private readonly SemaphoreSlim serial = new(1, 1);
    private StorageRevision storageRevision = StorageRevision.Empty;
    private Dictionary<string, NovelSourceDefinition>? saved;
    internal IReadOnlyCollection<NovelSourceDefinition> Sources => (saved ?? throw new InvalidOperationException("NOT_INITIALIZED")).Values;
    internal IReadOnlyList<string> ChangedIds { get; private set; } = [];

    internal async Task LoadAsync(CancellationToken token, bool reload = false)
    {
        await serial.WaitAsync(token);
        try { await LoadCoreAsync(token, reload); }
        finally { serial.Release(); }
    }
    private async Task LoadCoreAsync(CancellationToken token, bool reload = false)
    {
        if (saved is not null && !reload) return;
        var (rows, _, rev) = await database.ReadSnapshotAsync(db => NovelSourceStore.Load(db, StorageOwner), token);
        storageRevision = rev;
        saved = rows.Select(FromRow).ToDictionary(source => source.InstallationId, StringComparer.Ordinal);
    }
    internal NovelSourceDefinition Require(NovelSource source) =>
        saved is not null && saved.TryGetValue(source.InstallationId, out var value) && value.Revision == source.Revision
            ? value : throw new BridgeException("STALE_SOURCE");
    internal async Task<NovelSourceDefinition> SaveAsync(NovelSource? source, string protocol, string definition, CancellationToken token)
    {
        NovelSourceDefinition? savedSource = null;
        await CommitAsync(db =>
        {
            var old = source is null ? null : Require(source);
            savedSource = Parse(definition, old, Sources.Count);
            if (savedSource.Protocol != protocol) throw new BridgeException("SOURCE_INTEGRITY");
            NovelSourceStore.Save(db, ToRow(savedSource));
            return ([savedSource], []);
        }, token);
        return saved![savedSource!.InstallationId];
    }
    internal async Task<JsonElement> ImportAsync(string text, string? fileName, string? url, CancellationToken token)
    {
        var imported = new List<NovelSourceDefinition>();
        var failures = new List<object>();
        await CommitAsync(db =>
        {
            var persistedByUrl = Sources.ToDictionary(source => source.SourceUrl, StringComparer.Ordinal);
            var byUrl = new Dictionary<string, NovelSourceDefinition>(persistedByUrl, StringComparer.Ordinal);
            foreach (var (entry, index) in Entries(text).Select((value, at) => (value, at)))
            {
                token.ThrowIfCancellationRequested();
                try
                {
                    var (raw, protocol, sourceUrl) = ParseEnvelope(entry, null, fileName, url);
                    NovelSourceDefinition value;
                    if (persistedByUrl.TryGetValue(sourceUrl, out var old))
                    {
                        value = BuildDefinition(raw, protocol, sourceUrl, old, Sources.Count + imported.Count, fileName);
                    }
                    else
                    {
                        var candidate = BuildDefinition(raw, protocol, sourceUrl, null, Sources.Count + imported.Count, fileName);
                        value = byUrl.TryGetValue(sourceUrl, out var prior)
                            ? candidate with { InstallationId = prior.InstallationId }
                            : candidate;
                    }
                    NovelSourceStore.Save(db, ToRow(value));
                    byUrl[value.SourceUrl] = value;
                    imported.RemoveAll(source => source.InstallationId == value.InstallationId);
                    imported.Add(value);
                }
                catch (Exception error) when (error is JsonException or InvalidDataException or BridgeException)
                { failures.Add(new { index, name = ExtractFailureName(entry, fileName), code = error is BridgeException bridge ? bridge.Code : "INVALID_REQUEST" }); }
            }
            return (imported, []);
        }, token);
        return NovelJson.Value(new { sources = imported.Select(s => saved![s.InstallationId].Source()), failures });
    }
    internal JsonElement Preview(string text, string? fileName, string? url)
    {
        var existingUrls = Sources.Select(s => s.SourceUrl).ToHashSet(StringComparer.Ordinal);
        var items = new List<object>(); var failures = new List<object>();
        foreach (var (entry, index) in Entries(text).Select((value, at) => (value, at)))
        {
            try
            {
                var item = Parse(entry, null, Sources.Count, fileName, url);
                items.Add(new { index, name = item.Name, sourceUrl = item.SourceUrl, group = item.Group, protocol = item.Protocol,
                    exists = existingUrls.Contains(item.SourceUrl), definition = item.Definition });
            }
            catch (Exception error) when (error is JsonException or InvalidDataException or BridgeException)
            { failures.Add(new { index, name = ExtractFailureName(entry, fileName), code = error is BridgeException bridge ? bridge.Code : "INVALID_REQUEST" }); }
        }
        return NovelJson.Value(new { items, failures });
    }
    private NovelSourceDefinition Patch(NovelSource source, JsonElement patch)
    {
        var old = Require(source);
        if (patch.ValueKind != JsonValueKind.Object) throw new BridgeException("INVALID_REQUEST");
        string name = old.Name, group = old.Group;
        double order = old.Order;
        bool enabled = old.Enabled, enabledExplore = old.EnabledExplore, enabledSearch = old.EnabledSearch;
        bool changed = false;

        if (patch.TryGetProperty("name", out var nameVal))
        {
            if (nameVal.ValueKind != JsonValueKind.String) throw new BridgeException("INVALID_REQUEST");
            string nextName = nameVal.GetString()!.Trim();
            if (nextName.Length == 0) nextName = old.SourceUrl;
            if (nextName != name) { name = nextName; changed = true; }
        }
        if (patch.TryGetProperty("group", out var groupVal))
        {
            if (groupVal.ValueKind != JsonValueKind.String) throw new BridgeException("INVALID_REQUEST");
            string nextGroup = groupVal.GetString()!;
            if (nextGroup != group) { group = nextGroup; changed = true; }
        }
        if (patch.TryGetProperty("order", out var orderVal))
        {
            double nextOrder = ParseCustomOrder(orderVal);
            order = nextOrder;
        }
        if (patch.TryGetProperty("enabled", out var enabledVal))
        {
            if (enabledVal.ValueKind is not (JsonValueKind.True or JsonValueKind.False)) throw new BridgeException("INVALID_REQUEST");
            bool nextEnabled = enabledVal.GetBoolean();
            if (nextEnabled != enabled) { enabled = nextEnabled; changed = true; }
        }
        if (patch.TryGetProperty("enabledExplore", out var exploreVal))
        {
            if (exploreVal.ValueKind is not (JsonValueKind.True or JsonValueKind.False)) throw new BridgeException("INVALID_REQUEST");
            bool nextExplore = exploreVal.GetBoolean();
            if (nextExplore != enabledExplore) { enabledExplore = nextExplore; changed = true; }
        }
        if (patch.TryGetProperty("enabledSearch", out var searchVal))
        {
            if (searchVal.ValueKind is not (JsonValueKind.True or JsonValueKind.False)) throw new BridgeException("INVALID_REQUEST");
            bool nextSearch = searchVal.GetBoolean();
            if (nextSearch != enabledSearch) { enabledSearch = nextSearch; changed = true; }
        }
        if (!changed) return order == old.Order ? old : old with { Order = order };
        if (old.Revision == MaximumRevision) throw new BridgeException("LIMIT");

        var item = old with
        {
            Revision = old.Revision + 1,
            Name = name,
            Group = group,
            Order = order,
            Enabled = enabled,
            EnabledExplore = enabledExplore,
            EnabledSearch = enabledSearch
        };
        return item;
    }
    internal Task UpdateAsync(NovelSource source, JsonElement patch, CancellationToken token) => UpdateBatchAsync([(source, patch)], token);
    internal Task UpdateBatchAsync(IReadOnlyList<(NovelSource Source, JsonElement Patch)> updates, CancellationToken token) => CommitAsync(db =>
    {
        var targets = updates.Select(update => Patch(update.Source, update.Patch)).Where(value => value != saved![value.InstallationId]).ToArray();
        foreach (var value in targets)
        {
            long expectedRevision = saved![value.InstallationId].Revision;
            if (value.Revision == expectedRevision)
            {
                SaveOrder(db, value);
                continue;
            }

            int changed = db.Execute("""
                UPDATE novel_sources SET revision=$nextRev,name=$name,source_group=$group,sort_order=$order,
                    enabled=$enabled,enabled_explore=$enabledExplore,enabled_search=$enabledSearch
                WHERE installation_id=$id AND revision=$expectedSourceRev
                """, ("$nextRev", value.Revision), ("$name", value.Name), ("$group", value.Group), ("$order", value.Order),
                ("$enabled", value.Enabled), ("$enabledExplore", value.EnabledExplore), ("$enabledSearch", value.EnabledSearch), ("$id", value.InstallationId),
                ("$expectedSourceRev", expectedRevision));
            if (changed != 1) throw new BridgeException("STALE_SOURCE");
        }
        return (targets, []);
    }, token);
    internal Task RemoveAsync(NovelSource source, CancellationToken token) => RemoveBatchAsync([source], token);
    internal Task RemoveBatchAsync(IReadOnlyList<NovelSource> targets, CancellationToken token) => CommitAsync(db =>
    {
        foreach (var source in targets)
        {
            Require(source);
            if (db.Execute("DELETE FROM novel_sources WHERE installation_id=$id AND revision=$expectedSourceRev",
                ("$id", source.InstallationId), ("$expectedSourceRev", source.Revision)) != 1) throw new BridgeException("STALE_SOURCE");
        }
        return ([], targets.Select(source => source.InstallationId).ToArray());
    }, token);
    private async Task CommitAsync(Func<DatabaseSession, (IReadOnlyList<NovelSourceDefinition> Updated, IReadOnlyList<string> Removed)> update, CancellationToken token)
    {
        await serial.WaitAsync(token);
        try
        {
            await LoadCoreAsync(token);
            var expected = storageRevision;
            var result = await database.WriteAsync(db =>
            {
                var changes = update(db);
                var updated = changes.Updated.Select(item => item.Definition is null ? item : item with { Projection = item.SourceFromDefinition() }).ToArray();
                bool changed = updated.Length + changes.Removed.Count > 0;
                if (changed && expected.Revision >= MaximumRevision - 1) throw new BridgeException("LIMIT");
                var revision = changed ? db.CommitRevision(StorageOwner, expected) : expected;
                if (changed)
                {
                    foreach (var item in updated)
                        SyncOutboxHelper.EnqueueInTransaction(db, "novel_sources", item.InstallationId, "upsert");
                    foreach (string removedId in changes.Removed)
                        SyncOutboxHelper.EnqueueInTransaction(db, "novel_sources", removedId, "delete");
                }
                return (Updated: updated, changes.Removed, Revision: revision);
            }, token);
            storageRevision = result.Revision;
            ChangedIds = result.Updated.Where(source => !saved!.TryGetValue(source.InstallationId, out var previous) ||
                previous.Revision != source.Revision).Select(source => source.InstallationId).Concat(result.Removed)
                .Distinct(StringComparer.Ordinal).ToArray();
            foreach (string id in result.Removed) saved!.Remove(id);
            foreach (var item in result.Updated) saved![item.InstallationId] = item with { Definition = null };
            if (result.Updated.Length > 0 || result.Removed.Count > 0)
                SyncOutboxHelper.NotifyCommitted("novel_sources", "");
        }
        finally { serial.Release(); }
    }

    internal async Task<NovelSource> RecordDetectionAsync(NovelSource source, NovelSourceDetection detection, CancellationToken token)
    {
        await serial.WaitAsync(token);
        try
        {
            await LoadCoreAsync(token, reload: false);
            var old = Require(source);
            var current = old.Source();
            bool supportsExplore = current.Actions.Contains("exploreKinds") && current.Actions.Contains("explore");
            var (enabled, explore, search) = detection.Result switch
            {
                "valid" => (true, supportsExplore, current.HasSearch),
                "explore_error" => (true, false, current.HasSearch),
                "search_error" => (true, supportsExplore, false),
                "invalid" => (false, false, false),
                _ => throw new BridgeException("INVALID_RESPONSE")
            };
            bool switchesChanged = (enabled, explore, search) != (old.Enabled, old.EnabledExplore, old.EnabledSearch);
            if (storageRevision.Revision >= MaximumRevision - 1 || switchesChanged && old.Revision == MaximumRevision)
                throw new BridgeException("LIMIT");
            var updated = old with
            {
                Revision = switchesChanged ? old.Revision + 1 : old.Revision,
                Enabled = enabled, EnabledExplore = explore, EnabledSearch = search,
                Projection = current with { Detection = detection }, Detection = detection
            };
            storageRevision = await database.WriteAsync(db =>
            {
                int changed = db.Execute("""
                    UPDATE novel_sources SET revision=$next,enabled=$enabled,enabled_explore=$explore,enabled_search=$search,
                        detection_result=$result,detection_checked_at_ms=$checked
                    WHERE installation_id=$id AND revision=$revision
                    """, ("$next", updated.Revision), ("$enabled", enabled), ("$explore", explore), ("$search", search),
                    ("$result", detection.Result), ("$checked", detection.CheckedAt), ("$id", old.InstallationId), ("$revision", old.Revision));
                if (changed != 1) throw new BridgeException("STALE_SOURCE");
                db.Execute("DELETE FROM novel_source_probe_steps WHERE installation_id=$id", ("$id", old.InstallationId));
                for (int i = 0; i < detection.Steps.Count; i++)
                {
                    var step = detection.Steps[i];
                    db.Execute("""
                        INSERT INTO novel_source_probe_steps(installation_id,position,operation,state,error)
                        VALUES($id,$position,$operation,$state,$error)
                        """, ("$id", old.InstallationId), ("$position", i), ("$operation", step.Operation),
                        ("$state", step.State), ("$error", step.Error));
                }
                if (switchesChanged) SyncOutboxHelper.EnqueueInTransaction(db, "novel_sources", old.InstallationId, "upsert");
                return db.CommitRevision(StorageOwner, storageRevision);
            }, token);
            saved![old.InstallationId] = updated;
            ChangedIds = switchesChanged ? [old.InstallationId] : [];
            if (switchesChanged) SyncOutboxHelper.NotifyCommitted("novel_sources", old.InstallationId);
            return updated.Source();
        }
        finally { serial.Release(); }
    }

    private static NovelSourceDefinition FromRow(StoredNovelSourceRow row) => new(
        row.InstallationId, row.Revision, row.Name, row.SourceUrl, row.Group, row.Order,
        row.Enabled, row.EnabledExplore, row.EnabledSearch, row.Protocol,
        null, row.Projection, row.Detection);

    internal async Task<NovelSourceDefinition> ReadDefinitionAsync(NovelSource source, CancellationToken token)
    {
        var metadata = Require(source);
        if (metadata.Definition is not null) return metadata;
        try
        {
            var definition = await database.ReadSnapshotAsync(db =>
            {
                if (db.Revision(StorageOwner) != storageRevision) throw new StorageException(StorageError.Conflict);
                return NovelSourceStore.LoadDefinition(db, source.InstallationId);
            }, token);
            return metadata with { Definition = StorageValueJson.ToJsonString(definition) };
        }
        catch (StorageException error) when (error.Error == StorageError.Corrupt)
        { throw new BridgeException("CORRUPT_STORAGE"); }
    }

    private static StoredNovelSourceRow ToRow(NovelSourceDefinition source)
    {
        StorageValue? definition = null;
        if (source.Definition is { } text)
        {
            using var doc = JsonDocument.Parse(text);
            if (doc.RootElement.ValueKind != JsonValueKind.Object) throw new StorageException(StorageError.InvalidRequest);
            definition = StorageValueJson.FromJsonElement(doc.RootElement);
        }
        return new(source.InstallationId, source.Revision, source.Name, source.SourceUrl, source.Group, source.Order,
            source.Enabled, source.EnabledExplore, source.EnabledSearch, source.Protocol, definition,
            source.Projection, source.Detection);
    }
    private static IEnumerable<string> Entries(string input)
    {
        input = input.Trim().TrimStart('\uFEFF');
        if (input.StartsWith('<')) return [input];
        try
        {
            using var json = JsonDocument.Parse(input);
            var value = json.RootElement;
            if (value.ValueKind == JsonValueKind.Object)
                foreach (string key in new[] { "sources", "bookSources", "data" })
                    if (value.TryGetProperty(key, out var section) && section.ValueKind == JsonValueKind.Array) { value = section; break; }
            return value.ValueKind == JsonValueKind.Array ? value.EnumerateArray().Select(v => v.GetRawText()).ToArray() : [value.GetRawText()];
        }
        catch (JsonException) when (input.StartsWith("{") || input.StartsWith("[")) { throw new InvalidDataException("JSON格式无效"); }
        catch (JsonException) { return input.Split(['\r', '\n'], StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries); }
    }
    internal async Task<IReadOnlyList<NovelSourceDefinition>> ReadDefinitionsAsync(
        IReadOnlyList<NovelSourceDefinition> targets,
        CancellationToken token)
    {
        if (targets.Count == 0) return [];
        var targetIds = targets.Select(t => t.InstallationId).ToHashSet(StringComparer.Ordinal);
        Dictionary<string, StorageValue> definitions;
        try
        {
            definitions = await database.ReadSnapshotAsync(db =>
            {
                if (db.Revision(StorageOwner) != storageRevision) throw new StorageException(StorageError.Conflict);
                var grouped = new Dictionary<string, List<TypedValueNodes.NodeRow>>(targetIds.Count, StringComparer.Ordinal);
                foreach (var (id, row) in db.Query("""
                    SELECT installation_id,node_id,parent_id,prop_key,item_index,kind,bool_value,int_value,real_value,text_value
                    FROM novel_source_definition_nodes
                    ORDER BY installation_id, node_id
                    """, r => (Id: r.GetString(0), Row: TypedValueNodes.ReadRow(r, 1))))
                {
                    if (!targetIds.Contains(id)) continue;
                    if (!grouped.TryGetValue(id, out var list))
                    {
                        list = [];
                        grouped[id] = list;
                    }
                    list.Add(row);
                }
                var decoded = new Dictionary<string, StorageValue>(targetIds.Count, StringComparer.Ordinal);
                foreach (string id in targetIds)
                {
                    if (!grouped.TryGetValue(id, out var list) || list.Count == 0)
                        throw new StorageException(StorageError.Corrupt);
                    var value = TypedValueNodes.Decode(list);
                    if (value is null || value.Kind != StorageValueKind.Object)
                        throw new StorageException(StorageError.Corrupt);
                    decoded[id] = value;
                }
                return decoded;
            }, token);
        }
        catch (StorageException error) when (error.Error == StorageError.Corrupt)
        { throw new BridgeException("CORRUPT_STORAGE"); }

        return targets.Select(t => t with { Definition = StorageValueJson.ToJsonString(definitions[t.InstallationId]) }).ToArray();
    }

    private static (JsonElement Raw, string Protocol, string SourceUrl) ParseEnvelope(
        string definition,
        NovelSourceDefinition? old,
        string? fileName = null,
        string? origin = null)
    {
        definition = definition.Trim().TrimStart('\uFEFF');
        var raw = definition.StartsWith('<') ? NovelJson.Value(new { html = definition }) : JsonSerializer.Deserialize<JsonElement>(definition);
        if (raw.ValueKind == JsonValueKind.Array && raw.GetArrayLength() == 1) raw = raw[0];
        if (raw.ValueKind == JsonValueKind.String && raw.GetString()!.TrimStart().StartsWith('<'))
            raw = NovelJson.Value(new { html = raw.GetString() });
        if (raw.ValueKind != JsonValueKind.Object) throw new InvalidDataException();
        JsonElement Member(string key) => raw.TryGetProperty(key, out var v) ? v : default;
        string Text(string key, string fallback = "") => Member(key) is { ValueKind: JsonValueKind.String } value ? value.GetString()! : fallback;
        string? htmlText = Member("html") is { ValueKind: JsonValueKind.String } htmlValue ? htmlValue.GetString() : null;
        string protocol = htmlText is not null && Regex.IsMatch(htmlText, @"<script\b", RegexOptions.IgnoreCase) ? "qysg" :
            new[] { "ruleSearch", "ruleBookInfo", "ruleToc", "ruleContent" }.Any(key =>
                Member(key).ValueKind is not (JsonValueKind.Undefined or JsonValueKind.Null)) ? "legado" :
            htmlText is not null &&
            !string.IsNullOrWhiteSpace(Text("bookSourceName")) &&
            !string.IsNullOrWhiteSpace(Text("bookSourceUrl")) &&
            IsRemoteHtmlList(htmlText) ? "qysg" :
            throw new BridgeException("UNSUPPORTED_PROTOCOL");
        string qysgFallbackUrl = !string.IsNullOrEmpty(origin)
            ? origin
            : "qysg:" + (!string.IsNullOrEmpty(fileName)
                ? fileName
                : Convert.ToHexStringLower(SHA256.HashData(Encoding.UTF8.GetBytes(definition))));
        string sourceUrl = Text("bookSourceUrl", old?.SourceUrl ?? (protocol == "qysg" ? qysgFallbackUrl : "")).Trim();
        if (sourceUrl.Length == 0) throw new InvalidDataException("请填写源 URL");
        return (raw, protocol, sourceUrl);
    }

    private static NovelSourceDefinition BuildDefinition(
        JsonElement raw,
        string protocol,
        string sourceUrl,
        NovelSourceDefinition? old,
        int order,
        string? fileName = null)
    {
        JsonElement Member(string key) => raw.TryGetProperty(key, out var v) ? v : default;
        string Text(string key, string fallback = "") => Member(key) is { ValueKind: JsonValueKind.String } value ? value.GetString()! : fallback;
        bool Bool(string key, bool fallback)
        {
            var value = Member(key);
            return value.ValueKind is JsonValueKind.Undefined or JsonValueKind.Null ? fallback :
                value.ToString().Trim().ToLowerInvariant() is not ("false" or "0" or "");
        }
        string name = Text("bookSourceName", old?.Name ?? fileName ?? "").Trim();
        if (name.Length == 0) name = sourceUrl;
        var orderMember = Member("customOrder");
        double customOrder = orderMember.ValueKind is JsonValueKind.Undefined or JsonValueKind.Null
            ? old?.Order ?? order : ParseCustomOrder(orderMember);
        if (old?.Revision == MaximumRevision) throw new BridgeException("LIMIT");
        var source = new NovelSourceDefinition(old?.InstallationId ?? Guid.NewGuid().ToString("N"), (old?.Revision ?? 0) + 1,
            name, sourceUrl, Text("bookSourceGroup", old?.Group ?? ""), customOrder, Bool("enabled", old?.Enabled ?? true),
            Bool("enabledExplore", old?.EnabledExplore ?? (Member("exploreUrl").ValueKind is not (JsonValueKind.Undefined or JsonValueKind.Null) || protocol == "qysg")),
            Bool("enabledSearch", old?.EnabledSearch ?? (protocol == "qysg" || Member("searchUrl").ValueKind is not (JsonValueKind.Undefined or JsonValueKind.Null))),
            protocol, "", old?.Projection, old?.Detection);
        return source with { Definition = raw.GetRawText() };
    }

    private static NovelSourceDefinition Parse(string definition, NovelSourceDefinition? old, int order,
        string? fileName = null, string? origin = null)
    {
        var (raw, protocol, sourceUrl) = ParseEnvelope(definition, old, fileName, origin);
        return BuildDefinition(raw, protocol, sourceUrl, old, order, fileName);
    }
    private static double ParseCustomOrder(JsonElement value)
    {
        double number;
        if (value.ValueKind == JsonValueKind.Number) number = value.GetDouble();
        else if (value.ValueKind == JsonValueKind.String && double.TryParse(value.GetString(), NumberStyles.Float,
            CultureInfo.InvariantCulture, out number)) { }
        else throw new InvalidDataException("排序格式无效");
        if (!double.IsFinite(number) || number <= -1e308 || number >= 1e308) throw new InvalidDataException("排序格式无效");
        return number;
    }
    private static bool IsRemoteHtmlList(string value)
    {
        var entries = value.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries);
        return entries.Length > 0 && entries.All(entry =>
            Uri.TryCreate(entry, UriKind.Absolute, out var uri) && uri.Scheme is "http" or "https");
    }
    private static string ExtractFailureName(string entry, string? fileName)
    {
        try
        {
            using var doc = JsonDocument.Parse(entry.Trim().TrimStart('\uFEFF'));
            var root = doc.RootElement;
            if (root.ValueKind == JsonValueKind.Array && root.GetArrayLength() == 1) root = root[0];
            if (root.ValueKind == JsonValueKind.Object)
            {
                if (root.TryGetProperty("bookSourceName", out var prop) && prop.ValueKind is not (JsonValueKind.Null or JsonValueKind.Undefined))
                    return prop.ValueKind == JsonValueKind.String ? prop.GetString()! : prop.GetRawText();
                return "";
            }
        }
        catch (JsonException) { }
        return fileName ?? "";
    }

    internal async Task<IReadOnlyList<NovelSourceDefinition>> ExportAllAsync(CancellationToken token)
    {
        await LoadAsync(token);
        var loaded = await ReadDefinitionsAsync(Sources.ToArray(), token);
        return loaded.Select(s => new NovelSourceDefinition(s.InstallationId, s.Revision, s.Name, s.SourceUrl, s.Group, s.Order,
            s.Enabled, s.EnabledExplore, s.EnabledSearch, s.Protocol, s.Definition!)).ToArray();
    }

    internal async Task<SettingsTransferGroupResult> ReplaceAllAsync(JsonElement items, CancellationToken token)
    {
        var result = new SettingsTransferGroupResult("novel", "sources");
        await CommitAsync(db =>
        {
            var existing = Sources.ToDictionary(s => s.InstallationId, StringComparer.Ordinal);
            var byUrl = existing.Values.ToDictionary(s => s.SourceUrl, StringComparer.Ordinal);
            var candidates = new Dictionary<string, NovelSourceDefinition>(StringComparer.Ordinal);
            var urls = new HashSet<string>(StringComparer.Ordinal);

            foreach (var item in items.EnumerateArray())
            {
                token.ThrowIfCancellationRequested();
                try
                {
                    if (item.ValueKind != JsonValueKind.Object) throw new InvalidDataException();
                    if (!TryGetObject(item, "definition", out var definition)) throw new InvalidDataException();
                    var parsed = Parse(definition.GetRawText(), null, existing.Count + candidates.Count);
                    string url = Text(item, "sourceUrl", parsed.SourceUrl).Trim();
                    string id = Text(item, "installationId", "").Trim();
                    var prior = existing.GetValueOrDefault(id) ?? byUrl.GetValueOrDefault(url);
                    id = prior?.InstallationId ?? (id.Length == 0 ? parsed.InstallationId : id);
                    double order = item.TryGetProperty("order", out var orderValue)
                        ? ParseCustomOrder(orderValue) : prior?.Order ?? parsed.Order;
                    string protocol = Text(item, "protocol", parsed.Protocol);
                    if (url.Length == 0 || protocol != parsed.Protocol) throw new InvalidDataException();
                    var candidate = parsed with
                    {
                        InstallationId = id,
                        SourceUrl = url,
                        Name = Text(item, "name", prior?.Name ?? parsed.Name),
                        Group = Text(item, "group", prior?.Group ?? parsed.Group),
                        Order = order,
                        Enabled = Bool(item, "enabled", prior?.Enabled ?? parsed.Enabled),
                        EnabledExplore = Bool(item, "enabledExplore", prior?.EnabledExplore ?? parsed.EnabledExplore),
                        EnabledSearch = Bool(item, "enabledSearch", prior?.EnabledSearch ?? parsed.EnabledSearch)
                    };
                    if (candidates.ContainsKey(id) || !urls.Add(url))
                    {
                        result.AddUnadopted("DUPLICATE_SOURCE");
                        continue;
                    }
                    candidates.Add(id, candidate);
                }
                catch (Exception error) when (error is JsonException or InvalidDataException or BridgeException)
                {
                    result.AddUnadopted("INVALID_SOURCE");
                }
            }

            if (result.Unadopted != 0)
            {
                // In a partial import, an address only becomes available when its
                // current owner also has a valid replacement.
                string[] blocked;
                do
                {
                    blocked = candidates.Values.Where(next => byUrl.TryGetValue(next.SourceUrl, out var owner) &&
                        owner.InstallationId != next.InstallationId && !candidates.ContainsKey(owner.InstallationId))
                        .Select(next => next.InstallationId).ToArray();
                    foreach (string id in blocked)
                    {
                        candidates.Remove(id);
                        result.AddUnadopted("SOURCE_ADDRESS_IN_USE");
                    }
                } while (blocked.Length != 0);
            }

            var definitions = new Dictionary<string, NovelSourceDefinition>(StringComparer.Ordinal);
            foreach (var candidate in candidates.Values)
            {
                if (!existing.TryGetValue(candidate.InstallationId, out var current)) continue;
                var definition = NovelSourceStore.LoadDefinition(db, current.InstallationId);
                definitions.Add(current.InstallationId, current with { Definition = StorageValueJson.ToJsonString(definition) });
            }
            var plan = SettingsTransferListPlanner.Plan(items.GetArrayLength() == 0, candidates.Values.ToArray(),
                result.Unadopted, existing, source => source.InstallationId,
                (current, next) => current.Order == next.Order && SameSourceContent(definitions[current.InstallationId], next));

            var removed = plan.RemovedItems.Select(source => source.InstallationId).ToArray();
            foreach (string id in removed) db.Execute("DELETE FROM novel_sources WHERE installation_id=$id", ("$id", id));
            var changed = new List<NovelSourceDefinition>(plan.Applied);
            foreach (var item in plan.Added.Concat(plan.Updated))
            {
                var value = item;
                if (definitions.TryGetValue(item.InstallationId, out var previous))
                {
                    if (SameSourceContent(previous, item))
                    {
                        var reordered = existing[item.InstallationId] with { Order = item.Order };
                        SaveOrder(db, reordered);
                        changed.Add(reordered);
                        continue;
                    }
                    if (previous.Revision == MaximumRevision) throw new BridgeException("LIMIT");
                    value = item with { Revision = previous.Revision + 1 };
                }
                NovelSourceStore.Save(db, ToRow(value), validateUrlUniqueness: false);
                changed.Add(value);
            }
            if (changed.Count != 0 || removed.Length != 0) NovelSourceStore.ValidateUniqueSourceUrls(db);
            result.Applied = plan.Applied;
            result.Removed = plan.Removed;
            result.Unchanged = plan.Unchanged;
            result.ExplicitlyCleared = plan.ExplicitlyCleared;
            return (changed, removed);
        }, token);
        return result;
    }

    private static void SaveOrder(DatabaseSession db, NovelSourceDefinition source)
    {
        if (db.Execute("UPDATE novel_sources SET sort_order=$order WHERE installation_id=$id AND revision=$expectedSourceRev",
            ("$order", source.Order), ("$id", source.InstallationId), ("$expectedSourceRev", source.Revision)) != 1)
            throw new BridgeException("STALE_SOURCE");
    }

    private static bool SameSourceContent(NovelSourceDefinition current, NovelSourceDefinition next) =>
        current.Name == next.Name && current.SourceUrl == next.SourceUrl && current.Group == next.Group &&
        current.Enabled == next.Enabled && current.EnabledExplore == next.EnabledExplore && current.EnabledSearch == next.EnabledSearch && current.Protocol == next.Protocol &&
        JsonElement.DeepEquals(JsonSerializer.Deserialize<JsonElement>(current.Definition!),
            JsonSerializer.Deserialize<JsonElement>(next.Definition!));

    private static string Text(JsonElement item, string key, string omitted) =>
        !item.TryGetProperty(key, out _) ? omitted :
        TryGetString(item, key, out var value) ? value : throw new InvalidDataException();

    private static bool Bool(JsonElement item, string key, bool omitted) =>
        !item.TryGetProperty(key, out _) ? omitted :
        TryGetBool(item, key, out var value) ? value : throw new InvalidDataException();

    private NovelSourceDefinition ParseSyncItem(JsonElement item, NovelSourceDefinition? prior, int fallbackOrder)
    {
        if (item.ValueKind != JsonValueKind.Object) throw new InvalidDataException();
        if (!TryGetString(item, "definition", out var defJson) || string.IsNullOrWhiteSpace(defJson))
            throw new InvalidDataException();
        var parsed = Parse(defJson, null, fallbackOrder);
        string url = Text(item, "sourceUrl", parsed.SourceUrl).Trim();
        string id = Text(item, "installationId", prior?.InstallationId ?? parsed.InstallationId).Trim();
        string protocol = Text(item, "protocolName", parsed.Protocol);
        if (url.Length == 0 || id.Length == 0 || protocol != parsed.Protocol)
            throw new InvalidDataException();
        double order = item.TryGetProperty("order", out var orderValue)
            ? ParseCustomOrder(orderValue) : prior?.Order ?? parsed.Order;
        return parsed with
        {
            InstallationId = id,
            SourceUrl = url,
            Name = Text(item, "name", prior?.Name ?? parsed.Name),
            Group = Text(item, "group", prior?.Group ?? parsed.Group),
            Order = order,
            Enabled = Bool(item, "enabled", prior?.Enabled ?? parsed.Enabled),
            EnabledExplore = Bool(item, "enabledExplore", prior?.EnabledExplore ?? parsed.EnabledExplore),
            EnabledSearch = Bool(item, "enabledSearch", prior?.EnabledSearch ?? parsed.EnabledSearch)
        };
    }

    /// <summary>Incrementally upserts or deletes a single novel source by installationId without touching siblings (R3-05).</summary>
    internal async Task<bool> ApplyRemoteSingleAsync(string installationId, JsonElement? payload, bool deleted, long afterSeq, bool forceOverwrite, CancellationToken token)
    {
        bool mutated = false;
        await CommitAsync(db =>
        {
            if (!forceOverwrite && SyncOutboxHelper.HasNewerOutboxInTransaction(db, "novel_sources", installationId, afterSeq))
                return ([], []);

            var existing = Sources.ToDictionary(s => s.InstallationId, StringComparer.Ordinal);
            existing.TryGetValue(installationId, out var current);

            if (deleted || payload is not { ValueKind: JsonValueKind.Object } obj)
            {
                if (current is null) return ([], []);
                db.Execute("DELETE FROM novel_sources WHERE installation_id=$id", ("$id", installationId));
                mutated = true;
                return ([], [installationId]);
            }

            NovelSourceDefinition candidate;
            try { candidate = ParseSyncItem(obj, current, existing.Count); }
            catch (Exception error) when (error is JsonException or InvalidDataException or BridgeException)
            { return ([], []); }

            candidate = candidate with { InstallationId = installationId };
            if (current is not null)
            {
                var def = NovelSourceStore.LoadDefinition(db, current.InstallationId);
                var prevWithDef = current with { Definition = StorageValueJson.ToJsonString(def) };
                if (prevWithDef.Order == candidate.Order && SameSourceContent(prevWithDef, candidate))
                    return ([], []);
                if (SameSourceContent(prevWithDef, candidate))
                {
                    var reordered = current with { Order = candidate.Order };
                    SaveOrder(db, reordered);
                    mutated = true;
                    return ([reordered], []);
                }
                if (current.Revision == MaximumRevision) throw new BridgeException("LIMIT");
                candidate = candidate with { Revision = current.Revision + 1 };
            }

            // Ensure URL uniqueness if another source previously held this URL.
            var urlConflict = existing.Values.FirstOrDefault(s => s.SourceUrl == candidate.SourceUrl && s.InstallationId != installationId);
            if (urlConflict is not null) return ([], []);

            NovelSourceStore.Save(db, ToRow(candidate), validateUrlUniqueness: true);
            mutated = true;
            return ([candidate], []);
        }, token);
        return mutated;
    }

    /// <summary>Replaces all novel sources from a frozen sync items[] array (protocolName + JSON string definition).</summary>
    internal async Task<bool> ReplaceAllFromSyncAsync(JsonElement items, bool respectDirty, CancellationToken token)
    {
        if (items.ValueKind != JsonValueKind.Array) return false;
        bool mutated = false;
        await CommitAsync(db =>
        {
            var dirty = respectDirty
                ? db.Query("SELECT DISTINCT entity_key FROM sync_outbox_events WHERE domain='novel_sources'", r => r.GetString(0)).ToHashSet(StringComparer.Ordinal)
                : new HashSet<string>(StringComparer.Ordinal);
            var existing = Sources.ToDictionary(s => s.InstallationId, StringComparer.Ordinal);
            var candidates = new Dictionary<string, NovelSourceDefinition>(StringComparer.Ordinal);
            var urls = new HashSet<string>(StringComparer.Ordinal);

            foreach (var item in items.EnumerateArray())
            {
                token.ThrowIfCancellationRequested();
                try
                {
                    string rawId = Text(item, "installationId", "").Trim();
                    existing.TryGetValue(rawId, out var prior);
                    var candidate = ParseSyncItem(item, prior, existing.Count + candidates.Count);
                    if (dirty.Contains(candidate.InstallationId)) continue;
                    if (candidates.ContainsKey(candidate.InstallationId) || !urls.Add(candidate.SourceUrl)) continue;
                    candidates.Add(candidate.InstallationId, candidate);
                }
                catch (Exception error) when (error is JsonException or InvalidDataException or BridgeException) { }
            }

            var removed = new List<string>();
            foreach (var old in existing.Values)
            {
                if (candidates.ContainsKey(old.InstallationId) || dirty.Contains(old.InstallationId)) continue;
                db.Execute("DELETE FROM novel_sources WHERE installation_id=$id", ("$id", old.InstallationId));
                removed.Add(old.InstallationId);
            }

            var changed = new List<NovelSourceDefinition>();
            foreach (var item in candidates.Values)
            {
                var value = item;
                if (existing.TryGetValue(item.InstallationId, out var previous))
                {
                    var def = NovelSourceStore.LoadDefinition(db, previous.InstallationId);
                    var prevWithDef = previous with { Definition = StorageValueJson.ToJsonString(def) };
                    if (prevWithDef.Order == item.Order && SameSourceContent(prevWithDef, item)) continue;
                    if (SameSourceContent(prevWithDef, item))
                    {
                        var reordered = previous with { Order = item.Order };
                        SaveOrder(db, reordered);
                        changed.Add(reordered);
                        continue;
                    }
                    if (previous.Revision == MaximumRevision) throw new BridgeException("LIMIT");
                    value = item with { Revision = previous.Revision + 1 };
                }
                NovelSourceStore.Save(db, ToRow(value), validateUrlUniqueness: false);
                changed.Add(value);
            }

            if (changed.Count > 0 || removed.Count > 0)
            {
                NovelSourceStore.ValidateUniqueSourceUrls(db);
                mutated = true;
            }
            return (changed, removed);
        }, token);
        return mutated;
    }

    /// <summary>Prunes non-dirty novel sources missing from a fullReplace remote snapshot.</summary>
    internal async Task<bool> PruneMissingRemoteAsync(IReadOnlySet<string> keepIds, bool respectDirty, CancellationToken token)
    {
        bool mutated = false;
        await CommitAsync(db =>
        {
            var dirty = respectDirty
                ? db.Query("SELECT DISTINCT entity_key FROM sync_outbox_events WHERE domain='novel_sources'", r => r.GetString(0)).ToHashSet(StringComparer.Ordinal)
                : new HashSet<string>(StringComparer.Ordinal);
            var removed = new List<string>();
            foreach (var s in Sources)
            {
                if (keepIds.Contains(s.InstallationId) || dirty.Contains(s.InstallationId)) continue;
                db.Execute("DELETE FROM novel_sources WHERE installation_id=$id", ("$id", s.InstallationId));
                removed.Add(s.InstallationId);
            }
            mutated = removed.Count > 0;
            return ([], removed);
        }, token);
        return mutated;
    }
}
