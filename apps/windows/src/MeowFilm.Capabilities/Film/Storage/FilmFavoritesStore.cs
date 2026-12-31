using MeowFilm.Platform.Storage;

namespace MeowFilm.Capabilities;

internal sealed record FilmFavoriteRecord(
    string TargetId,
    string Keyword,
    string Title,
    string Poster,
    string Score,
    string TextBadge,
    string Subtitle,
    string? ContentKind,
    int? Year,
    string? TmdbKind,
    int? TmdbId,
    string? DoubanKind,
    string? DoubanId,
    long AddedAtMs,
    FilmSiteEntryRef? SiteEntry);

internal static class FilmFavoritesStore
{
    internal const string Owner = "film.playback.library";

    internal static IReadOnlyList<FilmFavoriteRecord> ReadAll(DatabaseSession db) =>
        db.Query("""
            SELECT target_id,keyword,title,poster,score,text_badge,subtitle,
                   content_kind,year,tmdb_kind,tmdb_id,douban_kind,douban_id,added_at_ms,
                   site_source_key,site_installation_id,site_key,site_detail_id_kind,site_detail_id_text,site_raw_title,site_remark,site_poster
            FROM film_favorites
            ORDER BY added_at_ms DESC, position DESC, target_id ASC
            """,
            ReadRow).ToArray();

    internal static bool SetFavorite(DatabaseSession db, FilmFavoriteRecord record, bool favorite)
    {
        string favoriteId = record.TargetId;
        if (!favorite)
        {
            if (db.Execute("DELETE FROM film_favorites WHERE target_id=$id", ("$id", favoriteId)) == 0)
                return false;
            db.CommitRevision(Owner, db.Revision(Owner));
            SyncOutboxHelper.EnqueueInTransaction(db, "film_favorite", favoriteId, "delete");
            return true;
        }

        bool exists = db.TryQuerySingle(
            "SELECT position FROM film_favorites WHERE target_id=$id",
            row => row.GetInt32(0),
            out int existingPosition,
            ("$id", favoriteId));

        int position = exists
            ? existingPosition
            : checked((int)db.Scalar<long>("SELECT coalesce(max(position),-1)+1 FROM film_favorites"));

        db.Execute("""
            INSERT INTO film_favorites(
                target_id,position,keyword,title,poster,score,text_badge,subtitle,
                content_kind,year,tmdb_kind,tmdb_id,douban_kind,douban_id,added_at_ms,
                   site_source_key,site_installation_id,site_key,site_detail_id_kind,site_detail_id_text,site_raw_title,site_remark,site_poster)
            VALUES(
                $fid,$pos,$kw,$title,$poster,$score,$badge,$sub,
                $kind,$year,$tkind,$tid,$dkind,$did,$addedAt,
                $source,$installation,$site,$detailKind,$detail,$raw,$remark,$sitePoster)
            ON CONFLICT(target_id) DO UPDATE SET
                position=excluded.position,
                keyword=excluded.keyword,
                title=excluded.title,
                poster=excluded.poster,
                score=excluded.score,
                text_badge=excluded.text_badge,
                subtitle=excluded.subtitle,
                content_kind=excluded.content_kind,
                year=excluded.year,
                tmdb_kind=excluded.tmdb_kind,
                tmdb_id=excluded.tmdb_id,
                douban_kind=excluded.douban_kind,
                douban_id=excluded.douban_id,
                added_at_ms=excluded.added_at_ms,
                site_source_key=excluded.site_source_key,site_installation_id=excluded.site_installation_id,
                site_key=excluded.site_key,site_detail_id_kind=excluded.site_detail_id_kind,site_detail_id_text=excluded.site_detail_id_text,
                site_raw_title=excluded.site_raw_title,site_remark=excluded.site_remark,site_poster=excluded.site_poster
            """,
            ("$fid", favoriteId),
            ("$pos", position),
            ("$kw", record.Keyword),
            ("$title", record.Title),
            ("$poster", record.Poster),
            ("$score", record.Score),
            ("$badge", record.TextBadge),
            ("$sub", record.Subtitle),
            ("$kind", record.ContentKind),
            ("$year", record.Year),
            ("$tkind", record.TmdbKind),
            ("$tid", record.TmdbId),
            ("$dkind", record.DoubanKind),
            ("$did", record.DoubanId),
            ("$addedAt", record.AddedAtMs),
            ("$source", record.SiteEntry?.SourceKey), ("$installation", record.SiteEntry?.InstallationId),
            ("$site", record.SiteEntry?.SiteKey),
            ("$detailKind", record.SiteEntry is { } site ? site.DetailId.ValueKind == System.Text.Json.JsonValueKind.String ? "text" : "number" : null),
            ("$detail", record.SiteEntry is { } detail ? detail.DetailId.ValueKind == System.Text.Json.JsonValueKind.String ? detail.DetailId.GetString() : detail.DetailId.GetRawText() : null),
            ("$raw", record.SiteEntry?.RawTitle), ("$remark", record.SiteEntry?.Remark), ("$sitePoster", record.SiteEntry?.Poster));

        db.CommitRevision(Owner, db.Revision(Owner));
        SyncOutboxHelper.EnqueueInTransaction(db, "film_favorite", favoriteId, "upsert");
        return true;
    }

    internal static bool Contains(DatabaseSession db, string targetId) => db.TryQuerySingle(
        "SELECT 1 FROM film_favorites WHERE target_id=$id", row => row.GetInt32(0), out _, ("$id", targetId));

    private static FilmSiteEntryRef? ReadSite(Microsoft.Data.Sqlite.SqliteDataReader row)
    {
        if (row.GetNullableString(14) is not { } source) return null;
        var detail = row.GetString(17) == "text"
            ? System.Text.Json.JsonSerializer.SerializeToElement(row.GetString(18))
            : System.Text.Json.JsonSerializer.Deserialize<System.Text.Json.JsonElement>(row.GetString(18));
        return new(source, row.GetNullableString(15), row.GetNullableString(16), detail,
            row.GetNullableString(19) ?? "", row.GetNullableString(20) ?? "", row.GetNullableString(21) ?? "");
    }

    private static int? ReadInt32(Microsoft.Data.Sqlite.SqliteDataReader row, int ordinal)
    {
        if (row.IsDBNull(ordinal)) return null;
        long value = row.GetInt64(ordinal);
        return value is < int.MinValue or > int.MaxValue ? throw new InvalidDataException("INTEGER_OUT_OF_RANGE") : (int)value;
    }

    private static FilmFavoriteRecord ReadRow(Microsoft.Data.Sqlite.SqliteDataReader row)
    {
        string favoriteId = row.GetString(0);
        string keyword = row.GetString(1);
        string title = row.GetString(2);
        string poster = row.GetString(3);
        string score = row.GetString(4);
        string textBadge = row.GetString(5);
        string subtitle = row.GetString(6);
        string? contentKind = row.GetNullableString(7);
        int? year = ReadInt32(row, 8);
        string? tmdbKind = row.GetNullableString(9);
        int? tmdbId = ReadInt32(row, 10);
        string? doubanKind = row.GetNullableString(11);
        string? doubanId = row.GetNullableString(12);
        long addedAtMs = row.GetInt64(13);

        return new FilmFavoriteRecord(
            favoriteId, keyword, title, poster, score, textBadge, subtitle,
            contentKind, year, tmdbKind, tmdbId, doubanKind, doubanId, addedAtMs, ReadSite(row));
    }
}
