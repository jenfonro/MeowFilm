import CoreFoundation
import Foundation
import MeowStorage
import MeowContracts
import MeowJSON
import MeowRuntime

public enum FilmPersonalDataTransfer {
    public struct ImportOutcome: Sendable {
        public let groups: [SettingsTransferGroupResult]
        public let favoritesChanged: Bool
        public let historyChanged: Bool
        public let preferencesChanged: Bool
        public init(groups: [SettingsTransferGroupResult], favoritesChanged: Bool, historyChanged: Bool, preferencesChanged: Bool) {
            self.groups = groups
            self.favoritesChanged = favoritesChanged
            self.historyChanged = historyChanged
            self.preferencesChanged = preferencesChanged
        }
    }

    private static func str(_ f: JSONObject.Fields, _ k: String, _ d: String? = nil) -> String? {
        guard let v = f[k], !(v is NSNull) else { return d }; return v as? String
    }
    private static func integer(_ f: JSONObject.Fields, _ k: String, _ d: Int64? = nil) -> Int64? {
        guard let v = f[k], !(v is NSNull) else { return d }
        if let n = v as? JSONNumber { return Int64(n.literal) ?? n.exactDouble.flatMap(Int64.init(exactly:)) }
        if let n = v as? NSNumber {
            guard CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
            return Int64(n.stringValue)
        }
        return nil
    }
    private static func double(_ f: JSONObject.Fields, _ k: String, _ d: Double? = nil) -> Double? {
        guard let v = f[k], !(v is NSNull) else { return d }
        if let n = v as? JSONNumber { return n.exactDouble }
        if let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() { return n.doubleValue }
        return nil
    }
    private static func bool(_ f: JSONObject.Fields, _ k: String, _ d: Bool? = nil) -> Bool? {
        guard let v = f[k], !(v is NSNull) else { return d }; return (v as? Bool)
    }
    private static func value(_ x: Any?) -> SQLiteValue {
        guard let x, !(x is NSNull) else { return .null }
        if let s = x as? String { return .text(s) }
        if let x = x as? JSONNumber {
            if let i = Int64(x.literal) { return .integer(i) }
            if let d = x.exactDouble { return .real(d) }
        }
        if let n = x as? NSNumber {
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return .bool(n.boolValue) }
            if let integer = Int64(n.stringValue) { return .integer(integer) }
            return .real(n.doubleValue)
        }
        return .null
    }
    private static func numberValue(_ text: String) -> Any { if let integer = Int64(text) { return integer }; if let double = Double(text), double.isFinite { return double }; return text }
    private static func siteID(_ value: Any?) -> (String, String)? {
        guard let value else { return nil }
        if let text = value as? String { return ("text", text) }
        if let number = value as? JSONNumber, Int64(number.literal) != nil || number.exactDouble != nil { return ("number", number.literal) }
        if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() { return ("number", number.stringValue) }
        return nil
    }
    private static func storedID(_ c: SQLiteCursor, _ kindIndex: Int32, _ valueIndex: Int32) throws -> Any {
        guard !c.isNull(kindIndex) else { return NSNull() }
        let kind = try c.text(kindIndex), text = try c.text(valueIndex)
        return kind == "integer" || kind == "number" ? numberValue(text) : text
    }
    private static func optionalText(_ c: SQLiteCursor, _ i: Int32) throws -> Any { try c.isNull(i) ? (NSNull() as Any) : c.text(i) }
    private static func optionalInt(_ c: SQLiteCursor, _ i: Int32) throws -> Any { try c.isNull(i) ? (NSNull() as Any) : c.int64(i) }
    private static func groups(_ key: String, _ applied: Int = 0, _ removed: Int = 0, _ unchanged: Int = 0, _ bad: [String] = [], _ cleared: Bool = false, _ touched: Bool = false) -> SettingsTransferGroupResult {
        .init(domain: "personalData", group: "film.\(key)", applied: applied, removed: removed, unchanged: unchanged, unadopted: bad.count, unadoptedReasons: bad, explicitlyCleared: cleared, touched: touched)
    }

    public static func exportPersonalData(database: SQLiteDatabase) async throws -> [String: Any] {
        try await database.snapshot { db in
            let favorites = try db.query("SELECT target_id,keyword,title,poster,score,text_badge,subtitle,content_kind,year,tmdb_kind,tmdb_id,douban_kind,douban_id,site_source_key,site_installation_id,site_key,site_detail_id_kind,site_detail_id_text,site_raw_title,site_remark,site_poster,added_at_ms FROM film_favorites ORDER BY position,target_id") { c -> [String: Any] in
                var item: [String: Any] = ["targetId": try c.text(0), "keyword": try c.text(1), "title": try c.text(2), "poster": try c.text(3), "score": try c.text(4), "textBadge": try c.text(5), "subtitle": try c.text(6), "contentKind": try optionalText(c,7), "year": try optionalInt(c,8), "addedAtMs": try c.int64(21)]
                item["tmdb"] = c.isNull(9) ? NSNull() : ["kind": try c.text(9), "id": try c.int64(10)] as [String: Any]
                item["douban"] = c.isNull(11) ? NSNull() : ["kind": try c.text(11), "id": try c.text(12)] as [String: Any]
                item["siteEntry"] = c.isNull(13) && c.isNull(14) && c.isNull(15) && c.isNull(16) ? NSNull() : ["sourceKey": try optionalText(c,13), "installationId": try optionalText(c,14), "siteKey": try optionalText(c,15), "detailId": c.isNull(16) ? NSNull() : (try c.text(16) == "number" ? numberValue(try c.text(17)) : c.text(17)), "rawTitle": try optionalText(c,18), "remark": try optionalText(c,19), "poster": try optionalText(c,20)] as [String: Any]
                return item
            }
            let history = try db.query("SELECT target_id,keyword,title,poster,content_kind,year,tmdb_kind,tmdb_id,douban_kind,douban_id,source_key,detail_id_kind,detail_id_text,line_id_kind,line_id_text,line_label,share_provider,share_url,share_password,candidate_id,file_name,season,episode,global_episode,position_sec,duration_sec,paused,ended,played_at_ms,updated_at_ms,has_episode FROM film_history ORDER BY updated_at_ms DESC,target_id") { c -> [String: Any] in
                var x: [String: Any] = ["targetId":try c.text(0),"keyword":try c.text(1),"title":try c.text(2),"poster":try c.text(3),"kind":try optionalText(c,4),"year":try optionalInt(c,5),"sourceKey":try c.text(10),"detailId":try storedID(c,11,12),"lineId":try storedID(c,13,14),"lineLabel":try c.text(15),"candidateId":try c.text(19),"fileName":try c.text(20),"season":try optionalInt(c,21),"episode":try optionalInt(c,22),"globalEpisode":try optionalInt(c,23),"position":try c.double(24),"duration":try c.double(25),"paused":try c.bool(26),"ended":try c.bool(27),"playedAt":try optionalInt(c,28),"updatedAt":try c.int64(29)]
                x["tmdb"] = c.isNull(6) ? NSNull() : ["kind":try c.text(6),"id":try c.int64(7)] as [String:Any]
                x["douban"] = c.isNull(8) ? NSNull() : ["kind":try c.text(8),"id":try c.text(9)] as [String:Any]
                x["share"] = c.isNull(16) ? NSNull() : ["provider":try c.text(16),"url":try c.text(17),"password":try optionalText(c,18)] as [String:Any]
                if try c.bool(30) { x["episode"] = ["season":try optionalInt(c,21),"episode":try optionalInt(c,22),"globalEpisode":try optionalInt(c,23)] as [String:Any] } else { x["episode"] = NSNull() }
                return x
            }
            let manual = try db.query("SELECT match_id,target_id,match_kind,title,name,source_key,detail_id_kind,detail_id_text,provider,share_url,share_password,season_hint,enabled,auto_disable,failure_count FROM film_manual_matches ORDER BY position_order") { c -> [String:Any] in
                ["matchId":try c.text(0),"targetId":try c.text(1),"matchKind":try optionalText(c,2),"title":try optionalText(c,3),"name":try optionalText(c,4),"sourceKey":try optionalText(c,5),"detailId": c.isNull(6) ? NSNull() : (try c.text(6) == "integer" ? numberValue(try c.text(7)) : c.text(7)),"provider":try optionalText(c,8),"shareUrl":try optionalText(c,9),"sharePassword":try optionalText(c,10),"seasonHint":try optionalInt(c,11),"enabled":try c.isNull(12) ? NSNull() : c.bool(12),"autoDisable":try c.isNull(13) ? NSNull() : c.bool(13),"failureCount":try c.int64(14)]
            }
            let blocked = try db.query("SELECT block_id,target_id,source_key,detail_id_kind,detail_id_text,line_id_kind,line_id_text FROM film_blocked_sources ORDER BY position_order") { c -> [String:Any] in
                ["blockId":try c.text(0),"targetId":try c.text(1),"sourceKey":try c.text(2),"detailId":try c.text(3) == "integer" ? numberValue(try c.text(4)) : c.text(4),"lineId": c.isNull(5) ? NSNull() : (try c.text(5) == "integer" ? numberValue(try c.text(6)) : c.text(6))]
            }
            return ["favorites":favorites,"history":history,"manualMatches":manual,"blockedSources":blocked]
        }
    }

    public static func importPersonalData(_ fields: JSONObject.Fields, database: SQLiteDatabase) async throws -> ImportOutcome {
        var receipts: [SettingsTransferGroupResult] = []
        var favoriteChanged = false, historyChanged = false, preferencesChanged = false
        var domains = Set<String>()
        func array(_ key: String) -> [Any]? { fields[key] as? [Any] }
        func target(_ f: JSONObject.Fields) -> String? { guard let s = str(f,"targetId"), s.hasPrefix("work:") else { return nil }; return s }
        func idText(_ value: Any?) -> (String,String)? {
            guard let value else { return nil }; if let s = value as? String { return ("text",s) }
            if let n = value as? JSONNumber, let integer = Int64(n.literal) { return ("integer",String(integer)) }
            if let n = value as? JSONNumber, let double = n.exactDouble, let integer = Int64(exactly: double) { return ("integer",String(integer)) }
            if let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), let integer = Int64(exactly: n.doubleValue) { return ("integer",String(integer)) }; return nil
        }
        if let items = array("favorites") {
            var bad: [String] = [], applied = 0, unchanged = 0, removed = 0
            try await database.transaction { db in
                let before = try db.query("SELECT target_id,added_at_ms FROM film_favorites", map: { (try $0.text(0),try $0.int64(1)) })
                let existing = Dictionary(uniqueKeysWithValues: before)
                if items.isEmpty {
                    let deleted = try db.query("SELECT target_id FROM film_favorites", map: { try $0.text(0) })
                    removed = try db.execute("DELETE FROM film_favorites"); favoriteChanged = removed > 0
                    for id in deleted { try SyncOutboxWriter.recordDelete(db, domain: "film_favorite", entityKey: id) }
                }
                else {
                    var valid: [(JSONObject.Fields,String,Int64)] = []
                    for (i,item) in items.enumerated() {
                        guard let f = JSONObject.dict(item), let t = target(f), let k = str(f,"keyword"), let title = str(f,"title"), let at = integer(f,"addedAtMs",0) else { bad.append("favorites[\(i)]"); continue }
                        valid.append((f,t,at))
                    }
                    for (position,(f,t,at)) in valid.enumerated() {
                        guard existing[t].map({ at >= $0 }) ?? true else { unchanged += 1; continue }
                        let tmdb = f["tmdb"] as? JSONObject.Fields, douban = f["douban"] as? JSONObject.Fields, site = f["siteEntry"] as? JSONObject.Fields
                        let tk = tmdb.flatMap { str($0,"kind") }, ti = tmdb.flatMap { integer($0,"id") }
                        let dk = douban.flatMap { str($0,"kind") }, di = douban.flatMap { str($0,"id") }
                        guard (tk == nil) == (ti == nil), (tk == nil || ["movie","tv"].contains(tk!)), (ti == nil || ti! > 0), (dk == nil) == (di == nil), (dk == nil || ["movie","tv"].contains(dk!)), (di == nil || !di!.isEmpty), let keyword = str(f,"keyword"), let title = str(f,"title") else { bad.append("favorites[\(position)]"); continue }
                        let detail = site.flatMap { $0["detailId"] }.flatMap(siteID)
                        var source = site.flatMap { str($0,"sourceKey") }, installation = site.flatMap { str($0,"installationId") }, siteKey = site.flatMap { str($0,"siteKey") }
                        if source?.isEmpty == true { source = nil }; if installation?.isEmpty == true { installation = nil }; if siteKey?.isEmpty == true { siteKey = nil }
                        try db.execute("INSERT INTO film_favorites(target_id,position,keyword,title,poster,score,text_badge,subtitle,content_kind,year,tmdb_kind,tmdb_id,douban_kind,douban_id,site_source_key,site_installation_id,site_key,site_detail_id_kind,site_detail_id_text,site_raw_title,site_remark,site_poster,added_at_ms) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?) ON CONFLICT(target_id) DO UPDATE SET position=excluded.position,keyword=excluded.keyword,title=excluded.title,poster=excluded.poster,score=excluded.score,text_badge=excluded.text_badge,subtitle=excluded.subtitle,content_kind=excluded.content_kind,year=excluded.year,tmdb_kind=excluded.tmdb_kind,tmdb_id=excluded.tmdb_id,douban_kind=excluded.douban_kind,douban_id=excluded.douban_id,site_source_key=excluded.site_source_key,site_installation_id=excluded.site_installation_id,site_key=excluded.site_key,site_detail_id_kind=excluded.site_detail_id_kind,site_detail_id_text=excluded.site_detail_id_text,site_raw_title=excluded.site_raw_title,site_remark=excluded.site_remark,site_poster=excluded.site_poster,added_at_ms=excluded.added_at_ms WHERE excluded.added_at_ms>=film_favorites.added_at_ms", [.text(t),.integer(position),.text(keyword),.text(title),.text(str(f,"poster","")!),.text(str(f,"score","")!),.text(str(f,"textBadge","")!),.text(str(f,"subtitle","")!),value(f["contentKind"]),value(f["year"]),value(tk),value(ti),value(dk),value(di),value(source),value(installation),value(siteKey),value(detail.map { $0.0 == "integer" ? "number" : $0.0 }),value(detail?.1),value(site.flatMap { $0["rawTitle"] }),value(site.flatMap { $0["remark"] }),value(site.flatMap { $0["poster"] }),.integer(at)])
                        if existing[t] == nil || at >= (existing[t] ?? Int64.min) { applied += 1 }
                    }
                    favoriteChanged = applied > 0 || removed > 0
                }
                if favoriteChanged { _ = try db.commitOwnerRevision("film.playback.library", expectedRevision: db.ownerRevision("film.playback.library")); for item in items { if let f = JSONObject.dict(item), let t = target(f) { try SyncOutboxWriter.recordUpsert(db,domain:"film_favorite",entityKey:t) } } }
            }
            receipts.append(groups("favorites",applied,removed,unchanged,bad,items.isEmpty,favoriteChanged))
        }
        if let items = array("history") {
            var bad: [String] = [], applied = 0, unchanged = 0, removed = 0
            try await database.transaction { db in
                var valid: [(JSONObject.Fields,String,Int64)] = []
                for (i,item) in items.enumerated() {
                    guard let f = JSONObject.dict(item), let t = target(f), str(f,"keyword") != nil, str(f,"title") != nil, let source = str(f,"sourceKey"), let detail = idText(f["detailId"]), let line = idText(f["lineId"]), let candidate = str(f,"candidateId"), let position = double(f,"position"), position >= 0, let duration = double(f,"duration"), duration >= 0, let updated = integer(f,"updatedAt") else { bad.append("history[\(i)]"); continue }
                    _ = source; _ = detail; _ = line; _ = candidate; _ = duration; valid.append((f,t,updated))
                }
                if items.isEmpty {
                    let deleted = try db.query("SELECT target_id FROM film_history", map: { try $0.text(0) })
                    removed = try db.execute("DELETE FROM film_history"); historyChanged = removed > 0
                    for id in deleted { try SyncOutboxWriter.recordDelete(db, domain: "film_history", entityKey: id) }
                }
                else {
                    for (i,(f,t,updated)) in valid.enumerated() {
                        let old = try db.queryOne("SELECT updated_at_ms FROM film_history WHERE target_id=?",[.text(t)],map:{try $0.int64(0)})
                        guard old.map({updated > $0}) ?? true else { unchanged += 1; continue }
                        let detail = idText(f["detailId"])!, line = idText(f["lineId"])!, source = str(f,"sourceKey")!, candidate = str(f,"candidateId")!, share = f["share"] as? JSONObject.Fields, ep = f["episode"] as? JSONObject.Fields
                        let provider = share.flatMap { str($0,"provider") }, url = share.flatMap { str($0,"url") }, password = share.flatMap { str($0,"password") }
                        guard (provider == nil) == (url == nil), provider == nil || (!provider!.isEmpty && !url!.isEmpty), (ep == nil || ["season","episode","globalEpisode"].allSatisfy { ep![$0] == nil || ep![$0] is NSNull || integer(ep!, $0).map({$0 >= 0}) == true }), let keyword = str(f,"keyword"), let title = str(f,"title"), let pos = double(f,"position"), let dur = double(f,"duration") else { bad.append("history[\(i)]"); continue }
                        let tmdb = f["tmdb"] as? JSONObject.Fields, douban = f["douban"] as? JSONObject.Fields
                        let tk = tmdb.flatMap{str($0,"kind")}, ti = tmdb.flatMap{integer($0,"id")}, dk = douban.flatMap{str($0,"kind")}, di = douban.flatMap{str($0,"id")}
                        guard (tk == nil) == (ti == nil), (dk == nil) == (di == nil) else { bad.append("history[\(i)]"); continue }
                        try db.execute("INSERT INTO film_history(target_id,keyword,title,poster,content_kind,year,tmdb_kind,tmdb_id,douban_kind,douban_id,source_key,detail_id_kind,detail_id_text,line_id_kind,line_id_text,line_label,share_provider,share_url,share_password,candidate_id,file_name,season,episode,global_episode,has_episode,position_sec,duration_sec,paused,ended,played_at_ms,updated_at_ms,row_revision) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,1) ON CONFLICT(target_id) DO UPDATE SET keyword=excluded.keyword,title=excluded.title,poster=excluded.poster,content_kind=excluded.content_kind,year=excluded.year,tmdb_kind=excluded.tmdb_kind,tmdb_id=excluded.tmdb_id,douban_kind=excluded.douban_kind,douban_id=excluded.douban_id,source_key=excluded.source_key,detail_id_kind=excluded.detail_id_kind,detail_id_text=excluded.detail_id_text,line_id_kind=excluded.line_id_kind,line_id_text=excluded.line_id_text,line_label=excluded.line_label,share_provider=excluded.share_provider,share_url=excluded.share_url,share_password=excluded.share_password,candidate_id=excluded.candidate_id,file_name=excluded.file_name,season=excluded.season,episode=excluded.episode,global_episode=excluded.global_episode,has_episode=excluded.has_episode,position_sec=excluded.position_sec,duration_sec=excluded.duration_sec,paused=excluded.paused,ended=excluded.ended,played_at_ms=excluded.played_at_ms,updated_at_ms=excluded.updated_at_ms,row_revision=film_history.row_revision+1 WHERE excluded.updated_at_ms>film_history.updated_at_ms", [.text(t),.text(keyword),.text(title),.text(str(f,"poster","")!),value(f["kind"]),value(f["year"]),value(tk),value(ti),value(dk),value(di),.text(source),.text(detail.0),.text(detail.1),.text(line.0),.text(line.1),.text(str(f,"lineLabel","")!),value(provider),value(url),value(password),.text(candidate),.text(str(f,"fileName","")!),value(ep.flatMap{$0["season"]}),value(ep.flatMap{$0["episode"]}),value(ep.flatMap{$0["globalEpisode"]}),.bool(ep != nil),.real(pos),.real(dur),.bool(bool(f,"paused",false)!),.bool(bool(f,"ended",false)!),value(f["playedAt"]),.integer(updated)])
                        applied += 1
                    }
                    historyChanged = applied > 0 || removed > 0
                }
                if historyChanged { _ = try db.commitOwnerRevision("film.playback.session",expectedRevision:db.ownerRevision("film.playback.session")); for (_,t,_) in valid { try SyncOutboxWriter.recordUpsert(db,domain:"film_history",entityKey:t) } }
            }
            receipts.append(groups("history",applied,removed,unchanged,bad,items.isEmpty,historyChanged))
        }
        for (key, table, idKey, idCol, columns, outbox) in [
            ("manualMatches","film_manual_matches","matchId","match_id",["target_id","match_kind","title","name","source_key","detail_id_kind","detail_id_text","provider","share_url","share_password","season_hint","enabled","auto_disable","failure_count"],"film_preferences"),
            ("blockedSources","film_blocked_sources","blockId","block_id",["target_id","source_key","detail_id_kind","detail_id_text","line_id_kind","line_id_text"],"film_preferences")
        ] {
            guard let items = array(key) else { continue }
            var bad: [String] = [], applied = 0, removed = 0, unchanged = 0
            var tableChanged = false
            try await database.transaction { db in
                var valid: [(JSONObject.Fields,String)] = []
                for (i,item) in items.enumerated() {
                    guard let f = JSONObject.dict(item), let id = str(f,idKey), !id.isEmpty, let t = target(f) else { bad.append("\(key)[\(i)]"); continue }
                    if key == "manualMatches" {
                        let detail = idText(f["detailId"]), kind = str(f,"detailIdKind") ?? detail?.0, text = str(f,"detailIdText") ?? detail?.1
                        guard (kind == nil) == (text == nil), kind == nil || ["text","integer"].contains(kind!), integer(f,"seasonHint").map({$0 >= 0}) ?? true, integer(f,"failureCount",0).map({$0 >= 0}) == true else { bad.append("\(key)[\(i)]"); continue }
                    } else {
                        let detail = str(f,"detailIdKind") ?? idText(f["detailId"])?.0, detailText = str(f,"detailIdText") ?? (idText(f["detailId"])?.1), lineKind = str(f,"lineIdKind") ?? idText(f["lineId"])?.0, lineText = str(f,"lineIdText") ?? (idText(f["lineId"])?.1)
                        guard let detail, ["text","integer"].contains(detail), let detailText, (lineKind == nil) == (lineText == nil), lineKind == nil || ["text","integer"].contains(lineKind!) else { bad.append("\(key)[\(i)]"); continue }
                        _ = detail
                    }
                    valid.append((f,id))
                }
                if items.isEmpty { removed = try db.execute("DELETE FROM \(table)"); tableChanged = removed > 0 }
                else {
                    for (position,(f,id)) in valid.enumerated() {
                        var values: [SQLiteValue] = [.text(id),.integer(position)]
                        for col in columns {
                            let jsonKey: String
                            switch col { case "target_id": jsonKey="targetId"; case "match_kind":jsonKey="matchKind"; case "source_key":jsonKey="sourceKey"; case "detail_id_kind":jsonKey="detailIdKind"; case "detail_id_text":jsonKey="detailIdText"; case "share_url":jsonKey="shareUrl"; case "share_password":jsonKey="sharePassword"; case "season_hint":jsonKey="seasonHint"; case "auto_disable":jsonKey="autoDisable"; case "failure_count":jsonKey="failureCount"; case "line_id_kind":jsonKey="lineIdKind"; case "line_id_text":jsonKey="lineIdText"; default: jsonKey=col }
                            var raw = f[jsonKey]
                            if (key == "blockedSources" || key == "manualMatches") && (jsonKey == "detailIdKind" || jsonKey == "detailIdText" || jsonKey == "lineIdKind" || jsonKey == "lineIdText") {
                                if jsonKey == "detailIdKind", raw == nil { raw = idText(f["detailId"])?.0 }
                                if jsonKey == "detailIdText", raw == nil { raw = idText(f["detailId"])?.1 }
                                if jsonKey == "lineIdKind", raw == nil { raw = idText(f["lineId"])?.0 }
                                if jsonKey == "lineIdText", raw == nil { raw = idText(f["lineId"])?.1 }
                            }
                            if col == "failure_count" { values.append(.integer(integer(f,jsonKey,0) ?? 0)) }
                            else { values.append(value(raw)) }
                        }
                        let names = ([idCol,"position_order"] + columns).joined(separator:",")
                        let marks = Array(repeating:"?",count:columns.count+2).joined(separator:",")
                        let updates = (["position_order"] + columns).map{"\($0)=excluded.\($0)"}.joined(separator:",")
                        try db.execute("INSERT INTO \(table)(\(names)) VALUES(\(marks)) ON CONFLICT(\(idCol)) DO UPDATE SET \(updates)",values)
                        applied += 1
                    }
                    tableChanged = applied > 0 || removed > 0
                }
                if tableChanged {
                    _ = try db.commitOwnerRevision("film.playback.session",expectedRevision:db.ownerRevision("film.playback.session"))
                    try SyncOutboxWriter.recordUpsert(db,domain:outbox,entityKey:"singleton")
                }
            }
            preferencesChanged = preferencesChanged || tableChanged
            receipts.append(groups(key,applied,removed,unchanged,bad,items.isEmpty,tableChanged))
        }
        if favoriteChanged { SyncOutboxWriter.notifyReady(domain:"film_favorite") }
        if historyChanged { SyncOutboxWriter.notifyReady(domain:"film_history") }
        if preferencesChanged { SyncOutboxWriter.notifyReady(domain:"film_preferences") }
        return ImportOutcome(groups:receipts,favoritesChanged:favoriteChanged,historyChanged:historyChanged,preferencesChanged:preferencesChanged)
    }
}
