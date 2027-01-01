#if os(iOS)
import Foundation
import MeowContracts
import MeowDebug
import MeowFilmFeature
import MeowJSON
import MeowMusicFeature
import MeowMusicNativeService
import MeowMusicPlatform
import MeowNovelFeature
import MeowRuntime
import MeowStorage

struct SyncClaimedOutboxEvent: Sendable {
    let domain: String
    let entityKey: String
    let op: String
    let payload: RuntimeValue
    let clientUpdatedAtMs: Int64
    let maxSeqIncluded: Int64

    var runtimeValue: RuntimeValue {
        .object([
            "domain": .string(domain),
            "entityKey": .string(entityKey),
            "op": .string(op),
            "payload": op == "delete" ? .null : payload,
            "clientUpdatedAtMs": .number(Double(clientUpdatedAtMs)),
            "clientSeq": .number(Double(maxSeqIncluded)),
            "maxSeqIncluded": .number(Double(maxSeqIncluded)),
        ])
    }
}

struct SyncClaimedAdminSharedConfig: Sendable {
    let key: String
    let data: RuntimeValue
    let expectedSha256: String?
    let maxSeqIncluded: Int64
}

/// Owns atomic G6-fix2 outbox claim/projection and `isApplyingRemote`-guarded remote application
/// across all native iOS domains on `meowfilm-data.sqlite3`.
enum SyncNativeStoreBridge {
    private static let musicScope = "device"

    // MARK: - G6-fix2 Atomic Claim & Authoritative Projection

    static func nextPendingAvailableAtMs(database: SQLiteDatabase) async throws -> Int64? {
        try await database.read { db in
            try db.queryOne(
                "SELECT MIN(available_at_ms) FROM sync_outbox_events WHERE state = 'pending'",
                map: { try $0.optionalInt64(0) }
            ) ?? nil
        }
    }

    static func discardSkippedOutboxCandidates(
        database: SQLiteDatabase,
        candidates: [(domain: String, entityKey: String, seq: Int64)]
    ) async throws {
        guard !candidates.isEmpty else { return }
        try await database.transaction { db in
            for item in candidates {
                try db.execute(
                    """
                    DELETE FROM sync_outbox_events
                    WHERE domain = ? AND entity_key = ? AND seq <= ? AND state = 'pending'
                    """,
                    [.text(item.domain), .text(item.entityKey), .integer(item.seq)]
                )
            }
        }
    }

    static func readSharedCursor(database: SQLiteDatabase, key: String) async throws -> String? {
        try await database.read { db in
            try db.queryOne(
                "SELECT remote_cursor FROM sync_domain_cursors WHERE domain = ?",
                [.text("shared.\(key)")],
                map: { try $0.text(0) }
            )
        }
    }

    static func saveSharedCursor(database: SQLiteDatabase, key: String, sha256: String, nowMs: Int64) async throws {
        guard !sha256.isEmpty else { return }
        try await database.transaction { db in
            try db.upsert(
                "sync_domain_cursors",
                columns: ["domain", "remote_cursor", "synced_at_ms"],
                values: [.text("shared.\(key)"), .text(sha256), .integer(nowMs)],
                key: ["domain"]
            )
        }
    }

    static func claimAndProjectAdminSharedConfig(
        database: SQLiteDatabase,
        key: String,
        nowMs: Int64,
        markInflight: Bool = true
    ) async throws -> SyncClaimedAdminSharedConfig? {
        try await database.transaction { db in
            guard let maxSeq = try db.queryOne(
                "SELECT MAX(seq) FROM sync_outbox_events WHERE domain = ? AND state = 'pending' AND available_at_ms <= ?",
                [.text(key), .integer(nowMs)],
                map: { try $0.optionalInt64(0) }
            ) ?? nil else { return nil }
            let expectedSha = try db.queryOne(
                "SELECT remote_cursor FROM sync_domain_cursors WHERE domain = ?",
                [.text("shared.\(key)")],
                map: { try $0.text(0) }
            )
            let data = try projectAdminSharedConfigInTx(db, key: key)
            if markInflight {
                try db.execute(
                    "UPDATE sync_outbox_events SET state = 'inflight' WHERE domain = ? AND state = 'pending' AND seq <= ?",
                    [.text(key), .integer(maxSeq)]
                )
            }
            return SyncClaimedAdminSharedConfig(
                key: key,
                data: data,
                expectedSha256: expectedSha,
                maxSeqIncluded: maxSeq
            )
        }
    }

    static func completeAdminSharedConfig(
        database: SQLiteDatabase,
        key: String,
        maxSeqIncluded: Int64,
        nextSha256: String?,
        nowMs: Int64,
        deleteOutbox: Bool = true
    ) async throws {
        try await database.transaction { db in
            if deleteOutbox {
                try db.execute(
                    "DELETE FROM sync_outbox_events WHERE domain = ? AND state = 'inflight' AND seq <= ?",
                    [.text(key), .integer(maxSeqIncluded)]
                )
            }
            if let nextSha256, !nextSha256.isEmpty {
                try db.upsert(
                    "sync_domain_cursors",
                    columns: ["domain", "remote_cursor", "synced_at_ms"],
                    values: [.text("shared.\(key)"), .text(nextSha256), .integer(nowMs)],
                    key: ["domain"]
                )
            }
        }
    }

    static func revertAdminSharedConfig(database: SQLiteDatabase, key: String, maxSeqIncluded: Int64) async {
        _ = try? await database.transaction { db in
            try db.execute(
                "UPDATE sync_outbox_events SET state = 'pending' WHERE domain = ? AND state = 'inflight' AND seq <= ?",
                [.text(key), .integer(maxSeqIncluded)]
            )
        }
    }

    static func claimAndProject(
        database: SQLiteDatabase,
        domain: String,
        entityKey: String,
        nowMs: Int64
    ) async throws -> SyncClaimedOutboxEvent? {
        try await database.transaction { db in
            guard let latest = try db.queryOne(
                """
                SELECT seq, op, state, available_at_ms, updated_at_ms
                FROM sync_outbox_events
                WHERE domain = ? AND entity_key = ?
                ORDER BY seq DESC LIMIT 1
                """,
                [.text(domain), .text(entityKey)],
                map: { (seq: try $0.int64(0), op: try $0.text(1), state: try $0.text(2), availableAtMs: try $0.int64(3), updatedAtMs: try $0.int64(4)) }
            ) else { return nil }
            guard latest.state == "pending", latest.availableAtMs <= nowMs else { return nil }

            let projected: RuntimeValue?
            if latest.op == "delete" {
                projected = nil
            } else {
                projected = try projectEntity(db, domain: domain, entityKey: entityKey)
            }

            try db.execute(
                """
                UPDATE sync_outbox_events
                SET state = 'inflight'
                WHERE domain = ? AND entity_key = ? AND seq <= ?
                """,
                [.text(domain), .text(entityKey), .integer(latest.seq)]
            )

            if let projected {
                return SyncClaimedOutboxEvent(
                    domain: domain,
                    entityKey: entityKey,
                    op: "upsert",
                    payload: projected,
                    clientUpdatedAtMs: latest.updatedAtMs,
                    maxSeqIncluded: latest.seq
                )
            } else {
                return SyncClaimedOutboxEvent(
                    domain: domain,
                    entityKey: entityKey,
                    op: "delete",
                    payload: .null,
                    clientUpdatedAtMs: latest.updatedAtMs,
                    maxSeqIncluded: latest.seq
                )
            }
        }
    }

    static func revertInflight(database: SQLiteDatabase, events: [SyncClaimedOutboxEvent]) async {
        guard !events.isEmpty else { return }
        _ = try? await database.transaction { db in
            for ev in events {
                try db.execute(
                    """
                    UPDATE sync_outbox_events
                    SET state = 'pending'
                    WHERE domain = ? AND entity_key = ? AND seq <= ? AND state = 'inflight'
                    """,
                    [.text(ev.domain), .text(ev.entityKey), .integer(ev.maxSeqIncluded)]
                )
            }
        }
    }

    static func projectAllLocalRecords(
        database: SQLiteDatabase,
        profile: SyncProfileDTO
    ) async throws -> [RuntimeValue] {
        let nowMs = SyncOutboxWriter.nowMillis()
        let isServer = profile.mode == .server
        let includePersonalMusicSources = !isServer || profile.musicSyncMode == .shared
        let includePersonalNovelSources = !isServer || !profile.novelFollowServer
        return try await database.snapshot { db in
            var records: [RuntimeValue] = []
            func appendRecord(_ domain: String, _ key: String, _ payload: RuntimeValue?) {
                guard let payload else { return }
                records.append(.object([
                    "domain": .string(domain),
                    "entityKey": .string(key),
                    "op": .string("upsert"),
                    "payload": payload,
                    "clientUpdatedAtMs": .number(Double(nowMs)),
                ]))
            }

            // film_favorite
            for key in try db.query("SELECT target_id FROM film_favorites ORDER BY added_at_ms DESC", map: { try $0.text(0) }) {
                appendRecord("film_favorite", key, try projectFilmFavorite(db, targetID: key))
            }
            // film_preferences
            appendRecord("film_preferences", "singleton", try projectFilmPreferences(db))
            // single-mode-only personal domains
            if !isServer {
                for id in try db.query("SELECT installation_id FROM cat_scripts WHERE source_type = 'network' ORDER BY position", map: { try $0.text(0) }) {
                    appendRecord("film_cat_sources", id, try projectFilmCatSource(db, installationID: id))
                }
                appendRecord("film_scraper", "singleton", try projectFilmScraper(db))
            }
            // film_pan_accounts (personal only in single mode or server standard user; admin uses shared/film_pan_accounts)
            if profile.mode == .single || profile.serverRole == .user {
                for provider in try db.query(
                    "SELECT provider FROM pan_accounts WHERE cookie IS NOT NULL OR username IS NOT NULL OR password IS NOT NULL OR authorization IS NOT NULL",
                    map: { try $0.text(0) }
                ) {
                    appendRecord("film_pan_accounts", provider, try projectFilmPanAccount(db, provider: provider))
                }
            }
            // music_collection
            for cid in try db.query("SELECT collection_id FROM music_collections WHERE scope=? AND deleted=0 ORDER BY position", [.text(musicScope)], map: { try $0.text(0) }) {
                appendRecord("music_collection", cid, try projectMusicCollection(db, collectionID: cid))
            }
            // music_settings
            appendRecord("music_settings", "singleton", try projectMusicSettings(db))
            // music_sources (personal only when single or server-shared; network scripts only)
            if includePersonalMusicSources {
                for id in try db.query("SELECT installation_id FROM music_script_installations WHERE origin_kind = 'network' ORDER BY position", map: { try $0.text(0) }) {
                    appendRecord("music_sources", id, try projectMusicSource(db, installationID: id))
                }
            }
            // music_accounts
            for platform in try db.query("SELECT platform FROM music_accounts WHERE cookie IS NOT NULL", map: { try $0.text(0) }) {
                appendRecord("music_accounts", platform, try projectMusicAccount(db, platform: platform))
            }
            // novel_book
            for bookID in try db.query("SELECT book_id FROM novel_books ORDER BY added_at_ms", map: { try $0.text(0) }) {
                appendRecord("novel_book", bookID, try projectNovelBook(db, bookID: bookID))
            }
            // novel_settings
            appendRecord("novel_settings", "singleton", try projectNovelSettings(db))
            // novel_sources (personal only when single or !novelFollowServer)
            if includePersonalNovelSources {
                for id in try db.query("SELECT installation_id FROM novel_sources ORDER BY position", map: { try $0.text(0) }) {
                    appendRecord("novel_sources", id, try projectNovelSource(db, installationID: id))
                }
            }
            return records
        }
    }

    static func projectAdminSharedConfig(database: SQLiteDatabase, key: String) async throws -> RuntimeValue {
        try await database.snapshot { db in
            try projectAdminSharedConfigInTx(db, key: key)
        }
    }

    private static func projectAdminSharedConfigInTx(_ db: SQLiteConnection, key: String) throws -> RuntimeValue {
        switch key {
        case "film_scraper":
            return try projectFilmScraper(db) ?? .object([:])
        case "film_cat_sources":
            let ids = try db.query("SELECT installation_id FROM cat_scripts WHERE source_type = 'network' ORDER BY position", map: { try $0.text(0) })
            let scripts = try ids.compactMap { try projectFilmCatSource(db, installationID: $0) }
            let port = try db.queryOne("SELECT port FROM cat_settings WHERE singleton=1", map: { try $0.integer(0) }) ?? 0
            var providersObj: RuntimeObject = [:]
            try db.scan("SELECT provider, enabled FROM cat_providers ORDER BY position") { c in
                providersObj[try c.text(0)] = .bool(try c.bool(1))
            }
            let mappingRows = try db.query("SELECT position, provider FROM cat_mappings ORDER BY position", map: { (pos: try $0.integer(0), provider: try $0.text(1)) })
            var mappings: [RuntimeValue] = []
            for row in mappingRows {
                let aliases = try db.query(
                    "SELECT alias FROM cat_mapping_aliases WHERE mapping_position = ? ORDER BY position",
                    [.integer(row.pos)],
                    map: { try $0.text(0) }
                )
                mappings.append(.object([
                    "provider": .string(row.provider),
                    "aliases": .array(aliases.map(RuntimeValue.string)),
                ]))
            }
            return .object([
                "port": .number(Double(port)),
                "providers": .object(providersObj),
                "mappings": .array(mappings),
                "scripts": .array(scripts),
            ])
        case "film_pan_accounts":
            var accounts: RuntimeObject = [:]
            for provider in ["baidu", "quark", "uc", "tianyi", "yidong"] {
                if let item = try projectFilmPanAccount(db, provider: provider) {
                    accounts[provider] = item
                }
            }
            return .object(["accounts": .object(accounts)])
        case "music_sources":
            let ids = try db.query("SELECT installation_id FROM music_script_installations WHERE origin_kind = 'network' ORDER BY position", map: { try $0.text(0) })
            let items = try ids.compactMap { try projectMusicSource(db, installationID: $0) }
            return .object(["items": .array(items)])
        case "novel_sources":
            let ids = try db.query("SELECT installation_id FROM novel_sources ORDER BY position", map: { try $0.text(0) })
            let items = try ids.compactMap { try projectNovelSource(db, installationID: $0) }
            return .object(["items": .array(items)])
        default:
            return .object([:])
        }
    }

    // MARK: - Single Entity Projections

    private static func projectEntity(_ db: SQLiteConnection, domain: String, entityKey: String) throws -> RuntimeValue? {
        switch domain {
        case "film_favorite": return try projectFilmFavorite(db, targetID: entityKey)
        case "film_preferences": return try projectFilmPreferences(db)
        case "film_cat_sources": return try projectFilmCatSource(db, installationID: entityKey)
        case "film_scraper": return try projectFilmScraper(db)
        case "film_pan_accounts": return try projectFilmPanAccount(db, provider: entityKey)
        case "music_collection": return try projectMusicCollection(db, collectionID: entityKey)
        case "music_settings": return try projectMusicSettings(db)
        case "music_sources": return try projectMusicSource(db, installationID: entityKey)
        case "music_accounts": return try projectMusicAccount(db, platform: entityKey)
        case "novel_book": return try projectNovelBook(db, bookID: entityKey)
        case "novel_settings": return try projectNovelSettings(db)
        case "novel_sources": return try projectNovelSource(db, installationID: entityKey)
        default: return nil
        }
    }

    private static func projectFilmFavorite(_ db: SQLiteConnection, targetID: String) throws -> RuntimeValue? {
        try db.queryOne(
            """
            SELECT target_id,keyword,title,poster,score,text_badge,subtitle,
                   content_kind,year,tmdb_kind,tmdb_id,douban_kind,douban_id,added_at_ms,
                   site_source_key,site_installation_id,site_key,site_detail_id_kind,site_detail_id_text,site_raw_title,site_remark,site_poster
            FROM film_favorites WHERE target_id = ?
            """,
            [.text(targetID)]
        ) { c in
            var obj: RuntimeObject = [
                "targetId": .string(try c.text(0)),
                "keyword": .string(try c.text(1)),
                "title": .string(try c.text(2)),
                "poster": .string(try c.text(3)),
                "score": .string(try c.text(4)),
                "textBadge": .string(try c.text(5)),
                "subtitle": .string(try c.text(6)),
                "addedAtMs": .number(Double(try c.int64(13))),
            ]
            if let kind = try c.optionalText(7) { obj["contentKind"] = .string(kind) }
            if let year = try c.optionalInt64(8) { obj["year"] = .number(Double(year)) }
            if let tk = try c.optionalText(9), let tid = try c.optionalInt64(10) {
                obj["tmdb"] = .object(["kind": .string(tk), "id": .number(Double(tid))])
            }
            if let dk = try c.optionalText(11), let did = try c.optionalText(12) {
                obj["douban"] = .object(["kind": .string(dk), "id": .string(did)])
            }
            if let sourceKey = try c.optionalText(14) {
                var site: RuntimeObject = [
                    "sourceKey": .string(sourceKey),
                    "detailIdKind": .string(try c.optionalText(17) ?? "text"),
                    "detailIdText": .string(try c.optionalText(18) ?? ""),
                    "rawTitle": .string(try c.optionalText(19) ?? ""),
                    "remark": .string(try c.optionalText(20) ?? ""),
                    "poster": .string(try c.optionalText(21) ?? ""),
                ]
                if let inst = try c.optionalText(15) { site["installationId"] = .string(inst) }
                if let sk = try c.optionalText(16) { site["siteKey"] = .string(sk) }
                obj["siteEntry"] = .object(site)
            }
            return .object(obj)
        }
    }

    private static func projectFilmPreferences(_ db: SQLiteConnection) throws -> RuntimeValue? {
        var obj: RuntimeObject = [:]
        if let pref = try db.queryOne(
            "SELECT ios_auto_prepare, metadata_view_provider, history_fast_start FROM film_preferences WHERE singleton = 1",
            map: { (try $0.bool(0), try $0.text(1), try $0.bool(2)) }
        ) {
            obj["iosAutoPrepare"] = .bool(pref.0)
            obj["metadataViewProvider"] = .string(pref.1)
            obj["historyFastStart"] = .bool(pref.2)
        }
        var lists: [String: [RuntimeValue]] = [:]
        try db.scan("SELECT list_kind, item_value FROM film_preference_items ORDER BY list_kind, position") { c in
            lists[try c.text(0), default: []].append(.string(try c.text(1)))
        }
        for kind in ["ruleOrder", "panOrder", "keywords", "siteCleanKeywords"] {
            obj[kind] = .array(lists[kind] ?? [])
        }
        if let dm = try db.queryOne(
            "SELECT enabled,display_area,opacity,font_scale,block_fixed,block_scroll,block_color,block_advanced,block_repeat_count FROM film_danmaku_settings WHERE singleton = 1",
            map: { c in
                RuntimeValue.object([
                    "enabled": .bool(try c.bool(0)),
                    "displayArea": .number(Double(try c.integer(1))),
                    "opacity": .number(Double(try c.integer(2))),
                    "fontScale": .number(Double(try c.integer(3))),
                    "blockFixed": .bool(try c.bool(4)),
                    "blockScroll": .bool(try c.bool(5)),
                    "blockColor": .bool(try c.bool(6)),
                    "blockAdvanced": .bool(try c.bool(7)),
                    "blockRepeatCount": .bool(try c.bool(8)),
                ])
            }
        ) {
            obj["danmaku"] = dm
        }
        var ruleGroupsObj: RuntimeObject = [:]
        let groups = try db.query("SELECT group_name, overridden FROM film_rule_groups", map: { (try $0.text(0), try $0.bool(1)) })
        for (groupName, overridden) in groups {
            let rows = try db.query(
                "SELECT pattern, replacement, flags FROM film_rules WHERE group_name = ? ORDER BY position",
                [.text(groupName)]
            ) { c in
                var rule: RuntimeObject = ["pattern": .string(try c.text(0))]
                if let rep = try c.optionalText(1) { rule["replacement"] = .string(rep) }
                if let flags = try c.optionalText(2) { rule["flags"] = .string(flags) }
                return RuntimeValue.object(rule)
            }
            ruleGroupsObj[groupName] = .object([
                "overridden": .bool(overridden),
                "rules": .array(rows),
            ])
        }
        obj["ruleGroups"] = .object(ruleGroupsObj)
        let manualMatches = try db.query(
            """
            SELECT match_id,position_order,target_id,match_kind,title,name,source_key,
                   detail_id_kind,detail_id_text,provider,share_url,share_password,season_hint,enabled,auto_disable,failure_count
            FROM film_manual_matches ORDER BY position_order
            """
        ) { c in
            var m: RuntimeObject = [
                "matchId": .string(try c.text(0)),
                "positionOrder": .number(Double(try c.integer(1))),
                "targetId": .string(try c.text(2)),
                "failureCount": .number(Double(try c.integer(15))),
            ]
            if let v = try c.optionalText(3) { m["matchKind"] = .string(v) }
            if let v = try c.optionalText(4) { m["title"] = .string(v) }
            if let v = try c.optionalText(5) { m["name"] = .string(v) }
            if let v = try c.optionalText(6) { m["sourceKey"] = .string(v) }
            if let v = try c.optionalText(7) { m["detailIdKind"] = .string(v) }
            if let v = try c.optionalText(8) { m["detailIdText"] = .string(v) }
            if let v = try c.optionalText(9) { m["provider"] = .string(v) }
            if let v = try c.optionalText(10) { m["shareUrl"] = .string(v) }
            if let v = try c.optionalText(11) { m["sharePassword"] = .string(v) }
            if let v = try c.optionalInteger(12) { m["seasonHint"] = .number(Double(v)) }
            if let v = try c.optionalBool(13) { m["enabled"] = .bool(v) }
            if let v = try c.optionalBool(14) { m["autoDisable"] = .bool(v) }
            return RuntimeValue.object(m)
        }
        obj["manualMatches"] = .array(manualMatches)
        let blocked = try db.query(
            """
            SELECT block_id,position_order,target_id,source_key,detail_id_kind,detail_id_text,line_id_kind,line_id_text
            FROM film_blocked_sources ORDER BY position_order
            """
        ) { c in
            var b: RuntimeObject = [
                "blockId": .string(try c.text(0)),
                "positionOrder": .number(Double(try c.integer(1))),
                "targetId": .string(try c.text(2)),
                "sourceKey": .string(try c.text(3)),
                "detailIdKind": .string(try c.text(4)),
                "detailIdText": .string(try c.text(5)),
            ]
            if let v = try c.optionalText(6) { b["lineIdKind"] = .string(v) }
            if let v = try c.optionalText(7) { b["lineIdText"] = .string(v) }
            return RuntimeValue.object(b)
        }
        obj["blockedSources"] = .array(blocked)
        return .object(obj)
    }

    private static func projectFilmCatSource(_ db: SQLiteConnection, installationID: String) throws -> RuntimeValue? {
        try db.queryOne(
            "SELECT installation_id,name,source_type,source_url,enabled,input_revision FROM cat_scripts WHERE installation_id = ? AND source_type = 'network'",
            [.text(installationID)]
        ) { c in
            var obj: RuntimeObject = [
                "installationId": .string(try c.text(0)),
                "name": .string(try c.text(1)),
                "sourceType": .string(try c.text(2)),
                "enabled": .bool(try c.bool(4)),
                "inputRevision": .number(Double(try c.int64(5))),
            ]
            if let url = try c.optionalText(3) { obj["sourceUrl"] = .string(url) }
            return .object(obj)
        }
    }

    private static func projectFilmScraper(_ db: SQLiteConnection) throws -> RuntimeValue? {
        var obj: RuntimeObject = [:]
        if let tmdb = try db.queryOne(
            "SELECT api_base,image_base,api_key,access_token,language,region,include_adult FROM tmdb_settings WHERE singleton = 1",
            map: { c in
                RuntimeValue.object([
                    "apiBase": .string(try c.text(0)),
                    "imageBase": .string(try c.text(1)),
                    "apiKey": .string(try c.text(2)),
                    "accessToken": .string(try c.text(3)),
                    "language": .string(try c.text(4)),
                    "region": .string(try c.text(5)),
                    "includeAdult": .bool(try c.bool(6)),
                ])
            }
        ) {
            obj["tmdb"] = tmdb
        }
        if let douban = try db.queryOne(
            "SELECT api_base,search_base,image_base,api_proxy,image_proxy,cookie FROM douban_settings WHERE singleton = 1",
            map: { c in
                RuntimeValue.object([
                    "apiBase": .string(try c.text(0)),
                    "searchBase": .string(try c.text(1)),
                    "imageBase": .string(try c.text(2)),
                    "apiProxy": .string(try c.text(3)),
                    "imageProxy": .string(try c.text(4)),
                    "cookie": .string(try c.text(5)),
                ])
            }
        ) {
            obj["douban"] = douban
        }
        return obj.isEmpty ? nil : .object(obj)
    }

    private static func projectFilmPanAccount(_ db: SQLiteConnection, provider: String) throws -> RuntimeValue? {
        try db.queryOne(
            "SELECT provider,cookie,username,password,authorization,refreshed_at_ms FROM pan_accounts WHERE provider = ?",
            [.text(provider)]
        ) { c -> RuntimeValue? in
            let cookie = try c.optionalText(1)
            let username = try c.optionalText(2)
            let password = try c.optionalText(3)
            let auth = try c.optionalText(4)
            let refreshed = try c.optionalInt64(5)
            guard cookie != nil || username != nil || password != nil || auth != nil else { return nil }
            var creds: RuntimeObject = [:]
            if let cookie { creds["cookie"] = .string(cookie) }
            if let username { creds["username"] = .string(username) }
            if let password { creds["password"] = .string(password) }
            if let auth { creds["authorization"] = .string(auth) }
            if let refreshed { creds["refreshedAt"] = .number(Double(refreshed)) }
            return .object(["provider": .string(try c.text(0)), "credentials": .object(creds)])
        } ?? nil
    }

    private static func projectMusicSongInline(_ db: SQLiteConnection, songID: String) throws -> RuntimeValue? {
        guard let row = try db.queryOne(
            "SELECT title, artist, album, duration, cover_url FROM music_songs WHERE song_id = ?",
            [.text(songID)],
            map: { (title: try $0.text(0), artist: try $0.text(1), album: try $0.text(2), duration: try $0.optionalDouble(3) ?? 0, coverUrl: try $0.text(4)) }
        ) else { return nil }
        let artists = try db.query(
            "SELECT name FROM music_song_artists WHERE song_id = ? ORDER BY position",
            [.text(songID)],
            map: { try $0.text(0) }
        )
        let sourceRows = try db.query(
            """
            SELECT source_key, platform, info_source, songmid, mid, native_id, hash,
                   name, singer, album_name, duration, img
            FROM music_song_sources WHERE song_id = ? ORDER BY position
            """,
            [.text(songID)]
        ) { c -> RuntimeValue in
            let platform = try c.text(1)
            let infoSource = try c.text(2)
            let songmid = try c.optionalText(3)
            let mid = try c.optionalText(4)
            let nativeId = try c.optionalText(5)
            let hash = try c.optionalText(6)
            let name = try c.optionalText(7)
            let singer = try c.optionalText(8)
            let albumName = try c.optionalText(9)
            let dur = try c.optionalDouble(10) ?? 0
            let img = try c.optionalText(11)
            var srcObj: RuntimeObject = [
                "sourceKey": .string(try c.text(0)),
                "platform": .string(platform),
                "infoSource": .string(infoSource.isEmpty ? platform : infoSource),
                "duration": .number(dur),
            ]
            if let songmid, !songmid.isEmpty { srcObj["songmid"] = .string(songmid) }
            if let mid, !mid.isEmpty { srcObj["mid"] = .string(mid) }
            if let nativeId, !nativeId.isEmpty { srcObj["nativeId"] = .string(nativeId) }
            if let hash, !hash.isEmpty { srcObj["hash"] = .string(hash) }
            if let name, !name.isEmpty { srcObj["name"] = .string(name) }
            if let singer, !singer.isEmpty { srcObj["singer"] = .string(singer) }
            if let albumName, !albumName.isEmpty { srcObj["albumName"] = .string(albumName) }
            if let img, !img.isEmpty { srcObj["img"] = .string(img) }
            return .object(srcObj)
        }
        return .object([
            "songId": .string(songID),
            "title": .string(row.title),
            "artist": .string(row.artist),
            "artists": .array(artists.map(RuntimeValue.string)),
            "album": .string(row.album),
            "duration": .number(row.duration),
            "coverUrl": .string(row.coverUrl),
            "sources": .array(sourceRows),
        ])
    }

    private static func projectMusicCollection(_ db: SQLiteConnection, collectionID: String) throws -> RuntimeValue? {
        guard let col = try db.queryOne(
            "SELECT collection_id,name,kind,revision,manual_order,deleted,locally_created,rename_conflict FROM music_collections WHERE scope=? AND collection_id=?",
            [.text(musicScope), .text(collectionID)],
            map: { (id: try $0.text(0), name: try $0.text(1), kind: try $0.text(2), rev: try $0.integer(3), manual: try $0.bool(4), deleted: try $0.bool(5), locallyCreated: try $0.bool(6), renameConflict: try $0.bool(7)) }
        ) else { return nil }
        if col.deleted { return nil }
        let songIDs = try db.query(
            "SELECT song_id FROM music_collection_songs WHERE scope=? AND collection_id=? ORDER BY position",
            [.text(musicScope), .text(collectionID)],
            map: { try $0.text(0) }
        )
        let tracks = try songIDs.compactMap { try projectMusicSongInline(db, songID: $0) }
        let bindings = try db.query(
            "SELECT binding_index,platform,account_id,remote_id,writable,name,system_default FROM music_collection_bindings WHERE scope=? AND collection_id=? ORDER BY binding_index",
            [.text(musicScope), .text(collectionID)]
        ) { c in
            RuntimeValue.object([
                "bindingIndex": .number(Double(try c.integer(0))),
                "platform": .string(try c.text(1)),
                "accountId": .string(try c.text(2)),
                "remoteId": .string(try c.text(3)),
                "writable": .bool(try c.bool(4)),
                "name": .string(try c.text(5)),
                "systemDefault": .bool(try c.bool(6)),
            ])
        }
        return .object([
            "collectionId": .string(col.id),
            "name": .string(col.name),
            "kind": .string(col.kind),
            "manualOrder": .bool(col.manual),
            "locallyCreated": .bool(col.locallyCreated),
            "renameConflict": .bool(col.renameConflict),
            "tracks": .array(tracks),
            "bindings": .array(bindings),
        ])
    }

    private static func projectMusicSettings(_ db: SQLiteConnection) throws -> RuntimeValue? {
        var obj: RuntimeObject = [:]
        if let cat = try db.queryOne("SELECT platform FROM music_catalog_source WHERE scope=?", [.text(musicScope)], map: { try $0.text(0) }) {
            obj["catalogSource"] = .string(cat)
        }
        if let app = try db.queryOne(
            "SELECT playlist_view,player_theme,color_mode,color_palette FROM music_appearance WHERE scope=?",
            [.text(musicScope)],
            map: { c in
                RuntimeValue.object([
                    "playlistView": .string(try c.text(0)),
                    "playerTheme": .string(try c.text(1)),
                    "colorMode": .string(try c.text(2)),
                    "colorPalette": .string(try c.text(3)),
                ])
            }
        ) {
            obj["appearance"] = app
        }
        if let pb = try db.queryOne(
            "SELECT mode,lyrics_enabled,show_main_lyric,show_translation,show_romanization,quality_request FROM music_playback_settings WHERE scope=?",
            [.text(musicScope)],
            map: { c in
                RuntimeValue.object([
                    "mode": .number(Double(try c.integer(0))),
                    "lyricsEnabled": .bool(try c.bool(1)),
                    "showMainLyric": .bool(try c.bool(2)),
                    "showTranslation": .bool(try c.bool(3)),
                    "showRomanization": .bool(try c.bool(4)),
                    "qualityRequest": .string(try c.optionalText(5) ?? "auto"),
                ])
            }
        ) {
            obj["playback"] = pb
        }
        var pbLists: [String: [RuntimeValue]] = [:]
        try db.scan("SELECT list_kind, item_value FROM music_playback_lists WHERE scope=? ORDER BY list_kind, position", [.text(musicScope)]) { c in
            pbLists[try c.text(0), default: []].append(.string(try c.text(1)))
        }
        var listsObj: RuntimeObject = [:]
        for (k, v) in pbLists { listsObj[k] = .array(v) }
        obj["playbackLists"] = .object(listsObj)

        var fbObj: RuntimeObject = [:]
        try db.scan("SELECT platform, enabled FROM music_feedback_platforms WHERE scope=?", [.text(musicScope)]) { c in
            fbObj[try c.text(0)] = .bool(try c.bool(1))
        }
        obj["feedbackPlatforms"] = .object(fbObj)

        if let sp = try db.queryOne(
            "SELECT songs_pages,songs_concurrency,songs_cache_minutes,playlists_pages,playlists_concurrency,playlists_cache_minutes FROM music_search_policy WHERE scope=?",
            [.text(musicScope)],
            map: { c -> RuntimeObject in
                [
                    "songsPages": .number(Double(try c.integer(0))),
                    "songsConcurrency": .number(Double(try c.integer(1))),
                    "songsCacheMinutes": .number(Double(try c.integer(2))),
                    "playlistsPages": .number(Double(try c.integer(3))),
                    "playlistsConcurrency": .number(Double(try c.integer(4))),
                    "playlistsCacheMinutes": .number(Double(try c.integer(5))),
                ]
            }
        ) {
            var spObj = sp
            var platMap: [String: [RuntimeValue]] = [:]
            try db.scan("SELECT target_kind,list_kind,platform FROM music_search_policy_platforms WHERE scope=? ORDER BY target_kind,list_kind,position", [.text(musicScope)]) { c in
                let key = "\(try c.text(0)).\(try c.text(1))"
                platMap[key, default: []].append(.string(try c.text(2)))
            }
            var platformsObj: RuntimeObject = [:]
            for (k, v) in platMap { platformsObj[k] = .array(v) }
            spObj["platforms"] = .object(platformsObj)
            obj["searchPolicy"] = .object(spObj)
        }

        let exclusionRows = try db.query(
            """
            SELECT exclusion_id,song_id,provider,platform,provider_name,title,artist,excluded_at_ms,source_key
            FROM music_source_exclusions WHERE scope=? ORDER BY position
            """,
            [.text(musicScope)]
        ) { c in
            (
                exclusionId: try c.text(0),
                songId: try c.text(1),
                provider: try c.text(2),
                platform: try c.text(3),
                providerName: try c.text(4),
                title: try c.text(5),
                artist: try c.text(6),
                excludedAtMs: try c.int64(7),
                sourceKey: try c.optionalText(8)
            )
        }
        var exclusions: [RuntimeValue] = []
        exclusions.reserveCapacity(exclusionRows.count)
        for row in exclusionRows {
            let songSourceKeys = try db.query(
                "SELECT source_key FROM music_song_sources WHERE song_id = ? ORDER BY position",
                [.text(row.songId)],
                map: { try $0.text(0) }
            )
            exclusions.append(.object([
                "exclusionId": .string(row.exclusionId),
                "songId": .string(row.songId),
                "provider": .string(row.provider),
                "platform": .string(row.platform),
                "providerName": .string(row.providerName),
                "title": .string(row.title),
                "artist": .string(row.artist),
                "excludedAtMs": .number(Double(row.excludedAtMs)),
                "sourceKey": row.sourceKey.map(RuntimeValue.string) ?? .null,
                "songSourceKeys": .array(songSourceKeys.map(RuntimeValue.string)),
            ]))
        }
        obj["sourceExclusions"] = .array(exclusions)
        return .object(obj)
    }

    private static func projectMusicSource(_ db: SQLiteConnection, installationID: String) throws -> RuntimeValue? {
        try db.queryOne(
            "SELECT installation_id,name,enabled,origin_kind,origin_url,current_hash,current_version FROM music_script_installations WHERE installation_id = ? AND origin_kind = 'network'",
            [.text(installationID)]
        ) { c in
            var obj: RuntimeObject = [
                "installationId": .string(try c.text(0)),
                "name": .string(try c.text(1)),
                "enabled": .bool(try c.bool(2)),
                "originKind": .string(try c.text(3)),
                "currentHash": .string(try c.text(5)),
                "currentVersion": .string(try c.text(6)),
            ]
            if let url = try c.optionalText(4) { obj["originUrl"] = .string(url) }
            return .object(obj)
        }
    }

    private static func projectMusicAccount(_ db: SQLiteConnection, platform: String) throws -> RuntimeValue? {
        try db.queryOne(
            "SELECT platform,share_enabled,cookie,profile_user_id,profile_display_name,profile_avatar FROM music_accounts WHERE platform = ?",
            [.text(platform)]
        ) { c -> RuntimeValue? in
            guard let cookie = try c.optionalText(2), !cookie.isEmpty,
                  let userId = try c.optionalText(3), !userId.isEmpty else { return nil }
            return .object([
                "platform": .string(try c.text(0)),
                "shareEnabled": .bool(try c.bool(1)),
                "cookie": .string(cookie),
                "userId": .string(userId),
                "displayName": .string(try c.optionalText(4) ?? ""),
                "avatar": .string(try c.optionalText(5) ?? ""),
            ])
        } ?? nil
    }

    private static func decodeNovelBookRow(_ c: SQLiteCursor) throws -> RuntimeObject {
        var obj = RuntimeObject()
        obj["bookId"] = .string(try c.text(0))
        obj["installationId"] = .string(try c.text(1))
        obj["bookUrl"] = .string(try c.text(2))
        obj["identityKey"] = .string(try c.text(3))
        obj["name"] = .string(try c.text(4))
        obj["author"] = .string(try c.text(5))
        obj["tocUrl"] = .string(try c.text(6))
        obj["coverUrl"] = .string(try c.text(7))
        obj["intro"] = .string(try c.text(8))
        obj["latestChapterTitle"] = .string(try c.text(9))
        obj["onShelf"] = .bool(try c.bool(10))
        if let pinned = try c.optionalInt64(11) {
            obj["pinnedAtMs"] = .number(Double(pinned))
        }
        obj["addedAtMs"] = .number(Double(try c.int64(12)))
        if let chapterUrl = try c.optionalText(13) {
            var prog = RuntimeObject()
            prog["chapterUrl"] = .string(chapterUrl)
            prog["chapterTitle"] = .string(try c.optionalText(14) ?? "")
            prog["chapterIndex"] = .number(Double(try c.optionalInteger(15) ?? 0))
            prog["blockIndex"] = .number(Double(try c.optionalInteger(16) ?? 0))
            prog["utf16Offset"] = .number(Double(try c.optionalInteger(17) ?? 0))
            prog["ratio"] = .number(try c.optionalDouble(18) ?? 0)
            prog["readAtMs"] = .number(Double(try c.optionalInt64(19) ?? 0))
            obj["progress"] = .object(prog)
        }
        return obj
    }

    private static func projectNovelBook(_ db: SQLiteConnection, bookID: String) throws -> RuntimeValue? {
        guard let book: RuntimeObject = try db.queryOne(
            """
            SELECT b.book_id,b.installation_id,b.book_url,b.identity_key,b.name,b.author,
                   b.toc_url,b.cover_url,b.intro,b.latest_chapter_title,b.on_shelf,b.pinned_at_ms,b.added_at_ms,
                   p.chapter_url,p.chapter_title,p.chapter_index,p.block_index,p.utf16_offset,p.ratio,p.read_at_ms
            FROM novel_books b LEFT JOIN novel_progress p ON p.book_id = b.book_id
            WHERE b.book_id = ?
            """,
            [.text(bookID)],
            map: decodeNovelBookRow
        ) else { return nil }
        var result = book
        let varNodes = try db.query(
            "SELECT \(SQLiteValueTree.selectColumns) FROM novel_book_variables WHERE book_id = ? ORDER BY node_id",
            [.text(bookID)],
            map: { try SQLiteValueTree.readNodeRow($0) }
        )
        if !varNodes.isEmpty, let tree = try? SQLiteValueTree.decode(varNodes) {
            result["variables"] = try RuntimeValue(storageTree: tree)
        }
        return .object(result)
    }

    private static func decodeNovelReadingRow(_ c: SQLiteCursor) throws -> RuntimeValue {
        var r = RuntimeObject()
        r["mode"] = .string(try c.text(0))
        r["fontSize"] = .number(try c.double(1))
        r["fontWeight"] = .number(Double(try c.integer(2)))
        r["fontFamily"] = .string(try c.text(3))
        r["lineSpacing"] = .number(try c.double(4))
        r["paragraphSpacing"] = .number(try c.double(5))
        r["margin"] = .number(try c.double(6))
        r["contentWidth"] = .number(try c.double(7))
        r["conversion"] = .string(try c.text(8))
        r["theme"] = .number(Double(try c.integer(9)))
        r["foreground"] = .string(try c.text(10))
        r["background"] = .string(try c.text(11))
        r["autoSpeed"] = .number(try c.double(12))
        if let blob = try c.optionalBlob(13), !blob.isEmpty {
            r["backgroundImageBase64"] = .string(blob.base64EncodedString())
        }
        return .object(r)
    }

    private static func decodeNovelRuleRow(_ c: SQLiteCursor) throws -> RuntimeValue {
        var r = RuntimeObject()
        r["id"] = .string(try c.text(0))
        r["name"] = .string(try c.text(1))
        r["group"] = .string(try c.text(2))
        r["pattern"] = .string(try c.text(3))
        r["replacement"] = .string(try c.text(4))
        r["isRegex"] = .bool(try c.bool(5))
        r["isEnabled"] = .bool(try c.bool(6))
        r["scopeTitle"] = .bool(try c.bool(7))
        r["scopeContent"] = .bool(try c.bool(8))
        r["scope"] = .string(try c.text(9))
        r["excludeScope"] = .string(try c.text(10))
        r["order"] = .number(Double(try c.integer(11)))
        r["timeoutMs"] = .number(Double(try c.integer(12)))
        return .object(r)
    }

    private static func projectNovelSettings(_ db: SQLiteConnection) throws -> RuntimeValue? {
        var obj = RuntimeObject()
        if let reading: RuntimeValue = try db.queryOne(
            """
            SELECT mode,font_size,font_weight,font_family,line_spacing,paragraph_spacing,
                   margin,content_width,conversion,theme,foreground,background,auto_speed,background_image_blob
            FROM novel_reading_settings WHERE singleton = 1
            """,
            map: decodeNovelReadingRow
        ) {
            obj["reading"] = reading
        }
        let rules: [RuntimeValue] = try db.query(
            """
            SELECT rule_id,name,rule_group,pattern,replacement,is_regex,is_enabled,
                   scope_title,scope_content,scope,exclude_scope,sort_order,timeout_ms
            FROM novel_rules ORDER BY position, rule_id
            """,
            map: decodeNovelRuleRow
        )
        obj["rules"] = .array(rules)
        return .object(obj)
    }

    private static func projectNovelSource(_ db: SQLiteConnection, installationID: String) throws -> RuntimeValue? {
        guard let row = try db.queryOne(
            """
            SELECT installation_id,revision,name,source_url,source_group,sort_order,enabled,enabled_explore,enabled_search,protocol
            FROM novel_sources WHERE installation_id = ?
            """,
            [.text(installationID)],
            map: { (id: try $0.text(0), rev: try $0.integer(1), name: try $0.text(2), url: try $0.text(3), group: try $0.text(4), order: try $0.double(5), enabled: try $0.bool(6), explore: try $0.bool(7), search: try $0.bool(8), proto: try $0.text(9)) }
        ) else { return nil }
        let nodes = try db.query(
            "SELECT \(SQLiteValueTree.selectColumns) FROM novel_source_definition_nodes WHERE installation_id = ? ORDER BY node_id",
            [.text(installationID)],
            map: { try SQLiteValueTree.readNodeRow($0) }
        )
        let definitionText: String
        if !nodes.isEmpty, let tree = try? SQLiteValueTree.decode(nodes) {
            let rv = try RuntimeValue(storageTree: tree)
            definitionText = String(decoding: try RuntimeJSON.encode(rv), as: UTF8.self)
        } else {
            definitionText = "{}"
        }
        return .object([
            "installationId": .string(row.id),
            "revision": .number(Double(row.rev)),
            "name": .string(row.name),
            "sourceUrl": .string(row.url),
            "group": .string(row.group),
            "order": .number(row.order),
            "enabled": .bool(row.enabled),
            "enabledExplore": .bool(row.explore),
            "enabledSearch": .bool(row.search),
            "protocolName": .string(row.proto),
            "definition": .string(definitionText),
        ])
    }

    // MARK: - Queue Projection & Remote Queue Restoration (G7)

    private static func projectFlatMusicSongValue(_ song: MusicSong) -> RuntimeValue {
        let flatSources: [RuntimeValue] = song.sources.map { src in
            let infoSource = src.text("source")
            var obj: RuntimeObject = [
                "sourceKey": .string(src.sourceKey),
                "platform": .string(src.platform),
                "infoSource": .string(infoSource.isEmpty ? src.platform : infoSource),
                "duration": .number(src.durationSeconds),
            ]
            if let v = src.optionalText("songmid"), !v.isEmpty { obj["songmid"] = .string(v) }
            if let v = src.optionalText("mid"), !v.isEmpty { obj["mid"] = .string(v) }
            if let v = src.optionalText("id"), !v.isEmpty { obj["nativeId"] = .string(v) }
            if let v = src.optionalText("hash"), !v.isEmpty { obj["hash"] = .string(v) }
            if let v = src.optionalText("name"), !v.isEmpty { obj["name"] = .string(v) }
            if let v = src.optionalText("singer"), !v.isEmpty { obj["singer"] = .string(v) }
            if let v = src.optionalText("albumName"), !v.isEmpty { obj["albumName"] = .string(v) }
            if let v = src.optionalText("img"), !v.isEmpty { obj["img"] = .string(v) }
            return .object(obj)
        }
        return .object([
            "songId": .string(song.songID),
            "title": .string(song.title),
            "artist": .string(song.artistText),
            "artists": .array(song.artists.map(RuntimeValue.string)),
            "album": .string(song.album),
            "duration": .number(song.durationSeconds),
            "coverUrl": .string(song.coverURL?.absoluteString ?? ""),
            "sources": .array(flatSources),
        ])
    }

    @MainActor
    static func projectCurrentQueue(assembly: MeowfilmAssembly) -> (
        isPlaying: Bool,
        currentEntryId: String,
        currentTrackTitle: String,
        currentTrackArtist: String,
        trackCount: Int,
        payload: RuntimeValue
    )? {
        guard let music = assembly.music else { return nil }
        let state = music.queue.queueState
        let isPlaying = music.playback.phase == .playing
        let currentEntryId = state.currentID ?? ""
        let currentSong = music.queue.currentSong
        let title = currentSong?.title ?? ""
        let artist = currentSong?.artistText ?? ""
        var entryValues: [RuntimeValue] = []
        entryValues.reserveCapacity(state.entries.count)
        for entry in state.entries {
            guard let song = music.queue.tracksByID[entry.songID] else { continue }
            entryValues.append(.object([
                "id": .string(entry.id),
                "songId": .string(entry.songID),
                "song": projectFlatMusicSongValue(song),
            ]))
        }
        let payload: RuntimeValue = .object([
            "currentId": currentEntryId.isEmpty ? .null : .string(currentEntryId),
            "entries": .array(entryValues),
        ])
        return (
            isPlaying: isPlaying,
            currentEntryId: currentEntryId,
            currentTrackTitle: title,
            currentTrackArtist: artist,
            trackCount: entryValues.count,
            payload: payload
        )
    }

    static func decodeInlineSong(_ value: RuntimeValue) -> MusicSong? {
        guard let rawSources = value["sources"].arrayValue, !rawSources.isEmpty else { return nil }
        var sources: [MusicSongSource] = []
        for row in rawSources {
            let platform = row["platform"].stringValue ?? ""
            guard !platform.isEmpty else { continue }
            var info: RuntimeObject = [
                "source": .string(row["infoSource"].stringValue ?? platform),
                "name": .string(row["name"].stringValue ?? value["title"].stringValue ?? ""),
                "singer": .string(row["singer"].stringValue ?? value["artist"].stringValue ?? ""),
                "albumName": .string(row["albumName"].stringValue ?? value["album"].stringValue ?? ""),
                "interval": .number(row["duration"].doubleValue ?? value["duration"].doubleValue ?? 0),
                "img": .string(row["img"].stringValue ?? value["coverUrl"].stringValue ?? ""),
            ]
            if let s = row["songmid"].stringValue, !s.isEmpty { info["songmid"] = .string(s) }
            if let s = row["mid"].stringValue, !s.isEmpty { info["mid"] = .string(s) }
            if let s = row["nativeId"].stringValue, !s.isEmpty { info["id"] = .string(s) }
            if let s = row["hash"].stringValue, !s.isEmpty { info["hash"] = .string(s) }
            if let src = try? MusicWireCodec.source(fromExternalInfo: MusicWireCodec.fromRuntimeValue(.object(info)), platformOverride: platform) {
                sources.append(src)
            }
        }
        guard !sources.isEmpty else { return nil }
        let title = value["title"].stringValue ?? ""
        let artist = value["artist"].stringValue ?? ""
        let artists = value["artists"].arrayValue?.compactMap(\.stringValue) ?? (artist.isEmpty ? [] : [artist])
        let album = value["album"].stringValue ?? ""
        let duration = value["duration"].doubleValue ?? 0
        let coverStr = value["coverUrl"].stringValue ?? ""
        return MusicSong(
            songID: "",
            title: title,
            artists: artists,
            artistText: artist,
            album: album,
            durationSeconds: duration,
            coverURL: MusicArtworkURL.normalized(coverStr),
            sources: sources
        )
    }

    @MainActor
    static func applyRemoteQueue(
        assembly: MeowfilmAssembly,
        resources: MeowfilmResources,
        slot: SyncQueueSlotDTO,
        startPlayback: Bool
    ) async throws {
        guard let music = assembly.music else { return }
        let entries = slot.payload["entries"].arrayValue ?? []
        if entries.isEmpty {
            if !startPlayback {
                let current = try await resources.music.queue.state()
                if !current.entries.isEmpty || current.currentID != nil {
                    var cleared = current
                    cleared.currentID = nil
                    cleared.entries = []
                    cleared.priority = []
                    cleared.history = []
                    cleared.failed = []
                    cleared.source = nil
                    _ = try await resources.music.queue.updateState(cleared, expectedRevision: current.revision)
                    try await music.queue.refresh()
                }
            }
            return
        }
        var decodedSongs: [MusicSong] = []
        var targetIndex = 0
        let desiredEntryID = slot.payload["currentId"].stringValue ?? slot.currentEntryId
        for entry in entries {
            let songVal = entry["song"] != .null ? entry["song"] : entry
            guard let song = decodeInlineSong(songVal) else { continue }
            if !desiredEntryID.isEmpty, entry["id"].stringValue == desiredEntryID {
                targetIndex = decodedSongs.count
            }
            decodedSongs.append(song)
        }
        guard !decodedSongs.isEmpty else { return }
        let policy = try await resources.music.preferences.metadataPreferences()
        let adopted = try await resources.music.songs.adoptSongs(decodedSongs, authoritative: false, durable: true, metadataPolicy: policy)
        guard !adopted.isEmpty else { return }
        let safeIndex = min(max(0, targetIndex), adopted.count - 1)
        if startPlayback {
            try await music.queue.play(adopted, index: safeIndex)
        } else {
            let rev = try await resources.music.queue.state().revision
            let intent = MusicQueueAuthorization()
            _ = try await resources.music.queue.replace(songs: adopted, startIndex: safeIndex, expectedRevision: rev, intent: intent)
            try await music.queue.refresh()
        }
    }

    // MARK: - Remote Apply (with isApplyingRemote guard -> zero outbox feedback)

    @MainActor
    static func applyRemoteRecords(
        assembly: MeowfilmAssembly,
        resources: MeowfilmResources,
        records: [SyncRecordDTO],
        fullReplace: Bool,
        forceOverwrite: Bool = false,
        profile: SyncProfileDTO?
    ) async throws {
        guard !records.isEmpty || fullReplace else { return }
        try await SyncOutboxWriter.withApplyingRemote {
            var touchedFilmLibrary = false
            var touchedFilmSettings = false
            var touchedFilmCats = false
            var touchedMusicLibrary = false
            var touchedMusicSettings = false
            var touchedMusicSources = false
            var touchedNovelLibrary = false
            var touchedNovelSources = false

            let byDomain = Dictionary(grouping: records, by: \.domain)
            let isServer = profile?.mode == .server
            let personalPanAllowed = !isServer || profile?.serverRole == .user

            // 1. film_favorite
            if let items = byDomain["film_favorite"] ?? (fullReplace ? [] : nil) {
                try await applyFilmFavorites(database: resources.database, items: items, fullReplace: fullReplace, forceOverwrite: forceOverwrite)
                touchedFilmLibrary = true
            }
            // 2. film_preferences
            if let items = byDomain["film_preferences"], let last = items.last, !last.deleted {
                try await applyFilmPreferences(database: resources.database, payload: last.payload, forceOverwrite: forceOverwrite, session: resources.scriptSession)
                touchedFilmSettings = true
            }
            // 3. film_cat_sources (personal only in single mode)
            if !isServer, let items = byDomain["film_cat_sources"] ?? (fullReplace ? [] : nil) {
                try await applyFilmCatSources(database: resources.database, items: items, fullReplace: fullReplace, forceOverwrite: forceOverwrite, session: resources.scriptSession)
                touchedFilmCats = true
                touchedFilmSettings = true
            }
            // 4. film_scraper (personal only in single mode)
            if !isServer, let items = byDomain["film_scraper"], let last = items.last, !last.deleted {
                try await applyFilmScraper(database: resources.database, payload: last.payload, forceOverwrite: forceOverwrite, session: resources.scriptSession)
                touchedFilmSettings = true
            }
            // 5. film_pan_accounts (personal only in single mode or server standard user; admin uses shared/film_pan_accounts)
            if personalPanAllowed, let items = byDomain["film_pan_accounts"] ?? (fullReplace ? [] : nil) {
                try await applyFilmPanAccounts(database: resources.database, items: items, fullReplace: fullReplace, forceOverwrite: forceOverwrite, session: resources.scriptSession)
                touchedFilmSettings = true
            }
            // 6. music_collection (ALWAYS applied before music_settings so exclusion song_ids can resolve against adopted songs)
            if let items = byDomain["music_collection"] ?? (fullReplace ? [] : nil) {
                try await applyMusicCollections(database: resources.database, resources: resources, items: items, fullReplace: fullReplace, forceOverwrite: forceOverwrite)
                touchedMusicLibrary = true
            }
            // 7. music_settings
            if let items = byDomain["music_settings"], let last = items.last, !last.deleted {
                try await applyMusicSettings(database: resources.database, payload: last.payload, forceOverwrite: forceOverwrite)
                touchedMusicSettings = true
            }
            // 8. music_sources (personal only when single or server-shared)
            if (!isServer || profile?.musicSyncMode == .shared), let items = byDomain["music_sources"] ?? (fullReplace ? [] : nil) {
                try await applyMusicSources(database: resources.database, resources: resources, items: items, fullReplace: fullReplace, forceOverwrite: forceOverwrite)
                touchedMusicSources = true
            }
            // 9. music_accounts
            if let items = byDomain["music_accounts"] ?? (fullReplace ? [] : nil) {
                try await applyMusicAccounts(database: resources.database, resources: resources, items: items, fullReplace: fullReplace, forceOverwrite: forceOverwrite)
                touchedMusicSettings = true
            }
            // 10. novel_book
            if let items = byDomain["novel_book"] ?? (fullReplace ? [] : nil) {
                try await applyNovelBooks(database: resources.database, items: items, fullReplace: fullReplace, forceOverwrite: forceOverwrite)
                touchedNovelLibrary = true
            }
            // 11. novel_settings
            if let items = byDomain["novel_settings"], let last = items.last, !last.deleted {
                try await applyNovelSettings(database: resources.database, payload: last.payload, forceOverwrite: forceOverwrite)
                touchedNovelLibrary = true
            }
            // 12. novel_sources (personal only when single or !novelFollowServer)
            if (!isServer || profile?.novelFollowServer == false), let items = byDomain["novel_sources"] ?? (fullReplace ? [] : nil) {
                try await applyNovelSources(resources: resources, items: items, fullReplace: fullReplace, forceOverwrite: forceOverwrite)
                touchedNovelSources = true
            }

            // Refresh UI & native owners
            if touchedFilmLibrary { try? await assembly.filmLibrary.reloadFromDatabase() }
            if touchedFilmCats {
                try? await resources.filmSourceSettings.refresh()
            }
            if touchedFilmSettings { try? await assembly.filmSettings?.reloadAfterImport() }
            if touchedMusicLibrary { try? await assembly.music?.library.load() }
            if touchedMusicSettings {
                _ = try? await resources.music.exclusions.sourceExclusions()
                await assembly.appearance.reload()
            }
            if touchedMusicSettings || touchedMusicSources {
                try? await assembly.music?.reloadAfterSettingsImport(modeChanged: false)
            }
            if touchedNovelLibrary { try? await assembly.novel?.reloadLocal() }
            if touchedNovelSources { try? await assembly.novel?.refreshSources() }
        }
    }

    @MainActor
    static func applyRemoteSharedConfigs(
        assembly: MeowfilmAssembly,
        resources: MeowfilmResources,
        items: [SyncSharedConfigItemDTO],
        profile: SyncProfileDTO?,
        forceOverwrite: Bool
    ) async throws {
        guard !items.isEmpty else { return }
        let isServerAdmin = profile?.mode == .server && profile?.serverRole == .admin
        let forceSharedConfig = forceOverwrite || !isServerAdmin
        try await SyncOutboxWriter.withApplyingRemote {
            var touchedFilmSettings = false
            var touchedFilmCats = false
            var touchedMusicSources = false
            var touchedNovelSources = false

            for item in items {
                switch item.key {
                case "film_scraper":
                    try await applyFilmScraper(database: resources.database, payload: item.data, forceOverwrite: forceSharedConfig, session: resources.scriptSession)
                    touchedFilmSettings = true
                case "film_cat_sources":
                    try await applySharedFilmCatSources(database: resources.database, data: item.data, session: resources.scriptSession)
                    touchedFilmCats = true
                    touchedFilmSettings = true
                case "film_pan_accounts":
                    // S2-03 (#13): ONLY server admin applies shared film_pan_accounts back into native pan_accounts (with dirtyMap guard on routine sync).
                    // Standard users NEVER persist admin shared pan credentials into native pan_accounts.
                    if isServerAdmin {
                        let accountsObj = item.data["accounts"].objectValue ?? [:]
                        let records = accountsObj.map { (provider, val) in
                            SyncRecordDTO(value: .object([
                                "domain": .string("film_pan_accounts"),
                                "entityKey": .string(provider),
                                "op": .string("upsert"),
                                "payload": val,
                            ]))
                        }
                        try await applyFilmPanAccounts(
                            database: resources.database,
                            items: records,
                            fullReplace: true,
                            forceOverwrite: forceOverwrite,
                            session: resources.scriptSession
                        )
                        touchedFilmSettings = true
                    }
                case "music_sources":
                    let rawItems = item.data["items"].arrayValue ?? []
                    let records = rawItems.compactMap { row -> SyncRecordDTO? in
                        guard let id = row["installationId"].stringValue, !id.isEmpty else { return nil }
                        return SyncRecordDTO(value: .object([
                            "domain": .string("music_sources"),
                            "entityKey": .string(id),
                            "op": .string("upsert"),
                            "payload": row,
                        ]))
                    }
                    try await applyMusicSources(database: resources.database, resources: resources, items: records, fullReplace: true, forceOverwrite: forceSharedConfig)
                    touchedMusicSources = true
                case "novel_sources":
                    let rawItems = item.data["items"].arrayValue ?? []
                    let records = rawItems.compactMap { row -> SyncRecordDTO? in
                        guard let id = row["installationId"].stringValue, !id.isEmpty else { return nil }
                        return SyncRecordDTO(value: .object([
                            "domain": .string("novel_sources"),
                            "entityKey": .string(id),
                            "op": .string("upsert"),
                            "payload": row,
                        ]))
                    }
                    try await applyNovelSources(resources: resources, items: records, fullReplace: true, forceOverwrite: forceSharedConfig)
                    touchedNovelSources = true
                default:
                    break
                }
            }

            if touchedFilmCats { try? await resources.filmSourceSettings.refresh() }
            if touchedFilmSettings { try? await assembly.filmSettings?.reloadAfterImport() }
            if touchedMusicSources { try? await assembly.music?.reloadAfterSettingsImport(modeChanged: false) }
            if touchedNovelSources { try? await assembly.novel?.refreshSources() }
        }
    }

    // MARK: - Domain Appliers

    private static func dirtyMap(_ db: SQLiteConnection, domain: String) throws -> [String: Int64] {
        var map: [String: Int64] = [:]
        try db.scan("SELECT entity_key, MAX(seq) FROM sync_outbox_events WHERE domain = ? GROUP BY entity_key", [.text(domain)]) { c in
            map[try c.text(0)] = try c.int64(1)
        }
        return map
    }

    private static func applyFilmFavorites(database: SQLiteDatabase, items: [SyncRecordDTO], fullReplace: Bool, forceOverwrite: Bool) async throws {
        try await database.transaction { db in
            let dirty = forceOverwrite ? [:] : try dirtyMap(db, domain: "film_favorite")
            var remoteKeys = Set<String>()
            var changed = false
            for item in items {
                if !forceOverwrite, let maxSeq = dirty[item.entityKey], maxSeq > item.maxSeqIncluded { continue }
                if item.deleted || item.payload == .null {
                    if try db.execute("DELETE FROM film_favorites WHERE target_id = ?", [.text(item.entityKey)]) > 0 { changed = true }
                    continue
                }
                remoteKeys.insert(item.entityKey)
                let p = item.payload
                let nextPos = try db.queryOne("SELECT coalesce(max(position),-1)+1 FROM film_favorites", map: { try $0.integer(0) }) ?? 0
                let tmdb = p["tmdb"]
                let douban = p["douban"]
                let site = p["siteEntry"]
                try db.upsert(
                    "film_favorites",
                    columns: [
                        "target_id", "position", "keyword", "title", "poster", "score", "text_badge", "subtitle",
                        "content_kind", "year", "tmdb_kind", "tmdb_id", "douban_kind", "douban_id", "added_at_ms",
                        "site_source_key", "site_installation_id", "site_key", "site_detail_id_kind",
                        "site_detail_id_text", "site_raw_title", "site_remark", "site_poster",
                    ],
                    values: [
                        .text(item.entityKey),
                        .integer(nextPos),
                        .text(p["keyword"].stringValue ?? p["title"].stringValue ?? item.entityKey),
                        .text(p["title"].stringValue ?? p["keyword"].stringValue ?? item.entityKey),
                        .text(p["poster"].stringValue ?? ""),
                        .text(p["score"].stringValue ?? ""),
                        .text(p["textBadge"].stringValue ?? ""),
                        .text(p["subtitle"].stringValue ?? ""),
                        .optional(p["contentKind"].stringValue),
                        p["year"].intValue.map(SQLiteValue.integer) ?? .null,
                        .optional(tmdb["kind"].stringValue),
                        tmdb["id"].intValue.map(SQLiteValue.integer) ?? .null,
                        .optional(douban["kind"].stringValue),
                        .optional(douban["id"].stringValue),
                        .integer(p["addedAtMs"].int64Value ?? item.clientUpdatedAtMs),
                        .optional(site["sourceKey"].stringValue),
                        .optional(site["installationId"].stringValue),
                        .optional(site["siteKey"].stringValue),
                        .optional(site["detailIdKind"].stringValue),
                        .optional(site["detailIdText"].stringValue),
                        .optional(site["rawTitle"].stringValue),
                        .optional(site["remark"].stringValue),
                        .optional(site["poster"].stringValue),
                    ],
                    key: ["target_id"]
                )
                changed = true
            }
            if fullReplace {
                let existing = try db.query("SELECT target_id FROM film_favorites", map: { try $0.text(0) })
                for key in existing where !remoteKeys.contains(key) && dirty[key] == nil {
                    try db.execute("DELETE FROM film_favorites WHERE target_id = ?", [.text(key)])
                    changed = true
                }
            }
            if changed {
                let rev = try db.ownerRevision("film.playback.library")
                try db.commitOwnerRevision("film.playback.library", expectedRevision: rev)
            }
        }
    }

    private static func applyFilmPreferences(database: SQLiteDatabase, payload p: RuntimeValue, forceOverwrite: Bool, session: RuntimeSession) async throws {
        try await database.transaction { db in
            if !forceOverwrite {
                let dirty = try dirtyMap(db, domain: "film_preferences")
                if dirty["singleton"] != nil { return }
            }
            if let autoPrep = p["iosAutoPrepare"].boolValue, let meta = p["metadataViewProvider"].stringValue, let fastStart = p["historyFastStart"].boolValue, ["tmdb", "douban"].contains(meta) {
                try db.upsert("film_preferences", columns: ["singleton", "ios_auto_prepare", "metadata_view_provider", "history_fast_start"],
                              values: [.integer(1), .bool(autoPrep), .text(meta), .bool(fastStart)], key: ["singleton"])
            }
            for kind in ["ruleOrder", "panOrder", "keywords", "siteCleanKeywords"] {
                if let arr = p[kind].arrayValue {
                    try db.execute("DELETE FROM film_preference_items WHERE list_kind = ?", [.text(kind)])
                    for (pos, v) in arr.compactMap(\.stringValue).enumerated() {
                        try db.execute("INSERT INTO film_preference_items(list_kind,position,item_value) VALUES(?,?,?)",
                                       [.text(kind), .integer(pos), .text(v)])
                    }
                }
            }
            let prefRev = try db.ownerRevision("film.preferences")
            try db.commitOwnerRevision("film.preferences", expectedRevision: prefRev)

            if case .object(let dm) = p["danmaku"] {
                try db.execute(
                    """
                    INSERT OR REPLACE INTO film_danmaku_settings
                    (singleton,enabled,display_area,opacity,font_scale,block_fixed,block_scroll,block_color,block_advanced,block_repeat_count)
                    VALUES(1,?,?,?,?,?,?,?,?,?)
                    """,
                    [
                        .bool(dm["enabled"]?.boolValue ?? true),
                        .integer(dm["displayArea"]?.intValue ?? 50),
                        .integer(dm["opacity"]?.intValue ?? 80),
                        .integer(dm["fontScale"]?.intValue ?? 100),
                        .bool(dm["blockFixed"]?.boolValue ?? false),
                        .bool(dm["blockScroll"]?.boolValue ?? false),
                        .bool(dm["blockColor"]?.boolValue ?? false),
                        .bool(dm["blockAdvanced"]?.boolValue ?? false),
                        .bool(dm["blockRepeatCount"]?.boolValue ?? false),
                    ]
                )
            }
            if case .object(let groupsObj) = p["ruleGroups"] {
                for (groupName, val) in groupsObj {
                    guard ["episodeCleanRegexRules", "episodeRules", "movieRules", "aggregateRegexRules", "seasonRules"].contains(groupName) else { continue }
                    let overridden = val["overridden"].boolValue ?? false
                    try db.execute("UPDATE film_rule_groups SET overridden = ?, row_revision = row_revision + 1 WHERE group_name = ?",
                                   [.bool(overridden), .text(groupName)])
                    try db.execute("DELETE FROM film_rules WHERE group_name = ?", [.text(groupName)])
                    let supportsRep = ["episodeRules", "movieRules", "seasonRules"].contains(groupName)
                    for (pos, r) in (val["rules"].arrayValue ?? []).enumerated() {
                        guard let pattern = r["pattern"].stringValue, !pattern.isEmpty else { continue }
                        try db.execute(
                            "INSERT INTO film_rules(group_name,position,pattern,replacement,flags) VALUES(?,?,?,?,?)",
                            [
                                .text(groupName), .integer(pos), .text(pattern),
                                supportsRep ? .optional(r["replacement"].stringValue) : .null,
                                supportsRep ? .optional(r["flags"].stringValue) : .null,
                            ]
                        )
                    }
                }
                let ruleRev = try db.ownerRevision("film.rules")
                try db.commitOwnerRevision("film.rules", expectedRevision: ruleRev)
            }
            if let matches = p["manualMatches"].arrayValue {
                try db.execute("DELETE FROM film_manual_matches")
                for (idx, m) in matches.enumerated() {
                    guard let matchId = m["matchId"].stringValue, let targetId = m["targetId"].stringValue, targetId.hasPrefix("work:") else { continue }
                    try db.execute(
                        """
                        INSERT INTO film_manual_matches(match_id,position_order,target_id,match_kind,title,name,source_key,detail_id_kind,detail_id_text,provider,share_url,share_password,season_hint,enabled,auto_disable,failure_count)
                        VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
                        """,
                        [
                            .text(matchId), .integer(m["positionOrder"].intValue ?? idx), .text(targetId),
                            .optional(m["matchKind"].stringValue), .optional(m["title"].stringValue), .optional(m["name"].stringValue),
                            .optional(m["sourceKey"].stringValue), .optional(m["detailIdKind"].stringValue), .optional(m["detailIdText"].stringValue),
                            .optional(m["provider"].stringValue), .optional(m["shareUrl"].stringValue), .optional(m["sharePassword"].stringValue),
                            m["seasonHint"].intValue.map(SQLiteValue.integer) ?? .null,
                            m["enabled"].boolValue.map(SQLiteValue.bool) ?? .null,
                            m["autoDisable"].boolValue.map(SQLiteValue.bool) ?? .null,
                            .integer(max(0, m["failureCount"].intValue ?? 0)),
                        ]
                    )
                }
            }
            if let blocks = p["blockedSources"].arrayValue {
                try db.execute("DELETE FROM film_blocked_sources")
                for (idx, b) in blocks.enumerated() {
                    guard let blockId = b["blockId"].stringValue, let targetId = b["targetId"].stringValue, targetId.hasPrefix("work:"),
                          let sourceKey = b["sourceKey"].stringValue, let detailKind = b["detailIdKind"].stringValue, let detailText = b["detailIdText"].stringValue else { continue }
                    try db.execute(
                        """
                        INSERT INTO film_blocked_sources(block_id,position_order,target_id,source_key,detail_id_kind,detail_id_text,line_id_kind,line_id_text)
                        VALUES(?,?,?,?,?,?,?,?)
                        """,
                        [
                            .text(blockId), .integer(b["positionOrder"].intValue ?? idx), .text(targetId),
                            .text(sourceKey), .text(detailKind), .text(detailText),
                            .optional(b["lineIdKind"].stringValue), .optional(b["lineIdText"].stringValue),
                        ]
                    )
                }
            }
        }
        await session.notifySettingsChanged(.filmPreferences(fields: ["ruleOrder", "panOrder", "keywords", "siteCleanKeywords", "metadataViewProvider"]))
        await session.notifySettingsChanged(.filmRules(groups: ["episodeCleanRegexRules", "episodeRules", "movieRules", "aggregateRegexRules", "seasonRules"]))
    }

    private static func applyFilmCatSources(database: SQLiteDatabase, items: [SyncRecordDTO], fullReplace: Bool, forceOverwrite: Bool, session: RuntimeSession) async throws {
        let changedIDs = try await database.transaction { db -> [String] in
            let dirty = forceOverwrite ? [:] : try dirtyMap(db, domain: "film_cat_sources")
            var remoteIDs = Set<String>()
            var touched: [String] = []
            for item in items {
                if !forceOverwrite, let maxSeq = dirty[item.entityKey], maxSeq > item.maxSeqIncluded { continue }
                if item.deleted || item.payload == .null {
                    if try db.execute("DELETE FROM cat_scripts WHERE installation_id = ? AND source_type = 'network'", [.text(item.entityKey)]) > 0 {
                        touched.append(item.entityKey)
                    }
                    continue
                }
                let p = item.payload
                guard p["sourceType"].stringValue == "network",
                      let url = p["sourceUrl"].stringValue, !url.isEmpty else { continue }
                remoteIDs.insert(item.entityKey)
                let nextPos = try db.queryOne("SELECT coalesce(max(position)+1,0) FROM cat_scripts", map: { try $0.integer(0) }) ?? 0
                try db.upsert(
                    "cat_scripts",
                    columns: ["installation_id", "position", "name", "source_type", "source_url", "local_path", "local_hash", "enabled", "input_revision"],
                    values: [
                        .text(item.entityKey),
                        .integer(nextPos),
                        .text(p["name"].stringValue ?? item.entityKey),
                        .text("network"),
                        .text(url),
                        .null,
                        .null,
                        .bool(p["enabled"].boolValue ?? true),
                        .integer(max(1, p["inputRevision"].int64Value ?? 1)),
                    ],
                    key: ["installation_id"]
                )
                touched.append(item.entityKey)
            }
            if fullReplace {
                let existing = try db.query("SELECT installation_id FROM cat_scripts WHERE source_type = 'network'", map: { try $0.text(0) })
                for id in existing where !remoteIDs.contains(id) && dirty[id] == nil {
                    try db.execute("DELETE FROM cat_scripts WHERE installation_id = ?", [.text(id)])
                    touched.append(id)
                }
            }
            if !touched.isEmpty {
                let rev = try db.ownerRevision("cat.sources")
                try db.commitOwnerRevision("cat.sources", expectedRevision: rev)
            }
            return touched
        }
        if !changedIDs.isEmpty {
            await session.notifySettingsChanged(.catSources(sections: ["scripts"], scripts: changedIDs, providers: nil))
        }
    }

    private static func applySharedFilmCatSources(database: SQLiteDatabase, data: RuntimeValue, session: RuntimeSession) async throws {
        let (touchedScripts, touchedProviders, sections) = try await database.transaction { db -> ([String], [String], [String]) in
            var sections: [String] = []
            var touchedProviders: [String] = []
            var touchedScripts: [String] = []

            if let port = data["port"].intValue, (0...65535).contains(port) {
                try db.upsert("cat_settings", columns: ["singleton", "port"], values: [.integer(1), .integer(port)], key: ["singleton"])
                sections.append("port")
            }

            if case .object(let provObj) = data["providers"] {
                for (idx, entry) in provObj.sorted(by: { $0.key < $1.key }).enumerated() {
                    guard let enabled = entry.value.boolValue else { continue }
                    try db.upsert(
                        "cat_providers",
                        columns: ["provider", "position", "enabled"],
                        values: [.text(entry.key), .integer(idx), .bool(enabled)],
                        key: ["provider"]
                    )
                    touchedProviders.append(entry.key)
                }
                if !touchedProviders.isEmpty { sections.append("providers") }
            }

            if let mappingsArr = data["mappings"].arrayValue {
                try db.execute("DELETE FROM cat_mappings")
                for (pos, entry) in mappingsArr.enumerated() {
                    guard let provider = entry["provider"].stringValue, !provider.isEmpty else { continue }
                    try db.execute("INSERT INTO cat_mappings(position, provider) VALUES(?, ?)", [.integer(pos), .text(provider)])
                    for (aliasPos, alias) in (entry["aliases"].arrayValue ?? []).compactMap(\.stringValue).enumerated() {
                        try db.execute(
                            "INSERT INTO cat_mapping_aliases(mapping_position, position, alias) VALUES(?, ?, ?)",
                            [.integer(pos), .integer(aliasPos), .text(alias)]
                        )
                    }
                }
                sections.append("mappings")
            }

            let scriptValues = data["scripts"].arrayValue ?? []
            var remoteIDs = Set<String>()
            for (pos, row) in scriptValues.enumerated() {
                guard let id = row["installationId"].stringValue, !id.isEmpty,
                      row["sourceType"].stringValue == "network",
                      let url = row["sourceUrl"].stringValue, !url.isEmpty else { continue }
                remoteIDs.insert(id)
                try db.upsert(
                    "cat_scripts",
                    columns: ["installation_id", "position", "name", "source_type", "source_url", "local_path", "local_hash", "enabled", "input_revision"],
                    values: [
                        .text(id),
                        .integer(pos),
                        .text(row["name"].stringValue ?? id),
                        .text("network"),
                        .text(url),
                        .null,
                        .null,
                        .bool(row["enabled"].boolValue ?? true),
                        .integer(max(1, row["inputRevision"].int64Value ?? 1)),
                    ],
                    key: ["installation_id"]
                )
                touchedScripts.append(id)
            }
            let existing = try db.query("SELECT installation_id FROM cat_scripts WHERE source_type = 'network'", map: { try $0.text(0) })
            for id in existing where !remoteIDs.contains(id) {
                try db.execute("DELETE FROM cat_scripts WHERE installation_id = ?", [.text(id)])
                touchedScripts.append(id)
            }
            if !touchedScripts.isEmpty || data["scripts"].arrayValue != nil {
                sections.append("scripts")
            }

            if !sections.isEmpty {
                let rev = try db.ownerRevision("cat.sources")
                try db.commitOwnerRevision("cat.sources", expectedRevision: rev)
            }
            return (touchedScripts, touchedProviders, sections)
        }
        if !sections.isEmpty {
            await session.notifySettingsChanged(.catSources(
                sections: sections,
                scripts: touchedScripts.isEmpty ? nil : touchedScripts,
                providers: touchedProviders.isEmpty ? nil : touchedProviders
            ))
        }
    }

    private static func applyFilmScraper(database: SQLiteDatabase, payload p: RuntimeValue, forceOverwrite: Bool, session: RuntimeSession) async throws {
        var tmdbChanged = false
        var doubanChanged = false
        try await database.transaction { db in
            if !forceOverwrite {
                let dirty = try dirtyMap(db, domain: "film_scraper")
                if dirty["singleton"] != nil { return }
            }
            if case .object(let tmdb) = p["tmdb"] {
                try db.execute(
                    """
                    INSERT INTO tmdb_settings(singleton,api_base,image_base,api_key,access_token,language,region,include_adult,row_revision)
                    VALUES(1,?,?,?,?,?,?,?,1) ON CONFLICT(singleton) DO UPDATE SET
                    api_base=excluded.api_base,image_base=excluded.image_base,api_key=excluded.api_key,
                    access_token=excluded.access_token,language=excluded.language,region=excluded.region,
                    include_adult=excluded.include_adult,row_revision=tmdb_settings.row_revision+1
                    """,
                    [
                        .text(tmdb["apiBase"]?.stringValue ?? ""),
                        .text(tmdb["imageBase"]?.stringValue ?? ""),
                        .text(tmdb["apiKey"]?.stringValue ?? ""),
                        .text(tmdb["accessToken"]?.stringValue ?? ""),
                        .text(tmdb["language"]?.stringValue ?? "zh-CN"),
                        .text(tmdb["region"]?.stringValue ?? "CN"),
                        .bool(tmdb["includeAdult"]?.boolValue ?? false),
                    ]
                )
                let rev = try db.ownerRevision("tmdb")
                try db.commitOwnerRevision("tmdb", expectedRevision: rev)
                tmdbChanged = true
            }
            if case .object(let douban) = p["douban"] {
                try db.execute(
                    """
                    INSERT INTO douban_settings(singleton,api_base,search_base,image_base,api_proxy,image_proxy,cookie,row_revision)
                    VALUES(1,?,?,?,?,?,?,1) ON CONFLICT(singleton) DO UPDATE SET
                    api_base=excluded.api_base,search_base=excluded.search_base,image_base=excluded.image_base,
                    api_proxy=excluded.api_proxy,image_proxy=excluded.image_proxy,cookie=excluded.cookie,
                    row_revision=douban_settings.row_revision+1
                    """,
                    [
                        .text(douban["apiBase"]?.stringValue ?? ""),
                        .text(douban["searchBase"]?.stringValue ?? ""),
                        .text(douban["imageBase"]?.stringValue ?? ""),
                        .text(douban["apiProxy"]?.stringValue ?? ""),
                        .text(douban["imageProxy"]?.stringValue ?? ""),
                        .text(douban["cookie"]?.stringValue ?? ""),
                    ]
                )
                let rev = try db.ownerRevision("douban")
                try db.commitOwnerRevision("douban", expectedRevision: rev)
                doubanChanged = true
            }
        }
        if tmdbChanged {
            await session.notifySettingsChanged(.tmdb(fields: ["apiBase", "imageBase", "apiKey", "accessToken", "language", "region", "includeAdult"]))
        }
        if doubanChanged {
            await session.notifySettingsChanged(.douban(fields: ["apiBase", "searchBase", "imageBase", "apiProxy", "imageProxy", "cookie"]))
        }
    }

    private static func applyFilmPanAccounts(database: SQLiteDatabase, items: [SyncRecordDTO], fullReplace: Bool, forceOverwrite: Bool, session: RuntimeSession) async throws {
        let validProviders: Set<String> = ["baidu", "quark", "uc", "tianyi", "yidong"]
        let changedProviders = try await database.transaction { db -> [String] in
            let dirty = forceOverwrite ? [:] : try dirtyMap(db, domain: "film_pan_accounts")
            var remoteProviders = Set<String>()
            var touched: [String] = []
            for item in items where validProviders.contains(item.entityKey) {
                if !forceOverwrite, let maxSeq = dirty[item.entityKey], maxSeq > item.maxSeqIncluded { continue }
                if item.deleted || item.payload == .null {
                    try db.execute(
                        "UPDATE pan_accounts SET account_revision=account_revision+1, row_revision=row_revision+1, cookie=NULL, username=NULL, password=NULL, authorization=NULL, refreshed_at_ms=NULL WHERE provider = ?",
                        [.text(item.entityKey)]
                    )
                    touched.append(item.entityKey)
                    continue
                }
                remoteProviders.insert(item.entityKey)
                let creds = item.payload["credentials"] != .null ? item.payload["credentials"] : item.payload
                try db.execute(
                    """
                    UPDATE pan_accounts
                    SET account_revision=account_revision+1, row_revision=row_revision+1,
                        cookie=?, username=?, password=?, authorization=?, refreshed_at_ms=?
                    WHERE provider = ?
                    """,
                    [
                        .optional(creds["cookie"].stringValue),
                        .optional(creds["username"].stringValue),
                        .optional(creds["password"].stringValue),
                        .optional(creds["authorization"].stringValue),
                        creds["refreshedAt"].int64Value.map(SQLiteValue.integer) ?? .null,
                        .text(item.entityKey),
                    ]
                )
                touched.append(item.entityKey)
            }
            if fullReplace {
                for provider in validProviders where !remoteProviders.contains(provider) && dirty[provider] == nil {
                    try db.execute(
                        "UPDATE pan_accounts SET account_revision=account_revision+1, row_revision=row_revision+1, cookie=NULL, username=NULL, password=NULL, authorization=NULL, refreshed_at_ms=NULL WHERE provider = ?",
                        [.text(provider)]
                    )
                    touched.append(provider)
                }
            }
            if !touched.isEmpty {
                let rev = try db.ownerRevision("pan.accounts")
                try db.commitOwnerRevision("pan.accounts", expectedRevision: rev)
            }
            return touched
        }
        if !changedProviders.isEmpty {
            await session.notifySettingsChanged(.panAccounts(providers: changedProviders, action: "replace"))
        }
    }

    private static func applyMusicCollections(database: SQLiteDatabase, resources: MeowfilmResources, items: [SyncRecordDTO], fullReplace: Bool, forceOverwrite: Bool) async throws {
        let policy = try await resources.music.preferences.metadataPreferences()
        try await database.transaction { db in
            let dirty = forceOverwrite ? [:] : try dirtyMap(db, domain: "music_collection")
            try db.execute("INSERT OR IGNORE INTO music_library_state(scope) VALUES(?)", [.text(musicScope)])
            try db.execute("INSERT OR IGNORE INTO music_collections(scope,collection_id,position,name,kind) VALUES(?,'favorites',0,'我的收藏','favorites')", [.text(musicScope)])
            var remoteIDs = Set<String>()
            var adoptedAnySongs = false
            for item in items {
                if !forceOverwrite, let maxSeq = dirty[item.entityKey], maxSeq > item.maxSeqIncluded { continue }
                if item.deleted || item.payload == .null {
                    if item.entityKey != "favorites" {
                        try db.execute("UPDATE music_collections SET deleted = 1, revision = revision + 1 WHERE scope = ? AND collection_id = ?", [.text(musicScope), .text(item.entityKey)])
                    }
                    continue
                }
                remoteIDs.insert(item.entityKey)
                let p = item.payload
                let name = p["name"].stringValue ?? (item.entityKey == "favorites" ? "我的收藏" : "歌单")
                let kind = item.entityKey == "favorites" ? "favorites" : (p["kind"].stringValue ?? "playlist")
                let manualOrder = p["manualOrder"].boolValue ?? true
                let locallyCreated = p["locallyCreated"].boolValue ?? (item.entityKey != "favorites")
                let renameConflict = p["renameConflict"].boolValue ?? false

                let existing = try db.queryOne(
                    "SELECT revision FROM music_collections WHERE scope = ? AND collection_id = ?",
                    [.text(musicScope), .text(item.entityKey)],
                    map: { try $0.integer(0) }
                )
                if let rev = existing {
                    try db.execute(
                        "UPDATE music_collections SET name=?,kind=?,revision=?,manual_order=?,deleted=0,locally_created=?,rename_conflict=? WHERE scope=? AND collection_id=?",
                        [.text(name), .text(kind), .integer(rev + 1), .bool(manualOrder), .bool(locallyCreated), .bool(renameConflict), .text(musicScope), .text(item.entityKey)]
                    )
                } else {
                    try db.execute(
                        "INSERT INTO music_collections(scope,collection_id,position,name,kind,revision,manual_order,deleted,locally_created,rename_conflict) VALUES(?,?,(SELECT coalesce(max(position)+1,0) FROM music_collections WHERE scope=?),?,?,1,?,0,?,?)",
                        [.text(musicScope), .text(item.entityKey), .text(musicScope), .text(name), .text(kind), .bool(manualOrder), .bool(locallyCreated), .bool(renameConflict)]
                    )
                }

                // G7: Validate `tracks` is an array before replacing collection songs, and adopt inline metadata via MusicSongService.
                if let rawTracks = p["tracks"].arrayValue {
                    let decodedSongs = rawTracks.compactMap(decodeInlineSong)
                    let adopted = decodedSongs.isEmpty ? [] : try resources.music.songs.adoptInTransaction(db, songs: decodedSongs, authoritative: false, durable: true, metadataPolicy: policy)
                    if !adopted.isEmpty { adoptedAnySongs = true }
                    var seen = Set<String>()
                    let songIDs = adopted.map(\.songID).filter { seen.insert($0).inserted }
                    try db.execute("DELETE FROM music_collection_songs WHERE scope = ? AND collection_id = ?", [.text(musicScope), .text(item.entityKey)])
                    for (pos, songID) in songIDs.enumerated() {
                        try db.execute(
                            "INSERT INTO music_collection_songs(scope,collection_id,position,song_id) VALUES(?,?,?,?)",
                            [.text(musicScope), .text(item.entityKey), .integer(pos), .text(songID)]
                        )
                    }
                }
                if let bindings = p["bindings"].arrayValue {
                    try db.execute("DELETE FROM music_collection_bindings WHERE scope = ? AND collection_id = ?", [.text(musicScope), .text(item.entityKey)])
                    for (idx, b) in bindings.enumerated() {
                        guard let platform = b["platform"].stringValue, let accountId = b["accountId"].stringValue, let remoteId = b["remoteId"].stringValue else { continue }
                        try db.upsert(
                            "music_collection_bindings",
                            columns: ["scope", "collection_id", "binding_index", "platform", "account_id", "remote_id", "writable", "name", "system_default"],
                            values: [
                                .text(musicScope), .text(item.entityKey), .integer(b["bindingIndex"].intValue ?? idx),
                                .text(platform), .text(accountId), .text(remoteId),
                                .bool(b["writable"].boolValue ?? false), .text(b["name"].stringValue ?? ""),
                                .bool(b["systemDefault"].boolValue ?? false),
                            ],
                            key: ["scope", "collection_id", "binding_index"]
                        )
                    }
                }
            }
            if fullReplace {
                if !remoteIDs.contains("favorites") && dirty["favorites"] == nil {
                    try db.execute("DELETE FROM music_collection_songs WHERE scope = ? AND collection_id = 'favorites'", [.text(musicScope)])
                    try db.execute("DELETE FROM music_collection_bindings WHERE scope = ? AND collection_id = 'favorites'", [.text(musicScope)])
                }
                let existing = try db.query("SELECT collection_id FROM music_collections WHERE scope=? AND deleted=0", [.text(musicScope)], map: { try $0.text(0) })
                for cid in existing where cid != "favorites" && !remoteIDs.contains(cid) && dirty[cid] == nil {
                    try db.execute("UPDATE music_collections SET deleted = 1, revision = revision + 1 WHERE scope = ? AND collection_id = ?", [.text(musicScope), .text(cid)])
                }
            }
            if adoptedAnySongs {
                // S2-01 (#20): Rebind any pending music_source_exclusions whose source_key matches newly adopted songs.
                try db.execute(
                    """
                    UPDATE music_source_exclusions
                    SET song_id = (
                        SELECT mss.song_id FROM music_song_sources mss
                        WHERE mss.source_key = music_source_exclusions.source_key
                    )
                    WHERE scope = ? AND source_key IS NOT NULL
                      AND EXISTS (
                          SELECT 1 FROM music_song_sources mss
                          WHERE mss.source_key = music_source_exclusions.source_key
                            AND mss.song_id <> music_source_exclusions.song_id
                      )
                    """,
                    [.text(musicScope)]
                )
            }
            try db.execute("UPDATE music_library_state SET library_revision = library_revision + 1 WHERE scope = ?", [.text(musicScope)])
        }
    }

    private static func applyMusicSettings(database: SQLiteDatabase, payload p: RuntimeValue, forceOverwrite: Bool) async throws {
        try await database.transaction { db in
            if !forceOverwrite {
                let dirty = try dirtyMap(db, domain: "music_settings")
                if dirty["singleton"] != nil { return }
            }
            if let cat = p["catalogSource"].stringValue, ["wy", "tx", "kg"].contains(cat) {
                try db.execute("INSERT OR IGNORE INTO music_catalog_source(scope) VALUES(?)", [.text(musicScope)])
                try db.execute("UPDATE music_catalog_source SET platform = ?, revision = revision + 1 WHERE scope = ?", [.text(cat), .text(musicScope)])
            }
            if case .object(let app) = p["appearance"] {
                try db.execute(
                    """
                    INSERT INTO music_appearance(scope,revision,playlist_view,player_theme,color_mode,color_palette)
                    VALUES(?,1,?,?,?,?)
                    ON CONFLICT(scope) DO UPDATE SET
                    revision=music_appearance.revision+1,playlist_view=excluded.playlist_view,
                    player_theme=excluded.player_theme,color_mode=excluded.color_mode,color_palette=excluded.color_palette
                    """,
                    [
                        .text(musicScope),
                        .text(app["playlistView"]?.stringValue ?? "grid"),
                        .text(app["playerTheme"]?.stringValue ?? "vinyl"),
                        .text(app["colorMode"]?.stringValue ?? "system"),
                        .text(app["colorPalette"]?.stringValue ?? "sky"),
                    ]
                )
            }
            if case .object(let pb) = p["playback"] {
                try db.execute("INSERT OR IGNORE INTO music_playback_settings(scope) VALUES(?)", [.text(musicScope)])
                let rawMode = pb["mode"]?.intValue ?? 1
                let safeMode = (1...3).contains(rawMode) ? rawMode : 1
                try db.execute(
                    """
                    UPDATE music_playback_settings
                    SET revision = revision + 1, mode = ?, lyrics_enabled = ?, show_main_lyric = ?,
                        show_translation = ?, show_romanization = ?, quality_request = ?
                    WHERE scope = ?
                    """,
                    [
                        .integer(safeMode),
                        .bool(pb["lyricsEnabled"]?.boolValue ?? true),
                        .bool(pb["showMainLyric"]?.boolValue ?? true),
                        .bool(pb["showTranslation"]?.boolValue ?? true),
                        .bool(pb["showRomanization"]?.boolValue ?? false),
                        .text(pb["qualityRequest"]?.stringValue ?? "auto"),
                        .text(musicScope),
                    ]
                )
            }
            if case .object(let lists) = p["playbackLists"] {
                try db.execute("INSERT OR IGNORE INTO music_playback_settings(scope) VALUES(?)", [.text(musicScope)])
                try db.execute("DELETE FROM music_playback_lists WHERE scope = ?", [.text(musicScope)])
                for (kind, val) in lists {
                    guard let arr = val.arrayValue else { continue }
                    for (pos, item) in arr.compactMap(\.stringValue).enumerated() {
                        try db.execute("INSERT INTO music_playback_lists(scope,list_kind,position,item_value) VALUES(?,?,?,?)",
                                       [.text(musicScope), .text(kind), .integer(pos), .text(item)])
                    }
                }
            }
            if case .object(let fb) = p["feedbackPlatforms"] {
                for (plat, val) in fb where ["wy", "tx", "kg"].contains(plat) {
                    if let enabled = val.boolValue {
                        try db.upsert("music_feedback_platforms", columns: ["scope", "platform", "enabled"],
                                      values: [.text(musicScope), .text(plat), .bool(enabled)], key: ["scope", "platform"])
                    }
                }
            }
            if case .object(let sp) = p["searchPolicy"] {
                let rev = try db.queryOne("SELECT revision FROM music_search_policy WHERE scope=?", [.text(musicScope)], map: { try $0.integer(0) }) ?? 0
                try db.upsert(
                    "music_search_policy",
                    columns: ["scope", "revision", "songs_pages", "songs_concurrency", "songs_cache_minutes", "playlists_pages", "playlists_concurrency", "playlists_cache_minutes"],
                    values: [
                        .text(musicScope), .integer(rev + 1),
                        .integer(max(1, sp["songsPages"]?.intValue ?? 1)),
                        .integer(max(1, sp["songsConcurrency"]?.intValue ?? 1)),
                        .integer(min(1440, max(1, sp["songsCacheMinutes"]?.intValue ?? 60))),
                        .integer(max(1, sp["playlistsPages"]?.intValue ?? 1)),
                        .integer(max(1, sp["playlistsConcurrency"]?.intValue ?? 1)),
                        .integer(min(1440, max(1, sp["playlistsCacheMinutes"]?.intValue ?? 60))),
                    ],
                    key: ["scope"]
                )
                if case .object(let platformsObj) = sp["platforms"] ?? .null {
                    try db.execute("DELETE FROM music_search_policy_platforms WHERE scope=?", [.text(musicScope)])
                    for target in ["songs", "playlists"] {
                        for listKind in ["order", "enabled"] {
                            if let arr = platformsObj["\(target).\(listKind)"]?.arrayValue {
                                for (pos, plat) in arr.compactMap(\.stringValue).enumerated() {
                                    try db.execute("INSERT INTO music_search_policy_platforms(scope,target_kind,list_kind,position,platform) VALUES(?,?,?,?,?)",
                                                   [.text(musicScope), .text(target), .text(listKind), .integer(pos), .text(plat)])
                                }
                            }
                        }
                    }
                }
            }
            if let exclusions = p["sourceExclusions"].arrayValue {
                try db.execute("INSERT OR IGNORE INTO music_playback_settings(scope) VALUES(?)", [.text(musicScope)])
                try db.execute("DELETE FROM music_source_exclusions WHERE scope = ?", [.text(musicScope)])
                for (pos, row) in exclusions.enumerated() {
                    guard let exclusionId = row["exclusionId"].stringValue, !exclusionId.isEmpty,
                          let rawSongId = row["songId"].stringValue, !rawSongId.isEmpty,
                          let platform = row["platform"].stringValue, !platform.isEmpty else { continue }
                    let provider = row["provider"].stringValue ?? ""
                    let sourceKey = row["sourceKey"].stringValue.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
                    if sourceKey == nil && provider.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { continue }

                    // S2-01 (#20): Resolve local song_id via sourceKey or songSourceKeys[] before falling back to remote songId.
                    var candidateKeys: [String] = []
                    if let sourceKey { candidateKeys.append(sourceKey) }
                    if let arr = row["songSourceKeys"].arrayValue {
                        candidateKeys.append(contentsOf: arr.compactMap(\.stringValue).filter { !$0.isEmpty })
                    }
                    var resolvedSongId = rawSongId
                    for key in candidateKeys {
                        if let localId = try db.queryOne(
                            "SELECT song_id FROM music_song_sources WHERE source_key = ?",
                            [.text(key)],
                            map: { try $0.text(0) }
                        ) {
                            resolvedSongId = localId
                            break
                        }
                    }

                    try db.upsert(
                        "music_source_exclusions",
                        columns: ["scope", "exclusion_id", "position", "song_id", "provider", "platform", "provider_name", "title", "artist", "excluded_at_ms", "source_key"],
                        values: [
                            .text(musicScope),
                            .text(exclusionId),
                            .integer(pos),
                            .text(resolvedSongId),
                            .text(provider),
                            .text(platform),
                            .text(row["providerName"].stringValue ?? ""),
                            .text(row["title"].stringValue ?? ""),
                            .text(row["artist"].stringValue ?? ""),
                            .integer(row["excludedAtMs"].int64Value ?? 0),
                            .optional(sourceKey),
                        ],
                        key: ["scope", "exclusion_id"]
                    )
                }
            }
        }
    }

    private static func applyMusicSources(
        database: SQLiteDatabase,
        resources: MeowfilmResources,
        items: [SyncRecordDTO],
        fullReplace: Bool,
        forceOverwrite: Bool
    ) async throws {
        let (dirty, existingByID) = try await database.read { db -> ([String: Int64], [String: (url: String, enabled: Bool, name: String, hash: String)]) in
            let dirty = forceOverwrite ? [:] : try dirtyMap(db, domain: "music_sources")
            var map: [String: (url: String, enabled: Bool, name: String, hash: String)] = [:]
            try db.scan("SELECT installation_id, origin_url, enabled, name, current_hash FROM music_script_installations WHERE origin_kind = 'network'") { c in
                map[try c.text(0)] = (
                    url: try c.optionalText(1) ?? "",
                    enabled: try c.bool(2),
                    name: try c.text(3),
                    hash: try c.text(4)
                )
            }
            return (dirty, map)
        }
        var remoteIDs = Set<String>()
        for item in items {
            if !forceOverwrite, let maxSeq = dirty[item.entityKey], maxSeq > item.maxSeqIncluded { continue }
            if item.deleted || item.payload == .null {
                if existingByID[item.entityKey] != nil {
                    try await resources.music.scripts.removeScriptSource(item.entityKey)
                }
                continue
            }
            guard let urlStr = item.payload["originUrl"].stringValue, !urlStr.isEmpty,
                  let url = URL(string: urlStr) else { continue }
            remoteIDs.insert(item.entityKey)
            let enabled = item.payload["enabled"].boolValue ?? true
            let name = item.payload["name"].stringValue ?? ""
            let remoteHash = item.payload["currentHash"].stringValue ?? ""
            if let current = existingByID[item.entityKey], current.url == urlStr {
                let hashChanged = !remoteHash.isEmpty && remoteHash != current.hash
                if hashChanged {
                    let downloaded = try await resources.music.scripts.downloadScriptSource(from: url, installationID: item.entityKey, enabled: enabled)
                    if !name.isEmpty, downloaded.name != name {
                        _ = try await resources.music.scripts.editScriptSource(item.entityKey, name: name, networkURL: urlStr)
                    }
                } else {
                    if current.enabled != enabled {
                        _ = try await resources.music.scripts.setScriptSourceEnabled(item.entityKey, enabled: enabled)
                    }
                    if !name.isEmpty, current.name != name {
                        _ = try await resources.music.scripts.editScriptSource(item.entityKey, name: name, networkURL: urlStr)
                    }
                }
            } else {
                let downloaded = try await resources.music.scripts.downloadScriptSource(from: url, installationID: item.entityKey, enabled: enabled)
                if !name.isEmpty, downloaded.name != name {
                    _ = try await resources.music.scripts.editScriptSource(item.entityKey, name: name, networkURL: urlStr)
                }
            }
        }
        if fullReplace {
            for id in existingByID.keys where !remoteIDs.contains(id) && (forceOverwrite || dirty[id] == nil) {
                try await resources.music.scripts.removeScriptSource(id)
            }
        }
    }

    private static func applyMusicAccounts(
        database: SQLiteDatabase,
        resources: MeowfilmResources,
        items: [SyncRecordDTO],
        fullReplace: Bool,
        forceOverwrite: Bool
    ) async throws {
        var remotePlatforms = Set<MusicAccountPlatform>()
        for item in items {
            guard let platform = MusicAccountPlatform(rawValue: item.entityKey) else { continue }
            let seqLimit: Int64? = forceOverwrite ? nil : item.maxSeqIncluded
            if item.deleted || item.payload == .null {
                try await resources.accountSessions.applyRemoteAccount(
                    platform: platform, userID: nil, cookie: nil, nickname: "", avatarURL: nil, shareEnabled: false,
                    skipIfDirtyAfterSeq: seqLimit
                )
                continue
            }
            remotePlatforms.insert(platform)
            let p = item.payload
            try await resources.accountSessions.applyRemoteAccount(
                platform: platform,
                userID: p["userId"].stringValue,
                cookie: p["cookie"].stringValue,
                nickname: p["displayName"].stringValue ?? "",
                avatarURL: p["avatar"].stringValue.flatMap(URL.init(string:)),
                shareEnabled: p["shareEnabled"].boolValue ?? false,
                skipIfDirtyAfterSeq: seqLimit
            )
        }
        if fullReplace {
            for platform in MusicAccountPlatform.allCases where !remotePlatforms.contains(platform) {
                try await resources.accountSessions.applyRemoteAccount(
                    platform: platform, userID: nil, cookie: nil, nickname: "", avatarURL: nil, shareEnabled: false,
                    skipIfDirtyAfterSeq: forceOverwrite ? nil : 0
                )
            }
        }
    }

    private static func applyNovelBooks(database: SQLiteDatabase, items: [SyncRecordDTO], fullReplace: Bool, forceOverwrite: Bool) async throws {
        try await database.transaction { db in
            let dirty = forceOverwrite ? [:] : try dirtyMap(db, domain: "novel_book")
            var remoteIDs = Set<String>()
            for item in items {
                if !forceOverwrite, let maxSeq = dirty[item.entityKey], maxSeq > item.maxSeqIncluded { continue }
                if item.deleted || item.payload == .null {
                    try db.execute("DELETE FROM novel_books WHERE book_id = ?", [.text(item.entityKey)])
                    continue
                }
                remoteIDs.insert(item.entityKey)
                let p = item.payload
                let instID = p["installationId"].stringValue ?? ""
                let bookUrl = p["bookUrl"].stringValue ?? ""
                let identityKey = p["identityKey"].stringValue ?? ""
                guard !instID.isEmpty, !bookUrl.isEmpty else { continue }
                // Clean any non-dirty conflicting unique key before upsert
                let conflicting = try db.query(
                    "SELECT book_id FROM novel_books WHERE book_id <> ? AND ((installation_id = ? AND book_url = ?) OR (? <> '' AND identity_key = ?))",
                    [.text(item.entityKey), .text(instID), .text(bookUrl), .text(identityKey), .text(identityKey)],
                    map: { try $0.text(0) }
                )
                if conflicting.contains(where: { dirty[$0] != nil }) { continue }
                for conflictID in conflicting {
                    try db.execute("DELETE FROM novel_books WHERE book_id = ?", [.text(conflictID)])
                }
                try db.upsert(
                    "novel_books",
                    columns: ["book_id", "installation_id", "book_url", "identity_key", "name", "author", "toc_url", "cover_url", "intro", "latest_chapter_title", "on_shelf", "pinned_at_ms", "added_at_ms"],
                    values: [
                        .text(item.entityKey),
                        .text(instID),
                        .text(bookUrl),
                        .text(identityKey),
                        .text(p["name"].stringValue ?? ""),
                        .text(p["author"].stringValue ?? ""),
                        .text(p["tocUrl"].stringValue ?? ""),
                        .text(p["coverUrl"].stringValue ?? ""),
                        .text(p["intro"].stringValue ?? ""),
                        .text(p["latestChapterTitle"].stringValue ?? ""),
                        .bool(p["onShelf"].boolValue ?? false),
                        p["pinnedAtMs"].int64Value.map(SQLiteValue.integer) ?? .null,
                        .integer(p["addedAtMs"].int64Value ?? item.clientUpdatedAtMs),
                    ],
                    key: ["book_id"]
                )
                if case .object(let prog) = p["progress"], let chapterUrl = prog["chapterUrl"]?.stringValue, !chapterUrl.isEmpty {
                    let ratio = min(1.0, max(0.0, prog["ratio"]?.doubleValue ?? 0))
                    try db.upsert(
                        "novel_progress",
                        columns: ["book_id", "chapter_url", "chapter_title", "chapter_index", "block_index", "utf16_offset", "ratio", "read_at_ms"],
                        values: [
                            .text(item.entityKey),
                            .text(chapterUrl),
                            .text(prog["chapterTitle"]?.stringValue ?? ""),
                            .integer(max(0, prog["chapterIndex"]?.intValue ?? 0)),
                            .integer(max(0, prog["blockIndex"]?.intValue ?? 0)),
                            .integer(max(0, prog["utf16Offset"]?.intValue ?? 0)),
                            .real(ratio),
                            .integer(prog["readAtMs"]?.int64Value ?? item.clientUpdatedAtMs),
                        ],
                        key: ["book_id"]
                    )
                    try db.upsert(
                        "ios_novel_progress_extras",
                        columns: ["book_id", "subline_ratio", "in_title_zone"],
                        values: [.text(item.entityKey), .real(0), .bool(false)],
                        key: ["book_id"]
                    )
                } else {
                    try db.execute("DELETE FROM novel_progress WHERE book_id = ?", [.text(item.entityKey)])
                    try db.execute("DELETE FROM ios_novel_progress_extras WHERE book_id = ?", [.text(item.entityKey)])
                }
                if p["variables"] != .null {
                    try db.execute("DELETE FROM novel_book_variables WHERE book_id = ?", [.text(item.entityKey)])
                    let rows = try SQLiteValueTree.rows(p["variables"].storageTree)
                    let cols = ["book_id"] + SQLiteValueTree.columns
                    let sql = "INSERT INTO novel_book_variables(\(cols.joined(separator: ","))) VALUES(\(Array(repeating: "?", count: cols.count).joined(separator: ",")))"
                    for row in rows {
                        try db.execute(sql, [.text(item.entityKey)] + row)
                    }
                } else {
                    try db.execute("DELETE FROM novel_book_variables WHERE book_id = ?", [.text(item.entityKey)])
                }
            }
            if fullReplace {
                let existing = try db.query("SELECT book_id FROM novel_books", map: { try $0.text(0) })
                for id in existing where !remoteIDs.contains(id) && dirty[id] == nil {
                    try db.execute("DELETE FROM novel_books WHERE book_id = ?", [.text(id)])
                }
            }
        }
    }

    private static func applyNovelSettings(database: SQLiteDatabase, payload p: RuntimeValue, forceOverwrite: Bool) async throws {
        try await database.transaction { db in
            if !forceOverwrite {
                let dirty = try dirtyMap(db, domain: "novel_settings")
                if dirty["singleton"] != nil { return }
            }
            if case .object(let r) = p["reading"] {
                let bgBlob = r["backgroundImageBase64"]?.stringValue.flatMap { Data(base64Encoded: $0) }
                try db.upsert(
                    "novel_reading_settings",
                    columns: ["singleton", "mode", "font_size", "font_weight", "font_family", "line_spacing", "paragraph_spacing", "margin", "content_width", "conversion", "theme", "foreground", "background", "auto_speed", "background_image_blob"],
                    values: [
                        .integer(1),
                        .text(r["mode"]?.stringValue ?? "cover"),
                        .real(r["fontSize"]?.doubleValue ?? 18),
                        .integer(min(900, max(100, r["fontWeight"]?.intValue ?? 400))),
                        .text(r["fontFamily"]?.stringValue ?? ""),
                        .real(min(4.0, max(1.2, r["lineSpacing"]?.doubleValue ?? 1.6))),
                        .real(max(0, r["paragraphSpacing"]?.doubleValue ?? 10)),
                        .real(max(0, r["margin"]?.doubleValue ?? 18)),
                        .real(max(100, r["contentWidth"]?.doubleValue ?? 720)),
                        .text(r["conversion"]?.stringValue ?? "none"),
                        .integer(r["theme"]?.intValue ?? 0),
                        .text(r["foreground"]?.stringValue ?? ""),
                        .text(r["background"]?.stringValue ?? ""),
                        .real(min(10, max(1, r["autoSpeed"]?.doubleValue ?? 3))),
                        bgBlob.map(SQLiteValue.blob) ?? .null,
                    ],
                    key: ["singleton"]
                )
            }
            if let rules = p["rules"].arrayValue {
                try db.execute("DELETE FROM novel_rules")
                for (pos, r) in rules.enumerated() {
                    guard let id = r["id"].stringValue, !id.isEmpty, let pattern = r["pattern"].stringValue, !pattern.isEmpty else { continue }
                    try db.upsert(
                        "novel_rules",
                        columns: ["rule_id", "position", "name", "rule_group", "pattern", "replacement", "is_regex", "is_enabled", "scope_title", "scope_content", "scope", "exclude_scope", "sort_order", "timeout_ms"],
                        values: [
                            .text(id), .integer(pos),
                            .text(r["name"].stringValue ?? ""),
                            .text(r["group"].stringValue ?? ""),
                            .text(pattern),
                            .text(r["replacement"].stringValue ?? ""),
                            .bool(r["isRegex"].boolValue ?? false),
                            .bool(r["isEnabled"].boolValue ?? true),
                            .bool(r["scopeTitle"].boolValue ?? false),
                            .bool(r["scopeContent"].boolValue ?? true),
                            .text(r["scope"].stringValue ?? ""),
                            .text(r["excludeScope"].stringValue ?? ""),
                            .integer(r["order"].intValue ?? pos),
                            .integer(min(3000, max(1, r["timeoutMs"].intValue ?? 3000))),
                        ],
                        key: ["rule_id"]
                    )
                }
            }
        }
    }

    private static func applyNovelSources(resources: MeowfilmResources, items: [SyncRecordDTO], fullReplace: Bool, forceOverwrite: Bool) async throws {
        var upserts: [ExportedNovelSourceItem] = []
        var deletes = Set<String>()
        var dirtySeqLimits: [String: Int64] = [:]
        for item in items {
            dirtySeqLimits[item.entityKey] = max(dirtySeqLimits[item.entityKey] ?? 0, item.maxSeqIncluded)
            if item.deleted || item.payload == .null {
                deletes.insert(item.entityKey)
                continue
            }
            let p = item.payload
            guard let def = p["definition"].stringValue, !def.isEmpty else { continue }
            upserts.append(ExportedNovelSourceItem(
                installationId: item.entityKey,
                revision: max(1, p["revision"].intValue ?? 1),
                name: p["name"].stringValue ?? "",
                sourceUrl: p["sourceUrl"].stringValue ?? "",
                group: p["group"].stringValue ?? "",
                order: p["order"].doubleValue ?? Double(upserts.count),
                enabled: p["enabled"].boolValue ?? true,
                enabledExplore: p["enabledExplore"].boolValue ?? true,
                enabledSearch: p["enabledSearch"].boolValue,
                protocolName: p["protocolName"].stringValue ?? "",
                definition: def
            ))
        }
        try await resources.novelSources.applyRemoteDefinitions(
            upserts: upserts,
            deletes: deletes,
            fullReplace: fullReplace,
            forceOverwrite: forceOverwrite,
            dirtySeqLimits: dirtySeqLimits
        )
    }
}
#endif
