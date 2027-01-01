using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;

namespace MeowFilm.Capabilities;

internal sealed record FilmShareLink(string Provider, string Url, string Password, string ShortIdentity);

internal static partial class FilmShareLinkParser
{
    private static readonly IReadOnlyDictionary<string, string[]> Hosts = new Dictionary<string, string[]>(StringComparer.Ordinal)
    {
        ["baidu"] = ["pan.baidu.com"], ["quark"] = ["pan.quark.cn", "drive.quark.cn", "drive-pc.quark.cn"],
        ["uc"] = ["drive.uc.cn", "pc-api.uc.cn", "fast.uc.cn", "open-api-drive.uc.cn"],
        ["tianyi"] = ["cloud.189.cn", "h5.cloud.189.cn", "content.21cn.com", "api.cloud.21cn.com"],
        ["yidong"] = ["caiyun.139.com", "yun.139.com", "139.com"]
    };

    internal static bool TryParse(string value, string password, out FilmShareLink? share)
    {
        share = null;
        var annotated = Annotated().Match(value.Trim());
        string source = annotated.Success ? annotated.Groups[1].Value : value.Trim();
        if (!Uri.TryCreate(source, UriKind.Absolute, out var uri) || uri.Scheme is not ("http" or "https") || uri.UserInfo.Length > 0) return false;
        string? provider = Hosts.FirstOrDefault(pair => pair.Value.Any(host => uri.Host.Equals(host, StringComparison.OrdinalIgnoreCase) ||
            uri.Host.EndsWith("." + host, StringComparison.OrdinalIgnoreCase))).Key;
        if (provider is null) return false;
        string? id = provider switch
        {
            "baidu" => MatchPath(uri.AbsolutePath, @"^/s/([A-Za-z0-9_-]+)/?$") ?? Query(uri, "surl"),
            "quark" or "uc" => MatchPath(uri.AbsolutePath, @"^/s/([A-Za-z0-9_-]+)/?$"),
            "tianyi" => MatchPath(uri.AbsolutePath, @"^/t/([A-Za-z0-9_-]+)/?$") ?? Query(uri, "shareCode") ?? Query(uri, "code"),
            "yidong" => Query(uri, "linkID") ?? Query(uri, "linkId") ?? MatchPath(uri.AbsolutePath + uri.Fragment, @"/(?:m|w|p)/i/([A-Za-z0-9_-]+)"),
            _ => null
        };
        if (provider == "baidu" && id?.StartsWith('1') == true) id = id[1..];
        if (id is null || !Regex.IsMatch(id, @"^[A-Za-z0-9_-]{4,256}$") || Regex.IsMatch(id, @"^(?:root\d*|share|nopass)$", RegexOptions.IgnoreCase)) return false;
        string code = password.Trim();
        var q = System.Web.HttpUtility.ParseQueryString(uri.Query);
        if (code.Length == 0) code = q["pwd"] ?? q["passcode"] ?? q["accessCode"] ?? q["password"] ?? q["passwd"] ?? "";
        if (code.Length == 0 && annotated.Success) code = annotated.Groups[2].Value;
        string url = provider switch
        {
            "baidu" => "https://pan.baidu.com/s/1" + id,
            "quark" => "https://pan.quark.cn/s/" + id,
            "uc" => "https://drive.uc.cn/s/" + id,
            "tianyi" => "https://cloud.189.cn/t/" + id,
            "yidong" => "https://caiyun.139.com/m/i?" + Uri.EscapeDataString(id),
            _ => throw new InvalidOperationException()
        };
        if (code.Length > 0 && provider != "yidong") url += (provider == "tianyi" ? "?accessCode=" : "?pwd=") + Uri.EscapeDataString(code);
        if (provider == "yidong" && code.Length > 0) url += "&pwd=" + Uri.EscapeDataString(code);
        string shortId = Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(provider + ":" + id))).ToLowerInvariant()[..8];
        share = new(provider, url, code, shortId);
        return true;
    }

    internal static string ShortIdentity(string value) => TryParse(value, "", out var share) ? share!.Provider + " · " + share.ShortIdentity : "分享链接";
    private static string? Query(Uri uri, string name) => System.Web.HttpUtility.ParseQueryString(uri.Query)[name];
    private static string? MatchPath(string value, string pattern) => Regex.Match(value, pattern, RegexOptions.IgnoreCase).Groups[1] is { Success: true } group ? group.Value : null;
    [GeneratedRegex(@"^(https?://[^\s（）()]+)\s*[（(]\s*(?:提取码|访问码|密码)\s*[:：]\s*([A-Za-z0-9]{1,16})\s*[）)]$", RegexOptions.IgnoreCase)]
    private static partial Regex Annotated();
}
