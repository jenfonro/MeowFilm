using MeowFilm.Platform.Storage;

namespace MeowFilm.Capabilities;

internal sealed record StoredNovelSourceRow(
    string InstallationId,
    long Revision,
    string Name,
    string SourceUrl,
    string Group,
    double Order,
    bool Enabled,
    bool EnabledExplore,
    string Protocol,
    StorageValue? Definition);

internal static class NovelSourceStore
{
    private const long MaximumRevision = 9007199254740991;

    internal static (StoredNovelSourceRow[] Sources, long Revision, StorageRevision StorageRevision) Load(DatabaseSession db, string owner)
    {
        var storageRevision = db.Revision(owner);
        var sources = db.Query("""
            SELECT installation_id,revision,name,source_url,source_group,sort_order,enabled,enabled_explore,protocol
            FROM novel_sources
            ORDER BY position, installation_id
            """, row =>
            {
                string id = row.GetString(0);
                long sourceRev = row.GetInt64(1);
                string name = row.GetString(2);
                string url = row.GetString(3);
                string group = row.GetString(4);
                double order = row.GetDouble(5);
                bool enabled = row.GetBool(6);
                bool enabledExplore = row.GetBool(7);
                string protocol = row.GetString(8);
                if (string.IsNullOrWhiteSpace(id) || string.IsNullOrWhiteSpace(url) ||
                    sourceRev is < 1 or > MaximumRevision || protocol is not ("legado" or "qysg") ||
                    !double.IsFinite(order) || order <= -1e308 || order >= 1e308)
                    throw new StorageException(StorageError.Corrupt);
                return new StoredNovelSourceRow(id, sourceRev, name, url, group, order, enabled, enabledExplore, protocol, null);
            }).ToArray();

        if (storageRevision == StorageRevision.Empty)
        {
            if (sources.Length > 0) throw new StorageException(StorageError.Corrupt);
            return ([], 1, storageRevision);
        }
        long revision = checked(storageRevision.Revision + 1);
        if (revision is < 1 or > MaximumRevision)
            throw new StorageException(StorageError.Corrupt);
        return (sources, revision, storageRevision);
    }

    internal static StorageRevision Save(
        DatabaseSession db,
        string owner,
        StorageRevision expected,
        long nextRevision,
        IReadOnlyList<StoredNovelSourceRow> previous,
        IReadOnlyList<StoredNovelSourceRow> sources)
    {
        if (db.Revision(owner) != expected)
            throw new StorageException(StorageError.Conflict);
        if (nextRevision != expected.Revision + 2)
            throw new StorageException(StorageError.Conflict);

        var prevMap = previous.Select((s, i) => (s.InstallationId, Pos: i, Source: s))
            .ToDictionary(x => x.InstallationId, x => (x.Pos, x.Source), StringComparer.Ordinal);
        var desiredIds = sources.Select(s => s.InstallationId).ToHashSet(StringComparer.Ordinal);
        foreach (var id in prevMap.Keys)
            if (!desiredIds.Contains(id))
                db.Execute("DELETE FROM novel_sources WHERE installation_id=$id", ("$id", id));

        for (int i = 0; i < sources.Count; i++)
        {
            var source = sources[i];
            if (source.Definition is { Kind: not StorageValueKind.Object })
                throw new StorageException(StorageError.InvalidRequest);
            bool hadOld = prevMap.TryGetValue(source.InstallationId, out var old);
            if (hadOld && old.Pos == i && RowEquals(old.Source, source))
                continue;

            db.Execute("""
                INSERT INTO novel_sources(
                    installation_id,position,revision,name,source_url,source_group,sort_order,enabled,enabled_explore,protocol)
                VALUES($id,$pos,$rev,$name,$url,$grp,$ord,$enabled,$explore,$proto)
                ON CONFLICT(installation_id) DO UPDATE SET
                    position=excluded.position,
                    revision=excluded.revision,
                    name=excluded.name,
                    source_url=excluded.source_url,
                    source_group=excluded.source_group,
                    sort_order=excluded.sort_order,
                    enabled=excluded.enabled,
                    enabled_explore=excluded.enabled_explore,
                    protocol=excluded.protocol
                """,
                ("$id", source.InstallationId),
                ("$pos", i),
                ("$rev", source.Revision),
                ("$name", source.Name),
                ("$url", source.SourceUrl),
                ("$grp", source.Group),
                ("$ord", source.Order),
                ("$enabled", source.Enabled),
                ("$explore", source.EnabledExplore),
                ("$proto", source.Protocol));

            if (source.Definition is not null && (!hadOld || !StorageValue.StructuralEquals(old.Source.Definition, source.Definition)))
                TypedValueNodes.Replace(db, "novel_source_definition_nodes",
                    [("installation_id", source.InstallationId)], source.Definition, omitEmptyObject: false);
        }

        return db.CommitRevision(owner, expected);
    }

    private static bool RowEquals(StoredNovelSourceRow a, StoredNovelSourceRow b) =>
        a.InstallationId == b.InstallationId && a.Revision == b.Revision && a.Name == b.Name &&
        a.SourceUrl == b.SourceUrl && a.Group == b.Group && a.Order == b.Order &&
        a.Enabled == b.Enabled && a.EnabledExplore == b.EnabledExplore && a.Protocol == b.Protocol &&
        StorageValue.StructuralEquals(a.Definition, b.Definition);

    internal static StorageValue LoadDefinition(DatabaseSession db, string installationId)
    {
        var definition = TypedValueNodes.ReadObject(db, "novel_source_definition_nodes", [("installation_id", installationId)]);
        return definition is { Kind: StorageValueKind.Object } ? definition : throw new StorageException(StorageError.Corrupt);
    }
}
