using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Encodings.Web;
using System.Text.Json.Nodes;
using MeowFilm.Platform.Storage;

namespace MeowFilm.App;

internal sealed record CloudSyncTransferDraft(
    string ProviderKind, string Mode, string Endpoint, string BasePath,
    string Username, string Password, string ServerUsername, string ServerPassword,
    bool CredentialsHidden, string MusicSyncMode, bool NovelFollowServer);

internal sealed record CloudSyncTransferValidation(CloudSyncTransferDraft? Draft, string? Error)
{
    public bool IsValid => Draft is not null;
}

internal static class CloudSyncSettingsTransfer
{
    private const string Prefix = "meowfilm-sync-v1:";
    private static readonly byte[] Aad = Encoding.UTF8.GetBytes("meowfilm-sync-v1");
    private static readonly byte[] KdfInfo = Encoding.UTF8.GetBytes("meowfilm-sync-webdav-connect-v1");
    private static readonly byte[] KdfIkm = Encoding.UTF8.GetBytes("meowfilm.sync.connect.webdav.v1.aes256gcm");
    private static readonly JsonSerializerOptions CompactJson = new() { WriteIndented = false, Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping };

    public static async Task<JsonObject?> ExportCloudSyncJsonAsync(IStorageDatabase dataStorage, CancellationToken cancellationToken = default)
    {
        var rows = await dataStorage.ReadAsync(db => db.Query("""
            SELECT provider_kind, mode, endpoint, base_path, username, password, server_username,
                   server_password, credentials_hidden, music_sync_mode, novel_follow_server
            FROM sync_profile WHERE singleton=1
            """, value => new CloudSyncTransferDraft(
                value.GetString(0), value.GetString(1), value.GetString(2), value.GetString(3),
                value.GetString(4), value.GetString(5), value.GetString(6), value.GetString(7),
                value.GetInt64(8) == 1, value.GetString(9), value.GetInt64(10) == 1)), cancellationToken).ConfigureAwait(false);
        var row = rows.FirstOrDefault();
        if (row is null || (string.IsNullOrWhiteSpace(row.Endpoint) && string.IsNullOrWhiteSpace(row.Username) && string.IsNullOrWhiteSpace(row.ServerUsername))) return null;
        if (row.ProviderKind == "webdav" && row.Mode == "server" && row.CredentialsHidden)
        {
            string package = Encrypt(new
            {
                format = "meowfilm.sync.connect", version = 1, provider = "webdav", mode = "server",
                endpoint = NormalizeEndpoint(row.Endpoint), basePath = NormalizeRemotePath(row.BasePath),
                webdavUsername = row.Username, webdavPassword = row.Password,
                serverUsername = row.ServerUsername.Trim(), serverPassword = row.ServerPassword,
                presets = new { musicSyncMode = row.MusicSyncMode, novelFollowServer = row.NovelFollowServer }
            });
            return new JsonObject
            {
                ["providerKind"] = row.ProviderKind, ["mode"] = row.Mode, ["credentialsHidden"] = true,
                ["encryptedPackage"] = package, ["musicSyncMode"] = row.MusicSyncMode,
                ["novelFollowServer"] = row.NovelFollowServer
            };
        }
        return new JsonObject
        {
            ["providerKind"] = row.ProviderKind, ["mode"] = row.Mode,
            ["endpoint"] = NormalizeEndpoint(row.Endpoint), ["basePath"] = row.ProviderKind == "http" ? "" : NormalizeRemotePath(row.BasePath),
            ["username"] = row.Username.Trim(), ["password"] = row.Password,
            ["serverUsername"] = row.ProviderKind == "webdav" && row.Mode == "server" ? row.ServerUsername.Trim() : "",
            ["serverPassword"] = row.ProviderKind == "webdav" && row.Mode == "server" ? row.ServerPassword : "",
            ["credentialsHidden"] = false, ["musicSyncMode"] = row.MusicSyncMode,
            ["novelFollowServer"] = row.NovelFollowServer
        };
    }

    public static CloudSyncTransferValidation ValidateAndDecode(JsonElement value)
    {
        try
        {
            if (value.ValueKind != JsonValueKind.Object) return new(null, "invalid_section");
            string provider = RequiredString(value, "providerKind");
            string mode = RequiredString(value, "mode");
            if (provider is not ("http" or "openlist" or "webdav") || mode is not ("single" or "server")) return new(null, "invalid_provider_or_mode");
            if (!value.TryGetProperty("credentialsHidden", out var h) || h.ValueKind is not (JsonValueKind.True or JsonValueKind.False)) return new(null, "invalid_credentials_hidden");
            bool hidden = h.GetBoolean();
            if (!value.TryGetProperty("musicSyncMode", out var mm) || mm.ValueKind != JsonValueKind.String || mm.GetString() is not ("server" or "shared")) return new(null, "invalid_music_sync_mode");
            string musicSync = mm.GetString()!;
            if (!value.TryGetProperty("novelFollowServer", out var nf) || nf.ValueKind is not (JsonValueKind.True or JsonValueKind.False)) return new(null, "invalid_novel_follow_server");
            bool novelFollow = nf.GetBoolean();
            if (hidden)
            {
                if (provider != "webdav" || mode != "server" || !value.TryGetProperty("encryptedPackage", out var encrypted) || encrypted.ValueKind != JsonValueKind.String)
                    return new(null, "credentials_hidden_guard");
                var payload = Decrypt(encrypted.GetString()!);
                if (payload.GetProperty("format").GetString() != "meowfilm.sync.connect" || payload.GetProperty("version").GetInt32() != 1 ||
                    payload.GetProperty("provider").GetString() != "webdav" || payload.GetProperty("mode").GetString() != "server") return new(null, "invalid_package");
                string encryptedBasePath = payload.TryGetProperty("basePath", out var rawPath) && rawPath.ValueKind == JsonValueKind.String ? rawPath.GetString()! : "/";
                string encryptedServerPassword = payload.TryGetProperty("serverPassword", out var rawServerPassword) && rawServerPassword.ValueKind == JsonValueKind.String ? rawServerPassword.GetString()! : "";
                var draft = new CloudSyncTransferDraft(provider, mode, NormalizeEndpoint(RequiredString(payload, "endpoint")),
                    NormalizeRemotePath(encryptedBasePath), RequiredString(payload, "webdavUsername"), RequiredString(payload, "webdavPassword"),
                    RequiredString(payload, "serverUsername").Trim(), encryptedServerPassword, true, musicSync, novelFollow);
                if (string.IsNullOrWhiteSpace(draft.ServerUsername)) return new(null, "invalid_server_username");
                return new(draft, null);
            }
            string endpoint = NormalizeEndpoint(RequiredString(value, "endpoint"));
            string basePath = provider == "http" ? "" : NormalizeRemotePath(RequiredString(value, "basePath"));
            string username = RequiredString(value, "username").Trim();
            if (!(provider == "webdav" && mode == "server") && username.Length == 0) return new(null, "invalid_username");
            string password = RequiredString(value, "password");
            string serverUsername = OptionalString(value, "serverUsername");
            string serverPassword = OptionalString(value, "serverPassword");
            if (provider == "webdav" && mode == "server" && string.IsNullOrWhiteSpace(serverUsername)) return new(null, "invalid_server_username");
            if (provider != "webdav" || mode != "server") { serverUsername = ""; serverPassword = ""; }
            return new(new(provider, mode, endpoint, basePath, username, password, serverUsername.Trim(), serverPassword, false, musicSync, novelFollow), null);
        }
        catch (Exception error)
        {
            return new(null, "invalid_cloud_sync:" + error.GetType().Name);
        }
    }

    public static async Task ApplyDraftAsync(IStorageDatabase dataStorage, CloudSyncTransferDraft draft, CancellationToken cancellationToken = default)
    {
        long now = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        await dataStorage.WriteAsync(db =>
        {
            db.Execute("""
                INSERT INTO sync_profile(singleton, enabled, provider_kind, mode, endpoint, base_path, username, password,
                    cached_token, server_username, server_password, server_role, credentials_hidden, music_sync_mode,
                    novel_follow_server, device_id, last_server_seq, migration_paused, migration_status_text, last_synced_at_ms, updated_at_ms)
                VALUES(1,0,$provider,$mode,$endpoint,$basePath,$username,$password,'',$serverUsername,$serverPassword,
                    'none',$hidden,$musicMode,$novelFollow,$device,0,0,'',0,$now)
                ON CONFLICT(singleton) DO UPDATE SET enabled=0, provider_kind=excluded.provider_kind, mode=excluded.mode,
                    endpoint=excluded.endpoint, base_path=excluded.base_path, username=excluded.username, password=excluded.password,
                    cached_token='', server_username=excluded.server_username, server_password=excluded.server_password,
                    server_role='none', credentials_hidden=excluded.credentials_hidden, music_sync_mode=excluded.music_sync_mode,
                    novel_follow_server=excluded.novel_follow_server,
                    device_id=CASE WHEN length(trim(sync_profile.device_id))>0 THEN sync_profile.device_id ELSE excluded.device_id END,
                    last_server_seq=0, migration_paused=0, migration_status_text='', last_synced_at_ms=0, updated_at_ms=excluded.updated_at_ms
                """, ("$provider", draft.ProviderKind), ("$mode", draft.Mode), ("$endpoint", draft.Endpoint), ("$basePath", draft.BasePath),
                ("$username", draft.Username), ("$password", draft.Password), ("$serverUsername", draft.ServerUsername),
                ("$serverPassword", draft.ServerPassword), ("$hidden", draft.CredentialsHidden ? 1 : 0),
                ("$musicMode", draft.MusicSyncMode), ("$novelFollow", draft.NovelFollowServer ? 1 : 0),
                ("$device", "win-" + Guid.NewGuid().ToString("D")), ("$now", now));
            db.Execute("DELETE FROM sync_outbox_events"); db.Execute("DELETE FROM sync_peer_cursors");
            db.Execute("DELETE FROM sync_domain_cursors"); db.Execute("DELETE FROM sync_tombstones");
            return true;
        }, cancellationToken).ConfigureAwait(false);
    }

    private static string Encrypt(object value)
    {
        byte[] salt = RandomNumberGenerator.GetBytes(16), iv = RandomNumberGenerator.GetBytes(12);
        byte[] key = HKDF.DeriveKey(HashAlgorithmName.SHA256, KdfIkm, 32, salt, KdfInfo);
        byte[] plain = JsonSerializer.SerializeToUtf8Bytes(value, CompactJson), cipher = new byte[plain.Length], tag = new byte[16];
        using (var aes = new AesGcm(key, 16)) aes.Encrypt(iv, plain, cipher, tag, Aad);
        byte[] packed = [.. salt, .. iv, .. tag, .. cipher];
        return Prefix + Convert.ToBase64String(packed).TrimEnd('=').Replace('+', '-').Replace('/', '_');
    }
    private static JsonElement Decrypt(string text)
    {
        if (!text.StartsWith(Prefix, StringComparison.Ordinal)) throw new FormatException("prefix");
        string encoded = text[Prefix.Length..];
        if (encoded.Length == 0 || encoded.Any(character => !(char.IsAsciiLetterOrDigit(character) || character is '-' or '_'))) throw new FormatException("base64url");
        byte[] packed = Convert.FromBase64String(encoded.Replace('-', '+').Replace('_', '/') + new string('=', (4 - encoded.Length % 4) % 4));
        if (packed.Length <= 44) throw new FormatException("payload");
        byte[] salt = packed[..16], iv = packed[16..28], tag = packed[28..44], cipher = packed[44..], plain = new byte[cipher.Length];
        byte[] key = HKDF.DeriveKey(HashAlgorithmName.SHA256, KdfIkm, 32, salt, KdfInfo);
        using (var aes = new AesGcm(key, 16)) aes.Decrypt(iv, cipher, tag, plain, Aad);
        using var doc = JsonDocument.Parse(plain);
        return doc.RootElement.Clone();
    }
    private static string RequiredString(JsonElement value, string key) => value.TryGetProperty(key, out var item) && item.ValueKind == JsonValueKind.String ? item.GetString()! : throw new FormatException(key);
    private static string OptionalString(JsonElement value, string key) => value.TryGetProperty(key, out var item) && item.ValueKind == JsonValueKind.String ? item.GetString()! : "";
    private static string NormalizeEndpoint(string endpoint)
    {
        if (!Uri.TryCreate(endpoint.Trim(), UriKind.Absolute, out var uri) || uri.Scheme is not ("http" or "https") || uri.UserInfo.Length != 0) throw new FormatException("endpoint");
        var builder = new UriBuilder(uri) { Query = "", Fragment = "" };
        return builder.Uri.ToString().TrimEnd('/');
    }
    private static string NormalizeRemotePath(string path)
    {
        path = path.Trim().Replace('\\', '/');
        if (path.Contains('\0')) throw new FormatException("basePath");
        var parts = path.Split('/', StringSplitOptions.RemoveEmptyEntries);
        if (parts.Any(part => part is "." or "..")) throw new FormatException("basePath");
        return "/" + string.Join('/', parts);
    }
}
