import Foundation
import MeowStorage
import MeowRuntime

struct FilmFavoriteRecord: Equatable, Sendable {
    var targetID: String
    var keyword: String
    var title: String
    var poster: String
    var score: String
    var textBadge: String
    var subtitle: String
    var contentKind: FilmItemKind?
    var year: Int?
    var tmdbKind: String?
    var tmdbID: Int?
    var doubanKind: String?
    var doubanID: String?
    var siteEntry: FilmSiteEntryRef?
    var addedAtMs: Int64
}

/// Strongly-typed SQLite repository for unified cross-platform `film_favorites`.
enum FilmFavoriteRepository {
    private static let ownerKey = "film.playback.library"

    static func load(_ db: SQLiteConnection) throws -> [FilmFavoriteRecord] {
        try db.query(
            "SELECT target_id,keyword,title,poster,score,text_badge,subtitle," +
            "content_kind,year,tmdb_kind,tmdb_id,douban_kind,douban_id,added_at_ms,site_source_key,site_installation_id,site_key,site_detail_id_kind,site_detail_id_text,site_raw_title,site_remark,site_poster " +
            "FROM film_favorites ORDER BY added_at_ms DESC,position DESC,target_id ASC"
        ) { c in
            let targetID = try c.text(0)
            let keyword = try c.text(1)
            let title = try c.text(2)
            let poster = try c.text(3)
            let score = try c.text(4)
            let textBadge = try c.text(5)
            let subtitle = try c.text(6)
            let rawKind = try c.optionalText(7)
            let contentKind: FilmItemKind?
            if let rawKind {
                guard let parsed = FilmItemKind(rawValue: rawKind) else { throw FilmLibraryError.corruptedData }
                contentKind = parsed
            } else {
                contentKind = nil
            }
            let year = try c.optionalInt64(8).map(Int.init)
            let tmdbKind = try c.optionalText(9)
            let tmdbID = try c.optionalInt64(10).map(Int.init)
            let doubanKind = try c.optionalText(11)
            let doubanID = try c.optionalText(12)
            let addedAtMs = try c.int64(13)

            guard !targetID.isEmpty, !keyword.isEmpty, !title.isEmpty,
                  (tmdbKind == nil) == (tmdbID == nil),
                  (doubanKind == nil) == (doubanID == nil) else {
                throw FilmLibraryError.corruptedData
            }

            let site: FilmSiteEntryRef?
            if let sourceKey = try c.optionalText(14) {
                let kind = try c.text(17), text = try c.text(18)
                let detailID: FilmPlaybackIdentifier
                switch kind {
                case "text": detailID = .string(text)
                case "number":
                    guard let number = Int64(text) else { throw FilmLibraryError.corruptedData }
                    detailID = .number(number)
                default: throw FilmLibraryError.corruptedData
                }
                site = FilmSiteEntryRef(sourceKey: sourceKey, installationId: try c.optionalText(15),
                    siteKey: try c.optionalText(16), detailId: detailID,
                    rawTitle: try c.optionalText(19) ?? "", remark: try c.optionalText(20) ?? "",
                    poster: try c.optionalText(21) ?? "")
            } else { site = nil }
            return FilmFavoriteRecord(
                targetID: targetID,
                keyword: keyword,
                title: title,
                poster: poster,
                score: score,
                textBadge: textBadge,
                subtitle: subtitle,
                contentKind: contentKind,
                year: year,
                tmdbKind: tmdbKind,
                tmdbID: tmdbID,
                doubanKind: doubanKind,
                doubanID: doubanID,
                siteEntry: site,
                addedAtMs: addedAtMs
            )
        }
    }

    static func contains(targetID: String, _ db: SQLiteConnection) throws -> Bool {
        try db.queryOne("SELECT 1 FROM film_favorites WHERE target_id=?", [.text(targetID)]) { try $0.integer(0) } != nil
    }

    static func toggle(_ record: FilmFavoriteRecord, _ db: SQLiteConnection) throws -> Bool {
        if try db.execute("DELETE FROM film_favorites WHERE target_id=?", [.text(record.targetID)]) > 0 {
            let current = try db.ownerRevision(ownerKey)
            _ = try db.commitOwnerRevision(ownerKey, expectedRevision: current)
            try SyncOutboxWriter.recordDelete(db, domain: "film_favorite", entityKey: record.targetID)
            return false
        }
        try insert(record, db)
        let current = try db.ownerRevision(ownerKey)
        _ = try db.commitOwnerRevision(ownerKey, expectedRevision: current)
        try SyncOutboxWriter.recordUpsert(db, domain: "film_favorite", entityKey: record.targetID)
        return true
    }

    static func insert(_ record: FilmFavoriteRecord, _ db: SQLiteConnection) throws {
        let nextPos = try db.queryOne("SELECT coalesce(max(position),-1)+1 FROM film_favorites") { try $0.integer(0) } ?? 0
        try db.upsert(
            "film_favorites",
            columns: [
                "target_id", "position", "keyword", "title", "poster", "score", "text_badge", "subtitle",
                "content_kind", "year", "tmdb_kind", "tmdb_id", "douban_kind", "douban_id", "added_at_ms",
                "site_source_key", "site_installation_id", "site_key", "site_detail_id_kind",
                "site_detail_id_text", "site_raw_title", "site_remark", "site_poster"
            ],
            values: [
                .text(record.targetID),
                .integer(nextPos),
                .text(record.keyword),
                .text(record.title),
                .text(record.poster),
                .text(record.score),
                .text(record.textBadge),
                .text(record.subtitle),
                .optional(record.contentKind?.rawValue),
                record.year.map(SQLiteValue.integer) ?? .null,
                .optional(record.tmdbKind),
                record.tmdbID.map(SQLiteValue.integer) ?? .null,
                .optional(record.doubanKind),
                .optional(record.doubanID),
                .integer(record.addedAtMs),
                .optional(record.siteEntry?.sourceKey), .optional(record.siteEntry?.installationId),
                .optional(record.siteEntry?.siteKey),
                .optional(record.siteEntry.map { if case .number = $0.detailId { "number" } else { "text" } }),
                .optional(record.siteEntry?.detailId.display), .optional(record.siteEntry?.rawTitle),
                .optional(record.siteEntry?.remark), .optional(record.siteEntry?.poster)
            ],
            key: ["target_id"]
        )
    }
}
