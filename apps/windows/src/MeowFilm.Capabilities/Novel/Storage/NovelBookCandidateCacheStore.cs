using MeowFilm.Platform.Storage;

namespace MeowFilm.Capabilities;

internal static class NovelBookCandidateCacheStore
{
    internal static NovelBookRecord[] Read(DatabaseSession db, string identityKey) => db.Query("""
        SELECT installation_id,source_revision,book_url,name,author,cover_url,intro,toc_url,latest_chapter_title
        FROM windows_novel_book_candidates WHERE identity_key=$identity_key ORDER BY position
        """, row =>
        {
            var installationId = row.GetString(0);
            var bookUrl = row.GetString(2);
            long revision = row.GetInt64(1);
            if (revision < 1 || revision > 9007199254740991) throw new StorageException(StorageError.Corrupt);
            return new NovelBookRecord(installationId, revision, bookUrl, row.GetString(3), row.GetString(4),
                row.GetString(5), row.GetString(6), row.GetString(7), row.GetString(8),
                TypedValueNodes.ReadObject(db, "windows_novel_book_candidate_extras", [
                    ("identity_key", identityKey), ("installation_id", installationId), ("book_url", bookUrl)
                ]));
        }, [("$identity_key", identityKey)]).ToArray();

    internal static void Replace(DatabaseSession db, string identityKey, IReadOnlyList<NovelBookRecord> books)
    {
        db.Execute("DELETE FROM windows_novel_book_candidates WHERE identity_key=$identity_key", ("$identity_key", identityKey));
        for (int position = 0; position < books.Count; position++)
        {
            var book = books[position];
            db.Execute("""
                INSERT INTO windows_novel_book_candidates(identity_key,position,installation_id,source_revision,book_url,name,author,cover_url,intro,toc_url,latest_chapter_title)
                VALUES($identity_key,$position,$installation_id,$source_revision,$book_url,$name,$author,$cover_url,$intro,$toc_url,$latest_chapter_title)
                """, ("$identity_key", identityKey), ("$position", position), ("$installation_id", book.InstallationId),
                ("$source_revision", book.Revision), ("$book_url", book.BookUrl), ("$name", book.Name), ("$author", book.Author),
                ("$cover_url", book.CoverUrl), ("$intro", book.Intro), ("$toc_url", book.TocUrl), ("$latest_chapter_title", book.LatestChapterTitle));
            TypedValueNodes.Replace(db, "windows_novel_book_candidate_extras", [
                ("identity_key", identityKey), ("installation_id", book.InstallationId), ("book_url", book.BookUrl)
            ], book.Extras);
        }
    }
}
