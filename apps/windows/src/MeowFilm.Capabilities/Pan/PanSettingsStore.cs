using System.Text.Json;
using MeowFilm.Core.Runtime;
using MeowFilm.Platform.Storage;

namespace MeowFilm.Capabilities;

internal sealed class PanSettingsStore(IRuntimeClient runtime, IStorageDatabase database)
{
    internal sealed record SaveOutcome(PanAccountSnapshot Account, RuntimeSettingsDelivery Delivery);
    private readonly Dictionary<(string Provider, long Revision), string> verified = new();
    private readonly object verificationLock = new();
    private readonly PanCredentialRepository repository = new(database);

    internal static IReadOnlyList<PanProviderDescriptor> Providers { get; } =
    [
        new("baidu", "百度网盘", ["cookie"], SupportsQr: true, SupportsRefresh: true),
        new("quark", "夸克网盘", ["cookie"], SupportsQr: true, SupportsRefresh: true),
        new("uc", "UC 网盘", ["cookie"], SupportsQr: true, SupportsRefresh: true),
        new("tianyi", "天翼云盘", ["cookie", "username", "password"], SupportsQr: false, SupportsRefresh: true),
        new("yidong", "移动云盘", ["authorization", "refreshedAt"], SupportsQr: false, SupportsRefresh: true)
    ];

    internal static PanProviderDescriptor? FindProvider(string provider)
    {
        foreach (var item in Providers)
            if (item.Provider == provider) return item;
        return null;
    }

    internal async Task<IReadOnlyList<PanAccountSnapshot>> ReadAsync(CancellationToken token)
    {
        try
        {
            var (rows, revision) = await repository.ReadAllAsync(token).ConfigureAwait(false);
            var byProvider = revision == 0
                ? new Dictionary<string, PanAccountRecord>(StringComparer.Ordinal)
                : rows.ToDictionary(r => r.Provider, StringComparer.Ordinal);
            return Providers.Select(provider =>
                ToSnapshot(provider.Provider, byProvider.GetValueOrDefault(provider.Provider))).ToArray();
        }
        catch (StorageException error) { throw MapStorageError(error); }
    }

    internal async Task<PanAccountSnapshot> ReadAsync(string provider, CancellationToken token)
    {
        try
        {
            var row = await repository.ReadOneAsync(provider, token).ConfigureAwait(false);
            return ToSnapshot(provider, row.AccountRevision > 0 ? row : null);
        }
        catch (StorageException error) { throw MapStorageError(error); }
    }

    internal async Task<IReadOnlyDictionary<string, string>> ReadCredentialsAsync(string provider, CancellationToken token)
    {
        try
        {
            var row = await repository.ReadOneAsync(provider, token).ConfigureAwait(false);
            return new Dictionary<string, string>(StringComparer.Ordinal)
            {
                ["cookie"] = row.Cookie ?? "",
                ["username"] = row.Username ?? "",
                ["password"] = row.Password ?? "",
                ["authorization"] = row.Authorization ?? ""
            };
        }
        catch (StorageException error) { throw MapStorageError(error); }
    }

    internal Task<SaveOutcome> SaveAsync(string provider, IReadOnlyDictionary<string, object> credentials,
        CancellationToken token = default) => ChangeAsync(provider, credentials, "replace", token);

    internal Task<SaveOutcome> ClearAsync(string provider, CancellationToken token = default) =>
        ChangeAsync(provider, new Dictionary<string, object>(), "clear", token);

    private async Task<SaveOutcome> ChangeAsync(string provider, IReadOnlyDictionary<string, object> credentials,
        string action, CancellationToken token)
    {
        var parsed = ParseCredentials(provider, credentials, "INVALID_REQUEST");
        IReadOnlyList<PanAccountRecord> savedRows;
        try
        {
            (savedRows, _) = await repository.SaveAsync(provider, parsed, refresh: false, token).ConfigureAwait(false);
        }
        catch (StorageException error) { throw MapStorageError(error); }
        var delivery = runtime is IRuntimeSettingsNotifications notifications
            ? await notifications.NotifySettingsChangedWithResultAsync(RuntimeSettingsChange.PanAccounts([provider], action), token).ConfigureAwait(false)
            : new RuntimeSettingsDelivery.RuntimeNotStarted();
        Invalidate(provider);
        SyncOutboxHelper.NotifyCommitted("film_pan_accounts", provider);
        return new(ToSnapshot(provider, savedRows.FirstOrDefault(r => r.Provider == provider)), delivery);
    }

    internal void SetVerified(PanAccountSnapshot account)
    {
        if (account.Revision is not > 0 || account.Status is not ("signedIn" or "expired")) return;
        lock (verificationLock) verified[(account.Provider, account.Revision.Value)] = account.Status;
    }

    internal static JsonElement UnwrapPanResult(JsonElement envelope)
    {
        try
        {
            string? actualContract = BridgeCodec.RequiredProperty(envelope, "contract").GetString();
            if (BridgeCodec.RequiredProperty(envelope, "ok").GetBoolean())
            {
                if (actualContract != "pan.runtime.v1") throw new BridgeException("INVALID_RESPONSE");
                return BridgeCodec.RequiredProperty(envelope, "value");
            }
            var code = BridgeCodec.RequiredProperty(envelope, "code").GetString();
            if (string.IsNullOrEmpty(code)) throw new BridgeException("INVALID_RESPONSE");
            throw new BridgeException(code);
        }
        catch (BridgeException) { throw; }
        catch { throw new BridgeException("INVALID_RESPONSE"); }
    }

    /// <summary>Mirrors runtime-observed expiry for the exact account revision; other statuses stay local.</summary>
    internal async Task SyncExpiredAsync(CancellationToken token)
    {
        var value = UnwrapPanResult(await runtime.CallAsync("pan.settings.get", new { }, token).ConfigureAwait(false));
        if (!value.TryGetProperty("accounts", out var accounts) ||
            accounts.ValueKind != JsonValueKind.Array)
            throw new BridgeException("INVALID_RESPONSE");
        foreach (var item in accounts.EnumerateArray())
        {
            var snapshot = PanAccountSnapshot.Read(item);
            if (snapshot.ErrorCode is not null || snapshot.Status != "expired" ||
                snapshot.Revision is not { } revision || revision <= 0) continue;
            lock (verificationLock) verified[(snapshot.Provider, revision)] = "expired";
        }
    }

    private void Invalidate(string provider)
    {
        lock (verificationLock)
            foreach (var key in verified.Keys.Where(key => key.Provider == provider).ToArray()) verified.Remove(key);
    }
    internal void InvalidateProvider(string provider) => Invalidate(provider);

    private static PanCredentialsInput ParseCredentials(string provider, IReadOnlyDictionary<string, object> credentials, string code) =>
        ParseFields(provider, credentials, code);
    internal static PanCredentialsInput ParseImport(string provider, IReadOnlyDictionary<string, object> credentials) => ParseCredentials(provider, credentials, "INVALID_REQUEST");

    private static PanCredentialsInput ParseFields(string provider, IEnumerable<KeyValuePair<string, object>> entries, string code)
    {
        var allowed = Fields(provider, code);
        string? cookie = null, username = null, password = null, authorization = null;
        long? refreshedAt = null;
        foreach (var (name, value) in entries)
        {
            if (!allowed.Contains(name)) throw new BridgeException(code);
            if (name == "refreshedAt")
            {
                long number = value switch
                {
                    int i => i,
                    long l => l,
                    JsonElement { ValueKind: JsonValueKind.Number } el when el.TryGetInt64(out long n) => n,
                    _ => throw new BridgeException(code)
                };
                if (number is < 0 or > BridgeCodec.MaximumSafeInteger) throw new BridgeException(code);
                refreshedAt = number;
                continue;
            }
            string? text = value switch
            {
                string s => s,
                JsonElement { ValueKind: JsonValueKind.String } el => el.GetString(),
                _ => null
            };
            if (text is null || text.Contains('\0') || name != "password" && text.IndexOfAny(['\r', '\n']) >= 0 || name == "password" && text.Length == 0)
                throw new BridgeException(code);
            switch (name)
            {
                case "cookie": cookie = text; break;
                case "username": username = text; break;
                case "password": password = text; break;
                case "authorization":
                    if (provider == "yidong" && !ValidYidongAuthorization(text)) throw new BridgeException(code);
                    authorization = text; break;
            }
        }
        return new PanCredentialsInput(cookie, username, password, authorization, refreshedAt);
    }

    private static bool ValidYidongAuthorization(string value)
    {
        string raw = System.Text.RegularExpressions.Regex.Replace(value.Trim(), "^Basic\\s+", "", System.Text.RegularExpressions.RegexOptions.IgnoreCase);
        if (!raw.Contains(':'))
        {
            try { raw = System.Text.Encoding.UTF8.GetString(Convert.FromBase64String(raw.Replace('-', '+').Replace('_', '/').PadRight((raw.Length + 3) / 4 * 4, '='))); }
            catch (FormatException) { return false; }
        }
        var pieces = raw.Split(':', 3);
        return pieces.Length == 3 && pieces.All(piece => !string.IsNullOrWhiteSpace(piece));
    }

    internal static string YidongAccount(string value)
    {
        string raw = System.Text.RegularExpressions.Regex.Replace(value.Trim(), "^Basic\\s+", "", System.Text.RegularExpressions.RegexOptions.IgnoreCase);
        if (!raw.Contains(':')) raw = System.Text.Encoding.UTF8.GetString(Convert.FromBase64String(raw.Replace('-', '+').Replace('_', '/').PadRight((raw.Length + 3) / 4 * 4, '=')));
        return raw.Split(':', 3)[1].Trim();
    }

    private static Exception MapStorageError(StorageException error) => error.Error switch
    {
        StorageError.Conflict => new PanAccountException("STALE_ACCOUNT"),
        StorageError.Corrupt or StorageError.UnsupportedVersion => new BridgeException("CORRUPT_STORAGE"),
        StorageError.Closed => new BridgeException("CLOSED"),
        _ => new BridgeException("STORAGE_ERROR")
    };

    private static HashSet<string> Fields(string provider, string code) =>
        (FindProvider(provider) ?? throw new BridgeException(code)).CredentialFields.ToHashSet(StringComparer.Ordinal);

    private PanAccountSnapshot ToSnapshot(string provider, PanAccountRecord? record)
    {
        var allowed = Fields(provider, "INVALID_REQUEST");
        if (record is null || record.AccountRevision <= 0)
            return new(provider, 0, false, "signedOut", []);
        var fields = new List<string>();
        if (allowed.Contains("cookie") && !string.IsNullOrWhiteSpace(record.Cookie)) fields.Add("cookie");
        if (allowed.Contains("username") && !string.IsNullOrWhiteSpace(record.Username)) fields.Add("username");
        if (allowed.Contains("password") && record.Password is { Length: > 0 }) fields.Add("password");
        if (allowed.Contains("authorization") && !string.IsNullOrWhiteSpace(record.Authorization)) fields.Add("authorization");
        if (allowed.Contains("refreshedAt") && record.RefreshedAtMs is > 0) fields.Add("refreshedAt");
        string status = fields.Count > 0 ? "unverified" : "signedOut";
        if (fields.Count > 0)
            lock (verificationLock) if (verified.TryGetValue((provider, record.AccountRevision), out var cached)) status = cached;
        return new(provider, record.AccountRevision, fields.Count > 0, status, fields.ToArray());
    }
}
