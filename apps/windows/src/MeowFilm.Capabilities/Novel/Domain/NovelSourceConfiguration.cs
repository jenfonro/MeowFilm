using System.Globalization;
using System.IO;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.RegularExpressions;
using MeowFilm.Capabilities.Library;
using MeowFilm.Core.Debug;
using MeowFilm.Core.Runtime;
using MeowFilm.Platform.Storage;

namespace MeowFilm.Capabilities;

internal sealed record NovelSourceDefinition(string InstallationId, long Revision, string Name, string SourceUrl,
    string Group, double Order, bool Enabled, bool EnabledExplore, string Protocol, string? Definition, NovelSource? Projection = null)
{
    internal NovelSource Source() => new(InstallationId, Revision, Name, SourceUrl, Group, Order,
        Enabled, EnabledExplore, Protocol, Projection?.Actions ?? [], Weight: Projection?.Weight ?? 0,
        LastUpdateTime: Projection?.LastUpdateTime ?? 0, RespondTime: Projection?.RespondTime ?? 180000,
        HasExplore: Projection?.HasExplore ?? EnabledExplore);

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
            if (Has("loginUrl") || Has("loginUi")) actions.Add("login");
        }
        double Number(string key, double fallback = 0) => double.TryParse(Member(key).ToString(),
            NumberStyles.Float, CultureInfo.InvariantCulture, out double value) &&
            double.IsFinite(value) ? value : fallback;
        return new(InstallationId, Revision, Name, SourceUrl, Group, Order, Enabled, EnabledExplore, Protocol,
            actions.ToArray(), Weight: Number("weight"), LastUpdateTime: Number("lastUpdateTime"),
            RespondTime: Number("respondTime", 180000), HasExplore: Protocol == "qysg" || Has("exploreUrl"));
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
        return savedSource!;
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
                    var candidate = Parse(entry, null, Sources.Count + imported.Count, fileName, url);
                    var value = persistedByUrl.TryGetValue(candidate.SourceUrl, out var old)
                        ? Parse(entry, old, Sources.Count + imported.Count, fileName, url)
                        : byUrl.TryGetValue(candidate.SourceUrl, out var prior) ? candidate with { InstallationId = prior.InstallationId } : candidate;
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
        return NovelJson.Value(new { sources = imported.Select(s => s.SourceFromDefinition()), failures });
    }
    internal JsonElement Preview(string text, string? fileName, string? url)
    {
        var items = new List<object>(); var failures = new List<object>();
        foreach (var (entry, index) in Entries(text).Select((value, at) => (value, at)))
        {
            try
            {
                var item = Parse(entry, null, Sources.Count, fileName, url);
                items.Add(new { index, name = item.Name, sourceUrl = item.SourceUrl, group = item.Group, protocol = item.Protocol,
                    exists = Sources.Any(s => s.SourceUrl == item.SourceUrl), definition = item.Definition });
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
        bool enabled = old.Enabled, enabledExplore = old.EnabledExplore;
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
            if (nextOrder != order) { order = nextOrder; changed = true; }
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
        if (!changed) return old;
        if (old.Revision == MaximumRevision) throw new BridgeException("LIMIT");

        var item = old with
        {
            Revision = old.Revision + 1,
            Name = name,
            Group = group,
            Order = order,
            Enabled = enabled,
            EnabledExplore = enabledExplore
        };
        return item;
    }
    internal Task UpdateAsync(NovelSource source, JsonElement patch, CancellationToken token) => UpdateBatchAsync([(source, patch)], token);
    internal Task UpdateBatchAsync(IReadOnlyList<(NovelSource Source, JsonElement Patch)> updates, CancellationToken token) => CommitAsync(db =>
    {
        var targets = updates.Select(update => Patch(update.Source, update.Patch)).Where(value => value != saved![value.InstallationId]).ToArray();
        foreach (var value in targets)
        {
            int changed = db.Execute("""
                UPDATE novel_sources SET revision=$nextRev,name=$name,source_group=$group,sort_order=$order,
                    enabled=$enabled,enabled_explore=$enabledExplore
                WHERE installation_id=$id AND revision=$expectedSourceRev
                """, ("$nextRev", value.Revision), ("$name", value.Name), ("$group", value.Group), ("$order", value.Order),
                ("$enabled", value.Enabled), ("$enabledExplore", value.EnabledExplore), ("$id", value.InstallationId),
                ("$expectedSourceRev", value.Revision - 1));
            if (changed != 1) throw new BridgeException("STALE_SOURCE");
            var storedDefinition = NovelSourceStore.LoadDefinition(db, value.InstallationId);
            var definition = JsonNode.Parse(StorageValueJson.ToJsonString(storedDefinition))!.AsObject();
            definition["bookSourceName"] = value.Name;
            definition["bookSourceGroup"] = value.Group;
            definition["customOrder"] = value.Order;
            definition["enabled"] = value.Enabled;
            definition["enabledExplore"] = value.EnabledExplore;
            TypedValueNodes.Replace(db, "novel_source_definition_nodes",
                [("installation_id", value.InstallationId)], StorageValueJson.FromJsonElement(JsonSerializer.SerializeToElement(definition)), omitEmptyObject: false);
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
                if (db.Revision(StorageOwner) != expected) throw new StorageException(StorageError.Conflict);
                var changes = update(db);
                var updated = changes.Updated.Select(item => item.Definition is null ? item : item with { Projection = item.SourceFromDefinition() }).ToArray();
                bool changed = updated.Length + changes.Removed.Count > 0;
                if (changed && expected.Revision >= MaximumRevision - 1) throw new BridgeException("LIMIT");
                var revision = changed ? db.CommitRevision(StorageOwner, expected) : expected;
                return (Updated: updated, changes.Removed, Revision: revision);
            }, token);
            storageRevision = result.Revision;
            foreach (string id in result.Removed) saved!.Remove(id);
            foreach (var item in result.Updated) saved![item.InstallationId] = item with { Definition = null };
            ChangedIds = result.Updated.Select(source => source.InstallationId).Concat(result.Removed).Distinct(StringComparer.Ordinal).ToArray();
        }
        finally { serial.Release(); }
    }

    private static NovelSourceDefinition FromRow(StoredNovelSourceRow row) => new(
        row.InstallationId, row.Revision, row.Name, row.SourceUrl, row.Group, row.Order,
        row.Enabled, row.EnabledExplore, row.Protocol,
        null, row.Projection);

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
            source.Enabled, source.EnabledExplore, source.Protocol, definition);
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
        catch (JsonException) { return input.Split(['\r', '\n'], StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries); }
    }
    private static NovelSourceDefinition Parse(string definition, NovelSourceDefinition? old, int order,
        string? fileName = null, string? origin = null)
    {
        definition = definition.Trim().TrimStart('\uFEFF');
        var raw = definition.StartsWith('<') ? NovelJson.Value(new { html = definition }) : JsonSerializer.Deserialize<JsonElement>(definition);
        if (raw.ValueKind == JsonValueKind.Array && raw.GetArrayLength() == 1) raw = raw[0];
        if (raw.ValueKind == JsonValueKind.String && raw.GetString()!.TrimStart().StartsWith('<'))
            raw = NovelJson.Value(new { html = raw.GetString() });
        if (raw.ValueKind != JsonValueKind.Object) throw new InvalidDataException();
        JsonElement Member(string key) => raw.TryGetProperty(key, out var v) ? v : default;
        string Text(string key, string fallback = "") => Member(key) is { ValueKind: JsonValueKind.String } value ? value.GetString()! : fallback;
        bool Bool(string key, bool fallback)
        {
            var value = Member(key);
            return value.ValueKind is JsonValueKind.Undefined or JsonValueKind.Null ? fallback :
                value.ToString().Trim().ToLowerInvariant() is not ("false" or "0" or "");
        }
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
        string name = Text("bookSourceName", old?.Name ?? fileName ?? "").Trim();
        if (name.Length == 0) name = sourceUrl;
        var orderMember = Member("customOrder");
        double customOrder = orderMember.ValueKind is JsonValueKind.Undefined or JsonValueKind.Null
            ? old?.Order ?? order : ParseCustomOrder(orderMember);
        if (old?.Revision == MaximumRevision) throw new BridgeException("LIMIT");
        var source = new NovelSourceDefinition(old?.InstallationId ?? Guid.NewGuid().ToString("N"), (old?.Revision ?? 0) + 1,
            name, sourceUrl, Text("bookSourceGroup", old?.Group ?? ""), customOrder, Bool("enabled", old?.Enabled ?? true),
            Bool("enabledExplore", old?.EnabledExplore ?? (Member("exploreUrl").ValueKind is not (JsonValueKind.Undefined or JsonValueKind.Null) || protocol == "qysg")), protocol, "");
        return source with { Definition = raw.GetRawText() };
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
        var result = new List<NovelSourceDefinition>();
        foreach (var metadata in Sources)
        {
            var s = await ReadDefinitionAsync(metadata.Source(), token);
            result.Add(new(s.InstallationId, s.Revision, s.Name, s.SourceUrl, s.Group, s.Order,
                s.Enabled, s.EnabledExplore, s.Protocol, s.Definition!));
        }
        return result;
    }

    internal Task ReplaceAllAsync(IReadOnlyList<NovelSourceDefinition> items, CancellationToken token) =>
        CommitAsync(db =>
        {
            var identities = new HashSet<string>(StringComparer.Ordinal);
            var values = items.Select(raw =>
            {
                var parsed = Parse(raw.Definition!, old: null, order: 0);
                if (!double.IsFinite(raw.Order) || raw.Order <= -1e308 || raw.Order >= 1e308 || raw.Revision < 1)
                    throw new StorageException(StorageError.InvalidRequest);
                if (!string.IsNullOrWhiteSpace(raw.Protocol) && raw.Protocol.Trim() != parsed.Protocol)
                    throw new StorageException(StorageError.InvalidRequest);
                var id = string.IsNullOrWhiteSpace(raw.InstallationId) ? parsed.InstallationId : raw.InstallationId.Trim();
                if (!identities.Add(id)) throw new StorageException(StorageError.InvalidRequest);
                var url = string.IsNullOrWhiteSpace(raw.SourceUrl) ? parsed.SourceUrl : raw.SourceUrl.Trim();
                if (string.IsNullOrWhiteSpace(url)) throw new StorageException(StorageError.InvalidRequest);
                var name = string.IsNullOrWhiteSpace(raw.Name) ? parsed.Name : raw.Name.Trim();
                long nextRevision = saved!.TryGetValue(id, out var prior) ? Math.Max(raw.Revision, prior.Revision + 1) : Math.Max(1L, raw.Revision);
                if (nextRevision > MaximumRevision) throw new BridgeException("LIMIT");
                return new NovelSourceDefinition(id, nextRevision, name, url, raw.Group,
                    raw.Order, raw.Enabled, raw.EnabledExplore, parsed.Protocol, parsed.Definition);
            }).ToArray();
            var removed = Sources.Where(source => !identities.Contains(source.InstallationId)).Select(source => source.InstallationId).ToArray();
            foreach (string id in removed) db.Execute("DELETE FROM novel_sources WHERE installation_id=$id", ("$id", id));
            foreach (var value in values) NovelSourceStore.Save(db, ToRow(value));
            return (values, removed);
        }, token);
}
