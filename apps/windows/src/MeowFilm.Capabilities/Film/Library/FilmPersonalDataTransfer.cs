using System.Text.Json;
using System.Text.Json.Nodes;
using MeowFilm.Core;
using MeowFilm.Core.Debug;
using MeowFilm.Core.Runtime;
using MeowFilm.Platform.Storage;

namespace MeowFilm.Capabilities;

internal sealed class FilmPersonalDataTransfer(IStorageDatabase database, IRuntimeClient runtime)
{
    private static object? Value(Microsoft.Data.Sqlite.SqliteDataReader r, int i) => r.IsDBNull(i) ? null : r.GetValue(i) switch
    {
        long n => n, int n => n, double n => n, string s => s, _ => r.GetValue(i)
    };
    private static JsonNode? Node(object? v) => v switch
    {
        null => null, long n => JsonValue.Create(n), int n => JsonValue.Create(n), double n => JsonValue.Create(n), bool b => JsonValue.Create(b), string s => JsonValue.Create(s), _ => null
    };
    private static JsonObject Row(Microsoft.Data.Sqlite.SqliteDataReader r, params string[] names)
    {
        var o = new JsonObject();
        for (int i = 0; i < names.Length; i++) o[names[i]] = Node(Value(r, i));
        return o;
    }
    private static JsonArray Read(DatabaseSession db, string sql, params string[] columns) => new(db.Query(sql, r => (JsonNode?)Row(r, columns)).ToArray());
    private static JsonNode? IdNode(JsonNode? kindNode, JsonNode? textNode)
    {
        if (kindNode is not JsonValue kindValue || textNode is not JsonValue textValue) return null;
        string kind = kindValue.GetValue<string>(), text = textValue.GetValue<string>();
        return kind == "integer" ? JsonValue.Create(long.Parse(text, System.Globalization.CultureInfo.InvariantCulture)) : JsonValue.Create(text);
    }

    public Task<JsonObject> ExportAsync(CancellationToken ct) => database.ReadSnapshotAsync(db =>
    {
        var favorites = new JsonArray();
        foreach (var r in db.Query("SELECT target_id,keyword,title,poster,score,text_badge,subtitle,content_kind,year,tmdb_kind,tmdb_id,douban_kind,douban_id,site_source_key,site_installation_id,site_key,site_detail_id_kind,site_detail_id_text,site_raw_title,site_remark,site_poster,added_at_ms FROM film_favorites ORDER BY position,target_id", r => new object?[] { Value(r,0),Value(r,1),Value(r,2),Value(r,3),Value(r,4),Value(r,5),Value(r,6),Value(r,7),Value(r,8),Value(r,9),Value(r,10),Value(r,11),Value(r,12),Value(r,13),Value(r,14),Value(r,15),Value(r,16),Value(r,17),Value(r,18),Value(r,19),Value(r,20),Value(r,21) }))
        {
            var o = new JsonObject { ["targetId"] = Node(r[0]), ["keyword"] = Node(r[1]), ["title"] = Node(r[2]), ["poster"] = Node(r[3]), ["score"] = Node(r[4]), ["textBadge"] = Node(r[5]), ["subtitle"] = Node(r[6]), ["contentKind"] = Node(r[7]), ["year"] = Node(r[8]), ["addedAtMs"] = Node(r[21]) };
            if (r[9] is string tk && r[10] is long ti) o["tmdb"] = new JsonObject { ["kind"] = tk, ["id"] = ti };
            if (r[11] is string dk && r[12] is string di) o["douban"] = new JsonObject { ["kind"] = dk, ["id"] = di };
            if (r[16] is string kind && r[17] is string text)
            {
                JsonNode id = kind == "number" ? JsonNode.Parse(text)! : JsonValue.Create(text)!;
                o["siteEntry"] = new JsonObject { ["sourceKey"] = Node(r[13]), ["installationId"] = Node(r[14]), ["siteKey"] = Node(r[15]), ["detailId"] = id, ["rawTitle"] = Node(r[18]), ["remark"] = Node(r[19]), ["poster"] = Node(r[20]) };
            }
            favorites.Add(o);
        }
        var history = Read(db, "SELECT target_id,keyword,title,poster,content_kind,year,tmdb_kind,tmdb_id,douban_kind,douban_id,source_key,detail_id_kind,detail_id_text,line_id_kind,line_id_text,line_label,share_provider,share_url,share_password,candidate_id,file_name,season,episode,global_episode,has_episode,position_sec,duration_sec,paused,ended,played_at_ms,updated_at_ms FROM film_history ORDER BY updated_at_ms DESC,target_id DESC", "targetId","keyword","title","poster","kind","year","_tk","_ti","_dk","_di","sourceKey","_dkind","_dtext","_lkind","_ltext","lineLabel","_provider","_shareUrl","_sharePassword","candidateId","fileName","_season","_episode","_global","_has","position","duration","paused","ended","playedAt","updatedAt");
        foreach (var item in history.OfType<JsonObject>())
        {
            item["paused"] = item["paused"]?.ToJsonString() == "1";
            item["ended"] = item["ended"]?.ToJsonString() == "1";
            JsonNode? Take(string k) { item.TryGetPropertyValue(k, out var value); item.Remove(k); return value; }
            var tk=Take("_tk"); var ti=Take("_ti"); if (tk is not null && ti is not null) item["tmdb"] = new JsonObject { ["kind"] = tk, ["id"] = ti };
            var dk=Take("_dk"); var di=Take("_di"); if (dk is not null && di is not null) item["douban"] = new JsonObject { ["kind"] = dk, ["id"] = di };
            var dkind=Take("_dkind")?.GetValue<string>(); var detail=Take("_dtext"); item["detailId"] = dkind == "integer" && detail is JsonValue dv && long.TryParse(dv.GetValue<string>(),out long dn) ? JsonValue.Create(dn) : detail;
            var lkind=Take("_lkind")?.GetValue<string>(); var line=Take("_ltext"); item["lineId"] = lkind == "integer" && line is JsonValue lv && long.TryParse(lv.GetValue<string>(),out long ln) ? JsonValue.Create(ln) : line;
            var provider=Take("_provider"); var url=Take("_shareUrl"); var password=Take("_sharePassword"); if (url is not null) item["share"] = new JsonObject { ["provider"] = provider, ["url"] = url, ["password"] = password };
            var has=Take("_has"); var season=Take("_season"); var episode=Take("_episode"); var global=Take("_global"); if (has?.ToJsonString() == "1") item["episode"] = new JsonObject { ["season"] = season, ["episode"] = episode, ["globalEpisode"] = global };
            item.Remove("_season"); item.Remove("_episode"); item.Remove("_global");
        }
        var matches = Read(db, "SELECT match_id,target_id,match_kind,title,name,source_key,detail_id_kind,detail_id_text,provider,share_url,share_password,season_hint,enabled,auto_disable,failure_count FROM film_manual_matches ORDER BY position_order,match_id", "matchId","targetId","matchKind","title","name","sourceKey","detailIdKind","detailIdText","provider","shareUrl","sharePassword","seasonHint","enabled","autoDisable","failureCount");
        foreach (var m in matches.OfType<JsonObject>())
        {
            m["detailId"] = IdNode(m["detailIdKind"],m["detailIdText"]);
            m.Remove("detailIdKind"); m.Remove("detailIdText");
            if (m["enabled"] is JsonValue ev) m["enabled"] = ev.ToJsonString() == "1";
            if (m["autoDisable"] is JsonValue av) m["autoDisable"] = av.ToJsonString() == "1";
        }
        var blocked = Read(db, "SELECT block_id,target_id,source_key,detail_id_kind,detail_id_text,line_id_kind,line_id_text FROM film_blocked_sources ORDER BY position_order,block_id", "blockId","targetId","sourceKey","detailIdKind","detailIdText","lineIdKind","lineIdText");
        foreach (var b in blocked.OfType<JsonObject>())
        {
            b["detailId"] = IdNode(b["detailIdKind"],b["detailIdText"]);
            b["lineId"] = IdNode(b["lineIdKind"],b["lineIdText"]);
            b.Remove("detailIdKind"); b.Remove("detailIdText"); b.Remove("lineIdKind"); b.Remove("lineIdText");
        }
        return new JsonObject { ["favorites"] = favorites, ["history"] = history, ["manualMatches"] = matches, ["blockedSources"] = blocked };
    }, ct);

    private static string S(JsonElement o, string key, string? fallback = null) => o.TryGetProperty(key, out var x) && x.ValueKind == JsonValueKind.String ? x.GetString()! : fallback ?? throw new FormatException(key);
    private static long L(JsonElement o, string key, long? fallback = null) => o.TryGetProperty(key, out var x) && x.ValueKind == JsonValueKind.Number && x.TryGetInt64(out long n) ? n : fallback ?? throw new FormatException(key);
    private static bool B(JsonElement o, string key, bool fallback = false) => o.TryGetProperty(key, out var x) && x.ValueKind is JsonValueKind.True or JsonValueKind.False ? x.GetBoolean() : fallback;
    private static string? OptText(JsonElement o, string key) => o.TryGetProperty(key, out var x) && x.ValueKind == JsonValueKind.String ? x.GetString() : null;
    private static object? Opt(JsonElement o, string key) => o.TryGetProperty(key, out var x) && x.ValueKind != JsonValueKind.Null ? x.ValueKind == JsonValueKind.String ? x.GetString() : x.ValueKind == JsonValueKind.Number ? x.GetRawText() : null : null;
    private static (string kind, string text) Identity(JsonElement x)
    {
        if (x.ValueKind == JsonValueKind.String) return ("text", x.GetString()!);
        if (x.ValueKind == JsonValueKind.Number && x.TryGetInt64(out long n)) return ("integer", n.ToString(System.Globalization.CultureInfo.InvariantCulture));
        throw new FormatException("identity");
    }

    public async Task<SettingsTransferReceipt> ImportAsync(JsonElement block, CancellationToken ct)
    {
        var receipt = new SettingsTransferReceipt();
        foreach (string key in new[] { "favorites", "history", "manualMatches", "blockedSources" })
        {
            if (!block.TryGetProperty(key, out var array) || array.ValueKind == JsonValueKind.Null) continue;
            var group = new SettingsTransferGroupResult("personalData", "film." + key);
            if (array.ValueKind != JsonValueKind.Array) { group.AddUnadopted("invalid_array"); receipt.Add(group); continue; }
            var valid = new List<JsonElement>();
            foreach (var item in array.EnumerateArray())
            {
                try { Validate(key, item); valid.Add(item.Clone()); }
                catch (FormatException) { group.AddUnadopted("invalid_record"); }
            }
            var result = await database.WriteAsync(db =>
            {
                bool any = false; var keys = new List<string>();
                if (array.GetArrayLength() == 0)
                {
                    string table = key switch { "favorites" => "film_favorites", "history" => "film_history", "manualMatches" => "film_manual_matches", _ => "film_blocked_sources" };
                    string idColumn = key switch { "favorites" => "target_id", "history" => "target_id", "manualMatches" => "match_id", _ => "block_id" };
                    var oldIds = db.Query($"SELECT {idColumn} FROM {table}", r => r.GetString(0));
                    foreach (string oldId in oldIds)
                    {
                        string domain = key switch { "favorites" => "film_favorite", "history" => "film_history", _ => "film_preferences" };
                        SyncOutboxHelper.EnqueueInTransaction(db, domain, key is "manualMatches" or "blockedSources" ? "singleton" : oldId, key is "manualMatches" or "blockedSources" ? "upsert" : "delete");
                    }
                    any = db.Execute($"DELETE FROM {table}") > 0; if (key is "manualMatches" or "blockedSources") keys.Add("singleton"); else keys.AddRange(oldIds); group.ExplicitlyCleared = true;
                }
                else
                {
                    for (int i = 0; i < valid.Count; i++)
                    {
                        if (!Apply(db, key, valid[i], i)) continue;
                        any = true;
                        keys.Add(key switch { "favorites" or "history" => S(valid[i], "targetId"), "manualMatches" => "singleton", _ => "singleton" });
                    }
                    if (any && key == "favorites") db.Execute("UPDATE film_favorites SET position=(SELECT COUNT(*)-1 FROM film_favorites f2 WHERE f2.position<film_favorites.position OR (f2.position=film_favorites.position AND f2.target_id<=film_favorites.target_id))");
                    if (any && key == "manualMatches") db.Execute("UPDATE film_manual_matches SET position_order=(SELECT COUNT(*)-1 FROM film_manual_matches f2 WHERE f2.position_order<film_manual_matches.position_order OR (f2.position_order=film_manual_matches.position_order AND f2.match_id<=film_manual_matches.match_id))");
                    if (any && key == "blockedSources") db.Execute("UPDATE film_blocked_sources SET position_order=(SELECT COUNT(*)-1 FROM film_blocked_sources f2 WHERE f2.position_order<film_blocked_sources.position_order OR (f2.position_order=film_blocked_sources.position_order AND f2.block_id<=film_blocked_sources.block_id))");
                }
                if (any) { string owner = key == "favorites" ? "film.playback.library" : "film.playback.session"; db.CommitRevision(owner, db.Revision(owner)); }
                return (Changed: any, Keys: keys.ToArray());
            }, ct).ConfigureAwait(false);
            group.Applied = result.Changed ? valid.Count : 0;
            string domainName = key switch { "favorites" => "film_favorite", "history" => "film_history", _ => "film_preferences" };
            if (result.Changed) foreach (string entityKey in result.Keys) SyncOutboxHelper.NotifyCommitted(domainName, entityKey);
            if (result.Changed && (key is "manualMatches" or "blockedSources") && runtime is IRuntimeSettingsNotifications notifications)
            {
                try { await notifications.NotifySettingsChangedAsync(RuntimeSettingsChange.FilmPreferences(), ct).ConfigureAwait(false); }
                catch (BridgeException error) { DebugLog.Warn(DebugCategories.FilmCatalog, "personal-data", "preferences.notify.failed", error: error); }
            }
            receipt.Add(group);
        }
        return receipt;
    }

    private static void Validate(string key, JsonElement x)
    {
        if (x.ValueKind != JsonValueKind.Object) throw new FormatException();
        bool OptionalString(JsonElement o, string name) => !o.TryGetProperty(name, out var v) || v.ValueKind is JsonValueKind.Null or JsonValueKind.String;
        bool OptionalInt(JsonElement o, string name, long min = long.MinValue) => !o.TryGetProperty(name, out var v) || v.ValueKind == JsonValueKind.Null || v.ValueKind == JsonValueKind.Number && v.TryGetInt64(out long n) && n >= min;
        bool OptionalInt32(JsonElement o,string name,long min=long.MinValue) => !o.TryGetProperty(name,out var v) || v.ValueKind==JsonValueKind.Null || v.ValueKind==JsonValueKind.Number && v.TryGetInt32(out int n) && n>=min;
        if (key == "favorites")
        {
            if (!S(x,"targetId").StartsWith("work:",StringComparison.Ordinal) || !x.TryGetProperty("keyword",out var k)||k.ValueKind!=JsonValueKind.String || !x.TryGetProperty("title",out var t)||t.ValueKind!=JsonValueKind.String) throw new FormatException();
            foreach(var field in new[]{"poster","score","textBadge","subtitle"}) if(!OptionalString(x,field))throw new FormatException();
            if(!OptionalString(x,"contentKind")||!OptionalInt32(x,"year",int.MinValue)||!OptionalInt(x,"addedAtMs"))throw new FormatException();
            if(x.TryGetProperty("contentKind",out var ck)&&ck.ValueKind==JsonValueKind.String&&ck.GetString() is not ("movie" or "tv"))throw new FormatException();
            foreach(var prop in new[]{"tmdb","douban"}) if(x.TryGetProperty(prop,out var nested)&&nested.ValueKind is not (JsonValueKind.Null or JsonValueKind.Object))throw new FormatException();
            if(x.TryGetProperty("tmdb",out var tm)&&tm.ValueKind==JsonValueKind.Object&&(!TryKind(tm,"kind")||!TryPositiveInt(tm,"id")))throw new FormatException();
            if(x.TryGetProperty("douban",out var dbn)&&dbn.ValueKind==JsonValueKind.Object&&(!TryKind(dbn,"kind")||!TryNonEmpty(dbn,"id")))throw new FormatException();
            if(x.TryGetProperty("siteEntry",out var site)&&site.ValueKind is not (JsonValueKind.Null or JsonValueKind.Object))throw new FormatException();
            if(x.TryGetProperty("siteEntry",out site)&&site.ValueKind==JsonValueKind.Object){foreach(var f in new[]{"sourceKey","installationId","siteKey","rawTitle","remark","poster"})if(!OptionalString(site,f))throw new FormatException();if(site.TryGetProperty("detailId",out var id)&&id.ValueKind is not (JsonValueKind.Null or JsonValueKind.String or JsonValueKind.Number))throw new FormatException();}
        }
        else if (key == "history")
        {
            if (!S(x,"targetId").StartsWith("work:",StringComparison.Ordinal)) throw new FormatException(); _=S(x,"keyword"); _=S(x,"title"); _=S(x,"sourceKey"); _=Identity(x.GetProperty("detailId")); _=Identity(x.GetProperty("lineId")); _=S(x,"candidateId");
            if(!x.TryGetProperty("position",out var pos)||pos.ValueKind!=JsonValueKind.Number||!pos.TryGetDouble(out double posVal)||posVal<0 || !x.TryGetProperty("duration",out var dur)||dur.ValueKind!=JsonValueKind.Number||!dur.TryGetDouble(out double durVal)||durVal<0) throw new FormatException(); _=L(x,"updatedAt");
            foreach(var f in new[]{"poster","lineLabel","fileName","kind"})if(!OptionalString(x,f))throw new FormatException(); if(!OptionalInt32(x,"year",int.MinValue)||!OptionalInt(x,"playedAt"))throw new FormatException();
            if(x.TryGetProperty("kind",out var kind)&&kind.ValueKind==JsonValueKind.String&&kind.GetString() is not ("movie" or "tv"))throw new FormatException();
            foreach(var flag in new[]{"paused","ended"})if(x.TryGetProperty(flag,out var fv)&&fv.ValueKind is not (JsonValueKind.True or JsonValueKind.False))throw new FormatException();
            if(x.TryGetProperty("tmdb",out var tm)&&tm.ValueKind is not (JsonValueKind.Null or JsonValueKind.Object) || x.TryGetProperty("douban",out var djn)&&djn.ValueKind is not (JsonValueKind.Null or JsonValueKind.Object))throw new FormatException();
            if(x.TryGetProperty("tmdb",out tm)&&tm.ValueKind==JsonValueKind.Object&&(!TryKind(tm,"kind")||!TryPositiveInt(tm,"id")))throw new FormatException(); if(x.TryGetProperty("douban",out djn)&&djn.ValueKind==JsonValueKind.Object&&(!TryKind(djn,"kind")||!TryNonEmpty(djn,"id")))throw new FormatException();
            if(x.TryGetProperty("share",out var share)&&share.ValueKind is not (JsonValueKind.Null or JsonValueKind.Object))throw new FormatException();
            if(x.TryGetProperty("share",out share)&&share.ValueKind==JsonValueKind.Object&&(!TryNonEmpty(share,"provider")||!TryNonEmpty(share,"url")||!OptionalString(share,"password")))throw new FormatException();
            if(x.TryGetProperty("episode",out var episode)&&episode.ValueKind is not (JsonValueKind.Null or JsonValueKind.Object))throw new FormatException();
            if(x.TryGetProperty("episode",out episode)&&episode.ValueKind==JsonValueKind.Object)foreach(var f in new[]{"season","episode","globalEpisode"})if(!OptionalInt32(episode,f,0))throw new FormatException();
        }
        else if (key == "manualMatches")
        {
            if (string.IsNullOrEmpty(S(x,"matchId")) || !S(x,"targetId").StartsWith("work:",StringComparison.Ordinal)) throw new FormatException();
            foreach(var f in new[]{"matchKind","title","name","sourceKey","provider","shareUrl","sharePassword"})if(!OptionalString(x,f))throw new FormatException(); if(!OptionalInt32(x,"seasonHint",0)||!OptionalInt32(x,"failureCount",0))throw new FormatException();
            if(x.TryGetProperty("enabled",out var en)&&en.ValueKind is not (JsonValueKind.True or JsonValueKind.False or JsonValueKind.Null))throw new FormatException(); if(x.TryGetProperty("autoDisable",out var au)&&au.ValueKind is not (JsonValueKind.True or JsonValueKind.False or JsonValueKind.Null))throw new FormatException();
            bool hasKind=x.TryGetProperty("detailIdKind",out var dk)&&dk.ValueKind!=JsonValueKind.Null; bool hasText=x.TryGetProperty("detailIdText",out var dt)&&dt.ValueKind!=JsonValueKind.Null; if(hasKind!=hasText)throw new FormatException(); if(hasKind&&(dk.ValueKind!=JsonValueKind.String||dk.GetString() is not ("text" or "integer")||dt.ValueKind!=JsonValueKind.String))throw new FormatException(); if(x.TryGetProperty("detailId",out var legacy)&&legacy.ValueKind is not (JsonValueKind.Null or JsonValueKind.String or JsonValueKind.Number))throw new FormatException();
        }
        else
        {
            if (string.IsNullOrEmpty(S(x,"blockId")) || !S(x,"targetId").StartsWith("work:",StringComparison.Ordinal)) throw new FormatException(); _=S(x,"sourceKey");
            JsonElement detail=default;if(x.TryGetProperty("detailId",out detail)&&detail.ValueKind!=JsonValueKind.Null){_=Identity(detail);}else if(x.TryGetProperty("detailIdText",out detail)&&detail.ValueKind==JsonValueKind.String){var kind=OptText(x,"detailIdKind");if(kind is not ("text" or "integer"))throw new FormatException();}else throw new FormatException();
            bool hasLineKind=x.TryGetProperty("lineIdKind",out var lineKind)&&lineKind.ValueKind!=JsonValueKind.Null; bool hasLineText=x.TryGetProperty("lineIdText",out var lt)&&lt.ValueKind!=JsonValueKind.Null;if(hasLineKind!=hasLineText)throw new FormatException();if(hasLineKind&&(lineKind.ValueKind!=JsonValueKind.String||lineKind.GetString() is not ("text" or "integer")||lt.ValueKind!=JsonValueKind.String))throw new FormatException();
            if(x.TryGetProperty("lineId",out var line)&&line.ValueKind is not (JsonValueKind.Null or JsonValueKind.String or JsonValueKind.Number))throw new FormatException();
        }
    }
    private static bool TryKind(JsonElement o,string name)=>o.TryGetProperty(name,out var v)&&v.ValueKind==JsonValueKind.String&&v.GetString() is "movie" or "tv";
    private static bool TryPositiveInt(JsonElement o,string name)=>o.TryGetProperty(name,out var v)&&v.ValueKind==JsonValueKind.Number&&v.TryGetInt32(out int n)&&n>0;
    private static bool TryNonEmpty(JsonElement o,string name)=>o.TryGetProperty(name,out var v)&&v.ValueKind==JsonValueKind.String&&!string.IsNullOrEmpty(v.GetString());

    private static bool Apply(DatabaseSession db, string key, JsonElement x, int pos)
    {
        if (key == "favorites")
        {
            string id=S(x,"targetId"); long added=L(x,"addedAtMs",0); long? old=db.Scalar<long?>("SELECT added_at_ms FROM film_favorites WHERE target_id=$id",("$id",id)); if(old is not null && added<old) return false;
            JsonElement tm=default,dbn=default,se=default; bool ht=x.TryGetProperty("tmdb",out tm)&&tm.ValueKind==JsonValueKind.Object, hd=x.TryGetProperty("douban",out dbn)&&dbn.ValueKind==JsonValueKind.Object, hs=x.TryGetProperty("siteEntry",out se)&&se.ValueKind==JsonValueKind.Object;
            string? kind=null,text=null,src=null,inst=null,site=null,raw=null,remark=null,poster=null; if(hs){src=OptText(se,"sourceKey");inst=OptText(se,"installationId");site=OptText(se,"siteKey");raw=OptText(se,"rawTitle");remark=OptText(se,"remark");poster=OptText(se,"poster");if(se.TryGetProperty("detailId",out var di)&&di.ValueKind is JsonValueKind.String or JsonValueKind.Number){kind=di.ValueKind==JsonValueKind.String?"text":"number";text=di.ValueKind==JsonValueKind.String?di.GetString():di.GetRawText();}}
            db.Execute("INSERT INTO film_favorites(target_id,position,keyword,title,poster,score,text_badge,subtitle,content_kind,year,tmdb_kind,tmdb_id,douban_kind,douban_id,site_source_key,site_installation_id,site_key,site_detail_id_kind,site_detail_id_text,site_raw_title,site_remark,site_poster,added_at_ms) VALUES($id,$pos,$kw,$title,$poster,$score,$badge,$subtitle,$kind,$year,$tk,$ti,$dk,$di,$src,$inst,$site,$sik,$sit,$raw,$remark,$sp,$added) ON CONFLICT(target_id) DO UPDATE SET position=excluded.position,keyword=excluded.keyword,title=excluded.title,poster=excluded.poster,score=excluded.score,text_badge=excluded.text_badge,subtitle=excluded.subtitle,content_kind=excluded.content_kind,year=excluded.year,tmdb_kind=excluded.tmdb_kind,tmdb_id=excluded.tmdb_id,douban_kind=excluded.douban_kind,douban_id=excluded.douban_id,site_source_key=excluded.site_source_key,site_installation_id=excluded.site_installation_id,site_key=excluded.site_key,site_detail_id_kind=excluded.site_detail_id_kind,site_detail_id_text=excluded.site_detail_id_text,site_raw_title=excluded.site_raw_title,site_remark=excluded.site_remark,site_poster=excluded.site_poster,added_at_ms=excluded.added_at_ms",("$id",id),("$pos",pos),("$kw",S(x,"keyword")),("$title",S(x,"title")),("$poster",S(x,"poster","")),("$score",S(x,"score","")),("$badge",S(x,"textBadge","")),("$subtitle",S(x,"subtitle","")),("$kind",OptText(x,"contentKind")),("$year",x.TryGetProperty("year",out var yr)&&yr.ValueKind==JsonValueKind.Number?yr.GetInt32():null),("$tk",ht?S(tm,"kind"):null),("$ti",ht?L(tm,"id"):null),("$dk",hd?S(dbn,"kind"):null),("$di",hd?S(dbn,"id"):null),("$src",string.IsNullOrEmpty(src)?null:src),("$inst",string.IsNullOrEmpty(inst)?null:inst),("$site",string.IsNullOrEmpty(site)?null:site),("$sik",kind),("$sit",text),("$raw",raw),("$remark",remark),("$sp",poster),("$added",added)); SyncOutboxHelper.EnqueueInTransaction(db,"film_favorite",id); return true;
        }
        if (key == "history")
        {
            string id=S(x,"targetId"); long updated=L(x,"updatedAt");
            var old=db.Scalar<long?>("SELECT updated_at_ms FROM film_history WHERE target_id=$id",("$id",id)); if(old is not null && updated<=old) return false;
            var d=Identity(x.GetProperty("detailId")); var l=Identity(x.GetProperty("lineId"));
            JsonElement tm=default, dj=default, sh=default, ep=default; bool ht=x.TryGetProperty("tmdb",out tm)&&tm.ValueKind==JsonValueKind.Object; bool hd=x.TryGetProperty("douban",out dj)&&dj.ValueKind==JsonValueKind.Object; bool hs=x.TryGetProperty("share",out sh)&&sh.ValueKind==JsonValueKind.Object; bool he=x.TryGetProperty("episode",out ep)&&ep.ValueKind==JsonValueKind.Object;
            bool wrote = db.Execute("INSERT INTO film_history(target_id,keyword,title,poster,content_kind,year,tmdb_kind,tmdb_id,douban_kind,douban_id,source_key,detail_id_kind,detail_id_text,line_id_kind,line_id_text,line_label,share_provider,share_url,share_password,candidate_id,file_name,season,episode,global_episode,has_episode,position_sec,duration_sec,paused,ended,played_at_ms,updated_at_ms,row_revision) VALUES($id,$kw,$title,$poster,$kind,$year,$tk,$ti,$dk,$di,$src,$dik,$dit,$lik,$lit,$label,$provider,$url,$password,$candidate,$file,$season,$episode,$global,$has,$position,$duration,$paused,$ended,$played,$updated,$revision) ON CONFLICT(target_id) DO UPDATE SET keyword=excluded.keyword,title=excluded.title,poster=excluded.poster,content_kind=excluded.content_kind,year=excluded.year,tmdb_kind=excluded.tmdb_kind,tmdb_id=excluded.tmdb_id,douban_kind=excluded.douban_kind,douban_id=excluded.douban_id,source_key=excluded.source_key,detail_id_kind=excluded.detail_id_kind,detail_id_text=excluded.detail_id_text,line_id_kind=excluded.line_id_kind,line_id_text=excluded.line_id_text,line_label=excluded.line_label,share_provider=excluded.share_provider,share_url=excluded.share_url,share_password=excluded.share_password,candidate_id=excluded.candidate_id,file_name=excluded.file_name,season=excluded.season,episode=excluded.episode,global_episode=excluded.global_episode,has_episode=excluded.has_episode,position_sec=excluded.position_sec,duration_sec=excluded.duration_sec,paused=excluded.paused,ended=excluded.ended,played_at_ms=excluded.played_at_ms,updated_at_ms=excluded.updated_at_ms,row_revision=film_history.row_revision+1 WHERE excluded.updated_at_ms>film_history.updated_at_ms",
                ("$id",id),("$kw",S(x,"keyword")),("$title",S(x,"title")),("$poster",S(x,"poster","")),("$kind",OptText(x,"kind")),("$year",x.TryGetProperty("year",out var yr)&&yr.ValueKind==JsonValueKind.Number?yr.GetInt32():null),("$tk",ht?S(tm,"kind"):null),("$ti",ht?L(tm,"id"):null),("$dk",hd?S(dj,"kind"):null),("$di",hd?S(dj,"id"):null),("$src",S(x,"sourceKey")),("$dik",d.kind),("$dit",d.text),("$lik",l.kind),("$lit",l.text),("$label",S(x,"lineLabel","")),("$provider",hs?S(sh,"provider"):null),("$url",hs?S(sh,"url"):null),("$password",hs?OptText(sh,"password"):null),("$candidate",S(x,"candidateId")),("$file",S(x,"fileName","")),("$season",he&&ep.TryGetProperty("season",out var ss)&&ss.ValueKind==JsonValueKind.Number?ss.GetInt32():null),("$episode",he&&ep.TryGetProperty("episode",out var ee)&&ee.ValueKind==JsonValueKind.Number?ee.GetInt32():null),("$global",he&&ep.TryGetProperty("globalEpisode",out var ge)&&ge.ValueKind==JsonValueKind.Number?ge.GetInt32():null),("$has",he),("$position",x.GetProperty("position").GetDouble()),("$duration",x.GetProperty("duration").GetDouble()),("$paused",B(x,"paused")),("$ended",B(x,"ended")),("$played",x.TryGetProperty("playedAt",out var pa)&&pa.ValueKind==JsonValueKind.Number?pa.GetInt64():null),("$updated",updated),("$revision",old is null?1:checked(db.Scalar<long>("SELECT row_revision FROM film_history WHERE target_id=$id",("$id",id))+1)))>0;
            if(wrote) SyncOutboxHelper.EnqueueInTransaction(db,"film_history",id); return wrote;
        }
        if (key == "manualMatches") { string? detailKind=OptText(x,"detailIdKind"), detailText=OptText(x,"detailIdText"); if(x.TryGetProperty("detailId",out var legacy)&&legacy.ValueKind is JsonValueKind.String or JsonValueKind.Number){var detail=Identity(legacy);detailKind=detail.kind;detailText=detail.text;} bool wrote = db.Execute("INSERT INTO film_manual_matches(match_id,position_order,target_id,match_kind,title,name,source_key,detail_id_kind,detail_id_text,provider,share_url,share_password,season_hint,enabled,auto_disable,failure_count) VALUES($id,$p,$target,$mk,$title,$name,$src,$dk,$dt,$provider,$url,$password,$season,$enabled,$auto,$fail) ON CONFLICT(match_id) DO UPDATE SET position_order=excluded.position_order,target_id=excluded.target_id,match_kind=excluded.match_kind,title=excluded.title,name=excluded.name,source_key=excluded.source_key,detail_id_kind=excluded.detail_id_kind,detail_id_text=excluded.detail_id_text,provider=excluded.provider,share_url=excluded.share_url,share_password=excluded.share_password,season_hint=excluded.season_hint,enabled=excluded.enabled,auto_disable=excluded.auto_disable,failure_count=excluded.failure_count",("$id",S(x,"matchId")),("$p",pos),("$target",S(x,"targetId")),("$mk",OptText(x,"matchKind")),("$title",OptText(x,"title")),("$name",OptText(x,"name")),("$src",OptText(x,"sourceKey")),("$dk",detailKind),("$dt",detailText),("$provider",OptText(x,"provider")),("$url",OptText(x,"shareUrl")),("$password",OptText(x,"sharePassword")),("$season",x.TryGetProperty("seasonHint",out var sh)&&sh.ValueKind==JsonValueKind.Number?sh.GetInt32():null),("$enabled",x.TryGetProperty("enabled",out var en)&&en.ValueKind is JsonValueKind.True or JsonValueKind.False?en.GetBoolean():null),("$auto",x.TryGetProperty("autoDisable",out var au)&&au.ValueKind is JsonValueKind.True or JsonValueKind.False?au.GetBoolean():null),("$fail",L(x,"failureCount",0)))>0; if(wrote) SyncOutboxHelper.EnqueueInTransaction(db,"film_preferences","singleton"); return wrote; }
        if (key == "blockedSources") { JsonElement di=default; bool gotDetail=x.TryGetProperty("detailId",out di)&&di.ValueKind!=JsonValueKind.Null; string dk; string dt; if(gotDetail){var d=Identity(di);dk=d.kind;dt=d.text;}else{_=x.TryGetProperty("detailIdText",out di);dk=OptText(x,"detailIdKind")??"text";dt=di.GetString()!;} JsonElement li=default; bool has=x.TryGetProperty("lineId",out li)&&li.ValueKind!=JsonValueKind.Null; string? lk=null,lt=null; if(has){var l=Identity(li);lk=l.kind;lt=l.text;}else if(x.TryGetProperty("lineIdText",out var lineText)&&lineText.ValueKind==JsonValueKind.String){lk=OptText(x,"lineIdKind")??"text";lt=lineText.GetString();} bool wrote = db.Execute("INSERT INTO film_blocked_sources(block_id,position_order,target_id,source_key,detail_id_kind,detail_id_text,line_id_kind,line_id_text) VALUES($id,$p,$target,$src,$dk,$dt,$lk,$lt) ON CONFLICT(block_id) DO UPDATE SET position_order=excluded.position_order,target_id=excluded.target_id,source_key=excluded.source_key,detail_id_kind=excluded.detail_id_kind,detail_id_text=excluded.detail_id_text,line_id_kind=excluded.line_id_kind,line_id_text=excluded.line_id_text",("$id",S(x,"blockId")),("$p",pos),("$target",S(x,"targetId")),("$src",S(x,"sourceKey")),("$dk",dk),("$dt",dt),("$lk",lk),("$lt",lt))>0; if(wrote) SyncOutboxHelper.EnqueueInTransaction(db,"film_preferences","singleton"); return wrote; }
        throw new NotSupportedException("film transfer key");
    }
}
