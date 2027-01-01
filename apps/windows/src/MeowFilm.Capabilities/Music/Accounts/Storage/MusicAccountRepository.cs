// SPDX-License-Identifier: GPL-3.0-only
using MeowFilm.Platform.Storage;

namespace MeowFilm.Capabilities.Accounts;

internal sealed class StoredAccount
{
    internal long Generation { get; init; }
    internal string? Cookie { get; init; }
    internal MusicAccountProfile? Profile { get; init; }
    internal string? Scope { get; init; }
    internal long? ValidatedAt { get; init; }
    internal bool ShareEnabled { get; init; }
    public override string ToString() => "StoredAccount (redacted)";
}

internal sealed class AccountSnapshot(IReadOnlyDictionary<string, StoredAccount> accounts, StorageRevision revision)
{
    internal StorageRevision Revision { get; } = revision;
    internal StoredAccount Get(string platform) =>
        accounts.TryGetValue(platform, out var account) ? account : new StoredAccount();
    public override string ToString() => "AccountSnapshot (redacted)";
}

/// <summary>Plaintext typed account rows; routine reads materialize only the requested platform.</summary>
internal sealed class MusicAccountRepository(IStorageDatabase database)
{
    internal Task<AccountSnapshot> ReadAsync(string? platform, CancellationToken token) => database.ReadSnapshotAsync(db =>
    {
        var revision = db.Revision(MusicAccountOwner.StorageOwner);
        var accounts = new Dictionary<string, StoredAccount>(StringComparer.Ordinal);
        if (platform is not null)
        {
            string target = AccountRules.Platform(platform);
            if (ReadPlatform(db, target) is { } account)
                accounts.Add(target, account);
        }
        else
        {
            foreach (var name in AccountRules.Platforms)
                if (ReadPlatform(db, name) is { } account)
                    accounts.Add(name, account);
        }
        return new AccountSnapshot(accounts, revision);
    }, token);

    internal Task<(StoredAccount Committed, StorageRevision Revision)> ReplaceAsync(
        string platform,
        StoredAccount expected,
        StoredAccount next,
        StorageRevision? expectedRevision,
        CancellationToken token,
        long? skipIfDirtyAfterSeq = null)
    {
        string target = AccountRules.Platform(platform);
        return database.WriteAsync(db =>
        {
            var currentRevision = db.Revision(MusicAccountOwner.StorageOwner);
            if (skipIfDirtyAfterSeq is { } afterSeq &&
                SyncOutboxHelper.HasNewerOutboxInTransaction(db, "music_accounts", target, afterSeq))
                return (expected, currentRevision);

            if (expectedRevision is { } rev && currentRevision != rev)
                throw new StorageException(StorageError.Conflict);

            var current = ReadPlatform(db, target) ?? new StoredAccount();
            if (current.Generation != expected.Generation ||
                current.Scope != expected.Scope ||
                current.Profile?.UserId != expected.Profile?.UserId)
                throw new StorageException(StorageError.Conflict);
            AccountRules.Require(next.Generation == current.Generation + 1 && next.Generation <= AccountRules.MaxInteger, "LIMIT");

            // Force share_enabled = 0 on logout or account switch (different user_id) in the same SQLite transaction!
            bool effectiveShareEnabled = next.Cookie is not null &&
                current.Profile?.UserId == next.Profile?.UserId
                ? next.ShareEnabled
                : false;
            var committedAccount = next.ShareEnabled == effectiveShareEnabled
                ? next
                : new StoredAccount
                {
                    Generation = next.Generation,
                    Cookie = next.Cookie,
                    Profile = next.Profile,
                    Scope = next.Scope,
                    ValidatedAt = next.ValidatedAt,
                    ShareEnabled = effectiveShareEnabled
                };

            db.Execute("""
                INSERT INTO music_accounts(
                    platform,generation,cookie,scope,validated_at_ms,
                    profile_platform,profile_user_id,profile_display_name,profile_avatar,share_enabled)
                VALUES($plat,$gen,$cookie,$scope,$valAt,$pPlat,$pUid,$pName,$pAvatar,$share)
                ON CONFLICT(platform) DO UPDATE SET
                    generation=excluded.generation,
                    cookie=excluded.cookie,
                    scope=excluded.scope,
                    validated_at_ms=excluded.validated_at_ms,
                    profile_platform=excluded.profile_platform,
                    profile_user_id=excluded.profile_user_id,
                    profile_display_name=excluded.profile_display_name,
                    profile_avatar=excluded.profile_avatar,
                    share_enabled=excluded.share_enabled
                """,
                ("$plat", target),
                ("$gen", committedAccount.Generation),
                ("$cookie", committedAccount.Cookie),
                ("$scope", committedAccount.Scope),
                ("$valAt", committedAccount.ValidatedAt),
                ("$pPlat", committedAccount.Profile?.Platform),
                ("$pUid", committedAccount.Profile?.UserId),
                ("$pName", committedAccount.Profile?.DisplayName),
                ("$pAvatar", committedAccount.Profile?.Avatar),
                ("$share", committedAccount.ShareEnabled));

            var actual = db.CommitRevision(MusicAccountOwner.StorageOwner, currentRevision);
            SyncOutboxHelper.EnqueueInTransaction(db, "music_accounts", target, committedAccount.Cookie is null ? "delete" : "upsert");
            return (committedAccount, actual);
        }, token);
    }

    internal Task<(StoredAccount Committed, StorageRevision Revision)> SetShareEnabledAsync(
        string platform,
        bool shareEnabled,
        CancellationToken token)
    {
        string target = AccountRules.Platform(platform);
        return database.WriteAsync(db =>
        {
            var expectedRevision = db.Revision(MusicAccountOwner.StorageOwner);
            var current = ReadPlatform(db, target) ?? new StoredAccount();
            if (current.Cookie is null)
                throw new StorageException(StorageError.InvalidRequest);
            if (current.ShareEnabled == shareEnabled)
                return (current, expectedRevision);

            db.Execute("UPDATE music_accounts SET share_enabled=$share WHERE platform=$plat",
                ("$share", shareEnabled), ("$plat", target));
            var actual = db.CommitRevision(MusicAccountOwner.StorageOwner, expectedRevision);
            SyncOutboxHelper.EnqueueInTransaction(db, "music_accounts", target, "upsert");
            return (new StoredAccount
            {
                Generation = current.Generation,
                Cookie = current.Cookie,
                Profile = current.Profile,
                Scope = current.Scope,
                ValidatedAt = current.ValidatedAt,
                ShareEnabled = shareEnabled
            }, actual);
        }, token);
    }

    private static StoredAccount? ReadPlatform(DatabaseSession db, string platform)
    {
        if (!db.TryQuerySingle("""
            SELECT generation,cookie,scope,validated_at_ms,
                   profile_platform,profile_user_id,profile_display_name,profile_avatar,share_enabled
            FROM music_accounts
            WHERE platform=$plat
            """,
            row =>
            {
                long generation = row.GetInt64(0);
                string? cookie = row.GetNullableString(1);
                string? scope = row.GetNullableString(2);
                long? validatedAt = row.GetNullableInt64(3);
                string? pPlatform = row.GetNullableString(4);
                string? pUserId = row.GetNullableString(5);
                string? pDisplayName = row.GetNullableString(6);
                string? pAvatar = row.GetNullableString(7);
                bool shareEnabled = row.GetBool(8);
                var profile = cookie is not null && pPlatform is not null && pUserId is not null && pDisplayName is not null
                    ? new MusicAccountProfile(pPlatform, pUserId, pDisplayName, pAvatar)
                    : null;
                return new StoredAccount
                {
                    Generation = generation,
                    Cookie = cookie,
                    Profile = profile,
                    Scope = scope,
                    ValidatedAt = validatedAt,
                    ShareEnabled = shareEnabled
                };
            },
            out var account,
            ("$plat", platform)))
            return null;
        return account;
    }
}
