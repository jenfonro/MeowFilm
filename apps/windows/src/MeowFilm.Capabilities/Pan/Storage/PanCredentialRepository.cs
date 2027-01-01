using MeowFilm.Core.Runtime;
using MeowFilm.Platform.Storage;

namespace MeowFilm.Capabilities;

internal sealed record PanAccountRecord(
    string Provider,
    long AccountRevision,
    long RowRevision,
    string? Cookie,
    string? Username,
    string? Password,
    string? Authorization,
    long? RefreshedAtMs);

internal readonly record struct PanCredentialsInput(
    string? Cookie,
    string? Username,
    string? Password,
    string? Authorization,
    long? RefreshedAtMs);

/// <summary>Five plaintext provider rows. Refreshes and replacements have separate durable revisions.</summary>
internal sealed class PanCredentialRepository(IStorageDatabase database)
{
    internal const string Owner = "pan.accounts";
    internal sealed record ImportResult(IReadOnlyList<string> Changed, int Applied, int Unchanged, int Unadopted);

    private static PanAccountRecord ReadRow(Microsoft.Data.Sqlite.SqliteDataReader row) => new(
        row.GetString(0),
        row.GetInt64(1),
        row.GetInt64(2),
        row.GetNullableString(3),
        row.GetNullableString(4),
        row.GetNullableString(5),
        row.GetNullableString(6),
        row.GetNullableInt64(7));

    private static (IReadOnlyList<PanAccountRecord> Accounts, long Revision) ReadAll(DatabaseSession db)
    {
        long revision = db.Revision(Owner).Revision;
        var rows = db.Query("""
            SELECT provider,account_revision,row_revision,cookie,username,password,authorization,refreshed_at_ms
            FROM pan_accounts
            WHERE account_revision>0
            ORDER BY provider
            """, ReadRow);
        return (rows, revision);
    }

    internal Task<(IReadOnlyList<PanAccountRecord> Accounts, long Revision)> ReadAllAsync(CancellationToken token) =>
        database.ReadSnapshotAsync(ReadAll, token);

    internal Task<PanAccountRecord> ReadOneAsync(string provider, CancellationToken token) => database.ReadAsync(db =>
    {
        ValidateProvider(provider);
        return db.Query("""
            SELECT provider,account_revision,row_revision,cookie,username,password,authorization,refreshed_at_ms
            FROM pan_accounts
            WHERE provider=$provider
            """, ReadRow, ("$provider", provider)).Single();
    }, token);

    internal Task<PanAccountRecord> SaveAsync(
        string provider,
        PanCredentialsInput credentials,
        bool refresh,
        CancellationToken token) => database.WriteAsync(db =>
    {
        ValidateProvider(provider);
        var current = db.Query("SELECT account_revision,row_revision FROM pan_accounts WHERE provider=$provider", r => (r.GetInt64(0), r.GetInt64(1)), ("$provider", provider)).Single();
        long nextAccountRevision = current.Item1 + (refresh ? 0 : 1);
        long nextRowRevision = current.Item2 + 1;
        Save(db, provider, credentials, current.Item1, current.Item2, refresh);
        return new PanAccountRecord(
            provider,
            nextAccountRevision,
            nextRowRevision,
            credentials.Cookie,
            credentials.Username,
            credentials.Password,
            credentials.Authorization,
            credentials.RefreshedAtMs);
    }, token);

    private static void Save(DatabaseSession db, string provider, PanCredentialsInput credentials,
        long accountRevision, long rowRevision, bool refresh, bool commitOwner = true)
    {
        if (accountRevision < 0 || rowRevision < 0 || refresh && accountRevision == 0)
            throw new StorageException(StorageError.Corrupt);
        if (db.Execute("""
            UPDATE pan_accounts
            SET account_revision=$next, row_revision=row_revision+1,
                cookie=$cookie, username=$username, password=$password,
                authorization=$authorization, refreshed_at_ms=$refreshedAt
            WHERE provider=$provider AND account_revision=$account AND row_revision=$row
            """,
            ("$provider", provider),
            ("$account", accountRevision),
            ("$row", rowRevision),
            ("$next", accountRevision + (refresh ? 0 : 1)),
            ("$cookie", credentials.Cookie),
            ("$username", credentials.Username),
            ("$password", credentials.Password),
            ("$authorization", credentials.Authorization),
            ("$refreshedAt", credentials.RefreshedAtMs)) != 1)
            throw new StorageException(StorageError.Conflict);
        if (commitOwner)
            db.BumpRevision(Owner);
        bool isEmpty = credentials.Cookie is null && credentials.Username is null &&
            credentials.Password is null && credentials.Authorization is null && credentials.RefreshedAtMs is null;
        SyncOutboxHelper.EnqueueInTransaction(db, "film_pan_accounts", provider, isEmpty ? "delete" : "upsert");
    }

    internal static void ValidateProvider(string provider)
    {
        if (provider is not ("baidu" or "quark" or "uc" or "tianyi" or "yidong"))
            throw new BridgeException("INVALID_REQUEST");
    }

    internal Task<ImportResult> ImportAsync(
        IReadOnlyDictionary<string, PanCredentialsInput?> values,
        CancellationToken token,
        long? skipIfDirtyAfterSeq = null) => database.WriteAsync(db =>
    {
        var changed = new List<string>();
        int applied = 0, unchanged = 0, unadopted = 0;
        foreach (var (provider, credentials) in values)
        {
            ValidateProvider(provider);
            if (skipIfDirtyAfterSeq is { } afterSeq &&
                SyncOutboxHelper.HasNewerOutboxInTransaction(db, "film_pan_accounts", provider, afterSeq))
            {
                unchanged++;
                continue;
            }
            var current = db.Query("SELECT account_revision,row_revision,cookie,username,password,authorization,refreshed_at_ms FROM pan_accounts WHERE provider=$provider",
                r => new PanAccountRecord(provider, r.GetInt64(0), r.GetInt64(1), r.GetNullableString(2), r.GetNullableString(3), r.GetNullableString(4), r.GetNullableString(5), r.GetNullableInt64(6)), ("$provider", provider)).Single();
            if (credentials is not { } incoming)
            {
                if (IsEmpty(current)) { unchanged++; continue; }
                Save(db, provider, new(), current.AccountRevision, current.RowRevision, false, commitOwner: false);
                changed.Add(provider); applied++; continue;
            }
            var next = Merge(provider, current, incoming, out bool accountChanged);
            if (next is null) { unadopted++; continue; }
            if (current.Cookie == next.Cookie && current.Username == next.Username && current.Password == next.Password && current.Authorization == next.Authorization && current.RefreshedAtMs == next.RefreshedAtMs)
            { unchanged++; continue; }
            if (db.Execute("UPDATE pan_accounts SET account_revision=$account,row_revision=row_revision+1,cookie=$cookie,username=$username,password=$password,authorization=$authorization,refreshed_at_ms=$refreshed WHERE provider=$provider AND row_revision=$row",
                ("$provider", provider), ("$account", current.AccountRevision + (accountChanged ? 1 : 0)), ("$row", current.RowRevision), ("$cookie", next.Cookie), ("$username", next.Username), ("$password", next.Password), ("$authorization", next.Authorization), ("$refreshed", next.RefreshedAtMs)) != 1) throw new StorageException(StorageError.Conflict);
            SyncOutboxHelper.EnqueueInTransaction(db, "film_pan_accounts", provider, "upsert");
            changed.Add(provider); applied++;
        }
        if (changed.Count > 0) db.BumpRevision(Owner);
        return new ImportResult(changed, applied, unchanged, unadopted);
    }, token);

    private static bool IsEmpty(PanAccountRecord account) =>
        account.Cookie is null && account.Username is null && account.Password is null &&
        account.Authorization is null && account.RefreshedAtMs is null;

    private static PanAccountRecord? Merge(string provider, PanAccountRecord current, PanCredentialsInput incoming, out bool accountChanged)
    {
        accountChanged = false;
        if (provider is "baidu" or "quark" or "uc")
        {
            if (incoming.Cookie is null) return null;
            accountChanged = current.Cookie != incoming.Cookie;
            return current with { Cookie = incoming.Cookie };
        }
        if (provider == "yidong")
        {
            if (incoming.Authorization is null)
            {
                if (incoming.RefreshedAtMs is null || current.Authorization is null) return null;
                return current with { RefreshedAtMs = incoming.RefreshedAtMs };
            }
            bool sameAccount = current.Authorization is not null && PanSettingsStore.YidongAccount(current.Authorization) == PanSettingsStore.YidongAccount(incoming.Authorization);
            accountChanged = !sameAccount;
            return current with { Authorization = incoming.Authorization, RefreshedAtMs = incoming.RefreshedAtMs ?? (sameAccount ? current.RefreshedAtMs : null) };
        }
        if (incoming.Username is null && incoming.Password is null)
        {
            if (incoming.Cookie is null) return null;
            if (current.Username is { Length: > 0 } && current.Password is { Length: > 0 })
                return current.Cookie == incoming.Cookie ? current : null;
            accountChanged = current.Cookie != incoming.Cookie;
            return current with { Cookie = incoming.Cookie };
        }
        if (incoming.Username is not null && incoming.Password is null && incoming.Cookie is not null &&
            current.Username == incoming.Username && current.Username is { Length: > 0 } && current.Password is { Length: > 0 })
            return current with { Cookie = incoming.Cookie };
        if (incoming.Username is null || incoming.Password is null) return null;
        bool sameUser = current.Username is { Length: > 0 } && current.Password is { Length: > 0 } && current.Username == incoming.Username;
        accountChanged = !sameUser;
        return new(provider, current.AccountRevision, current.RowRevision,
            incoming.Cookie ?? (sameUser && current.Password == incoming.Password ? current.Cookie : null), incoming.Username, incoming.Password, null, null);
    }

}
