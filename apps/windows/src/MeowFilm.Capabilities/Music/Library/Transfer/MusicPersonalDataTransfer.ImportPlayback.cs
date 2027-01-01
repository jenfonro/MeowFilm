using System.Text.Json;
using MeowFilm.Core;
using MeowFilm.Platform.Storage;

namespace MeowFilm.Capabilities.Library;

internal sealed partial class MusicPersonalDataTransfer
{
    private static void ImportPlaybackSections(JsonElement block, DatabaseSession db,
        Dictionary<string, string> songIds, Dictionary<string, MusicPlayContextRecord> contextMap,
        Func<string, SettingsTransferGroupResult> group)
    {
        MusicPlayContextRecord Context(JsonElement e) => Text(e, "contextRef") is string r && contextMap.TryGetValue(r, out var c) ? c : MusicPlayContextRecord.Empty;
        MusicQueueSourceRecord? Source(JsonElement e) => e.ValueKind == JsonValueKind.Object
            ? new(Text(e,"id"),Text(e,"title"),Text(e,"kind"),Text(e,"platform")) : null;
        MusicQueueEntryRecord[] Entries(JsonElement e, string name, string groupName)
        {
            if (!e.TryGetProperty(name, out var a) || a.ValueKind != JsonValueKind.Array) return [];
            var result = new List<MusicQueueEntryRecord>();
            foreach (var x in a.EnumerateArray())
            {
                string? sr = Text(x,"songRef");
                if (sr is null || !songIds.TryGetValue(sr,out var sid)) { group(groupName).AddUnadopted("UNKNOWN_SONG"); continue; }
                result.Add(new(Text(x,"entryId") ?? Guid.NewGuid().ToString("D"),sid,Context(x)));
            }
            return result.ToArray();
        }
        if (block.TryGetProperty("queue",out var q) && q.ValueKind == JsonValueKind.Object)
        {
            var src=q.TryGetProperty("source",out var qSrc) ? Source(qSrc) : null;
            if(src?.Kind=="fm") group("queue").AddUnadopted("UNSUPPORTED_FM_QUEUE");
            else if(q.TryGetProperty("entries",out var ea) && ea.ValueKind==JsonValueKind.Array)
            {
                var previous=MusicQueueStore.ReadRecord(db,Scope);
                if(ea.GetArrayLength()==0)
                {
                    long serial=(previous?.Serial??0)+1, rev=(previous?.Revision??0)+1;
                    db.Execute("DELETE FROM music_queue_entries WHERE scope=$scope",("$scope",Scope));
                    db.Execute("DELETE FROM music_queue_list_items WHERE scope=$scope",("$scope",Scope));
                    db.Execute("DELETE FROM windows_music_queue_source_kind WHERE scope=$scope",("$scope",Scope));
                    db.Execute("INSERT INTO music_queue_state(scope,current_id,serial,revision,source_id,source_title,source_platform) VALUES($scope,NULL,$ser,$rev,NULL,NULL,NULL) ON CONFLICT(scope) DO UPDATE SET current_id=NULL,serial=$ser,revision=$rev,source_id=NULL,source_title=NULL,source_platform=NULL",("$scope",Scope),("$ser",serial),("$rev",rev));
                    group("queue").ExplicitlyCleared=true;
                }
                else
                {
                    var entries=Entries(q,"entries","queue"); var ids=entries.Select(x=>x.EntryId).ToArray();
                    var next=new MusicQueueStateRecord(Text(q,"currentEntryId"), (previous?.Serial??0)+1,(previous?.Revision??0)+1,src,entries,Strings(q,"priority"));
                    MusicQueueStore.Save(db,Scope,previous,next);
                    db.Execute("DELETE FROM music_queue_list_items WHERE scope=$scope AND list_kind='history'",("$scope",Scope));
                    string[] hist=Strings(q,"history"); for(int i=0;i<hist.Length;i++) db.Execute("INSERT INTO music_queue_list_items(scope,list_kind,position,item_value) VALUES($scope,'history',$pos,$val)",("$scope",Scope),("$pos",i),("$val",hist[i]));
                    group("queue").Applied++;
                }
            }
        }
        if(block.TryGetProperty("historyDays",out var days) && days.ValueKind==JsonValueKind.Array)
        {
            if(days.GetArrayLength()==0){db.Execute("DELETE FROM music_history_day_songs WHERE scope=$scope",("$scope",Scope));db.Execute("DELETE FROM music_history_days WHERE scope=$scope",("$scope",Scope));group("historyDays").ExplicitlyCleared=true;}
            else foreach(var d in days.EnumerateArray())
            {
                string? date=Text(d,"dayDate"); if(date is null || !DateOnly.TryParseExact(date,"yyyy-MM-dd",out _) || !d.TryGetProperty("updatedAtMs",out var ua) || !ua.TryGetInt64(out long updated) || !d.TryGetProperty("songs",out var sa) || sa.ValueKind!=JsonValueKind.Array) continue;
                var merged=new Dictionary<string,(long at,MusicPlayContextRecord ctx)>(StringComparer.Ordinal);
                foreach(var old in MusicHistoryStore.ReadDaySongs(db,Scope,date)) merged[old.SongId]=(old.PlayedAtMs,old.Context);
                foreach(var x in sa.EnumerateArray()) { string? sr=Text(x,"songRef"); if(sr is null || !songIds.TryGetValue(sr,out var sid) || !x.TryGetProperty("playedAtMs",out var pa) || !pa.TryGetInt64(out long at)) continue; var ctx=Context(x); if(!merged.TryGetValue(sid,out var old)||at>old.at) merged[sid]=(at,ctx); }
                db.Execute("INSERT INTO music_history_days(scope,day_date,position,day_id,updated_at_ms) VALUES($scope,$date,COALESCE((SELECT position FROM music_history_days WHERE scope=$scope AND day_date=$date),(SELECT COALESCE(MAX(position)+1,0) FROM music_history_days WHERE scope=$scope)), $did,$at) ON CONFLICT(scope,day_date) DO UPDATE SET updated_at_ms=MAX(updated_at_ms,excluded.updated_at_ms)",("$scope",Scope),("$date",date),("$did",Guid.NewGuid().ToString("D")),("$at",updated));
                int pos=0; foreach(var pair in merged.OrderByDescending(x=>x.Value.at)){string? ctx=MusicPlayContextStore.Ensure(db,pair.Value.ctx);db.Execute("INSERT INTO music_history_day_songs(scope,day_date,song_id,position,played_at_ms,context_id) VALUES($scope,$date,$sid,$pos,$at,$ctx) ON CONFLICT(scope,day_date,song_id) DO UPDATE SET position=excluded.position,played_at_ms=excluded.played_at_ms,context_id=excluded.context_id",("$scope",Scope),("$date",date),("$sid",pair.Key),("$pos",pos++),("$at",pair.Value.at),("$ctx",ctx));}
                group("historyDays").Applied++;
            }
        }
        if(block.TryGetProperty("historyPlaylists",out var hs) && hs.ValueKind==JsonValueKind.Array)
        {
            if(hs.GetArrayLength()==0){db.Execute("DELETE FROM windows_music_history_playlist_source_kind WHERE scope=$scope",("$scope",Scope));db.Execute("DELETE FROM music_history_playlist_lists WHERE scope=$scope",("$scope",Scope));db.Execute("DELETE FROM music_history_playlist_entries WHERE scope=$scope",("$scope",Scope));db.Execute("DELETE FROM music_history_playlists WHERE scope=$scope",("$scope",Scope));group("historyPlaylists").ExplicitlyCleared=true;}
            else foreach(var h in hs.EnumerateArray())
            {
                string? pid=Text(h,"playlistId"); if(pid is null || !h.TryGetProperty("playedAtMs",out var pt) || !pt.TryGetInt64(out long at)) continue;
                long? existing=db.Scalar<long?>("SELECT played_at_ms FROM music_history_playlists WHERE scope=$scope AND playlist_id=$pid",("$scope",Scope),("$pid",pid)); if(existing.HasValue && at<=existing.Value) continue;
                var src=h.TryGetProperty("source",out var hSrc) ? Source(hSrc)??MusicQueueSourceRecord.Empty : MusicQueueSourceRecord.Empty; int position=(int)(db.Scalar<long?>("SELECT position FROM music_history_playlists WHERE scope=$scope AND playlist_id=$pid",("$scope",Scope),("$pid",pid)) ?? db.Scalar<long?>("SELECT COALESCE(MAX(position)+1,0) FROM music_history_playlists WHERE scope=$scope",("$scope",Scope)) ?? 0);
                db.Execute("INSERT INTO music_history_playlists(scope,playlist_id,position,played_at_ms,title,current_id,source_id,source_title,source_platform) VALUES($scope,$pid,$pos,$at,$title,$cid,$sid,$st,$sp) ON CONFLICT(scope,playlist_id) DO UPDATE SET played_at_ms=excluded.played_at_ms,title=excluded.title,current_id=excluded.current_id,source_id=excluded.source_id,source_title=excluded.source_title,source_platform=excluded.source_platform",("$scope",Scope),("$pid",pid),("$pos",position),("$at",at),("$title",Text(h,"title")??""),("$cid",Text(h,"currentEntryId")),("$sid",src.Id),("$st",src.Title),("$sp",src.Platform));
                db.Execute("DELETE FROM music_history_playlist_entries WHERE scope=$scope AND playlist_id=$pid",("$scope",Scope),("$pid",pid)); var entries=Entries(h,"entries","historyPlaylists"); for(int i=0;i<entries.Length;i++){var e=entries[i];var ctx=MusicPlayContextStore.Ensure(db,e.Context);db.Execute("INSERT INTO music_history_playlist_entries(scope,playlist_id,entry_id,position,song_id,context_id) VALUES($scope,$pid,$eid,$pos,$sid,$ctx)",("$scope",Scope),("$pid",pid),("$eid",e.EntryId),("$pos",i),("$sid",e.SongId),("$ctx",ctx));}
                foreach(var lk in new[]{("priority",Strings(h,"priority")),("history",Strings(h,"history"))}){db.Execute("DELETE FROM music_history_playlist_lists WHERE scope=$scope AND playlist_id=$pid AND list_kind=$kind",("$scope",Scope),("$pid",pid),("$kind",lk.Item1));for(int i=0;i<lk.Item2.Length;i++)db.Execute("INSERT INTO music_history_playlist_lists(scope,playlist_id,list_kind,position,item_value) VALUES($scope,$pid,$kind,$pos,$val)",("$scope",Scope),("$pid",pid),("$kind",lk.Item1),("$pos",i),("$val",lk.Item2[i]));}
                if(src.Kind is null) db.Execute("DELETE FROM windows_music_history_playlist_source_kind WHERE scope=$scope AND playlist_id=$pid",("$scope",Scope),("$pid",pid)); else db.Execute("INSERT INTO windows_music_history_playlist_source_kind(scope,playlist_id,source_kind) VALUES($scope,$pid,$kind) ON CONFLICT(scope,playlist_id) DO UPDATE SET source_kind=excluded.source_kind",("$scope",Scope),("$pid",pid),("$kind",src.Kind)); group("historyPlaylists").Applied++;
            }
        }
    }
}
