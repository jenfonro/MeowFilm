using System.Text.Json;

namespace MeowFilm.Core.Runtime;

public abstract record RuntimeSettingsDelivery
{
    private RuntimeSettingsDelivery() { }
    public sealed record Delivered : RuntimeSettingsDelivery;
    public sealed record RuntimeNotStarted : RuntimeSettingsDelivery;
    public sealed record Failed(string? ErrorCode) : RuntimeSettingsDelivery;
}

public sealed record RuntimeVideoSourceKey(string InstallationId, string SiteKey);

public sealed class RuntimeSettingsChange
{
    private RuntimeSettingsChange(string block, IReadOnlyList<string>? sections = null,
        IReadOnlyList<string>? scripts = null, IReadOnlyList<string>? providers = null,
        string? action = null, IReadOnlyList<string>? fields = null, IReadOnlyList<string>? groups = null,
        IReadOnlyList<RuntimeVideoSourceKey>? keys = null, IReadOnlyList<string>? sources = null)
    {
        Block = block; Sections = sections; Scripts = scripts; Providers = providers; Action = action;
        Fields = fields; Groups = groups; Keys = keys; Sources = sources;
    }
    public string Block { get; }
    public IReadOnlyList<string>? Sections { get; }
    public IReadOnlyList<string>? Scripts { get; }
    public IReadOnlyList<string>? Providers { get; }
    public string? Action { get; }
    public IReadOnlyList<string>? Fields { get; }
    public IReadOnlyList<string>? Groups { get; }
    public IReadOnlyList<RuntimeVideoSourceKey>? Keys { get; }
    public IReadOnlyList<string>? Sources { get; }
    public static RuntimeSettingsChange CatSources(IReadOnlyList<string>? sections = null,
        IReadOnlyList<string>? scripts = null, IReadOnlyList<string>? providers = null) => new("cat.sources", sections: sections, scripts: scripts, providers: providers);
    public static RuntimeSettingsChange PanAccounts(IReadOnlyList<string>? providers = null, string? action = null) => new("pan.accounts", providers: providers, action: action);
    public static RuntimeSettingsChange Tmdb(IReadOnlyList<string>? fields = null) => new("tmdb", fields: fields);
    public static RuntimeSettingsChange Douban(IReadOnlyList<string>? fields = null) => new("douban", fields: fields);
    public static RuntimeSettingsChange FilmRules(IReadOnlyList<string>? groups = null) => new("film.rules", groups: groups);
    public static RuntimeSettingsChange FilmPreferences(IReadOnlyList<string>? fields = null) => new("film.preferences", fields: fields);
    public static RuntimeSettingsChange FilmVideoSources(string? action = null, IReadOnlyList<RuntimeVideoSourceKey>? keys = null) => new("film.video-sources", action: action, keys: keys);
    public static RuntimeSettingsChange NovelSources(IReadOnlyList<string>? sections = null,
        IReadOnlyList<string>? sources = null) => new("novel.sources", sections: sections, sources: sources);
    public object ToWirePayload() => new Dictionary<string, object?>(StringComparer.Ordinal)
    {
        ["block"] = Block, ["sections"] = Sections, ["scripts"] = Scripts, ["providers"] = Providers,
        ["action"] = Action, ["fields"] = Fields, ["groups"] = Groups, ["sources"] = Sources,
        ["keys"] = Keys?.Select(key => new Dictionary<string, string> { ["installationId"] = key.InstallationId, ["siteKey"] = key.SiteKey }).ToArray()
    }.Where(pair => pair.Value is not null).ToDictionary(pair => pair.Key, pair => pair.Value, StringComparer.Ordinal);
}

public interface IRuntimeSettingsNotifications
{
    Task NotifySettingsChangedAsync(RuntimeSettingsChange change, CancellationToken cancellationToken = default);
    void NotifySettingsChanged(RuntimeSettingsChange change);
    Task<RuntimeSettingsDelivery> NotifySettingsChangedWithResultAsync(RuntimeSettingsChange change, CancellationToken cancellationToken = default);
}
