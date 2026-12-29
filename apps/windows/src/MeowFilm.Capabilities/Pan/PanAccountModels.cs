using System.ComponentModel;
using System.Globalization;
using System.Text.Json;
using MeowFilm.Core.Runtime;
using MeowFilm.Desktop;

namespace MeowFilm.Capabilities;

internal sealed record PanProviderDescriptor(
    string Provider,
    string Name,
    IReadOnlyList<string> CredentialFields,
    bool SupportsQr,
    bool SupportsRefresh)
{
    internal bool HasField(string field) => CredentialFields.Contains(field, StringComparer.Ordinal);
}

internal sealed class PanAccountException(string code) : Exception(code)
{
    internal string Code { get; } = code;
}

public sealed class PanCredentialField(string id)
{
    public string Id { get; } = id;
    public string Label => Id switch
    {
        "cookie" => "Cookie", "username" => "账号", "password" => "密码",
        "authorization" => "Authorization", "refreshedAt" => "刷新时间（毫秒）",
        _ => throw new BridgeException("INVALID_RESPONSE")
    };
    public bool IsNumber => Id is "refreshedAt";
    public bool IsSecret => Id is "cookie" or "password" or "authorization";
    public bool IsUserEditable => Id is not "refreshedAt";

    internal object Parse(string text)
    {
        if (!IsNumber) return text;
        if (!long.TryParse(text, NumberStyles.None, CultureInfo.InvariantCulture, out long value) ||
            value < 0 || value > BridgeCodec.MaximumSafeInteger)
            throw new BridgeException("INVALID_REQUEST");
        return value;
    }
}

internal sealed record PanAccountSnapshot(string Provider,
    long? Revision,
    bool? Configured,
    string? Status,
    string[]? Fields,
    string? ErrorCode = null)
{
    internal static PanAccountSnapshot Corrupt(string provider) => new(provider, null, null, null, null, "CORRUPT_STORAGE");

    internal static PanAccountSnapshot Read(JsonElement value)
    {
        if (value.ValueKind != JsonValueKind.Object ||
            !value.TryGetProperty("provider", out var providerVal) || providerVal.GetString() is not { } provider ||
            PanSettingsStore.FindProvider(provider) is not { } declaration)
            throw new BridgeException("INVALID_RESPONSE");
        if (value.TryGetProperty("errorCode", out var errVal))
        {
            return errVal.GetString() is "CORRUPT_STORAGE" or "STORAGE_ERROR" or "CLOSED"
                ? new(provider, null, null, null, null, errVal.GetString()) : throw new BridgeException("INVALID_RESPONSE");
        }
        if (!value.TryGetProperty("revision", out var revisionValue) || !revisionValue.TryGetInt64(out long revision) ||
            !value.TryGetProperty("configured", out var configuredValue) ||
            configuredValue.ValueKind is not (JsonValueKind.True or JsonValueKind.False) ||
            !value.TryGetProperty("status", out var statusValue) || statusValue.GetString() is not { } status ||
            !value.TryGetProperty("fields", out var fieldValues) || fieldValues.ValueKind != JsonValueKind.Array)
            throw new BridgeException("INVALID_RESPONSE");
        bool configured = configuredValue.GetBoolean();
        var fields = fieldValues.EnumerateArray().Select(item => item.GetString() ?? throw new BridgeException("INVALID_RESPONSE")).ToArray();
        if (fields.Any(field => !declaration.HasField(field)) ||
            status is not ("signedIn" or "expired" or "signedOut"))
            throw new BridgeException("INVALID_RESPONSE");
        return new(provider, revision, configured, status, fields);
    }
}

public sealed class PanAccountRow : INotifyPropertyChanged
{
    internal PanAccountRow(PanProviderDescriptor provider)
    {
        Provider = provider.Provider;
        Name = provider.Name;
        CredentialFields = provider.CredentialFields
            .Select(field => new PanCredentialField(field)).ToArray();
        foreach (var field in CredentialFields) _ = field.Label;
        SupportsQr = provider.SupportsQr;
        SupportsRefresh = provider.SupportsRefresh;
    }

    public string Provider { get; }
    public string Name { get; }
    public IReadOnlyList<PanCredentialField> CredentialFields { get; }
    public bool SupportsQr { get; }
    public bool SupportsRefresh { get; }
    public long? Revision => snapshot?.Revision;
    public bool Configured => snapshot?.Configured == true;
    public string? Status => verifying ? "verifying" : snapshot?.Status;
    public string? ErrorCode => snapshot?.ErrorCode;
    public string StatusText => ErrorCode is "CORRUPT_STORAGE" or "STORAGE_ERROR" or "CLOSED" ? "凭据不可用" :
        Status switch
        {
            "signedIn" => "已登录",
            "verifying" => "验证中",
            "unverified" => "未验证",
            "expired" => "失效",
            "signedOut" => "未登录",
            _ => ""
        };
    public ManagementStatusTone StatusTone => ErrorCode is "CORRUPT_STORAGE" or "STORAGE_ERROR" or "CLOSED" ? ManagementStatusTone.Failure :
        Status switch
        {
            "signedIn" => ManagementStatusTone.Success,
            "verifying" => ManagementStatusTone.Info,
            "unverified" => ManagementStatusTone.Warning,
            "expired" => ManagementStatusTone.Failure,
            _ => ManagementStatusTone.Neutral
        };
    public bool HasSnapshot => snapshot is not null;
    public bool IsBusy => Request is not null;
    public bool IsVerifying => verifying;
    public bool IsRefreshing { get; private set; }
    public bool IsLoggingOut { get; private set; }
    private string? SnapshotStatus => snapshot?.Status;
    public bool CanLogin => Available && !IsBusy && SnapshotStatus is ("signedOut" or "expired");
    public bool CanEdit => Available && !IsBusy;
    public bool CanRefresh => Available && SupportsRefresh && !verifying &&
        SnapshotStatus is ("signedIn" or "unverified") && (!IsBusy || IsRefreshing);
    public bool CanLogout => Available && Configured && SnapshotStatus is ("signedIn" or "unverified" or "expired") &&
        (!IsBusy || IsLoggingOut);
    public bool ShowLogin => HasSnapshot && SnapshotStatus is ("signedOut" or "expired");
    public bool ShowEdit => SnapshotStatus is ("signedIn" or "unverified");
    public bool ShowRefresh => SnapshotStatus is ("signedIn" or "unverified");
    public bool ShowLogout => SnapshotStatus is ("signedIn" or "unverified" or "expired");
    public string LoginText => SnapshotStatus == "expired" ? "重新登录" : "登录";
    internal CancellationTokenSource? Request;
    internal bool Editing;
    internal bool Active;
    private PanAccountSnapshot? snapshot;
    private bool verifying;
    private bool Available => Active && snapshot is { ErrorCode: null, Revision: not null } && !Editing;

    internal void Publish(PanAccountSnapshot value)
    {
        if (value.Provider != Provider) throw new BridgeException("INVALID_RESPONSE");
        if (value.ErrorCode is null && value.Revision < Revision) return;
        snapshot = value;
        Changed();
    }
    internal void SetVerifying(bool value)
    {
        if (verifying == value) return;
        verifying = value;
        Changed();
    }
    internal void SetRefreshing(bool value)
    {
        if (IsRefreshing == value) return;
        IsRefreshing = value;
        Changed();
    }
    internal void SetLoggingOut(bool value)
    {
        if (IsLoggingOut == value) return;
        IsLoggingOut = value;
        Changed();
    }
    internal void Changed()
    {
        foreach (string name in new[] { nameof(Revision), nameof(Configured), nameof(Status), nameof(StatusText), nameof(ErrorCode),
            nameof(StatusTone), nameof(HasSnapshot), nameof(IsBusy), nameof(IsVerifying),
            nameof(IsRefreshing), nameof(IsLoggingOut),
            nameof(CanLogin), nameof(CanEdit), nameof(CanRefresh), nameof(CanLogout),
            nameof(ShowLogin), nameof(ShowEdit), nameof(ShowRefresh), nameof(ShowLogout), nameof(LoginText) })
            PropertyChanged?.Invoke(this, new(name));
    }
    public event PropertyChangedEventHandler? PropertyChanged;
}
