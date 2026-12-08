using System.Globalization;
using System.Net;

namespace MeowFilm.Core.Debug;

public sealed record DebugLaunchOptions(
    bool Enabled,
    int Port,
    string Bind,
    string? DebugDir,
    IReadOnlyList<string> Modules,
    int InlineLimit,
    int EventBytesLimit,
    int KeepSessions,
    bool FirstChanceExceptions,
    string? DataRoot)
{
    public const int DefaultInlineLimit = 2048;
    public const int DefaultEventBytesLimit = 16384;
    public const int DefaultKeepSessions = 10;
    public const string DefaultBind = "127.0.0.1";

    public static DebugLaunchOptions Disabled { get; } = new(false, 0, DefaultBind, null, ["all"],
        DefaultInlineLimit, DefaultEventBytesLimit, DefaultKeepSessions, false, null);

    public static (DebugLaunchOptions Options, string? Error) Parse(string[]? args)
    {
        if (args is null || args.Length == 0) return (Disabled, null);
        bool enabled = args.Contains("--debug", StringComparer.Ordinal);
        // Non-debug launch ignores all --debug-* and --data-root options with zero side effects.
        if (!enabled) return (Disabled, null);

        int port = 0;
        string bind = DefaultBind;
        string? debugDir = null;
        IReadOnlyList<string> modules = ["all"];
        int inlineLimit = DefaultInlineLimit;
        int eventLimit = DefaultEventBytesLimit;
        int keep = DefaultKeepSessions;
        bool firstChance = false;
        string? dataRoot = null;

        for (int i = 0; i < args.Length; i++)
        {
            string arg = args[i];
            string flag = arg;
            string? inlineValue = null;
            if (arg.StartsWith("--debug-", StringComparison.Ordinal) ||
                arg.StartsWith("--data-root=", StringComparison.Ordinal))
            {
                int eq = arg.IndexOf('=');
                if (eq >= 0)
                {
                    flag = arg[..eq];
                    inlineValue = arg[(eq + 1)..];
                }
            }

            string? ParseIntOption(ref int value, int min, int max, string expected)
            {
                if (!TryOptionValue(args, ref i, flag, inlineValue, out var raw, out var error)) return error;
                return int.TryParse(raw, NumberStyles.None, CultureInfo.InvariantCulture, out value) && value >= min && value <= max
                    ? null : $"Invalid value for {flag}: '{raw}' (expected {expected}).";
            }
            string? ParsePathOption(out string? value)
            {
                value = null;
                if (!TryOptionValue(args, ref i, flag, inlineValue, out var raw, out var error)) return error;
                if (!TryNormalizeDirectoryPath(raw, flag, out var path, out error)) return error;
                value = path;
                return null;
            }

            switch (flag)
            {
                case "--debug":
                    break;
                case "--debug-first-chance":
                {
                    if (inlineValue is not null)
                    {
                        if (!TryParseBoolValue(inlineValue, out firstChance))
                            return (Disabled, $"Invalid value for --debug-first-chance: '{inlineValue}' (expected true|false|1|0).");
                    }
                    else if (i + 1 < args.Length && !args[i + 1].StartsWith('-') &&
                        TryParseBoolValue(args[i + 1], out var parsedBool))
                    {
                        firstChance = parsedBool;
                        i++;
                    }
                    else firstChance = true;
                    break;
                }
                case "--debug-port":
                    if (ParseIntOption(ref port, 0, 65535, "0..65535") is { } portError) return (Disabled, portError);
                    break;
                case "--debug-bind":
                {
                    if (!TryOptionValue(args, ref i, flag, inlineValue, out var raw, out var error)) return (Disabled, error);
                    string normalized = raw.Equals("localhost", StringComparison.OrdinalIgnoreCase) ? DefaultBind : raw;
                    if (!IPAddress.TryParse(normalized, out _))
                        return (Disabled, $"Invalid IP address for --debug-bind: '{raw}'.");
                    bind = normalized;
                    break;
                }
                case "--debug-dir":
                    if (ParsePathOption(out debugDir) is { } debugDirError) return (Disabled, debugDirError);
                    break;
                case "--debug-modules":
                {
                    if (!TryOptionValue(args, ref i, flag, inlineValue, out var raw, out var error)) return (Disabled, error);
                    var parsed = DebugCategories.ParseModules(raw);
                    if (parsed.Error is not null) return (Disabled, parsed.Error);
                    modules = parsed.Modules;
                    break;
                }
                case "--debug-inline-limit":
                    if (ParseIntOption(ref inlineLimit, 0, int.MaxValue, ">= 0") is { } inlineLimitError) return (Disabled, inlineLimitError);
                    break;
                case "--debug-event-limit":
                    if (ParseIntOption(ref eventLimit, 0, int.MaxValue, ">= 0") is { } eventLimitError) return (Disabled, eventLimitError);
                    break;
                case "--debug-keep":
                    if (ParseIntOption(ref keep, 1, int.MaxValue, ">= 1") is { } keepError) return (Disabled, keepError);
                    break;
                case "--data-root":
                    if (ParsePathOption(out dataRoot) is { } dataRootError) return (Disabled, dataRootError);
                    break;
                default:
                    if (flag.StartsWith("--debug-", StringComparison.Ordinal))
                        return (Disabled, $"Unknown debug option: '{flag}'.");
                    break;
            }
        }

        if (debugDir is not null && dataRoot is not null && PathsOverlap(debugDir, dataRoot))
            return (Disabled, $"--debug-dir ('{debugDir}') must not overlap with --data-root ('{dataRoot}').");

        return (new DebugLaunchOptions(true, port, bind, debugDir, modules, inlineLimit, eventLimit, keep, firstChance, dataRoot), null);
    }

    public static bool PathsOverlap(string a, string b)
    {
        var na = Path.GetFullPath(a).TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);
        var nb = Path.GetFullPath(b).TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);
        if (string.Equals(na, nb, StringComparison.OrdinalIgnoreCase)) return true;
        return na.StartsWith(nb + Path.DirectorySeparatorChar, StringComparison.OrdinalIgnoreCase) ||
               nb.StartsWith(na + Path.DirectorySeparatorChar, StringComparison.OrdinalIgnoreCase);
    }

    private static bool TryNormalizeDirectoryPath(string raw, string option, out string fullPath, out string? error)
    {
        fullPath = "";
        if (string.IsNullOrWhiteSpace(raw))
        {
            error = $"Invalid path for {option}: '{raw}'.";
            return false;
        }
        try
        {
            fullPath = Path.GetFullPath(raw);
            error = null;
            return true;
        }
        catch (Exception ex)
        {
            error = $"Invalid path for {option}: {ex.Message}";
            return false;
        }
    }

    private static bool TryParseBoolValue(string raw, out bool value)
    {
        value = raw.Equals("true", StringComparison.OrdinalIgnoreCase) || raw == "1";
        return value || raw.Equals("false", StringComparison.OrdinalIgnoreCase) || raw == "0";
    }

    private static bool TryOptionValue(string[] args, ref int index, string option, string? inlineValue, out string value, out string? error)
    {
        bool hasValue = inlineValue is not null || index + 1 < args.Length;
        value = inlineValue ?? (hasValue ? args[++index] : "");
        error = hasValue ? null : $"Missing value for {option}.";
        return hasValue;
    }
}
