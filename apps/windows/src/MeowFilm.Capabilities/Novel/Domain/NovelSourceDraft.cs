using System.IO;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace MeowFilm.Capabilities;

/// <summary>Page-local form state, not a second source repository.</summary>
internal sealed partial class NovelSourceDraft
{
    internal string Protocol { get; }
    internal bool HasInput { get; private set; }
    private JsonObject original;
    private readonly Dictionary<string, string> edits = [];
    internal NovelSourceTab[] Tabs => TabsFor(Protocol);
    internal NovelSourceDraft(string protocol, string? definition = null)
    {
        Protocol = protocol;
        original = definition is null ? new JsonObject { ["bookSourceName"] = "新建书源", ["bookSourceType"] = 0, ["enabledCookieJar"] = true,
            ["enabledExplore"] = true, ["enabledSearch"] = true, ["enabled"] = true } : JsonNode.Parse(definition) switch
            { JsonObject value => value, JsonValue value when protocol == "qysg" && value.TryGetValue<string>(out _) => new() { ["html"] = value.DeepClone() }, _ => throw new InvalidDataException() };
        if (definition is null) original[protocol == "legado" ? "ruleSearch" : "html"] =
            protocol == "legado" ? new JsonObject() : JsonValue.Create("");
    }
    private static JsonObject Object(JsonNode? value) => value switch
    {
        JsonObject obj => (JsonObject)obj.DeepClone(),
        JsonValue text when text.TryGetValue<string>(out var json) => ParseObject(json), _ => new()
    };
    private static JsonObject ParseObject(string text) { try { return JsonNode.Parse(text) as JsonObject ?? throw new InvalidDataException("JSON格式无效"); } catch (JsonException error) { throw new InvalidDataException("JSON格式无效", error); } }
    private JsonNode? Original(NovelSourceField field)
    {
        string[] parts = field.Parts;
        if (parts.Length == 1) return original[parts[0]];
        var group = Object(original[parts[0]]);
        return group[parts[1]];
    }
    private static string Text(JsonNode? value) => value is null ? "" : value is JsonValue scalar && scalar.TryGetValue<string>(out var text) ? text : value.ToJsonString();
    private string OriginalText(NovelSourceField field) => field.Kind == NovelSourceFieldKind.Json ? Original(field)?.ToJsonString() ?? "null" : Text(Original(field));
    internal string Text(NovelSourceField field) => edits.TryGetValue(field.Key, out var text) ? text : OriginalText(field);
    internal void Set(NovelSourceField field, string text)
    {
        if (text == Text(field)) return;
        HasInput = true;
        if (text == OriginalText(field)) edits.Remove(field.Key); else edits[field.Key] = text;
    }
    internal void MarkSaved(string definition)
    {
        original = JsonNode.Parse(definition)?.AsObject() ?? throw new InvalidDataException("JSON格式无效");
        edits.Clear(); HasInput = false;
    }
    internal bool Bool(string key, bool fallback = true) { string text = Text(new NovelSourceField(key, key)).Trim().ToLowerInvariant(); return text.Length == 0 ? fallback : text is not ("false" or "0"); }
    internal void SetBool(string key, bool value) => Set(new(key, key, Kind: NovelSourceFieldKind.Bool), value ? "true" : "false");
    internal NovelSourceField[] ExtensionFields
    {
        get
        {
            var known = Tabs.SelectMany(t => t.Fields).Select(f => f.Path).Concat(["bookSourceType", "enabled", "enabledExplore", "enabledSearch", "enabledCookieJar"]).ToHashSet();
            var fields = new List<NovelSourceField>();
            foreach (var (key, value) in original.Where(pair => !known.Contains(pair.Key)))
            {
                if (known.Any(path => path.StartsWith(key + ".", StringComparison.Ordinal)))
                {
                    foreach (var (child, item) in Object(value).Where(pair => !known.Contains(key + "." + pair.Key)))
                    {
                        fields.Add(new(key + "." + child, key + "." + child, 3, Kind(item), [key, child]));
                    }
                }
                else fields.Add(new(key, key, 3, Kind(value), [key]));
            }
            return fields.OrderBy(f => f.Path, StringComparer.Ordinal).ToArray();
        }
    }
    private static NovelSourceFieldKind Kind(JsonNode? value) => value?.GetValueKind() switch
    { JsonValueKind.String => NovelSourceFieldKind.Text, JsonValueKind.Number => NovelSourceFieldKind.Number,
        JsonValueKind.True or JsonValueKind.False => NovelSourceFieldKind.Bool, _ => NovelSourceFieldKind.Json };
    internal string Definition()
    {
        var result = (JsonObject)original.DeepClone();
        var fields = Tabs.SelectMany(t => t.Fields).Concat(ExtensionFields).Concat([
            new("bookSourceType", "内容类型", Kind: NovelSourceFieldKind.Number), new("enabled", "启用", Kind: NovelSourceFieldKind.Bool),
            new("enabledExplore", "发现", Kind: NovelSourceFieldKind.Bool), new("enabledSearch", "搜索", Kind: NovelSourceFieldKind.Bool), new("enabledCookieJar", "CookieJar", Kind: NovelSourceFieldKind.Bool)]);
        foreach (var field in fields)
        {
            if (!edits.TryGetValue(field.Key, out string? text)) continue;
            JsonNode? value = field.Kind switch
            {
                NovelSourceFieldKind.Text => JsonValue.Create(text),
                NovelSourceFieldKind.Number when double.TryParse(text, System.Globalization.NumberStyles.Float, System.Globalization.CultureInfo.InvariantCulture, out double number) && double.IsFinite(number) => JsonValue.Create(number),
                NovelSourceFieldKind.Bool when text is "true" or "false" => JsonValue.Create(text == "true"),
                NovelSourceFieldKind.Json => JsonNode.Parse(text), _ => throw new InvalidDataException(field.Label + "格式无效")
            };
            string[] parts = field.Parts;
            if (parts.Length == 1) result[parts[0]] = value;
            else
            {
                var group = Object(result[parts[0]]);
                group[parts[1]] = value;
                result[parts[0]] = group;
            }
        }
        foreach (string key in new[] { "bookSourceName", "bookSourceUrl" })
        {
            string value = Text(result[key]).Trim();
            if (value.Length == 0) throw new InvalidDataException(key == "bookSourceName" ? "请填写源名称" : "请填写源 URL");
            result[key] = value;
        }
        return result.ToJsonString();
    }
}

internal static class NovelGroups
{
    internal static string[] Split(string text) => text.Split(['，', ',', ';', '；', '\n'], StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries).Distinct().Order(StringComparer.CurrentCulture).ToArray();
    internal static string Replacing(string text, string old, string? next) => string.Join(',', Split(text).Where(g => g != old).Concat(next is null ? [] : Split(next)).Distinct().Order(StringComparer.CurrentCulture));
}


internal enum NovelSourceFieldKind { Text, Number, Bool, Json }
internal sealed record NovelSourceField(string Path, string Label, int Rows = 1, NovelSourceFieldKind Kind = NovelSourceFieldKind.Text, string[]? Components = null, bool IsRequired = false)
{
    internal string[] Parts => Components ?? Path.Split('.');
    internal string Key => string.Concat(Parts.Select(part => part.Length + ":" + part));
}
internal sealed record NovelSourceTab(string Title, NovelSourceField[] Fields);
internal sealed partial class NovelSourceDraft
{
    internal static string Title(string protocol) => protocol switch { "legado" => "阅读源", "qysg" => "轻悦时光", _ => protocol };
    internal static readonly NovelSourceTab[] Legado = [
        new("基本", [
            new("bookSourceUrl", "源 URL（sourceUrl）", 1, NovelSourceFieldKind.Text, IsRequired: true),
            new("bookSourceName", "源名称（sourceName）", 1, NovelSourceFieldKind.Text, IsRequired: true),
            new("bookSourceGroup", "源分组（sourceGroup）", 1, NovelSourceFieldKind.Text),
            new("bookSourceComment", "源注释（sourceComment）", 4, NovelSourceFieldKind.Text),
            new("loginUrl", "登录 URL(loginUrl)", 1, NovelSourceFieldKind.Text),
            new("loginUi", "登录 UI（loginUi）", 1, NovelSourceFieldKind.Text),
            new("loginCheckJs", "登录检查 JS（loginCheckJs）", 1, NovelSourceFieldKind.Text),
            new("coverDecodeJs", "封面解密（coverDecodeJs）", 1, NovelSourceFieldKind.Text),
            new("bookUrlPattern", "书籍 URL 正则（bookUrlPattern）", 1, NovelSourceFieldKind.Text),
            new("header", "请求头（header）", 3, NovelSourceFieldKind.Text),
            new("variableComment", "变量说明(variableComment)", 3, NovelSourceFieldKind.Text),
            new("concurrentRate", "并发率（concurrentRate）", 1, NovelSourceFieldKind.Text),
            new("jsLib", "jsLib", 3, NovelSourceFieldKind.Text),
        ]),
        new("搜索", [
            new("searchUrl", "搜索地址（url）", 4, NovelSourceFieldKind.Text),
            new("ruleSearch.checkKeyWord", "校验关键字（checkKeyWord）", 1, NovelSourceFieldKind.Text),
            new("ruleSearch.bookList", "书籍列表规则（bookList）", 8, NovelSourceFieldKind.Text),
            new("ruleSearch.name", "书名规则（name）", 1, NovelSourceFieldKind.Text),
            new("ruleSearch.author", "作者规则（author）", 1, NovelSourceFieldKind.Text),
            new("ruleSearch.kind", "分类规则（kind）", 1, NovelSourceFieldKind.Text),
            new("ruleSearch.wordCount", "字数规则（wordCount）", 1, NovelSourceFieldKind.Text),
            new("ruleSearch.lastChapter", "最新章节规则（lastChapter）", 1, NovelSourceFieldKind.Text),
            new("ruleSearch.intro", "简介规则（intro）", 1, NovelSourceFieldKind.Text),
            new("ruleSearch.coverUrl", "封面规则（coverUrl）", 1, NovelSourceFieldKind.Text),
            new("ruleSearch.bookUrl", "详情页 URL 规则（bookUrl）", 1, NovelSourceFieldKind.Text),
        ]),
        new("发现", [
            new("exploreUrl", "发现地址规则（url）", 12, NovelSourceFieldKind.Text),
            new("ruleExplore.bookList", "书籍列表规则（bookList）", 1, NovelSourceFieldKind.Text),
            new("ruleExplore.name", "书名规则（name）", 1, NovelSourceFieldKind.Text),
            new("ruleExplore.author", "作者规则（author）", 1, NovelSourceFieldKind.Text),
            new("ruleExplore.kind", "分类规则（kind）", 1, NovelSourceFieldKind.Text),
            new("ruleExplore.wordCount", "字数规则（wordCount）", 1, NovelSourceFieldKind.Text),
            new("ruleExplore.lastChapter", "最新章节规则（lastChapter）", 1, NovelSourceFieldKind.Text),
            new("ruleExplore.intro", "简介规则（intro）", 1, NovelSourceFieldKind.Text),
            new("ruleExplore.coverUrl", "封面规则（coverUrl）", 1, NovelSourceFieldKind.Text),
            new("ruleExplore.bookUrl", "详情页 URL 规则（bookUrl）", 1, NovelSourceFieldKind.Text),
        ]),
        new("详情", [
            new("ruleBookInfo.init", "预处理规则（bookInfoInit）", 3, NovelSourceFieldKind.Text),
            new("ruleBookInfo.name", "书名规则（name）", 1, NovelSourceFieldKind.Text),
            new("ruleBookInfo.author", "作者规则（author）", 1, NovelSourceFieldKind.Text),
            new("ruleBookInfo.kind", "分类规则（kind）", 3, NovelSourceFieldKind.Text),
            new("ruleBookInfo.wordCount", "字数规则（wordCount）", 1, NovelSourceFieldKind.Text),
            new("ruleBookInfo.lastChapter", "最新章节规则（lastChapter）", 1, NovelSourceFieldKind.Text),
            new("ruleBookInfo.intro", "简介规则（intro）", 1, NovelSourceFieldKind.Text),
            new("ruleBookInfo.coverUrl", "封面规则（coverUrl）", 1, NovelSourceFieldKind.Text),
            new("ruleBookInfo.tocUrl", "目录 URL 规则（tocUrl）", 1, NovelSourceFieldKind.Text),
            new("ruleBookInfo.canReName", "允许修改书名作者（canReName）", 1, NovelSourceFieldKind.Text),
            new("ruleBookInfo.downloadUrls", "下载URL规则(downloadUrls)", 1, NovelSourceFieldKind.Text),
        ]),
        new("目录", [
            new("ruleToc.preUpdateJs", "更新之前 JS（preUpdateJs）", 3, NovelSourceFieldKind.Text),
            new("ruleToc.chapterList", "目录列表规则（chapterList）", 1, NovelSourceFieldKind.Text),
            new("ruleToc.chapterName", "章节名称规则（ChapterName）", 1, NovelSourceFieldKind.Text),
            new("ruleToc.chapterUrl", "章节 URL 规则（chapterUrl）", 4, NovelSourceFieldKind.Text),
            new("ruleToc.formatJs", "格式化规则(formatJs)", 3, NovelSourceFieldKind.Text),
            new("ruleToc.isVolume", "Volume 标识（isVolume）", 1, NovelSourceFieldKind.Text),
            new("ruleToc.updateTime", "更新时间（ChapterInfo）", 1, NovelSourceFieldKind.Text),
            new("ruleToc.isVip", "VIP 标识（isVip）", 1, NovelSourceFieldKind.Text),
            new("ruleToc.isPay", "购买标识（isPay）", 1, NovelSourceFieldKind.Text),
            new("ruleToc.nextTocUrl", "目录下一页规则（nextTocUrl）", 1, NovelSourceFieldKind.Text),
        ]),
        new("正文", [
            new("ruleContent.content", "正文规则（content）", 1, NovelSourceFieldKind.Text),
            new("ruleContent.title", "章节名称规则（ChapterName）", 1, NovelSourceFieldKind.Text),
            new("ruleContent.nextContentUrl", "正文下一页 URL 规则（nextContentUrl）", 1, NovelSourceFieldKind.Text),
            new("ruleContent.webJs", "WebView JS（webJs）", 3, NovelSourceFieldKind.Text),
            new("ruleContent.sourceRegex", "资源正则（sourceRegex）", 3, NovelSourceFieldKind.Text),
            new("ruleContent.replaceRegex", "替换规则（replaceRegex）", 3, NovelSourceFieldKind.Text),
            new("ruleContent.imageStyle", "图片样式（imageStyle）", 3, NovelSourceFieldKind.Text),
            new("ruleContent.imageDecode", "图片解密（imageDecode）", 3, NovelSourceFieldKind.Text),
            new("ruleContent.payAction", "购买操作（payAction）", 3, NovelSourceFieldKind.Text),
        ]),
    ];
    internal static readonly NovelSourceTab[] Qysg = [
        new("基本", [
            new("bookSourceUrl", "源 URL（bookSourceUrl）", 1, NovelSourceFieldKind.Text, IsRequired: true),
            new("bookSourceName", "源名称（bookSourceName）", 1, NovelSourceFieldKind.Text, IsRequired: true),
            new("bookSourceGroup", "源分组（bookSourceGroup）", 1, NovelSourceFieldKind.Text),
            new("bookSourceComment", "源注释（bookSourceComment）", 4, NovelSourceFieldKind.Text),
            new("customOrder", "排序（customOrder）", 1, NovelSourceFieldKind.Number),
        ]),
        new("定义", [
            new("html", "HTML／脚本或远程候选地址（html）", 20, NovelSourceFieldKind.Text),
        ]),
        new("登录与请求", [
            new("login", "支持登录（login）", 1, NovelSourceFieldKind.Bool),
            new("header", "请求头（header）", 4, NovelSourceFieldKind.Text),
        ]),
    ];
    internal static NovelSourceTab[] TabsFor(string protocol) => protocol switch { "legado" => Legado, "qysg" => Qysg, _ => throw new InvalidDataException("不支持的书源协议") };
}
