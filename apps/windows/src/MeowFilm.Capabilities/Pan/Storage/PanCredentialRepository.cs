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

    internal Task<(IReadOnlyList<PanAccountRecord> Accounts, long Revision)> SaveAsync(
        string provider,
        PanCredentialsInput credentials,
        bool refresh,
        CancellationToken token) => database.WriteAsync(db =>
    {
        ValidateProvider(provider);
        var current = db.Query("SELECT account_revision,row_revision FROM pan_accounts WHERE provider=$provider", r => (r.GetInt64(0), r.GetInt64(1)), ("$provider", provider)).Single();
        Save(db, provider, credentials, current.Item1, current.Item2, refresh);
        return ReadAll(db);
    }, token);

    private static void Save(DatabaseSession db, string provider, PanCredentialsInput credentials,
        long accountRevision, long rowRevision, bool refresh)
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
        var current = db.Revision(Owner);
        db.CommitRevision(Owner, current);
    }

    internal static void ValidateProvider(string provider)
    {
        if (provider is not ("baidu" or "quark" or "uc" or "tianyi" or "yidong"))
            throw new BridgeException("INVALID_REQUEST");
    }

    internal Task<IReadOnlyList<string>> ImportAsync(IReadOnlyDictionary<string, PanCredentialsInput?> values, CancellationToken token) => database.WriteAsync(db =>
    {
        var changed = new List<string>();
        foreach (var (provider, credentials) in values)
        {
            ValidateProvider(provider);
            var current = db.Query("SELECT account_revision,row_revision FROM pan_accounts WHERE provider=$provider", r => (r.GetInt64(0), r.GetInt64(1)), ("$provider", provider)).Single();
            Save(db, provider, credentials ?? new(), current.Item1, current.Item2, false);
            changed.Add(provider);
        }
        return (IReadOnlyList<string>)changed;
    }, token);
}
