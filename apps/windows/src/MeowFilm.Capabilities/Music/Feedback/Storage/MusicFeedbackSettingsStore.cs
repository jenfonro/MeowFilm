using System.Collections.ObjectModel;
using MeowFilm.Platform.Storage;

namespace MeowFilm.Capabilities.Feedback;

internal static class MusicFeedbackSettingsStore
{
    internal const string Owner = MusicFeedbackSettingsOwner.StorageOwner;

    internal static Task<(MusicFeedbackSettings Settings, StorageRevision StorageRevision)> ReadAsync(
        IStorageDatabase database, CancellationToken token) =>
        database.ReadSnapshotAsync(db =>
        {
            var storageRevision = db.Revision(Owner);
            if (storageRevision == StorageRevision.Empty)
                return (new MusicFeedbackSettings(0, Array.Empty<string>()), storageRevision);

            var enabled = db.Query("""
                SELECT platform
                FROM music_feedback_platforms
                WHERE scope='device' AND enabled=1
                ORDER BY position
                """,
                row => row.GetString(0)).ToArray();

            return (new MusicFeedbackSettings(storageRevision.Revision, new ReadOnlyCollection<string>(enabled)), storageRevision);
        }, token);

    internal static Task<StorageRevision> SaveAsync(
        IStorageDatabase database,
        MusicFeedbackSettings next,
        StorageRevision expected,
        CancellationToken token) =>
        database.WriteAsync(db =>
        {
            if (db.Revision(Owner) != expected || next.Revision != expected.Revision + 1)
                throw new StorageException(StorageError.Conflict);

            var nextSet = next.Enabled.ToHashSet(StringComparer.Ordinal);
            string[] platforms = ["wy", "tx", "kg"];
            for (int position = 0; position < platforms.Length; position++)
            {
                string platform = platforms[position];
                db.Execute("""
                    INSERT INTO music_feedback_platforms(scope,platform,enabled,position)
                    VALUES('device',$plat,$enabled,$position)
                    ON CONFLICT(scope,platform) DO UPDATE SET enabled=excluded.enabled,position=excluded.position
                    """, ("$plat", platform), ("$enabled", nextSet.Contains(platform)), ("$position", position));
            }

            return db.CommitRevision(Owner, expected);
        }, token);
}
