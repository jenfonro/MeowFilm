using System.Text.Json.Nodes;

namespace MeowFilm.Core;

public enum SettingsTransferListMode
{
    ClearTransferable,
    RejectAllInvalid,
    ReplaceTransferable,
    UpsertPreserveExisting
}

public sealed class SettingsTransferGroupResult
{
    public SettingsTransferGroupResult(string domain, string group)
    {
        Domain = domain;
        Group = group;
    }

    public string Domain { get; }
    public string Group { get; }
    public int Applied { get; set; }
    public int Removed { get; set; }
    public int Unchanged { get; set; }
    public int Unadopted { get; set; }
    public List<string> UnadoptedReasons { get; } = [];
    public List<string> Warnings { get; } = [];
    public bool ExplicitlyCleared { get; set; }
    public bool Touched => Applied != 0 || Removed != 0;

    public SettingsTransferGroupResult AddUnadopted(string? reason = null)
    {
        Unadopted++;
        if (!string.IsNullOrWhiteSpace(reason)) UnadoptedReasons.Add(reason);
        return this;
    }
}

public sealed class SettingsTransferReceipt
{
    public SettingsTransferReceipt(IEnumerable<SettingsTransferGroupResult>? groups = null)
    {
        Groups = groups?.ToList() ?? [];
    }

    public List<SettingsTransferGroupResult> Groups { get; }
    public int TotalApplied => Groups.Sum(group => group.Applied);
    public int TotalRemoved => Groups.Sum(group => group.Removed);
    public int TotalUnchanged => Groups.Sum(group => group.Unchanged);
    public int TotalUnadopted => Groups.Sum(group => group.Unadopted);
    public bool HasChanges => TotalApplied != 0 || TotalRemoved != 0;
    public bool HasUnadopted => TotalUnadopted != 0;
    public bool HasWarnings => Warnings.Count != 0;
    public IReadOnlyList<string> Warnings => Groups.SelectMany(group => group.Warnings).ToArray();

    public void Add(SettingsTransferGroupResult group) => Groups.Add(group);

    public string SummaryText()
    {
        if (!HasChanges && !HasUnadopted && !HasWarnings) return "设置未发生变化";
        var summary = $"已导入 {TotalApplied} 项，移除 {TotalRemoved} 项，未变化 {TotalUnchanged} 项";
        if (HasUnadopted) summary += $"，未采用 {TotalUnadopted} 项";
        if (HasWarnings) summary += "，运行器告警";
        return summary;
    }

    public JsonObject ToJsonObject()
    {
        var groups = new JsonArray();
        foreach (var group in Groups)
        {
            var value = new JsonObject
            {
                ["domain"] = group.Domain,
                ["group"] = group.Group,
                ["applied"] = group.Applied,
                ["removed"] = group.Removed,
                ["unchanged"] = group.Unchanged,
                ["unadopted"] = group.Unadopted,
                ["explicitlyCleared"] = group.ExplicitlyCleared,
                ["touched"] = group.Touched,
                ["unadoptedReasons"] = SettingsTransferJson.ToJsonArray(group.UnadoptedReasons),
                ["warnings"] = SettingsTransferJson.ToJsonArray(group.Warnings)
            };
            groups.Add(value);
        }
        return new JsonObject
        {
            ["applied"] = TotalApplied,
            ["removed"] = TotalRemoved,
            ["unchanged"] = TotalUnchanged,
            ["unadopted"] = TotalUnadopted,
            ["warnings"] = SettingsTransferJson.ToJsonArray(Warnings),
            ["groups"] = groups
        };
    }

    public JsonObject ToDebugPayload() => ToJsonObject();
}

public sealed class SettingsTransferListPlan<TKey, TItem> where TKey : notnull
{
    internal SettingsTransferListPlan(SettingsTransferListMode mode) => Mode = mode;
    public SettingsTransferListMode Mode { get; }
    public int Applied { get; internal set; }
    public int Removed { get; internal set; }
    public int Unchanged { get; internal set; }
    public int Unadopted { get; internal set; }
    public bool ExplicitlyCleared { get; internal set; }
    public IReadOnlyList<TItem> Added { get; internal set; } = [];
    public IReadOnlyList<TItem> Updated { get; internal set; } = [];
    public IReadOnlyList<TItem> UnchangedItems { get; internal set; } = [];
    public IReadOnlyList<TItem> RemovedItems { get; internal set; } = [];
}

public static class SettingsTransferListPlanner
{
    public static SettingsTransferListPlan<TKey, TItem> Plan<TKey, TItem>(
        bool inputWasEmpty,
        IReadOnlyList<TItem> validItems,
        int unadoptedCount,
        IReadOnlyDictionary<TKey, TItem> transferableExisting,
        Func<TItem, TKey> keyOf,
        Func<TItem, TItem, bool> contentEquals) where TKey : notnull
    {
        ArgumentNullException.ThrowIfNull(validItems);
        ArgumentNullException.ThrowIfNull(transferableExisting);
        ArgumentNullException.ThrowIfNull(keyOf);
        ArgumentNullException.ThrowIfNull(contentEquals);

        if (inputWasEmpty)
        {
            var clear = new SettingsTransferListPlan<TKey, TItem>(SettingsTransferListMode.ClearTransferable)
            {
                Removed = transferableExisting.Count,
                ExplicitlyCleared = true,
                RemovedItems = transferableExisting.Values.ToArray()
            };
            return clear;
        }
        if (validItems.Count == 0)
            return new SettingsTransferListPlan<TKey, TItem>(SettingsTransferListMode.RejectAllInvalid)
            { Unadopted = unadoptedCount };

        var mode = unadoptedCount == 0
            ? SettingsTransferListMode.ReplaceTransferable
            : SettingsTransferListMode.UpsertPreserveExisting;
        var result = new SettingsTransferListPlan<TKey, TItem>(mode) { Unadopted = unadoptedCount };
        var incoming = validItems.ToDictionary(keyOf);
        var added = new List<TItem>();
        var updated = new List<TItem>();
        var unchanged = new List<TItem>();
        foreach (var item in validItems)
        {
            var key = keyOf(item);
            if (!transferableExisting.TryGetValue(key, out var current)) added.Add(item);
            else if (contentEquals(current, item)) unchanged.Add(item);
            else updated.Add(item);
        }
        var removed = mode == SettingsTransferListMode.ReplaceTransferable
            ? transferableExisting.Where(pair => !incoming.ContainsKey(pair.Key)).Select(pair => pair.Value).ToArray()
            : [];
        result.Added = added;
        result.Updated = updated;
        result.UnchangedItems = unchanged;
        result.RemovedItems = removed;
        result.Applied = added.Count + updated.Count;
        result.Removed = removed.Length;
        result.Unchanged = unchanged.Count;
        return result;
    }
}
