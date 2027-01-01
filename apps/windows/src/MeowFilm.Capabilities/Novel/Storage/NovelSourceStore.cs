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
    bool EnabledSearch,
    string Protocol,
    StorageValue? Definition,
    NovelSource? Projection = null,
    NovelSourceDetection? Detection = null);

internal static class NovelSourceStore
{
    private const long MaximumRevision = 9007199254740991;

    internal static (StoredNovelSourceRow[] Sources, long Revision, StorageRevision StorageRevision) Load(DatabaseSession db, string owner)
    {
        var storageRevision = db.Revision(owner);
        var steps = db.Query("""
            SELECT installation_id,operation,state,error FROM novel_source_probe_steps ORDER BY installation_id,position
            """, row => (Id: row.GetString(0), Step: new NovelSourceProbeStep(row.GetString(1), row.GetString(2), row.GetNullableString(3))))
            .ToLookup(row => row.Id, row => row.Step, StringComparer.Ordinal);
        var rows = db.Query("""
            SELECT installation_id,revision,name,source_url,source_group,sort_order,enabled,enabled_explore,enabled_search,protocol,detection_result,detection_checked_at_ms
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
                bool enabledSearch = row.GetBool(8);
                string protocol = row.GetString(9);
                if (string.IsNullOrWhiteSpace(id) || string.IsNullOrWhiteSpace(url) ||
                    sourceRev is < 1 or > MaximumRevision || protocol is not ("legado" or "qysg") ||
                    !double.IsFinite(order) || order <= -1e308 || order >= 1e308)
                    throw new StorageException(StorageError.Corrupt);
                var detection = row.GetNullableString(10) is { } result
                    ? new NovelSourceDetection(result, row.GetInt64(11), Array.AsReadOnly(steps[id].ToArray())) : null;
                return new StoredNovelSourceRow(id, sourceRev, name, url, group, order, enabled, enabledExplore,
                    enabledSearch, protocol, null, Detection: detection);
            }).ToArray();

        var hints = db.Query("""
            SELECT n.installation_id,n.prop_key,n.kind,n.text_value,n.int_value,n.real_value,
                EXISTS(SELECT 1 FROM novel_source_definition_nodes c
                    WHERE c.installation_id=n.installation_id AND c.parent_id=n.node_id),
                EXISTS(SELECT 1 FROM novel_source_definition_nodes c
                    WHERE c.installation_id=n.installation_id AND c.parent_id=n.node_id
                        AND c.prop_key='payAction' AND c.kind='text' AND c.text_value<>'')
            FROM novel_source_definition_nodes n
            WHERE n.parent_id=0 AND n.prop_key IN
                ('searchUrl','exploreUrl','ruleBookInfo','ruleToc','ruleContent','loginUrl','loginUi','bookSourceUrl',
                 'weight','lastUpdateTime','respondTime')
            """, row => (Id: row.GetString(0), Key: row.GetString(1), Kind: row.GetString(2),
                Text: row.GetNullableString(3), Integer: row.GetNullableInt64(4), Real: row.GetNullableDouble(5),
                Children: row.GetBool(6), Pay: row.GetBool(7)))
            .ToLookup(row => row.Id, StringComparer.Ordinal);
        if (hints.SelectMany(group => group).GroupBy(row => (row.Id, row.Key)).Any(group => group.Count() > 1))
            throw new StorageException(StorageError.Corrupt);
        var sources = rows.Select(row =>
        {
            var source = row;
            var values = hints[source.InstallationId].ToDictionary(value => value.Key, StringComparer.Ordinal);
            bool Has(string key) => values.TryGetValue(key, out var value) && (value.Kind switch
            { "null" => false, "text" => value.Text!.Length > 0, "object" => value.Children, _ => true });
            double Number(string key, double fallback = 0)
            {
                if (!values.TryGetValue(key, out var value)) return fallback;
                string? text = value.Kind switch
                {
                    "integer" => value.Integer?.ToString(System.Globalization.CultureInfo.InvariantCulture),
                    "real" => value.Real?.ToString(System.Globalization.CultureInfo.InvariantCulture),
                    "number_text" or "text" => value.Text, _ => null
                };
                return double.TryParse(text, System.Globalization.NumberStyles.Float,
                    System.Globalization.CultureInfo.InvariantCulture, out double number) && double.IsFinite(number) ? number : fallback;
            }
            var actions = new List<string> { "image", "loginStatus" };
            if (source.Protocol == "qysg") actions.AddRange(["search", "exploreKinds", "explore", "bookInfo", "toc", "content", "login"]);
            else
            {
                if (Has("searchUrl")) actions.Add("search");
                if (Has("exploreUrl")) actions.AddRange(["exploreKinds", "explore"]);
                if (Has("ruleBookInfo")) actions.Add("bookInfo");
                if (Has("ruleToc")) actions.Add("toc");
                if (Has("ruleContent"))
                {
                    actions.Add("content");
                    if (values["ruleContent"].Kind == "object" && values["ruleContent"].Pay) actions.Add("payAction");
                }
                if (Has("loginUrl") || Has("loginUi") || Has("bookSourceUrl")) actions.Add("login");
            }
            return source with { Projection = new(source.InstallationId, source.Revision, source.Name, source.SourceUrl,
                source.Group, source.Order, source.Enabled, source.EnabledExplore, source.EnabledSearch, source.Protocol, actions.ToArray(),
                Weight: Number("weight"), LastUpdateTime: Number("lastUpdateTime"), RespondTime: Number("respondTime", 180000),
                HasExplore: source.Protocol == "qysg" || Has("exploreUrl"), Detection: source.Detection) };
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

    internal static void Save(DatabaseSession db, StoredNovelSourceRow source, bool validateUrlUniqueness = true)
    {
        if (string.IsNullOrWhiteSpace(source.InstallationId) || string.IsNullOrWhiteSpace(source.SourceUrl))
            throw new StorageException(StorageError.InvalidRequest);
        // Validate URL uniqueness before mutating the row; callers execute this inside one transaction.
        if (validateUrlUniqueness && db.Scalar<long>("SELECT COUNT(*) FROM novel_sources WHERE source_url=$url AND installation_id<>$id", ("$url", source.SourceUrl), ("$id", source.InstallationId)) > 0)
            throw new StorageException(StorageError.InvalidRequest);
        db.Execute("""
            INSERT INTO novel_sources(
                installation_id,position,revision,name,source_url,source_group,sort_order,enabled,enabled_explore,enabled_search,protocol)
            VALUES($id,COALESCE((SELECT position FROM novel_sources WHERE installation_id=$id),
                (SELECT COALESCE(MAX(position)+1,0) FROM novel_sources)),$rev,$name,$url,$grp,$ord,$enabled,$explore,$search,$proto)
            ON CONFLICT(installation_id) DO UPDATE SET
                position=excluded.position,
                revision=excluded.revision,
                name=excluded.name,
                source_url=excluded.source_url,
                source_group=excluded.source_group,
                sort_order=excluded.sort_order,
                enabled=excluded.enabled,
                enabled_explore=excluded.enabled_explore,
                enabled_search=excluded.enabled_search,
                protocol=excluded.protocol
            """,
            ("$id", source.InstallationId),
            ("$rev", source.Revision),
            ("$name", source.Name),
            ("$url", source.SourceUrl),
            ("$grp", source.Group),
            ("$ord", source.Order),
            ("$enabled", source.Enabled),
            ("$explore", source.EnabledExplore),
            ("$search", source.EnabledSearch),
            ("$proto", source.Protocol));

        if (source.Definition is not null)
            TypedValueNodes.Replace(db, "novel_source_definition_nodes",
                [("installation_id", source.InstallationId)], source.Definition, omitEmptyObject: false);
    }

    internal static void ValidateUniqueSourceUrls(DatabaseSession db)
    {
        if (db.Query("SELECT source_url FROM novel_sources GROUP BY source_url HAVING COUNT(*) > 1",
            row => row.GetString(0)).Any())
            throw new StorageException(StorageError.InvalidRequest);
    }

    internal static StorageValue LoadDefinition(DatabaseSession db, string installationId)
    {
        var definition = TypedValueNodes.ReadObject(db, "novel_source_definition_nodes", [("installation_id", installationId)]);
        return definition is { Kind: StorageValueKind.Object } ? definition : throw new StorageException(StorageError.Corrupt);
    }
}
