// SPDX-License-Identifier: GPL-3.0-only
using System.Text.Json;
using System.Text.RegularExpressions;
using MeowFilm.Platform.Storage;

namespace MeowFilm.Capabilities.Accounts;

internal static class AccountRules
{
    internal static readonly string[] Platforms = ["wy", "tx", "kg"];
    internal const long MaxInteger = 9007199254740991;
    private static readonly HashSet<string> Codes = new(StringComparer.Ordinal)
    {
        "INVALID_REQUEST", "INVALID_CREDENTIALS", "AUTH_REQUIRED", "AUTH_EXPIRED", "FORBIDDEN", "NO_COPYRIGHT",
        "VERIFICATION_REQUIRED", "SIGNATURE_REQUIRED", "DEVICE_CONTEXT_REQUIRED", "UNSUPPORTED",
        "NETWORK_ERROR", "UPSTREAM_HTTP", "STORAGE_ERROR", "NOT_FOUND", "MEDIA_UNAVAILABLE", "TRIAL_ONLY", "QUALITY_UNAVAILABLE", "UPSTREAM_ERROR", "INVALID_RESPONSE", "REDIRECT_DENIED", "RATE_LIMITED",
        "CANCELLED", "TIMEOUT", "CLOSED", "LIMIT", "STORAGE", "STORAGE_CONFLICT", "STORAGE_UNAVAILABLE",
        "CORRUPT_STORAGE", "STALE_SESSION", "IDENTITY_MISMATCH", "ORIGIN_DENIED",
        "SESSION_CHANGED", "SUPERSEDED", "BUSY", "QR_EXPIRED", "HANDOFF_REJECTED",
        "ACCOUNT_FAILED", "DEVICE_LIMIT", "INVALID_CODE", "INVALID_PHONE", "ACCOUNT_SELECTION_REQUIRED",
        "SMS_SEND_UNCONFIRMED", "TRANSFER_FILE", "TRANSFER_FORMAT", "COMMIT_UNKNOWN"
    };
    internal static string SafeCode(string? code) => code is not null && Codes.Contains(code) ? code : "ACCOUNT_FAILED";
    internal static string Error(Exception error) => error switch
    {
        MusicAccountException known => known.Code,
        MeowFilm.Capabilities.Platforms.MusicPlatformException known =>
            SafeCode(known.Code == "AUTH_REQUIRED" ? "AUTH_EXPIRED" : known.Code),
        OperationCanceledException => "CANCELLED",
        StorageException e => e.Error switch
        {
            StorageError.Conflict => "STORAGE_CONFLICT",
            StorageError.Unavailable => "STORAGE_UNAVAILABLE",
            StorageError.Corrupt or StorageError.UnsupportedVersion => "CORRUPT_STORAGE",
            StorageError.Limit => "LIMIT",
            StorageError.Closed => "CLOSED",
            _ => "STORAGE"
        },
        _ => "ACCOUNT_FAILED"
    };
    internal static void Require(bool test, string code = "INVALID_REQUEST")
    { if (!test) throw new MusicAccountException(code); }
    internal static string Platform(string value)
    { Require(value is "wy" or "tx" or "kg"); return value; }
    internal static void Required(JsonElement value, string[] required, string code = "INVALID_REQUEST")
    {
        Require(value.ValueKind == JsonValueKind.Object, code);
        foreach (var name in required) Require(value.TryGetProperty(name, out _), code);
    }
    internal static Dictionary<string, string> Cookies(string cookie)
    {
        Require(!string.IsNullOrEmpty(cookie) && cookie.All(c => c is >= ' ' and <= '~'), "INVALID_CREDENTIALS");
        var parts = cookie.Split(';');
        var result = new Dictionary<string, string>(StringComparer.Ordinal);
        for (int i = 0; i < parts.Length; i++)
        {
            string part = parts[i].Trim();
            if (part.Length == 0 && i == parts.Length - 1) continue;
            int at = part.IndexOf('=');
            Require(at > 0, "INVALID_CREDENTIALS");
            string key = part[..at], value = part[(at + 1)..];
            Require(Regex.IsMatch(key, "^[A-Za-z0-9_-]{1,80}$", RegexOptions.CultureInvariant | RegexOptions.NonBacktracking) &&
                key is not ("__proto__" or "prototype" or "constructor") &&
                key.ToLowerInvariant() is not ("domain" or "path" or "expires" or "max-age" or "secure" or "httponly" or "samesite" or "priority") &&
                !value.Any(c => char.IsWhiteSpace(c) || c is '"' or '\\' || c == ',' && key != "_ntes_nnid") && result.TryAdd(key, value), "INVALID_CREDENTIALS");
        }
        return result;
    }
}
