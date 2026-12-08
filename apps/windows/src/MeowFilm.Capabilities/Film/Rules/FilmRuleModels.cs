using System.Globalization;
using MeowFilm.Capabilities;
using MeowFilm.Capabilities.Film.Rules;
using System.Collections.Generic;
using System.Text.Json.Serialization;

namespace MeowFilm.Capabilities.Film.Rules
{

[JsonConverter(typeof(JsonStringEnumConverter<FilmRuleSection>))]
public enum FilmRuleSection { Episode, Movie, Search, Season }

public sealed record FilmMatchRule(string Pattern, string Replace = "", string Flags = "");

public sealed record FilmRuleSet
{
    public IReadOnlyList<string> EpisodeCleanRegexRules { get; init; } = [];
    public IReadOnlyList<FilmMatchRule> EpisodeRules { get; init; } = [];
    public IReadOnlyList<FilmMatchRule> MovieRules { get; init; } = [];
    public IReadOnlyList<string> AggregateRegexRules { get; init; } = [];
    public IReadOnlyList<FilmMatchRule> SeasonRules { get; init; } = [];

    internal (string Name, IReadOnlyList<FilmMatchRule> Rules, bool Match)[] Groups() =>
    [
        ("episodeCleanRegexRules", EpisodeCleanRegexRules.Select(pattern => new FilmMatchRule(pattern)).ToArray(), false),
        ("episodeRules", EpisodeRules, true),
        ("movieRules", MovieRules, true),
        ("aggregateRegexRules", AggregateRegexRules.Select(pattern => new FilmMatchRule(pattern)).ToArray(), false),
        ("seasonRules", SeasonRules, true)
    ];
}

public sealed record FilmRuleRequest(FilmRuleSection Section, string Text, string? Query = null);

/// <param name="Group">episodeClean, episode, movie, search or season.</param>
/// <param name="RuleIndex">One-based index in that group.</param>
public sealed record FilmRuleError(string Group, int RuleIndex, string Text);

public sealed record FilmRuleResult
{
    public FilmRuleSection Section { get; init; }
    /// <summary>Settings-page status: empty, success or error.</summary>
    public string Type { get; init; } = "";
    public string Text { get; init; } = "";
    public string InputText { get; init; } = "";
    /// <summary>Text after preprocessing, before any matching-rule replacement.</summary>
    public string ProcessedText { get; init; } = "";
    public bool Matched { get; init; }
    /// <summary>One-based; null when no matching rule was hit.</summary>
    public int? MatchedRuleIndex { get; init; }
    public bool RewriteApplied { get; init; }
    /// <summary>Null means no replacement; an empty string means replacement failed.</summary>
    public string? RewrittenText { get; init; }
    public int? Season { get; init; }
    public string GroupKey { get; init; } = "";
    public string TrailingDigits { get; init; } = "";
    public IReadOnlyList<FilmRuleError> Errors { get; init; } = [];
    /// <summary>Cumulative cleaning previews, in the original row order.</summary>
    public IReadOnlyList<string> Previews { get; init; } = [];
}
}

namespace MeowFilm.Capabilities
{

public sealed class FilmRuleResultLine(string name, string display)
{
    public string Name { get; } = name;
    public string Display { get; } = display;
}

internal static class FilmRuleEditorLogic
{
    internal static string SectionTitle(FilmRuleSection section) => section switch
    {
        FilmRuleSection.Episode => "列表净化",
        FilmRuleSection.Movie => "电影匹配",
        FilmRuleSection.Season => "原始标题季度提取",
        _ => "搜索列表净化"
    };

    internal static FilmRuleSet ApplyGroupEdit(FilmRuleSet draft, string groupTag, FilmSettingsRuleAction action,
        int index, bool hasReplacement, string pattern, string replace, string flags = "")
    {
        FilmMatchRule? addedMatch = null;
        string? addedClean = null;
        if (action == FilmSettingsRuleAction.Add)
        {
            if (pattern.Trim(FilmJson.InputWhitespace).Length == 0) throw new ArgumentException("请输入正则");
            var rule = new FilmMatchRule(pattern, replace, flags);
            FilmRuleService.Validate(new FilmRuleSet { EpisodeRules = [rule] });
            if (hasReplacement) addedMatch = rule;
            else addedClean = pattern;
        }
        return groupTag switch
        {
            "episodeClean" => draft with { EpisodeCleanRegexRules = Edit(draft.EpisodeCleanRegexRules, action, index, addedClean) },
            "episode" => draft with { EpisodeRules = Edit(draft.EpisodeRules, action, index, addedMatch) },
            "movie" => draft with { MovieRules = Edit(draft.MovieRules, action, index, addedMatch) },
            "search" => draft with { AggregateRegexRules = Edit(draft.AggregateRegexRules, action, index, addedClean) },
            "season" => draft with { SeasonRules = Edit(draft.SeasonRules, action, index, addedMatch) },
            _ => throw new InvalidOperationException("未知规则组")
        };

        static T[] Edit<T>(IReadOnlyList<T> values, FilmSettingsRuleAction change, int at, T? added)
        {
            var copy = values.ToList();
            if (change == FilmSettingsRuleAction.Delete) copy.RemoveAt(at);
            else if (change == FilmSettingsRuleAction.Add) copy.Add(added!);
            return copy.ToArray();
        }
    }

    internal static IReadOnlyList<FilmRuleResultLine> BuildResultLines(FilmRuleResult result)
    {
        var lines = new List<FilmRuleResultLine>();
        void Add(string name, string value) => lines.Add(new(name, name + "：" + value));
        Add("结果", result.Text);
        if (result.InputText.Length != 0)
            Add(result.Section is FilmRuleSection.Movie or FilmRuleSection.Season ? "匹配文本" : "净化后", result.ProcessedText);
        if (result.MatchedRuleIndex is { } index) Add("命中规则", index.ToString(CultureInfo.InvariantCulture));
        if (result.RewrittenText is { } rewrite) Add("改写结果", rewrite);
        if (result.Section == FilmRuleSection.Season && result.Season is { } season)
            Add("提取季度", $"第{season}季");
        if (result.Section == FilmRuleSection.Search && result.InputText.Length != 0)
        {
            Add("聚合键", result.GroupKey);
            if (result.TrailingDigits.Length != 0) Add("搜索尾号保护", result.TrailingDigits);
        }
        foreach (var error in result.Errors) Add($"规则 {error.RuleIndex}", error.Text);
        return lines;
    }
}
}
