using System.Text.Json;
using System.Text.Json.Nodes;
using MeowFilm.Core;
using MeowFilm.Platform.Storage;

namespace MeowFilm.Capabilities;

internal sealed class NovelPersonalDataTransfer(IStorageDatabase database)
{
    private static JsonNode? N(object? value) => value switch { null => null, long l => JsonValue.Create(l), int i => JsonValue.Create(i), double d => JsonValue.Create(d), string s => JsonValue.Create(s), bool b => JsonValue.Create(b), _ => null };
    private static object? V(Microsoft.Data.Sqlite.SqliteDataReader r, int i) => r.IsDBNull(i) ? null : r.GetValue(i);
    private static JsonObject ReadBook(Microsoft.Data.Sqlite.SqliteDataReader r)
    {
        var b=new JsonObject { ["bookId"]=N(V(r,0)),["installationId"]=N(V(r,1)),["bookUrl"]=N(V(r,2)),["identityKey"]=N(V(r,3)),["name"]=N(V(r,4)),["author"]=N(V(r,5)),["tocUrl"]=N(V(r,6)),["coverUrl"]=N(V(r,7)),["intro"]=N(V(r,8)),["latestChapterTitle"]=N(V(r,9)),["onShelf"]=r.GetInt64(10)!=0,["pinnedAtMs"]=N(V(r,11)),["addedAtMs"]=N(V(r,12)) };
        if (V(r,13) is string chapter)
        {
            var p=new JsonObject { ["chapterUrl"]=chapter,["chapterTitle"]=N(V(r,14)),["chapterIndex"]=N(V(r,15)),["blockIndex"]=N(V(r,16)),["utf16Offset"]=N(V(r,17)),["ratio"]=N(V(r,18)),["readAtMs"]=N(V(r,19)),["sublineRatio"]=N(V(r,20)),["inTitleZone"]=!r.IsDBNull(21)&&r.GetInt64(21)!=0 };
            b["progress"]=p;
        }
        else b["progress"]=null;
        var extras=new JsonObject(); if(V(r,22) is long count) extras["chapterCount"]=count; if(V(r,23) is string sig) extras["contentSignature"]=sig; b["windowsExtras"]=extras;
        return b;
    }
    public Task<JsonObject> ExportAsync(CancellationToken ct) => database.ReadSnapshotAsync(db =>
    {
        var books=new JsonArray();
        foreach(var b in db.Query("SELECT b.book_id,b.installation_id,b.book_url,b.identity_key,b.name,b.author,b.toc_url,b.cover_url,b.intro,b.latest_chapter_title,b.on_shelf,b.pinned_at_ms,b.added_at_ms,p.chapter_url,p.chapter_title,p.chapter_index,p.block_index,p.utf16_offset,p.ratio,p.read_at_ms,e.subline_ratio,e.in_title_zone,e.chapter_count,e.content_signature FROM novel_books b LEFT JOIN novel_progress p ON p.book_id=b.book_id LEFT JOIN windows_novel_book_extras e ON e.book_id=b.book_id ORDER BY e.position,b.book_id",ReadBook))
        {
            var vars=ReadVariables(db,b["bookId"]!.GetValue<string>()); if(vars is not null) b["variables"]=ToJson(vars); books.Add(b);
        }
        return new JsonObject { ["books"]=books };
    },ct);

    private static StorageValue? ReadVariables(DatabaseSession db,string id) => TypedValueNodes.Decode(db.Query("SELECT node_id,parent_id,prop_key,item_index,kind,bool_value,int_value,real_value,text_value FROM novel_book_variables WHERE book_id=$id ORDER BY node_id",r=>TypedValueNodes.ReadRow(r,0),("$id",id)));
    private static JsonNode ToJson(StorageValue v) => v.Kind switch
    {
        StorageValueKind.Null => null!, StorageValueKind.Boolean => JsonValue.Create(v.BoolValue)!, StorageValueKind.Integer => JsonValue.Create(v.IntValue)!, StorageValueKind.Real => JsonValue.Create(v.RealValue)!, StorageValueKind.ExactNumber => JsonValue.Create(v.TextValue)!, StorageValueKind.Text => JsonValue.Create(v.TextValue)!, StorageValueKind.Array => new JsonArray(v.ArrayItems!.Select(ToJson).ToArray()), StorageValueKind.Object => Object(v), _ => null!
    };
    private static JsonObject Object(StorageValue v) { var o=new JsonObject(); foreach(var f in v.ObjectFields!) o[f.Name]=ToJson(f.Value); return o; }
    private static StorageValue FromJson(JsonElement e) => e.ValueKind switch
    {
        JsonValueKind.Null => StorageValue.Null, JsonValueKind.True => StorageValue.True, JsonValueKind.False => StorageValue.False,
        JsonValueKind.String => StorageValue.FromText(e.GetString()!), JsonValueKind.Number when e.TryGetInt64(out long l) => StorageValue.FromInt64(l), JsonValueKind.Number => StorageValue.FromReal(e.GetDouble()),
        JsonValueKind.Array => StorageValue.FromArray(e.EnumerateArray().Select(FromJson).ToArray()), JsonValueKind.Object => StorageValue.FromObject(e.EnumerateObject().Select(p=>new StorageValueField(p.Name,FromJson(p.Value))).ToArray()), _ => throw new FormatException()
    };
    private static string S(JsonElement o,string k,string? fb=null) => o.TryGetProperty(k,out var v)&&v.ValueKind==JsonValueKind.String?v.GetString()!:fb??throw new FormatException(k);
    private static long L(JsonElement o,string k,long? fb=null) => o.TryGetProperty(k,out var v)&&v.ValueKind==JsonValueKind.Number&&v.TryGetInt64(out long l)?l:fb??throw new FormatException(k);
    private static bool Bool(JsonElement o,string k,bool? fb=null) => o.TryGetProperty(k,out var v)&&v.ValueKind is JsonValueKind.True or JsonValueKind.False?v.GetBoolean():fb??throw new FormatException(k);
    private static double D(JsonElement o,string k,double? fb=null) => o.TryGetProperty(k,out var v)&&v.ValueKind==JsonValueKind.Number&&v.TryGetDouble(out double d)&&double.IsFinite(d)?d:fb??throw new FormatException(k);
    private static void Validate(JsonElement x)
    {
        if(x.ValueKind!=JsonValueKind.Object || string.IsNullOrWhiteSpace(S(x,"bookId")) || string.IsNullOrWhiteSpace(S(x,"installationId")) || string.IsNullOrWhiteSpace(S(x,"bookUrl")) || string.IsNullOrWhiteSpace(S(x,"name"))) throw new FormatException(); _=Bool(x,"onShelf");
        foreach(var f in new[]{"identityKey","author","tocUrl","coverUrl","intro","latestChapterTitle"})if(x.TryGetProperty(f,out var text)&&text.ValueKind is not (JsonValueKind.String or JsonValueKind.Null))throw new FormatException();
        if(x.TryGetProperty("pinnedAtMs",out var pin)&&pin.ValueKind!=JsonValueKind.Null&&(pin.ValueKind!=JsonValueKind.Number||!pin.TryGetInt64(out _))||x.TryGetProperty("addedAtMs",out var added)&&added.ValueKind!=JsonValueKind.Null&&(added.ValueKind!=JsonValueKind.Number||!added.TryGetInt64(out _)))throw new FormatException();
        if(x.TryGetProperty("progress",out var progress)&&progress.ValueKind is not (JsonValueKind.Object or JsonValueKind.Null))throw new FormatException();
        if(x.TryGetProperty("progress",out var p)&&p.ValueKind==JsonValueKind.Object){_=S(p,"chapterUrl");_=S(p,"chapterTitle");if(L(p,"chapterIndex")<0||L(p,"chapterIndex")>int.MaxValue||L(p,"blockIndex")<0||L(p,"blockIndex")>int.MaxValue||L(p,"utf16Offset")<0||L(p,"utf16Offset")>int.MaxValue||D(p,"ratio")<0||D(p,"ratio")>1)throw new FormatException();_=L(p,"readAtMs");if(p.TryGetProperty("sublineRatio",out var sr)&&sr.ValueKind!=JsonValueKind.Null&&(sr.ValueKind!=JsonValueKind.Number||!sr.TryGetDouble(out _)))throw new FormatException();if(p.TryGetProperty("inTitleZone",out var iz)&&iz.ValueKind is not (JsonValueKind.True or JsonValueKind.False or JsonValueKind.Null))throw new FormatException();}
        if(x.TryGetProperty("windowsExtras",out var extras)&&extras.ValueKind is not (JsonValueKind.Null or JsonValueKind.Object))throw new FormatException();
        if(x.TryGetProperty("windowsExtras",out extras)&&extras.ValueKind==JsonValueKind.Object){if(extras.TryGetProperty("chapterCount",out var count)&&count.ValueKind!=JsonValueKind.Number||extras.TryGetProperty("contentSignature",out var signature)&&signature.ValueKind is not (JsonValueKind.String or JsonValueKind.Null))throw new FormatException();if(extras.TryGetProperty("chapterCount",out count)&&(!count.TryGetInt32(out int c)||c<0))throw new FormatException();}
        if(x.TryGetProperty("variables",out var vars)){if(vars.ValueKind is not (JsonValueKind.Null or JsonValueKind.Object or JsonValueKind.Array or JsonValueKind.String or JsonValueKind.Number or JsonValueKind.True or JsonValueKind.False))throw new FormatException();if(vars.ValueKind!=JsonValueKind.Null) _=TypedValueNodes.Encode(FromJson(vars));}
    }
    private static void BumpOwnerRevision(DatabaseSession db) =>
        db.Execute("""
            INSERT INTO owner_revisions(owner, revision) VALUES($owner, 1)
            ON CONFLICT(owner) DO UPDATE SET revision = revision + 1
            """, ("$owner", NovelLibrary.StorageOwner));

    public async Task<SettingsTransferReceipt> ImportAsync(JsonElement block,CancellationToken ct)
    {
        var receipt=new SettingsTransferReceipt(); if(!block.TryGetProperty("books",out var array)||array.ValueKind==JsonValueKind.Null)return receipt;
        var g=new SettingsTransferGroupResult("personalData","novel.books"); receipt.Add(g); if(array.ValueKind!=JsonValueKind.Array){g.AddUnadopted("invalid_array");return receipt;}
        var items=new List<JsonElement>(); foreach(var x in array.EnumerateArray())try{Validate(x);items.Add(x.Clone());}catch(Exception error) when(error is FormatException or StorageException or OverflowException){g.AddUnadopted("invalid_record");}
        var result=await database.WriteAsync(db=>{
            bool any=false;
            if(array.GetArrayLength()==0){var ids=db.Query("SELECT book_id FROM novel_books",r=>r.GetString(0));foreach(string id in ids)SyncOutboxHelper.EnqueueInTransaction(db,"novel_book",id,"delete",0);int n=db.Execute("DELETE FROM novel_books"); if(n>0){BumpOwnerRevision(db);any=true;}g.ExplicitlyCleared=true;return (Changed:any,Ids:ids.ToArray());}
            foreach(var x in items) any|=Apply(db,x);
            if(any) BumpOwnerRevision(db); return (Changed:any,Ids:items.Select(x=>S(x,"bookId")).ToArray());
        },ct).ConfigureAwait(false);
        if(result.Changed){g.Applied=items.Count; foreach(string id in result.Ids) SyncOutboxHelper.NotifyCommitted("novel_book",id);}
        return receipt;
    }
    private static bool Apply(DatabaseSession db,JsonElement x)
    {
        string id=S(x,"bookId"), inst=S(x,"installationId"), url=S(x,"bookUrl"), identity=S(x,"identityKey","");
        var conflicts=db.Query("SELECT book_id FROM novel_books WHERE book_id=$id OR (installation_id=$inst AND book_url=$url) OR ($identity<>'' AND identity_key=$identity)",r=>r.GetString(0),("$id",id),("$inst",inst),("$url",url),("$identity",identity));
        string? oldId=conflicts.FirstOrDefault(); long? oldRead=null;
        foreach(string conflict in conflicts){var at=db.Scalar<long?>("SELECT read_at_ms FROM novel_progress WHERE book_id=$id",("$id",conflict));if(at is not null&&(oldRead is null||at>oldRead)){oldRead=at;oldId=conflict;}}
        JsonElement incoming=default; bool hasProgress=x.TryGetProperty("progress",out incoming)&&incoming.ValueKind==JsonValueKind.Object;
        bool useIncoming=hasProgress && (oldRead is null || L(incoming,"readAtMs")>=oldRead);
        string mergedVarsId=oldId??id; StorageValue? vars=ReadVariables(db,mergedVarsId);
        if(x.TryGetProperty("variables",out var v)) vars=FromJson(v);
        double subline=hasProgress&&incoming.TryGetProperty("sublineRatio",out var sr)&&sr.ValueKind==JsonValueKind.Number?Math.Clamp(sr.GetDouble(),0,1):0;
        bool titleZone=hasProgress&&incoming.TryGetProperty("inTitleZone",out var iz)&&iz.ValueKind is JsonValueKind.True or JsonValueKind.False&&iz.GetBoolean();
        bool hasOldExtras=false; double oldSubline=0; bool oldTitleZone=false; int oldChapterCount=0; string oldContentSignature="";
        foreach(string conflict in conflicts)
        {
            if(!db.TryQuerySingle("SELECT subline_ratio,in_title_zone,chapter_count,content_signature FROM windows_novel_book_extras WHERE book_id=$id",r=>(Sub:r.GetDouble(0),Title:r.GetBoolean(1),Count:r.GetInt32(2),Signature:r.GetString(3)),out var e,("$id",conflict))) continue;
            oldChapterCount=Math.Max(oldChapterCount,e.Count);
            if(oldContentSignature.Length==0 && e.Signature.Length!=0 || conflict==oldId && e.Signature.Length!=0) oldContentSignature=e.Signature;
            if(conflict==oldId || !hasOldExtras) { oldSubline=e.Sub; oldTitleZone=e.Title; }
            hasOldExtras=true;
        }
        if(!useIncoming && hasOldExtras) { subline=oldSubline; titleZone=oldTitleZone; }
        JsonElement ex=default; bool hasEx=x.TryGetProperty("windowsExtras",out ex)&&ex.ValueKind==JsonValueKind.Object;
        int chapterCount=hasEx&&ex.TryGetProperty("chapterCount",out var count)&&count.ValueKind==JsonValueKind.Number ? checked((int)count.GetInt32()) : oldChapterCount;
        string signature=hasEx&&ex.TryGetProperty("contentSignature",out var sig)&&sig.ValueKind==JsonValueKind.String ? sig.GetString()! : oldContentSignature;
        (string Url,string Title,int Chapter,int Block,int Offset,double Ratio,long ReadAt)? savedProgress=null;
        if(!useIncoming && oldRead is not null && oldId is not null)
        {
            if(db.TryQuerySingle("SELECT chapter_url,chapter_title,chapter_index,block_index,utf16_offset,ratio,read_at_ms FROM novel_progress WHERE book_id=$id",r=>(Url:r.GetString(0),Title:r.GetString(1),Chapter:r.GetInt32(2),Block:r.GetInt32(3),Offset:r.GetInt32(4),Ratio:r.GetDouble(5),ReadAt:r.GetInt64(6)),out var saved,("$id",oldId))) savedProgress=saved;
        }
        foreach(string conflict in conflicts.Where(c=>c!=id)) { SyncOutboxHelper.EnqueueInTransaction(db,"novel_book",conflict,"delete",0); db.Execute("DELETE FROM novel_books WHERE book_id=$id",("$id",conflict)); }
        if(conflicts.Contains(id)) db.Execute("DELETE FROM novel_books WHERE book_id=$id",("$id",id));
        db.Execute("INSERT INTO novel_books(book_id,installation_id,book_url,identity_key,name,author,toc_url,cover_url,intro,latest_chapter_title,on_shelf,pinned_at_ms,added_at_ms) VALUES($id,$inst,$url,$identity,$name,$author,$toc,$cover,$intro,$latest,$shelf,$pinned,$added)",("$id",id),("$inst",inst),("$url",url),("$identity",identity),("$name",S(x,"name")),("$author",S(x,"author","")),("$toc",S(x,"tocUrl","")),("$cover",S(x,"coverUrl","")),("$intro",S(x,"intro","")),("$latest",S(x,"latestChapterTitle","")),("$shelf",Bool(x,"onShelf")),("$pinned",x.TryGetProperty("pinnedAtMs",out var pin)&&pin.ValueKind==JsonValueKind.Number?pin.GetInt64():null),("$added",L(x,"addedAtMs",0)));
        if(savedProgress is { } sp) db.Execute("INSERT INTO novel_progress(book_id,chapter_url,chapter_title,chapter_index,block_index,utf16_offset,ratio,read_at_ms) VALUES($id,$url,$title,$ci,$bi,$u,$ratio,$at)",("$id",id),("$url",sp.Url),("$title",sp.Title),("$ci",sp.Chapter),("$bi",sp.Block),("$u",sp.Offset),("$ratio",sp.Ratio),("$at",sp.ReadAt));
        else if(hasProgress && (oldRead is null || useIncoming)) db.Execute("INSERT INTO novel_progress(book_id,chapter_url,chapter_title,chapter_index,block_index,utf16_offset,ratio,read_at_ms) VALUES($id,$url,$title,$ci,$bi,$u,$ratio,$at)",("$id",id),("$url",S(incoming,"chapterUrl")),("$title",S(incoming,"chapterTitle")),("$ci",L(incoming,"chapterIndex")),("$bi",L(incoming,"blockIndex")),("$u",L(incoming,"utf16Offset")),("$ratio",D(incoming,"ratio")),("$at",L(incoming,"readAtMs")));
        db.Execute("INSERT INTO windows_novel_book_extras(book_id,position,chapter_count,content_signature,subline_ratio,in_title_zone) VALUES($id,COALESCE((SELECT MAX(position)+1 FROM windows_novel_book_extras),0),$count,$sig,$sub,$zone)",("$id",id),("$count",chapterCount),("$sig",signature),("$sub",subline),("$zone",titleZone));
        TypedValueNodes.Replace(db,"novel_book_variables",[("book_id",id)],vars);
        SyncOutboxHelper.EnqueueInTransaction(db,"novel_book",id,"upsert",0);
        return true;
    }
}
