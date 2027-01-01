using System.IO;
using System.Text.Json;
using System.ComponentModel;
using System.Text.Json.Serialization;

namespace MeowFilm.Capabilities;

public sealed record NovelSourceProbeStep(string Operation, string State, string? Error);
public sealed record NovelSourceDetection(string Result, long CheckedAt, IReadOnlyList<NovelSourceProbeStep> Steps);

public sealed record NovelSource(string InstallationId, long Revision, string Name, string SourceUrl,
    string Group, double Order, bool Enabled, bool EnabledExplore, bool EnabledSearch, string Protocol, string[] Actions,
    string? ErrorCode = null, double Weight = 0, double LastUpdateTime = 0,
    double RespondTime = 180000, bool HasExplore = false, NovelSourceDetection? Detection = null)
{
    public bool HasSearch => Actions.Contains("search");
    public bool CanSearch => Enabled && EnabledSearch && HasSearch;
    public bool CanExplore => Enabled && EnabledExplore && Actions.Contains("exploreKinds") && Actions.Contains("explore");
    public override string ToString() => Name;
}
public sealed record NovelAnchor(string ChapterUrl = "", string ChapterTitle = "", int ChapterIndex = 0,
    int BlockIndex = 0, int Utf16Offset = 0, double Ratio = 0, double SublineRatio = 0, bool InTitleZone = false);
[JsonConverter(typeof(NovelBlockConverter))]
public sealed record NovelBlock(string Type, string Text = "", string Src = "", string Alt = "");
public static class NovelContent
{
    public static bool HasValidContent(IReadOnlyList<NovelBlock> blocks) => blocks.Any(block => (block.Type == "text" && !string.IsNullOrWhiteSpace(block.Text)) || (block.Type == "image" && !string.IsNullOrWhiteSpace(block.Src)));
}
public sealed record NovelChapter(string Name, string ChapterUrl, int Index, bool IsVip = false,
    bool IsPay = false, bool IsVolume = false, JsonElement? Variable = null)
{
    // Keep the runtime's public chapter context (including rule-specific fields) at the
    // same JSON level. It is invocation data, not a native copy of the source definition.
    [JsonExtensionData]
    public Dictionary<string, JsonElement>? Data { get; init; }
    internal NovelChapter Update(JsonElement response)
    {
        var value = System.Text.Json.Nodes.JsonNode.Parse(NovelJson.Value(this).GetRawText())!.AsObject();
        foreach (var property in response.EnumerateObject())
        {
            if (property.Name == "chapterUrl" &&
                (property.Value.ValueKind == JsonValueKind.Null ||
                 (property.Value.ValueKind == JsonValueKind.String && string.IsNullOrEmpty(property.Value.GetString()))))
                continue;
            value[property.Name] = System.Text.Json.Nodes.JsonNode.Parse(property.Value.GetRawText());
        }
        return NovelJson.Decode<NovelChapter>(JsonSerializer.SerializeToElement(value, NovelJson.Options));
    }
    internal bool ContentEquals(NovelChapter? other) =>
        other is not null &&
        (ReferenceEquals(this, other) ||
         (Index == other.Index &&
          IsVip == other.IsVip &&
          IsPay == other.IsPay &&
          IsVolume == other.IsVolume &&
          string.Equals(Name, other.Name, StringComparison.Ordinal) &&
          string.Equals(ChapterUrl, other.ChapterUrl, StringComparison.Ordinal) &&
          NovelJson.NullableElementEquals(Variable, other.Variable) &&
          NovelJson.ExtensionDataEquals(Data, other.Data)));
    public override string ToString() => (IsVip && !IsPay ? "付费 · " : "") + Name;
}
public sealed record NovelBook(string InstallationId, long Revision, string BookUrl, string Name,
    string Author = "", string CoverUrl = "", string Intro = "", string TocUrl = "",
    string LatestChapterTitle = "", [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingDefault)] JsonElement Data = default)
{
    [JsonIgnore]
    public string SourceIdentity => InstallationId + "\n" + BookUrl;
    [JsonIgnore]
    public JsonElement? Variable => Data.ValueKind == JsonValueKind.Object && Data.TryGetProperty("variable", out var value)
        ? value : null;
    internal NovelBook WithoutTransientTocHtml()
    {
        if (Data.ValueKind != JsonValueKind.Object || !Data.TryGetProperty("tocHtml", out _)) return this;
        var data = System.Text.Json.Nodes.JsonNode.Parse(Data.GetRawText())!.AsObject();
        data.Remove("tocHtml");
        return this with { Data = JsonSerializer.SerializeToElement(data, NovelJson.Options) };
    }

    internal bool ContentEquals(NovelBook? other) =>
        other is not null &&
        (ReferenceEquals(this, other) ||
         (Revision == other.Revision &&
          string.Equals(InstallationId, other.InstallationId, StringComparison.Ordinal) &&
          string.Equals(BookUrl, other.BookUrl, StringComparison.Ordinal) &&
          string.Equals(Name, other.Name, StringComparison.Ordinal) &&
          string.Equals(Author, other.Author, StringComparison.Ordinal) &&
          string.Equals(CoverUrl, other.CoverUrl, StringComparison.Ordinal) &&
          string.Equals(Intro, other.Intro, StringComparison.Ordinal) &&
          string.Equals(TocUrl, other.TocUrl, StringComparison.Ordinal) &&
          string.Equals(LatestChapterTitle, other.LatestChapterTitle, StringComparison.Ordinal) &&
          NovelJson.ElementEquals(Data, other.Data)));
    public NovelBook WithVariable(JsonElement? variable)
    {
        var data = Data.ValueKind == JsonValueKind.Object
            ? System.Text.Json.Nodes.JsonNode.Parse(Data.GetRawText())!.AsObject() : new System.Text.Json.Nodes.JsonObject();
        data["variable"] = variable is { ValueKind: not JsonValueKind.Undefined } value
            ? System.Text.Json.Nodes.JsonNode.Parse(value.GetRawText())
            : null;
        return this with { Data = JsonSerializer.SerializeToElement(data, NovelJson.Options) };
    }
    public override string ToString() => Name + (Author.Length == 0 ? "" : " · " + Author);
    public object Payload(NovelChapter? chapter = null, IReadOnlyList<NovelChapter>? chapters = null) => new
    {
        bookUrl = BookUrl, tocUrl = TocUrl, book = Json(), variable = Variable,
        chapter = chapter is null ? (JsonElement?)null : NovelJson.Value(chapter),
        chapterUrl = chapter?.ChapterUrl,
        nextChapterUrl = chapter is not null && chapters is not null && chapter.Index + 1 < chapters.Count
            ? chapters[chapter.Index + 1].ChapterUrl : null,
        chapters = chapters is null ? (JsonElement?)null : NovelJson.Value(chapters)
    };
    public JsonElement Json()
    {
        var data = Data.ValueKind == JsonValueKind.Object
            ? System.Text.Json.Nodes.JsonNode.Parse(Data.GetRawText())!.AsObject() : new System.Text.Json.Nodes.JsonObject();
        data["installationId"] = InstallationId; data["bookUrl"] = BookUrl; data["name"] = Name;
        data["author"] = Author; data["coverUrl"] = CoverUrl; data["tocUrl"] = TocUrl;
        data["intro"] = Intro; data["latestChapterTitle"] = LatestChapterTitle;
        return JsonSerializer.SerializeToElement(data, NovelJson.Options);
    }
    public string[] ExtractTags()
    {
        if (Data.ValueKind != JsonValueKind.Object) return [];
        var result = new List<string>(5);
        var seen = new HashSet<string>(StringComparer.Ordinal);
        void Add(string? raw)
        {
            if (result.Count >= 5 || string.IsNullOrWhiteSpace(raw)) return;
            string tag = raw.Trim();
            if (tag.Length is > 0 and <= 16 && seen.Add(tag))
                result.Add(tag);
        }
        if (Data.TryGetProperty("tags", out var tags) && tags.ValueKind == JsonValueKind.Array)
        {
            foreach (var item in tags.EnumerateArray())
            {
                if (item.ValueKind == JsonValueKind.String)
                    Add(item.GetString());
                if (result.Count >= 5) break;
            }
            if (result.Count > 0) return result.ToArray();
        }
        char[] separators = [',', '，', '/', '|', ' '];
        foreach (string key in new[] { "kind", "category", "typeName" })
        {
            if (Data.TryGetProperty(key, out var value) && value.ValueKind == JsonValueKind.String)
            {
                string text = value.GetString()!;
                foreach (string part in text.Split(separators, StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries))
                {
                    Add(part);
                    if (result.Count >= 5) return result.ToArray();
                }
            }
        }
        return result.ToArray();
    }
    public static NovelBook From(JsonElement data, NovelSource source)
    {
        string bookUrl = NovelJson.Text(data, "bookUrl");
        string tocUrl = NovelJson.Text(data, "tocUrl");
        if (string.IsNullOrWhiteSpace(tocUrl)) tocUrl = bookUrl;
        return new(source.InstallationId, source.Revision,
            bookUrl, NovelJson.Text(data, "name"), NovelJson.Text(data, "author"),
            NovelJson.Text(data, "coverUrl"), NovelJson.Text(data, "intro"), tocUrl,
            NovelJson.Text(data, "latestChapterTitle"), data.Clone());
    }
    internal static NovelBook[] ReadList(JsonElement values, NovelSource source, string errorCode)
    {
        if (values.ValueKind != JsonValueKind.Array) throw new JsonException(errorCode);
        var result = new List<NovelBook>();
        foreach (var value in values.EnumerateArray())
        {
            if (value.ValueKind == JsonValueKind.Object &&
                !string.IsNullOrWhiteSpace(NovelJson.Text(value, "bookUrl")) &&
                !string.IsNullOrWhiteSpace(NovelJson.Text(value, "name")))
            {
                result.Add(From(value, source));
            }
        }
        if (values.GetArrayLength() > 0 && result.Count == 0) throw new JsonException(errorCode);
        return result.ToArray();
    }
}
public sealed record NovelEntry(string BookId, string IdentityKey, NovelBook Book, bool OnShelf = false,
    DateTimeOffset? AddedAt = null, DateTimeOffset? PinnedAt = null, DateTimeOffset? ReadAt = null,
    NovelAnchor? Anchor = null, int ChapterCount = 0, string ContentSignature = "")
{
    [JsonIgnore]
    public string Progress => Anchor is null ? "未开始" : $"{Anchor.ChapterTitle} · {Anchor.Ratio:P0}";
    internal bool ContentEquals(NovelEntry? other) =>
        other is not null &&
        (ReferenceEquals(this, other) ||
         (OnShelf == other.OnShelf &&
          ChapterCount == other.ChapterCount &&
          AddedAt == other.AddedAt &&
          PinnedAt == other.PinnedAt &&
          ReadAt == other.ReadAt &&
          string.Equals(BookId, other.BookId, StringComparison.Ordinal) &&
          string.Equals(IdentityKey, other.IdentityKey, StringComparison.Ordinal) &&
          string.Equals(ContentSignature, other.ContentSignature, StringComparison.Ordinal) &&
          Equals(Anchor, other.Anchor) &&
          Book.ContentEquals(other.Book)));
}
public sealed record NovelOpenRequest(NovelBook PrimaryBook, IReadOnlyList<NovelBook> FrozenCandidatesSnapshot, string CleanTitle, NovelBook? FallbackCoverBook = null);
public sealed record NovelSearchCleanRule(string Id, string Pattern, string Replacement = "", bool IsRegex = true,
    [property: JsonPropertyName("isEnabled")] bool Enabled = true,
    [property: JsonPropertyName("timeoutMillisecond")] int TimeoutMs = 3000);
public sealed class NovelSearchDisplay : ICatalogCardDisplay, INotifyPropertyChanged
{
    private string title, author, poster, badge, subtitle;
    private int sourceCount;
    private NovelBook primaryBook;
    private NovelBook[] candidates;
    public string DisplayKey { get; }
    public string Title => title;
    public string Author => author;
    public string Poster => poster;
    public IReadOnlyList<string> PosterCandidates
    {
        get
        {
            var values = candidates.Select(book => NovelSourceService.BuildCoverAddress(book.InstallationId, book.Revision, book.CoverUrl, book.BookUrl)).Where(address => address.Length > 0).Distinct(StringComparer.Ordinal).ToList();
            if (poster.Length > 0) { values.Remove(poster); values.Insert(0, poster); }
            return values;
        }
    }
    public string ImageUrl => poster;
    public string Badge => badge;
    public string Subtitle => subtitle;
    public int SourceCount => sourceCount;
    public NovelBook PrimaryBook => primaryBook;
    public NovelBook[] Candidates => candidates;
    public NovelSearchDisplay(string displayKey,string title,string author,string poster,string badge,string subtitle,int sourceCount,NovelBook primaryBook,NovelBook[] candidates) => (DisplayKey,this.title,this.author,this.poster,this.badge,this.subtitle,this.sourceCount,this.primaryBook,this.candidates)=(displayKey,title,author,poster,badge,subtitle,sourceCount,primaryBook,candidates);
    public event PropertyChangedEventHandler? PropertyChanged;
    public void Apply(NovelSearchDisplay n)
    {
        void Changed(string name) => PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(name));
        if (title != n.title) { title = n.title; Changed(nameof(Title)); }
        if (author != n.author) { author = n.author; Changed(nameof(Author)); }
        if (poster != n.poster) { poster = n.poster; Changed(nameof(Poster)); Changed(nameof(PosterCandidates)); Changed(nameof(ImageUrl)); }
        if (badge != n.badge) { badge = n.badge; Changed(nameof(Badge)); Changed(nameof(TextBadge)); Changed(nameof(HasTextBadge)); }
        if (subtitle != n.subtitle) { subtitle = n.subtitle; Changed(nameof(Subtitle)); Changed(nameof(HasSubtitle)); }
        if (sourceCount != n.sourceCount) { sourceCount = n.sourceCount; Changed(nameof(SourceCount)); }
        if (!primaryBook.ContentEquals(n.primaryBook)) { primaryBook = n.primaryBook; Changed(nameof(PrimaryBook)); }
        if (candidates.Length != n.candidates.Length || !candidates.Select(c => c.SourceIdentity).SequenceEqual(n.candidates.Select(c => c.SourceIdentity), StringComparer.Ordinal))
        { candidates = n.candidates; Changed(nameof(Candidates)); Changed(nameof(PosterCandidates)); }
    }
    public string Id => DisplayKey;
    public string Score => "";
    public bool HasScore => false;
    public string TextBadge => Badge;
    public bool HasTextBadge => Badge.Length > 0;
    public bool HasSubtitle => Subtitle.Length > 0;
    public bool ShowPlayMark => false;
    public IEnumerable<MeowFilm.Desktop.Artwork.ArtworkItemResource> ArtworkResources =>
        MeowFilm.Desktop.Artwork.ArtworkItemResource.Cover(PosterCandidates, DisplayKey);
    public bool HasSameDisplay(ICatalogCardDisplay other) => other is NovelSearchDisplay n && DisplayKey == n.DisplayKey && Title == n.Title && Poster == n.Poster && PosterCandidates.SequenceEqual(n.PosterCandidates, StringComparer.Ordinal) && Badge == n.Badge && Subtitle == n.Subtitle;
}

public sealed record NovelRule
{
    public string Id { get; init; } = Guid.NewGuid().ToString("N");
    public string Name { get; init; } = "";
    public string Group { get; init; } = "";
    public string Pattern { get; init; } = "";
    public string Replacement { get; init; } = "";
    public bool IsRegex { get; init; } = true;
    [JsonPropertyName("isEnabled")]
    public bool Enabled { get; init; } = true;
    public bool ScopeTitle { get; init; }
    public bool ScopeContent { get; init; } = true;
    public string Scope { get; init; } = "";
    public string ExcludeScope { get; init; } = "";
    public long Order { get; init; }
    public int TimeoutMillisecond { get; init; } = 3000;
}
public sealed record NovelThemePreset(string Name, string Preview, string Stage, string Paper, string Popup, string Foreground, bool IsNight);

public sealed record NovelClickZones(string Top = "previous", string Middle = "menu", string Bottom = "next",
    string Grid0 = "previous", string Grid1 = "previous", string Grid2 = "previous",
    string Grid3 = "previous", string Grid4 = "menu", string Grid5 = "next",
    string Grid6 = "next", string Grid7 = "next", string Grid8 = "next")
{
    public static readonly NovelClickZones Default = new();
    public string[] ThreeZoneArray() => [Top, Middle, Bottom];
    public string[] NineGridArray() => [Grid0, Grid1, Grid2, Grid3, Grid4, Grid5, Grid6, Grid7, Grid8];
    public static NovelClickZones FromArrays(IReadOnlyList<string> three, IReadOnlyList<string> nine) => new(
        three.Count > 0 ? three[0] : "previous", three.Count > 1 ? three[1] : "menu", three.Count > 2 ? three[2] : "next",
        nine.Count > 0 ? nine[0] : "previous", nine.Count > 1 ? nine[1] : "previous", nine.Count > 2 ? nine[2] : "previous",
        nine.Count > 3 ? nine[3] : "previous", nine.Count > 4 ? nine[4] : "menu", nine.Count > 5 ? nine[5] : "next",
        nine.Count > 6 ? nine[6] : "next", nine.Count > 7 ? nine[7] : "next", nine.Count > 8 ? nine[8] : "next");
    internal static bool IsValidAction(string? value) => value is "previous" or "menu" or "next" or "none";
    internal bool AllValid() =>
        IsValidAction(Top) && IsValidAction(Middle) && IsValidAction(Bottom) &&
        IsValidAction(Grid0) && IsValidAction(Grid1) && IsValidAction(Grid2) &&
        IsValidAction(Grid3) && IsValidAction(Grid4) && IsValidAction(Grid5) &&
        IsValidAction(Grid6) && IsValidAction(Grid7) && IsValidAction(Grid8);
    internal NovelClickZones Normalized()
    {
        static string Normalize(string? value, string fallback) => IsValidAction(value) ? value! : fallback;
        var d = Default;
        return new(
            Normalize(Top, d.Top), Normalize(Middle, d.Middle), Normalize(Bottom, d.Bottom),
            Normalize(Grid0, d.Grid0), Normalize(Grid1, d.Grid1), Normalize(Grid2, d.Grid2),
            Normalize(Grid3, d.Grid3), Normalize(Grid4, d.Grid4), Normalize(Grid5, d.Grid5),
            Normalize(Grid6, d.Grid6), Normalize(Grid7, d.Grid7), Normalize(Grid8, d.Grid8));
    }
}

public sealed record NovelAppearance
{
    public string Mode { get; init; } = "scroll";
    public double FontSize { get; init; } = 19;
    public string FontFamily { get; init; } = "Microsoft YaHei UI";
    public int FontWeight { get; init; } = 400;
    public bool AutoSwitchSource { get; init; } = true;
    public int SearchConcurrency { get; init; } = 64;
    public int AutoSwitchConcurrency { get; init; } = 10;
    public double AnimateMs { get; init; } = 300;
    public double Brightness { get; init; } = 1.0;
    public double LineHeight { get; init; } = 1.75;
    public double ParagraphSpacing { get; init; } = 14;
    public double Margin { get; init; } = 16;
    public double TopMargin { get; init; } = 0;
    public double BottomMargin { get; init; } = 0;
    public double ContentWidth { get; init; } = 540;
    public string Conversion { get; init; } = "none";
    public int Theme { get; init; }
    public string StageColor { get; init; } = "";
    public string Background { get; init; } = "#F7F2E8";
    public string PopupColor { get; init; } = "";
    public string Foreground { get; init; } = "#262626";
    public byte[]? BackgroundImage { get; init; }
    public double AutoSpeed { get; init; } = 4;
    public string AutoReadMode { get; init; } = "scroll";
    public string ClickAreaMode { get; init; } = "three-zone";
    public NovelClickZones ClickZones { get; init; } = NovelClickZones.Default;
    public static readonly NovelThemePreset[] Themes =
    [
        new("默认", "#F5EACC", "#E9E3D6", "#F7F2E8", "#F2ECE0", "#262626", false),
        new("米白", "#FAF5EB", "#DFCEA0", "#F3E9C7", "#F8F1D9", "#262626", false),
        new("浅绿", "#E6F2E6", "#CEE0CE", "#E3EFE3", "#EEF6EE", "#263326", false),
        new("浅蓝", "#E4F1F5", "#CEDCE0", "#E1EEF2", "#ECF5F8", "#263238", false),
        new("浅粉", "#F5E4E4", "#EBCECE", "#F5E4E4", "#FAECEB", "#322626", false),
        new("浅灰", "#E0E0E0", "#D1D1D1", "#DCDCDC", "#E6E6E6", "#262626", false),
        new("夜间", "#26282B", "#101113", "#17191A", "#202225", "#A6AAB0", true),
        new("纯白", "#FFFFFF", "#EFEFEF", "#FFFFFF", "#F7F7F7", "#262626", false)
    ];
    [JsonIgnore]
    public NovelThemePreset CurrentPreset => Themes[Theme >= 0 && Theme < Themes.Length ? Theme : 0];
    [JsonIgnore]
    public string ResolvedStageColor => StageColor.Length > 0 && TryParseColor(StageColor, out _, out _, out _, out _) ? StageColor : CurrentPreset.Stage;
    [JsonIgnore]
    public string ResolvedPaperColor => Background.Length > 0 && TryParseColor(Background, out _, out _, out _, out _) ? Background : CurrentPreset.Paper;
    [JsonIgnore]
    public string ResolvedPopupColor => PopupColor.Length > 0 && TryParseColor(PopupColor, out _, out _, out _, out _) ? PopupColor : CurrentPreset.Popup;
    private static readonly NovelAppearance Default = new();
    public static bool ValidSize(double value) => value > 0 && float.IsFinite((float)value) && (float)value > 0 && value * 1.15 <= float.MaxValue;
    public static bool ValidLineHeight(double size, double value) => value > 0 &&
        float.IsFinite((float)(size * value * 1.15)) && (float)(size * value) > 0;
    public static bool ValidFamily(string value) => !string.IsNullOrWhiteSpace(value) && value.IndexOf('\0') < 0;
    public static bool TryParseColor(string? value, out byte a, out byte r, out byte g, out byte b)
    {
        a = r = g = b = 0;
        if (string.IsNullOrWhiteSpace(value)) return false;
        var span = value.AsSpan().Trim();
        if (span.Length > 0 && span[0] == '#')
        {
            var hex = span[1..];
            static bool Hex(char ch, out byte nibble)
            {
                if (ch is >= '0' and <= '9') { nibble = (byte)(ch - '0'); return true; }
                if (ch is >= 'a' and <= 'f') { nibble = (byte)(ch - 'a' + 10); return true; }
                if (ch is >= 'A' and <= 'F') { nibble = (byte)(ch - 'A' + 10); return true; }
                nibble = 0; return false;
            }
            static bool Byte(ReadOnlySpan<char> pair, out byte result)
            {
                if (Hex(pair[0], out byte hi) && Hex(pair[1], out byte lo)) { result = (byte)((hi << 4) | lo); return true; }
                result = 0; return false;
            }
            if (hex.Length == 3 && Hex(hex[0], out byte r1) && Hex(hex[1], out byte g1) && Hex(hex[2], out byte b1))
            { a = 255; r = (byte)(r1 * 17); g = (byte)(g1 * 17); b = (byte)(b1 * 17); return true; }
            if (hex.Length == 4 && Hex(hex[0], out byte a1) && Hex(hex[1], out r1) && Hex(hex[2], out g1) && Hex(hex[3], out b1))
            { a = (byte)(a1 * 17); r = (byte)(r1 * 17); g = (byte)(g1 * 17); b = (byte)(b1 * 17); return true; }
            if (hex.Length == 6 && Byte(hex[..2], out r) && Byte(hex.Slice(2, 2), out g) && Byte(hex.Slice(4, 2), out b))
            { a = 255; return true; }
            if (hex.Length == 8 && Byte(hex[..2], out a) && Byte(hex.Slice(2, 2), out r) && Byte(hex.Slice(4, 2), out g) && Byte(hex.Slice(6, 2), out b))
            { return true; }
            return false;
        }
        foreach (char ch in span) if (!char.IsAsciiLetter(ch)) return false;
        var known = System.Drawing.Color.FromName(span.ToString());
        if (!known.IsKnownColor || known.IsSystemColor) return false;
        a = known.A; r = known.R; g = known.G; b = known.B;
        return true;
    }
    [JsonIgnore]
    internal string ReadingConversion => Conversion is "simplified" or "traditional" ? Conversion : "none";
    internal NovelAppearance ForReading()
    {
        var fallback = Default;
        static bool Positive(double value) => double.IsFinite(value) && value > 0;
        static bool Nonnegative(double value) => double.IsFinite(value) && value >= 0;
        static string Color(string value, string fallback) => TryParseColor(value, out _, out _, out _, out _) ? value : fallback;
        string font = ValidFamily(FontFamily) ? FontFamily : fallback.FontFamily;
        double size = ValidSize(FontSize) ? FontSize : fallback.FontSize;
        double lineHeight = ValidLineHeight(size, LineHeight) ? LineHeight : fallback.LineHeight;
        if (!ValidLineHeight(size, lineHeight)) size = fallback.FontSize;
        int theme = Theme >= 0 && Theme < Themes.Length ? Theme : fallback.Theme;
        var preset = Themes[theme];
        return this with
        {
            Mode = Mode is "cover" or "slide" or "none" or "scroll" ? Mode : fallback.Mode,
            Conversion = ReadingConversion,
            Theme = theme,
            FontWeight = Math.Clamp(FontWeight, 100, 900),
            AnimateMs = double.IsFinite(AnimateMs) ? Math.Clamp(AnimateMs, 0, 500) : fallback.AnimateMs,
            Brightness = double.IsFinite(Brightness) ? Math.Clamp(Brightness, 0.3, 1.0) : fallback.Brightness,
            FontFamily = font,
            FontSize = size,
            LineHeight = lineHeight,
            ParagraphSpacing = Nonnegative(ParagraphSpacing) ? ParagraphSpacing : fallback.ParagraphSpacing,
            Margin = Nonnegative(Margin) && double.IsFinite(Margin * 2) ? Margin : fallback.Margin,
            TopMargin = Nonnegative(TopMargin) ? TopMargin : fallback.TopMargin,
            BottomMargin = Nonnegative(BottomMargin) ? BottomMargin : fallback.BottomMargin,
            ContentWidth = Positive(ContentWidth) ? Math.Clamp(ContentWidth, 420, 580) : fallback.ContentWidth,
            AutoSpeed = double.IsFinite(AutoSpeed) && AutoSpeed is >= 1 and <= 10 ? AutoSpeed : fallback.AutoSpeed,
            AutoReadMode = AutoReadMode is "paged" or "scroll" ? AutoReadMode : fallback.AutoReadMode,
            ClickAreaMode = ClickAreaMode is "three-zone" or "nine-grid" ? ClickAreaMode : fallback.ClickAreaMode,
            ClickZones = (ClickZones ?? NovelClickZones.Default).Normalized(),
            StageColor = StageColor.Length > 0 && TryParseColor(StageColor, out _, out _, out _, out _) ? StageColor : "",
            Background = Color(Background, preset.Paper),
            PopupColor = PopupColor.Length > 0 && TryParseColor(PopupColor, out _, out _, out _, out _) ? PopupColor : "",
            Foreground = Color(Foreground, preset.Foreground)
        };
    }
}
internal static class NovelJson
{
    internal static readonly JsonSerializerOptions Options = new(JsonSerializerDefaults.Web);
    internal static string Text(JsonElement e, string name) => e.ValueKind == JsonValueKind.Object &&
        e.TryGetProperty(name, out var value) && value.ValueKind == JsonValueKind.String ? value.GetString()! : "";
    internal static T Decode<T>(JsonElement e) => e.Deserialize<T>(Options) ?? throw new InvalidDataException("INVALID_RESPONSE");
    internal static JsonElement Value(object value) => JsonSerializer.SerializeToElement(value, Options);
    internal static bool ElementEquals(JsonElement left, JsonElement right)
    {
        if (left.ValueKind != right.ValueKind) return false;
        if (left.ValueKind == JsonValueKind.Undefined) return true;
        return string.Equals(left.GetRawText(), right.GetRawText(), StringComparison.Ordinal);
    }
    internal static bool NullableElementEquals(JsonElement? left, JsonElement? right) =>
        left.HasValue == right.HasValue && (!left.HasValue || ElementEquals(left.Value, right!.Value));
    internal static bool ExtensionDataEquals(Dictionary<string, JsonElement>? left, Dictionary<string, JsonElement>? right)
    {
        if (ReferenceEquals(left, right)) return true;
        int leftCount = left?.Count ?? 0;
        int rightCount = right?.Count ?? 0;
        if (leftCount != rightCount) return false;
        if (leftCount == 0) return true;
        foreach (var pair in left!)
        {
            if (!right!.TryGetValue(pair.Key, out var other) || !ElementEquals(pair.Value, other))
                return false;
        }
        return true;
    }
}

internal sealed class NovelBlockConverter : JsonConverter<NovelBlock>
{
    public override bool HandleNull => true;
    public override NovelBlock Read(ref Utf8JsonReader reader, Type type, JsonSerializerOptions options)
    {
        using var document = JsonDocument.ParseValue(ref reader); var value = document.RootElement;
        string kind = NovelJson.Text(value, "type");
        if (kind is not ("text" or "image")) throw new JsonException();
        string member = kind == "text" ? "text" : "src";
        if (!value.TryGetProperty(member, out var material) || material.ValueKind != JsonValueKind.String)
            throw new JsonException();
        string content = material.GetString()!;
        if (kind == "image" && string.IsNullOrWhiteSpace(content)) throw new JsonException();
        return kind == "text" ? new(kind, Text: content) : new(kind, Src: content, Alt: NovelJson.Text(value, "alt"));
    }
    public override void Write(Utf8JsonWriter writer, NovelBlock value, JsonSerializerOptions options)
    {
        writer.WriteStartObject(); writer.WriteString("type", value.Type);
        if (value.Type == "text") writer.WriteString("text", value.Text);
        else { writer.WriteString("src", value.Src); writer.WriteString("alt", value.Alt); }
        writer.WriteEndObject();
    }
}
