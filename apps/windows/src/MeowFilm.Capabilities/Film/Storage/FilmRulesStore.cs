using MeowFilm.Capabilities.Film.Rules;
using MeowFilm.Platform.Storage;

namespace MeowFilm.Capabilities;

internal static class FilmRulesStore
{
    internal const string Owner = "film.rules";

    internal static (FilmRuleSet? Rules, StorageRevision Revision) Read(DatabaseSession db)
    {
        var revision = db.Revision(Owner);
        if (revision == StorageRevision.Empty)
            return (null, revision);

        var rows = db.Query("""
            SELECT group_name,pattern,replacement,flags
            FROM film_rules
            ORDER BY group_name, position
            """,
            row => (
                Group: row.GetString(0),
                Pattern: row.GetString(1),
                Replacement: row.GetNullableString(2),
                Flags: row.GetNullableString(3)));

        var episodeClean = new List<string>();
        var episodeRules = new List<FilmMatchRule>();
        var movieRules = new List<FilmMatchRule>();
        var aggregate = new List<string>();
        var seasonRules = new List<FilmMatchRule>();

        foreach (var (group, pattern, replacement, flags) in rows)
        {
            switch (group)
            {
                case "episodeCleanRegexRules":
                    episodeClean.Add(pattern);
                    break;
                case "episodeRules":
                    episodeRules.Add(new FilmMatchRule(pattern, replacement ?? "", flags ?? ""));
                    break;
                case "movieRules":
                    movieRules.Add(new FilmMatchRule(pattern, replacement ?? "", flags ?? ""));
                    break;
                case "aggregateRegexRules":
                    aggregate.Add(pattern);
                    break;
                case "seasonRules":
                    seasonRules.Add(new FilmMatchRule(pattern, replacement ?? "", flags ?? ""));
                    break;
                default:
                    throw new StorageException(StorageError.Corrupt);
            }
        }

        return (new FilmRuleSet
        {
            EpisodeCleanRegexRules = episodeClean,
            EpisodeRules = episodeRules,
            MovieRules = movieRules,
            AggregateRegexRules = aggregate,
            SeasonRules = seasonRules
        }, revision);
    }

    internal static Task<(FilmRuleSet? Rules, StorageRevision Revision)> ReadAsync(
        IStorageDatabase database, CancellationToken token) =>
        database.ReadSnapshotAsync(Read, token);

    internal static Task<StorageRevision> SaveAsync(
        IStorageDatabase database,
        FilmRuleSet rules,
        StorageRevision expected,
        CancellationToken token) =>
        database.WriteAsync(db =>
        {
            if (db.Revision(Owner) != expected)
                throw new StorageException(StorageError.Conflict);

            static void UpsertRule(DatabaseSession session, string group, int pos, string pat, string? rep, string? flags)
            {
                session.Execute("""
                    INSERT INTO film_rules(group_name,position,pattern,replacement,flags)
                    VALUES($g,$pos,$pat,$rep,$flags)
                    ON CONFLICT(group_name,position) DO UPDATE SET
                        pattern=excluded.pattern,
                        replacement=excluded.replacement,
                        flags=excluded.flags
                    WHERE film_rules.pattern IS NOT excluded.pattern
                       OR film_rules.replacement IS NOT excluded.replacement
                       OR film_rules.flags IS NOT excluded.flags
                    """, ("$g", group), ("$pos", pos), ("$pat", pat), ("$rep", rep), ("$flags", flags));
            }

            static void TrimGroup(DatabaseSession session, string group, int count) =>
                session.Execute("DELETE FROM film_rules WHERE group_name=$g AND position>=$len",
                    ("$g", group), ("$len", count));

            foreach (var (group, rows, match) in rules.Groups())
            {
                for (int index = 0; index < rows.Count; index++)
                {
                    var rule = rows[index];
                    UpsertRule(db, group, index, rule.Pattern, match ? rule.Replace : null, match ? rule.Flags : null);
                }
                TrimGroup(db, group, rows.Count);
                db.Execute("""
                    INSERT INTO film_rule_groups(group_name,overridden,row_revision)
                    VALUES($g,1,1)
                    ON CONFLICT(group_name) DO UPDATE SET
                        overridden=1,
                        row_revision=film_rule_groups.row_revision+1
                    """, ("$g", group));
            }

            var rev = db.CommitRevision(Owner, expected);
            SyncOutboxHelper.EnqueueInTransaction(db, "film_preferences", "singleton", "upsert");
            return rev;
        }, token).ContinueWith(t =>
        {
            if (t.IsCompletedSuccessfully) SyncOutboxHelper.NotifyCommitted("film_preferences", "singleton");
            return t.GetAwaiter().GetResult();
        }, TaskContinuationOptions.ExecuteSynchronously);
}
