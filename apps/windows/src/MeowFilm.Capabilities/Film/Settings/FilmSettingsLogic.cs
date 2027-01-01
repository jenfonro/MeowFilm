using System.ComponentModel;
using System.Collections.ObjectModel;
using System.Text.Json;
using MeowFilm.Desktop;
using System.Globalization;
using System.Runtime.CompilerServices;

namespace MeowFilm.Capabilities;

public sealed class FilmOrderOption(string id, string label) : ISettingsPriorityItem
{
    public string Id { get; } = id;
    public string Label { get; } = label;
    public bool Enabled => false;
    public event PropertyChangedEventHandler? PropertyChanged { add { } remove { } }
}

public sealed record FilmAvailableSourceItem(string SourceKey, string InstallationId, string SiteId, string Name, bool Enabled, bool Searchable, bool Live);
public sealed record FilmTargetMeta(string TargetId, string Title, string Poster, string? Kind, int? Year, string? TmdbKind, int? TmdbId);
public sealed record FilmTmdbCandidate(string TargetId, string Title, string Poster, string Kind, int? Year, int TmdbId)
{
    public string Subtitle => Year is { } year ? $"{year} · {Kind}" : Kind;
}
public sealed record FilmSiteSearchCandidate(JsonElement DetailIdValue, string Title, string Remark, string Poster)
{
    public string DetailId => DetailIdValue.ValueKind == JsonValueKind.String ? DetailIdValue.GetString() ?? "" : DetailIdValue.ToString();
}
public sealed record FilmLibraryMetadata(IReadOnlyDictionary<string, string> SourceNames,
    IReadOnlyList<FilmAvailableSourceItem> AvailableSources, IReadOnlyDictionary<string, FilmTargetMeta> Targets);

public sealed class FilmSettingRow(string title, JsonElement value, bool manual, string sourceDisplay,
    string lineOrPanDisplay, string detailOrShareDisplay, string seasonDisplay, string failureText)
{
    public string Title { get; } = title;
    public JsonElement Value { get; } = value;
    public bool Manual { get; } = manual;
    public string SourceDisplay { get; } = sourceDisplay;
    public string LineOrPanDisplay { get; } = lineOrPanDisplay;
    public string DetailOrShareDisplay { get; } = detailOrShareDisplay;
    public string SeasonDisplay { get; } = seasonDisplay;
    public string FailureText { get; } = failureText;
    public string TargetId => FilmJson.Text(Value, "targetId");
    public bool Enabled => FilmJson.Bool(Value, "enabled");
    public bool AutoDisable => FilmJson.Bool(Value, "autoDisable");
    public string AutoDisableText => AutoDisable ? "开启" : "关闭";
    public string Source => SourceDisplay;
    public string Pan => LineOrPanDisplay;
    public string DetailId => DetailOrShareDisplay;
    public string Season => SeasonDisplay;
    public string State => $"{StateText} · {FailureText}";
    public int FailureCount => FilmJson.Integer(Value, "failureCount") ?? 0;
    public string StateText => Enabled ? "已启用" : "已停用";
}

public sealed class FilmSettingGroup : INotifyPropertyChanged
{
    public FilmSettingGroup(string id, string title, string poster, string subtitle) =>
        (Id, Title, Poster, Subtitle) = (id, title, poster, subtitle);
    public string Id { get; }
    public string Title { get; private set; }
    public string Poster { get; private set; }
    public string Subtitle { get; private set; }
    public ObservableCollection<FilmSettingRow> Rows { get; } = [];
    public string CountText => Manual ? $"已配置 {Rows.Count} 条" : $"已禁用 {Rows.Count} 条";
    internal bool Manual { get; set; }
    internal void ApplyFrom(FilmSettingGroup value)
    {
        if (Title != value.Title) { Title = value.Title; PropertyChanged?.Invoke(this, new(nameof(Title))); }
        if (Poster != value.Poster) { Poster = value.Poster; PropertyChanged?.Invoke(this, new(nameof(Poster))); }
        if (Subtitle != value.Subtitle) { Subtitle = value.Subtitle; PropertyChanged?.Invoke(this, new(nameof(Subtitle))); }
        Manual = value.Manual;
        SetRows(value.Rows.ToArray());
    }
    internal void SetRows(IReadOnlyList<FilmSettingRow> values)
    {
        for (int i = 0; i < values.Count; i++)
        {
            int index = -1;
            for (int j = i; j < Rows.Count; j++) if (Rows[j].Value.GetRawText() == values[i].Value.GetRawText()) { index = j; break; }
            if (index < 0) Rows.Insert(i, values[i]);
            else { if (index != i) Rows.Move(index, i); if (!Equals(Rows[i], values[i])) Rows[i] = values[i]; }
        }
        while (Rows.Count > values.Count) Rows.RemoveAt(Rows.Count - 1);
        PropertyChanged?.Invoke(this, new(nameof(CountText)));
    }
    public event PropertyChangedEventHandler? PropertyChanged;
}

internal static class FilmSettingsLogic
{
    internal static IReadOnlyList<FilmSettingsView.MetadataRoute> DoubanDataRoutes { get; } =
    [
        new("direct", "无", FilmMetadataSettingsStore.DoubanDefaults.ApiBase),
        new("cors", "Cors Proxy By Zwei", FilmMetadataSettingsStore.DoubanDefaults.ApiBase, "https://ciao-cors.is-an.org/"),
        new("cdn-tx", "豆瓣 CDN By CMLiussss（腾讯云）", "https://m.douban.cmliussss.net"),
        new("cdn-ali", "豆瓣 CDN By CMLiussss（阿里云）", "https://m.douban.cmliussss.com"),
        new("custom", "自定义代理", FilmMetadataSettingsStore.DoubanDefaults.ApiBase)
    ];

    internal static IReadOnlyList<FilmSettingsView.MetadataRoute> DoubanImageRoutes { get; } =
    [
        new("direct", "无", FilmMetadataSettingsStore.DoubanDefaults.ImageBase),
        new("cdn-tx", "豆瓣 CDN By CMLiussss（腾讯云）", "https://img.doubanio.cmliussss.net"),
        new("cdn-ali", "豆瓣 CDN By CMLiussss（阿里云）", "https://img.doubanio.cmliussss.com"),
        new("custom", "自定义代理", FilmMetadataSettingsStore.DoubanDefaults.ImageBase)
    ];

    internal static string FormatPanLabel(string value)
    {
        string trimmed = value.Trim();
        if (trimmed.Length == 0) return "未知";
        return trimmed.ToLowerInvariant() switch
        {
            "yidong" => "移动云盘",
            "tianyi" => "天翼云盘",
            "quark" => "夸克网盘",
            "uc" => "UC 网盘",
            "baidu" => "百度网盘",
            _ => ContainsCjk(trimmed) ? trimmed : "未知"
        };
    }

    internal static bool ContainsCjk(string text)
    {
        foreach (char ch in text)
            if (ch is >= '\u4e00' and <= '\u9fff') return true;
        return false;
    }

    internal static string? LocalizeSourceError(string? raw, string fallback)
    {
        if (string.IsNullOrWhiteSpace(raw)) return null;
        string trimmed = raw.Trim();
        if (FilmPlaybackError.IsCancelled(trimmed)) return null;
        string mapped = FilmPlaybackError.Message(trimmed, "");
        if (mapped.Length > 0) return mapped;
        return ContainsCjk(trimmed) ? trimmed : fallback;
    }

    internal static string FormatProbeOperation(string operation) => operation.Trim().ToLowerInvariant() switch
    {
        "home" => "首页",
        "category" => "分类",
        "search" => "搜索",
        "detail" => "详情",
        "play" => "播放",
        _ => "检测"
    };

    internal static string FormatOptionLabel(string id) => id switch
    {
        "quality" => "画质",
        "pan" => "网盘",
        "keyword" => "关键词",
        _ => FormatPanLabel(id)
    };

    internal static FilmLibraryMetadata ParseLibraryMetadata(JsonElement library)
    {
        var names = new Dictionary<string, string>(StringComparer.Ordinal);
        var namesValue = FilmJson.Member(library, "sourceNames");
        if (namesValue.ValueKind == JsonValueKind.Object)
            foreach (var item in namesValue.EnumerateObject()) if (item.Value.ValueKind == JsonValueKind.String) names[item.Name] = item.Value.GetString() ?? "";
        var sources = FilmJson.Array(library, "availableSources").Select(item => new FilmAvailableSourceItem(
            FilmJson.Text(item, "sourceKey"), FilmJson.Text(item, "installationId"), FilmJson.Text(item, "siteId"),
            FilmJson.Text(item, "name"), FilmJson.Bool(item, "enabled"), FilmJson.Bool(item, "searchable"), FilmJson.Bool(item, "live"))).ToArray();
        var targets = new Dictionary<string, FilmTargetMeta>(StringComparer.Ordinal);
        var targetValue = FilmJson.Member(library, "targets");
        if (targetValue.ValueKind == JsonValueKind.Object)
            foreach (var item in targetValue.EnumerateObject())
            {
                var value = item.Value;
                var tmdb = FilmJson.Member(value, "tmdb");
                targets[item.Name] = new(item.Name, FilmJson.Text(value, "title"), FilmJson.Text(value, "poster"),
                    FilmJson.Text(value, "kind") is { Length: > 0 } kind ? kind : null,
                    FilmJson.Integer(value, "year"), FilmJson.Text(tmdb, "kind") is { Length: > 0 } tk ? tk : null,
                    FilmJson.Integer(tmdb, "id"));
            }
        return new(names, sources, targets);
    }

    internal static FilmSettingRow[] ReadLibraryRows(JsonElement library, string field, FilmLibraryMetadata metadata)
    {
        if (FilmJson.Member(library, field).ValueKind != JsonValueKind.Array) throw new FilmPlaybackException("INVALID_RESPONSE");
        bool manual = field == "manual";
        return FilmJson.Array(library, field).Select(value =>
        {
            string targetId = FilmJson.Text(value, "targetId");
            metadata.Targets.TryGetValue(targetId, out var target);
            string title = target?.Title ?? FilmJson.Text(value, "title");
            if (title.Length == 0) title = targetId.StartsWith("work:", StringComparison.Ordinal) ? targetId[5..] : targetId;
            string sourceKey = FilmJson.Text(value, "sourceKey");
            string provider = FilmJson.Text(value, "provider");
            string shareUrl = FilmJson.Text(FilmJson.Member(value, "share"), "url");
            bool share = manual && shareUrl.Length > 0;
            string source = share ? ProviderLabel(provider) : metadata.SourceNames.GetValueOrDefault(sourceKey, "已移除站点");
            string lineIdValue = IdentifierText(FilmJson.Member(value, "lineId"));
            string detailIdValue = IdentifierText(FilmJson.Member(value, "detailId"));
            string line = manual ? (share ? ProviderLabel(provider) : "站点全线路") :
                (lineIdValue.Length > 0 ? ReadableLine(lineIdValue) : "全部线路");
            string detail = share ? FilmShareLinkParser.ShortIdentity(shareUrl) : detailIdValue;
            string season = FilmJson.Integer(value, "seasonHint") is { } number ? $"第 {number} 季" : "—";
            int failure = FilmJson.Integer(value, "failureCount") ?? 0;
            return new FilmSettingRow(title, value.Clone(), manual, source, line, detail, season, $"失败 {failure} 次");
        }).ToArray();
    }

    internal static FilmSettingGroup[] GroupLibraryRows(IEnumerable<FilmSettingRow> values, FilmLibraryMetadata metadata, bool manual) =>
        values.GroupBy(row => row.TargetId, StringComparer.Ordinal).Select(group =>
        {
            string id = group.Key;
            metadata.Targets.TryGetValue(id, out var target);
            var rows = group.ToArray();
            var value = target ?? new FilmTargetMeta(id, rows[0].Title, "", null, null, null, null);
            var result = new FilmSettingGroup(id, value.Title, value.Poster,
                value.Year is { } year ? $"{year} · {value.Kind}" : value.Kind ?? "") { Manual = manual };
            result.SetRows(rows);
            return result;
        }).ToArray();

    private static string IdentifierText(JsonElement value) => value.ValueKind switch
    { JsonValueKind.String => value.GetString() ?? "", JsonValueKind.Number => value.ToString(), _ => "" };
    private static string ProviderLabel(string provider) => provider switch
    { "baidu" => "百度网盘", "quark" => "夸克网盘", "uc" => "UC网盘", "tianyi" => "天翼云盘", "yidong" => "移动云盘", _ => "网盘分享" };
    private static string ReadableLine(string line) => line switch
    { "baidu" or "Baidu" => "百度网盘", "quark" or "Quark" => "夸克网盘", "uc" or "UC" => "UC网盘", "tianyi" => "天翼云盘", "yidong" => "移动云盘", _ => line };

    internal static string[] ParseKeywords(string value) =>
        value.Split([',', '，']).Select(word => word.Trim()).Where(word => word.Length > 0).ToArray();

    internal static (FilmPreferences Next, string Field) BuildRestorePreferences(FilmPreferences current, string group)
    {
        var defaults = FilmPreferences.Defaults;
        return group switch
        {
            "rule" => (current with { RuleOrder = defaults.RuleOrder }, "ruleOrder"),
            "pan" => (current with { PanOrder = defaults.PanOrder }, "panOrder"),
            "keywords" => (current with { Keywords = defaults.Keywords }, "keywords"),
            _ => (current with { SiteCleanKeywords = defaults.SiteCleanKeywords }, "siteCleanKeywords")
        };
    }

    internal static string ResolveDoubanDataRouteId(FilmDoubanSettings value) =>
        value.SearchBase == FilmMetadataSettingsStore.DoubanDefaults.SearchBase
            ? DoubanDataRoutes.FirstOrDefault(route => route.Id != "custom" &&
                route.Base == value.ApiBase && route.Proxy == value.ApiProxy)?.Id ?? "custom"
            : "custom";

    internal static string ResolveDoubanImageRouteId(FilmDoubanSettings value) =>
        DoubanImageRoutes.FirstOrDefault(route => route.Id != "custom" &&
            route.Base == value.ImageBase && route.Proxy == value.ImageProxy)?.Id ?? "custom";

    internal static Dictionary<string, object?> BuildTmdbPatch(string apiBase, string imageBase,
        string apiToken, string language, string region, bool includeAdult) => new()
        {
            ["apiBase"] = apiBase.Trim(),
            ["imageBase"] = imageBase.Trim(),
            ["apiKey"] = apiToken,
            ["language"] = language,
            ["region"] = region,
            ["includeAdult"] = includeAdult
        };

    internal static Dictionary<string, object?> BuildDoubanPatch(FilmDoubanSettings? saved,
        FilmSettingsView.MetadataRoute? dataRoute, string customDataProxy,
        FilmSettingsView.MetadataRoute? imageRoute, string customImageProxy, string cookie)
    {
        var data = dataRoute ?? DoubanDataRoutes[0];
        var image = imageRoute ?? DoubanImageRoutes[0];
        var defaults = FilmMetadataSettingsStore.DoubanDefaults;
        string apiBase = data.Id == "custom"
            ? (saved?.ApiBase is { Length: > 0 } existingApi ? existingApi : defaults.ApiBase)
            : data.Base;
        string searchBase = data.Id == "custom"
            ? (saved?.SearchBase is { Length: > 0 } existingSearch ? existingSearch : defaults.SearchBase)
            : defaults.SearchBase;
        string imageBase = image.Id == "custom"
            ? (saved?.ImageBase is { Length: > 0 } existingImage ? existingImage : defaults.ImageBase)
            : image.Base;
        return new()
        {
            ["apiBase"] = apiBase,
            ["searchBase"] = searchBase,
            ["apiProxy"] = data.Id == "custom" ? customDataProxy.Trim() : data.Proxy,
            ["imageBase"] = imageBase,
            ["imageProxy"] = image.Id == "custom" ? customImageProxy.Trim() : image.Proxy,
            ["cookie"] = cookie
        };
    }

    internal static FilmVideoOptions ApplyVideoOption(FilmVideoOptions current, string option, bool enabled) => option switch
    {
        "enabled" => current with { Enabled = enabled },
        "home" => current with { HomeVisible = enabled },
        "search" => current with { SearchEnabled = enabled },
        _ => throw new InvalidOperationException("未知视频源选项")
    };

    internal static bool TryResolveVideoOrder(IReadOnlyList<string> order,
        IReadOnlyDictionary<string, FilmSourceKey> byId, out FilmSourceKey[] resolved)
    {
        resolved = [];
        if (order.Count != byId.Count || order.Distinct(StringComparer.Ordinal).Count() != byId.Count ||
            order.Any(id => !byId.ContainsKey(id)))
            return false;
        resolved = order.Select(id => byId[id]).ToArray();
        return true;
    }
}

public abstract class FilmSettingsSourceRow : INotifyPropertyChanged
{
    private bool selected;
    private bool updating, restarting;
    public bool Selected { get => selected; set { if (selected == value) return; selected = value; Changed(); } }
    public bool IsUpdating { get => updating; private set { if (updating == value) return; updating = value; Changed(); } }
    public bool IsRestarting { get => restarting; private set { if (restarting == value) return; restarting = value; Changed(); } }
    internal void SetUpdating(bool value) => IsUpdating = value;
    internal void SetRestarting(bool value) => IsRestarting = value;
    public event PropertyChangedEventHandler? PropertyChanged;
    protected void Changed([CallerMemberName] string? name = null) => PropertyChanged?.Invoke(this, new(name));
}

public sealed class FilmSettingsCatRow(FilmCatSource source) : FilmSettingsSourceRow
{
    public FilmCatSource Source { get; private set; } = source;
    public string Name => Source.Name;
    public bool Enabled => Source.Enabled;
    public bool CanRestart => Source.CanRestart;
    public string TypeText => Source.SourceType switch { "local" => "本地", "network" => "网络", _ => "未知" };
    public string StateText => Source.State switch
    {
        "ready" => "正常", "starting" => "启动中", "stopping" => "停止中",
        "error" or "failed" => "运行失败", "stopped" or "idle" => Source.Enabled ? "未运行" : "已停用",
        "disabled" => "已停用", _ => "未知状态"
    };
    public ManagementStatusTone StateTone => Source.State switch
    {
        "ready" => ManagementStatusTone.Success,
        "starting" or "stopping" => ManagementStatusTone.Info,
        "error" or "failed" => ManagementStatusTone.Failure,
        _ => ManagementStatusTone.Neutral
    };
    public string ModifiedText => Source.ModifiedAt is { } timestamp
        ? DateTimeOffset.FromUnixTimeMilliseconds(timestamp).ToLocalTime().ToString("yyyy-MM-dd\nHH:mm", CultureInfo.CurrentCulture) : "—";
    public string UpdateText => Source.UpdateState switch
    {
        "updated" or "success" => "成功", "unchanged" or "current" => "无变化",
        "checking" or "updating" => "更新中", "failed" or "error" => "失败",
        "" or "idle" or "none" or "never" => "—", _ => "未知状态"
    };
    public ManagementStatusTone UpdateTone => Source.UpdateState switch
    {
        "updated" or "success" => ManagementStatusTone.Success,
        "checking" or "updating" => ManagementStatusTone.Info,
        "failed" or "error" => ManagementStatusTone.Failure,
        _ => ManagementStatusTone.Neutral
    };
    public string? ErrorText => FilmSettingsLogic.LocalizeSourceError(Source.Error, "操作失败");
    public string? UpdateErrorText => FilmSettingsLogic.LocalizeSourceError(Source.UpdateError, "更新失败");
    public string ErrorHelpText => ErrorText ?? "";
    public string UpdateErrorHelpText => UpdateErrorText ?? "";
    public string StateAccessibleName => $"猫源状态 {Name}";
    public string EnabledAccessibleName => $"启用猫源 {Name}";
    public string UpdateAccessibleName => $"猫源更新状态 {Name}";
    public string EditAccessibleName => $"编辑猫源 {Name}";
    public string UpdateActionAccessibleName => $"更新猫源 {Name}";
    public string RestartAccessibleName => $"重启猫源 {Name}";
    public string DeleteAccessibleName => $"删除猫源 {Name}";
    public void Update(FilmCatSource source)
    {
        Source = source;
        foreach (var name in new[] { nameof(Source), nameof(Name), nameof(Enabled), nameof(CanRestart), nameof(TypeText), nameof(StateText), nameof(StateTone), nameof(ModifiedText), nameof(UpdateText), nameof(UpdateTone), nameof(ErrorText), nameof(UpdateErrorText), nameof(ErrorHelpText), nameof(UpdateErrorHelpText), nameof(StateAccessibleName), nameof(EnabledAccessibleName), nameof(UpdateAccessibleName), nameof(EditAccessibleName), nameof(UpdateActionAccessibleName), nameof(RestartAccessibleName), nameof(DeleteAccessibleName) }) Changed(name);
    }
}

public sealed class FilmSettingsVideoRow(FilmVideoSource source, bool canDetect) : FilmSettingsSourceRow
{
    public FilmVideoSource Source { get; private set; } = source;
    public string Name => Source.Name;
    public bool IsBuiltin => Source.IsBuiltin;
    public bool CanToggleHome => Enabled;
    public bool CanToggleSearch => Source.SupportsSearch && Enabled;
    public bool CanToggleAggregate => Source.AllowsAggregateImages;
    public bool CanManageCat => !IsBuiltin;
    public bool Enabled => Source.Options.Enabled;
    public bool HomeVisible => Source.Options.HomeVisible;
    public bool SearchEnabled => Source.Options.SearchEnabled;
    public bool AggregateImages => Source.Options.AggregateImages;
    public bool CanDetect { get; private set; } = !source.IsBuiltin && canDetect;
    public bool Detecting { get; private set; }
    public string StateText => IsBuiltin ? "内置" : Detecting ? "检测中" : Source.Detection?.Result switch
    {
        "valid" => "通过", "search_error" => "搜索异常", "category_error" => "分类异常",
        "invalid" => "失效", "skipped" => "跳过", null => "未检测", _ => "未知状态"
    };
    public ManagementStatusTone StateTone => IsBuiltin ? ManagementStatusTone.Neutral : Detecting ? ManagementStatusTone.Info : Source.Detection?.Result switch
    {
        "valid" => ManagementStatusTone.Success,
        "invalid" => ManagementStatusTone.Failure,
        "search_error" or "category_error" => ManagementStatusTone.Warning,
        _ => ManagementStatusTone.Neutral
    };
    public bool HasDetection => !Detecting && Source.Detection is not null;
    public string Diagnostics => Source.Detection is { } detection
        ? string.Join("\n", new[] { StateText, DateTimeOffset.FromUnixTimeMilliseconds(detection.CheckedAt).ToLocalTime().ToString("g") }
            .Concat(detection.Steps.Select(step =>
            {
                var status = step.State switch
                {
                    "success" => "通过", "failed" => "失败", "empty" => "无结果", "unsupported" => "不支持", _ => step.State
                };
                var error = FilmSettingsLogic.LocalizeSourceError(step.Error, "检测失败");
                return $"{FilmSettingsLogic.FormatProbeOperation(step.Operation)}：{status}" + (error is null ? "" : $"（{error}）");
            })))
        : "";
    public string AggregateAccessibleName => $"聚合图片 {Name}";
    public string StateAccessibleName => $"检测状态 {Name}";
    public string EnabledAccessibleName => $"启用视频源 {Name}";
    public string HomeAccessibleName => $"首页显示 {Name}";
    public string SearchAccessibleName => $"搜索启用 {Name}";
    public string DetectAccessibleName => $"检测视频源 {Name}";
    public string DeleteAccessibleName => $"删除视频源 {Name}";
    public string MoreAccessibleName => $"视频源更多操作 {Name}";
    public void SetDetecting(bool detecting)
    {
        Detecting = detecting;
        Changed(nameof(Detecting)); Changed(nameof(StateText)); Changed(nameof(StateTone)); Changed(nameof(HasDetection));
    }
    public void Update(FilmVideoSource source, bool canDetect)
    {
        Source = source; CanDetect = !source.IsBuiltin && canDetect; Changed(nameof(Source)); Changed(nameof(Name)); Changed(nameof(Enabled)); Changed(nameof(HomeVisible)); Changed(nameof(SearchEnabled)); Changed(nameof(CanToggleHome)); Changed(nameof(CanToggleSearch)); Changed(nameof(CanToggleAggregate)); Changed(nameof(AggregateAccessibleName)); Changed(nameof(AggregateImages)); Changed(nameof(CanDetect)); Changed(nameof(StateText)); Changed(nameof(StateTone)); Changed(nameof(HasDetection)); Changed(nameof(Diagnostics));
    }
}
