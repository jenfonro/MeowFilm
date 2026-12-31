using MeowFilm.Core.Debug;

namespace MeowFilm.Capabilities;

public static class FilmCatConfigLauncher
{
    private static readonly HashSet<string> StrongSlugs = new(StringComparer.Ordinal)
    {
        "baseset", "base_set", "base-set", "wexconfig", "wex_config", "wex-config",
        "configcenter", "config_center", "config-center", "siteconfig", "site_config", "site-config"
    };
    private static readonly HashSet<string> GenericSlugs = new(StringComparer.Ordinal)
    { "config", "setting", "settings", "website" };

    public static bool IsConfigSite(string siteKey, string api, IReadOnlyList<string> actions)
    {
        string path = api.Trim();
        int query = path.IndexOfAny(['?', '#']);
        if (query >= 0) path = path[..query];
        if (path.StartsWith("http://", StringComparison.OrdinalIgnoreCase) ||
            path.StartsWith("https://", StringComparison.OrdinalIgnoreCase))
            path = Uri.TryCreate(api.Trim(), UriKind.Absolute, out var parsed) ? parsed.AbsolutePath : "";
        var segments = path.Split('/', StringSplitOptions.RemoveEmptyEntries)
            .Select(segment => segment.ToLowerInvariant()).ToArray();
        string apiSlug = segments.Length >= 2 && (segments[0] is "spider" or "api") ? segments[1] :
            segments.Length == 1 || segments.Length == 2 && segments[1].All(char.IsAsciiDigit) ? segments[0] : "";
        string keySlug = siteKey.Trim().ToLowerInvariant();
        foreach (string prefix in new[] { "nodejs", "node", "cat", "catvod", "csp", "js", "py", "spider" })
            if (keySlug.StartsWith(prefix + "_", StringComparison.Ordinal) || keySlug.StartsWith(prefix + "-", StringComparison.Ordinal))
            { keySlug = keySlug[prefix.Length..].TrimStart('_', '-'); break; }
        if (StrongSlugs.Contains(apiSlug) || StrongSlugs.Contains(keySlug)) return true;
        return (GenericSlugs.Contains(apiSlug) || GenericSlugs.Contains(keySlug)) &&
            !actions.Contains("play", StringComparer.Ordinal) && !actions.Contains("search", StringComparer.Ordinal);
    }

    public static bool TryValidateManagementUri(string? raw, out Uri? uri)
    {
        uri = null;
        if (raw is null || raw.Any(character => character < 0x20 || character == 0x7f) ||
            !Uri.TryCreate(raw, UriKind.Absolute, out var parsed) ||
            !(parsed.Scheme.Equals("http", StringComparison.OrdinalIgnoreCase) || parsed.Scheme.Equals("https", StringComparison.OrdinalIgnoreCase)) ||
            parsed.Host != "127.0.0.1" || parsed.Port is < 1 or > 65535) return false;
        int authorityStart = raw.IndexOf("://", StringComparison.Ordinal) + 3;
        int authorityEnd = raw.IndexOfAny(['/', '?', '#'], authorityStart);
        string authority = authorityEnd < 0 ? raw[authorityStart..] : raw[authorityStart..authorityEnd];
        int colon = authority.LastIndexOf(':');
        if (!string.IsNullOrEmpty(parsed.UserInfo) ||
            !authority.StartsWith("127.0.0.1:", StringComparison.OrdinalIgnoreCase) ||
            colon != "127.0.0.1".Length ||
            !int.TryParse(authority[(colon + 1)..], out int explicitPort) || explicitPort is < 1 or > 65535) return false;
        uri = parsed;
        return true;
    }

    public static string MoreAccessibleName(string name) => $"猫源更多操作 {name}";

    internal sealed record OpenResult(bool Launched, Uri? Uri, string? ErrorMessage);

    internal static async Task<OpenResult> OpenAsync(FilmSourceService sources, string installationId)
    {
        var cat = sources.Cats.FirstOrDefault(item => item.InstallationId == installationId);
        if (cat is null) return new(false, null, "未找到对应的猫源");
        if (!cat.Enabled || cat.State != "ready" || cat.Generation <= 0)
            return new(false, null, "该猫源尚未就绪，暂无法打开配置页");
        if (!TryValidateManagementUri(cat.ManagementUrl, out var uri) || uri is null)
            return new(false, null, "该猫源未提供配置页");
        bool launched = await Windows.System.Launcher.LaunchUriAsync(uri);
        DebugLog.Info(DebugCategories.FilmCatalog, "cat.config", "open.browser", new { installationId, url = uri.AbsoluteUri, launched });
        return launched ? new(true, uri, null) : new(false, uri, "无法打开系统默认浏览器");
    }
}
