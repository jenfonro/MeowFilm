// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import MeowStorage

public struct MusicNetworkPlaylistReference: Codable, Equatable, Sendable {
 public let platform: MusicPlatformID; public let remoteID: String; public let creator: String
 public init(platform: MusicPlatformID, remoteID: String, creator: String = "") { self.platform=platform; self.remoteID=remoteID; self.creator=creator }
}
public struct MusicCollection: Equatable, Sendable, Identifiable {
 public var id:String; public var title:String; public var kind:String; public var order:[String]; public var revision:Int; public var manualOrder:Bool; public var deleted:Bool; public var locallyCreated:Bool; public var renameConflict:Bool; public var artwork:URL?; public var networkReference:MusicNetworkPlaylistReference?
 public var remoteCollection: MusicPublicBrowseCollection? { networkReference.map { .init(platform: $0.platform, nativeID: $0.remoteID, title: title, creator: $0.creator, artwork: artwork, count: count) } }; public var count:Int { order.count }; public var canEdit:Bool { networkReference == nil && ["playlist","favorites"].contains(kind) }
 public init(id:String,title:String,kind:String="playlist",order:[String]=[],revision:Int=0,manualOrder:Bool=false,deleted:Bool=false,locallyCreated:Bool=false,renameConflict:Bool=false,artwork:URL?=nil,networkReference:MusicNetworkPlaylistReference?=nil){self.id=id;self.title=title;self.kind=kind;self.order=order;self.revision=revision;self.manualOrder=manualOrder;self.deleted=deleted;self.locallyCreated=locallyCreated;self.renameConflict=renameConflict;self.artwork=artwork;self.networkReference=networkReference}
}
public struct MusicQueueDisplayIdentity: Codable, Equatable, Sendable {
 public let songID:String; public let occurrenceID:String; public let sourceType:String; public let sourceID:String; public let hasContext:Bool
 public init(songID:String,occurrenceID:String,sourceType:String,sourceID:String,hasContext:Bool){self.songID=songID;self.occurrenceID=occurrenceID;self.sourceType=sourceType;self.sourceID=sourceID;self.hasContext=hasContext}
 public func matches(_ current:MusicQueueDisplayIdentity?)->Bool { guard let c=current,!songID.isEmpty,songID==c.songID else{return false}; if !sourceType.isEmpty || !sourceID.isEmpty{return sourceType==c.sourceType && sourceID==c.sourceID}; return !hasContext && !c.hasContext && !occurrenceID.isEmpty && occurrenceID==c.occurrenceID }
}
public enum MusicDisplayedQueueOrigin: Sendable { case song; case section(title:String); case history(date:String) }
public enum MusicRemoteCollectionFilter { public static func matches(_ track:MusicSong,query:String)->Bool { matches(title:track.title,artist:track.artistText,album:track.album,query:query) }
 public static func matches(title:String,artist:String,album:String,query:String)->Bool { let q=query.trimmingCharacters(in:.whitespacesAndNewlines).localizedLowercase; return q.isEmpty || [title,artist,album].contains{$0.localizedLowercase.range(of:q,options:.literal) != nil} } }

public struct MusicPlayContext: Equatable, Sendable {
 public var id:String?; public var title:String?; public var seedEntryId:String?; public var collectionId:String?; public var sourceTitle:String?; public var playlist:String?; public var sourceType:String?; public var sourceId:String?; public var platform:String?; public var searchKeyword:String?; public var dailyBranch:String?; public var provider:String?; public var remoteSession:String?; public var similarBatchId:String?; public var similarBasedOnSongId:String?; public var similarProvider:String?
 public init(id:String?=nil,title:String?=nil,seedEntryId:String?=nil,collectionId:String?=nil,sourceTitle:String?=nil,playlist:String?=nil,sourceType:String?=nil,sourceId:String?=nil,platform:String?=nil,searchKeyword:String?=nil,dailyBranch:String?=nil,provider:String?=nil,remoteSession:String?=nil,similarBatchId:String?=nil,similarBasedOnSongId:String?=nil,similarProvider:String?=nil){self.id=id;self.title=title;self.seedEntryId=seedEntryId;self.collectionId=collectionId;self.sourceTitle=sourceTitle;self.playlist=playlist;self.sourceType=sourceType;self.sourceId=sourceId;self.platform=platform;self.searchKeyword=searchKeyword;self.dailyBranch=dailyBranch;self.provider=provider;self.remoteSession=remoteSession;self.similarBatchId=similarBatchId;self.similarBasedOnSongId=similarBasedOnSongId;self.similarProvider=similarProvider}
 public static let empty=MusicPlayContext(); public var isEmpty:Bool { [id,title,seedEntryId,collectionId,sourceTitle,playlist,sourceType,sourceId,platform,searchKeyword,dailyBranch,provider,remoteSession,similarBatchId,similarBasedOnSongId,similarProvider].allSatisfy{$0==nil} }
 public var hasIOSExtras:Bool { collectionId != nil || platform != nil || provider != nil || remoteSession != nil || similarBatchId != nil || similarBasedOnSongId != nil || similarProvider != nil }
 public var orderedFields: [String?] { [sourceTitle, playlist, sourceType, sourceId, searchKeyword, dailyBranch, collectionId, platform, provider, remoteSession, similarBatchId, similarBasedOnSongId, similarProvider] }
 public var hasSourceExtras: Bool { sourceType != nil || sourceTitle != nil || sourceId != nil || playlist != nil || seedEntryId != nil || remoteSession != nil || dailyBranch != nil || searchKeyword != nil }
 public var sharedSQLiteValues:[SQLiteValue] { [.optional(sourceTitle),.optional(playlist),.optional(sourceType),.optional(sourceId),.optional(searchKeyword),.optional(dailyBranch)] }
 public var extrasSQLiteValues:[SQLiteValue] { [.optional(collectionId),.optional(platform),.optional(provider),.optional(remoteSession),.optional(similarBatchId),.optional(similarBasedOnSongId),.optional(similarProvider)] }
 public var sourceSQLiteValues:[SQLiteValue] { [.optional(id),.optional(title),.optional(platform)] }
 public var sourceExtrasSQLiteValues:[SQLiteValue] { [.optional(sourceType),.optional(sourceTitle),.optional(sourceId),.optional(playlist),.optional(seedEntryId),.optional(remoteSession),.optional(dailyBranch),.optional(searchKeyword)] }
 public static func sourceColumns(prefix:String)->[String]{["\(prefix)id","\(prefix)title","\(prefix)platform"]}
 public static func sourceExtrasColumns(prefix:String)->[String]{["\(prefix)type","\(prefix)source_title","\(prefix)source_id","\(prefix)playlist","\(prefix)seed_entry_id","\(prefix)remote_session","\(prefix)daily_branch","\(prefix)search_keyword"]}
 public static func read(from c:SQLiteCursor,offset:Int32)throws->MusicPlayContext { var x=MusicPlayContext(); x.sourceTitle=try c.optionalText(offset);x.playlist=try c.optionalText(offset+1);x.sourceType=try c.optionalText(offset+2);x.sourceId=try c.optionalText(offset+3);x.searchKeyword=try c.optionalText(offset+4);x.dailyBranch=try c.optionalText(offset+5);x.collectionId=try c.optionalText(offset+6);x.platform=try c.optionalText(offset+7);x.provider=try c.optionalText(offset+8);x.remoteSession=try c.optionalText(offset+9);x.similarBatchId=try c.optionalText(offset+10);x.similarBasedOnSongId=try c.optionalText(offset+11);x.similarProvider=try c.optionalText(offset+12); return x }
 public static func readSource(from c:SQLiteCursor,offset:Int32)throws->MusicPlayContext? { var x=MusicPlayContext();x.id=try c.optionalText(offset);x.title=try c.optionalText(offset+1);x.platform=try c.optionalText(offset+2);x.sourceType=try c.optionalText(offset+3);x.sourceTitle=try c.optionalText(offset+4);x.sourceId=try c.optionalText(offset+5);x.playlist=try c.optionalText(offset+6);x.seedEntryId=try c.optionalText(offset+7);x.remoteSession=try c.optionalText(offset+8);x.dailyBranch=try c.optionalText(offset+9);x.searchKeyword=try c.optionalText(offset+10); return x.isEmpty ? nil : x }
}
public struct MusicQueueEntry: Equatable, Sendable, Identifiable { public var id:String; public var songID:String; public var context:MusicPlayContext; public init(id:String,songID:String,context:MusicPlayContext = .empty){self.id=id;self.songID=songID;self.context=context} }
public struct MusicQueueSimilarState: Equatable, Sendable {
 public struct ReturnQueue: Equatable, Sendable { public var entries:[MusicQueueEntry]; public var currentID:String?; public var priority:[String]; public var history:[String]; public var source:MusicPlayContext?; public init(entries:[MusicQueueEntry]=[],currentID:String?=nil,priority:[String]=[],history:[String]=[],source:MusicPlayContext?=nil){self.entries=entries;self.currentID=currentID;self.priority=priority;self.history=history;self.source=source} }
 public struct Batch: Equatable, Sendable { public var id:String; public var basedOnSongID:String?; public var basedOnTitle:String; public var provider:String; public var entryIDs:[String]; public init(id:String,basedOnSongID:String?=nil,basedOnTitle:String="",provider:String,entryIDs:[String]=[]){self.id=id;self.basedOnSongID=basedOnSongID;self.basedOnTitle=basedOnTitle;self.provider=provider;self.entryIDs=entryIDs} }
 public var seedSongID:String?; public var seedTitle:String; public var seedEntryID:String?; public var fromHome:Bool; public var provider:String; public var continueEnabled:Bool; public var offsetVal:Int; public var exhausted:Bool; public var similarScope:String; public var status:String; public var providerPID:String?; public var providerSID:String?; public var providerCount:Int?; public var returnQueue:ReturnQueue?; public var sourceIDs:[String]; public var attempted:[String]; public var batches:[Batch]
 public init(seedSongID:String?=nil,seedTitle:String="",seedEntryID:String?=nil,fromHome:Bool=false,provider:String="",continueEnabled:Bool=false,offsetVal:Int=0,exhausted:Bool=false,similarScope:String="",status:String="",providerPID:String?=nil,providerSID:String?=nil,providerCount:Int?=nil,returnQueue:ReturnQueue?=nil,sourceIDs:[String]=[],attempted:[String]=[],batches:[Batch]=[]){self.seedSongID=seedSongID;self.seedTitle=seedTitle;self.seedEntryID=seedEntryID;self.fromHome=fromHome;self.provider=provider;self.continueEnabled=continueEnabled;self.offsetVal=offsetVal;self.exhausted=exhausted;self.similarScope=similarScope;self.status=status;self.providerPID=providerPID;self.providerSID=providerSID;self.providerCount=providerCount;self.returnQueue=returnQueue;self.sourceIDs=sourceIDs;self.attempted=attempted;self.batches=batches}
}
public struct MusicQueueState: Equatable, Sendable { public var currentID:String?; public var serial:Int; public var revision:Int; public var runID:String?; public var source:MusicPlayContext?; public var entries:[MusicQueueEntry]; public var priority:[String]; public var history:[String]; public var failed:[String]; public var similar:MusicQueueSimilarState?; public init(currentID:String?=nil,serial:Int=0,revision:Int=0,runID:String?=nil,source:MusicPlayContext?=nil,entries:[MusicQueueEntry]=[],priority:[String]=[],history:[String]=[],failed:[String]=[],similar:MusicQueueSimilarState?=nil){self.currentID=currentID;self.serial=serial;self.revision=revision;self.runID=runID;self.source=source;self.entries=entries;self.priority=priority;self.history=history;self.failed=failed;self.similar=similar}; public static let `default`=MusicQueueState() }

public struct MusicPlayedSong: Sendable, Equatable, Identifiable { public let date:String; public let at:Double; public let track:MusicSong; public let displayIdentity:MusicQueueDisplayIdentity?; public var id:String { "\(date):\(at.bitPattern):\(track.songID)" }; public init(date:String,at:Double,track:MusicSong,displayIdentity:MusicQueueDisplayIdentity?=nil){self.date=date;self.at=at;self.track=track;self.displayIdentity=displayIdentity} }
public struct MusicPlayedPlaylist: Codable, Sendable, Equatable, Identifiable { public let id:String;public let title:String;public let count:Int;public let at:Double; public init(id:String,title:String,count:Int,at:Double){self.id=id;self.title=title;self.count=count;self.at=at} }
public struct MusicHistoryDetail: Sendable, Identifiable { public let summary:MusicPlayedPlaylist;public let entries:[MusicSong];public let selectedIndex:Int?;public let sourceLabel:String?;public var id:String{summary.id};public init(summary:MusicPlayedPlaylist,entries:[MusicSong],selectedIndex:Int?,sourceLabel:String?){self.summary=summary;self.entries=entries;self.selectedIndex=selectedIndex;self.sourceLabel=sourceLabel} }
public enum MusicHistoryCategory: Equatable, Sendable { case songs, playlists }

public enum MusicLibrarySyncKind:String,Codable,CaseIterable,Sendable{case favorites,playlist}
public struct MusicLibrarySyncSelection: Codable,Equatable,Sendable { public let platform:MusicAccountPlatform;public var favorites:Bool;public var playlists:Bool;public var accountID:String?;public var accountScope:String?;public var overwriteFavoritesDigest:String?;public var overwritePlaylistsDigest:String?;public var approvedConfirmationToken:String?;public var kinds:[MusicLibrarySyncKind]{pushKinds};public var pullKinds:[MusicLibrarySyncKind]{playlists ? [.favorites,.playlist] : (favorites ? [.favorites]:[])};public var pushKinds:[MusicLibrarySyncKind]{(favorites ? [.favorites]:[])+(playlists ? [.playlist]:[])};public var hasAnyEnabled:Bool{favorites || playlists};public init(platform:MusicAccountPlatform,favorites:Bool=false,playlists:Bool=false,accountID:String?=nil,accountScope:String?=nil,overwriteFavoritesDigest:String?=nil,overwritePlaylistsDigest:String?=nil,approvedConfirmationToken:String?=nil){self.platform=platform;self.favorites=favorites;self.playlists=playlists;self.accountID=accountID;self.accountScope=accountScope;self.overwriteFavoritesDigest=overwriteFavoritesDigest;self.overwritePlaylistsDigest=overwritePlaylistsDigest;self.approvedConfirmationToken=approvedConfirmationToken} }
public enum MusicSyncTriggerScope: Sendable, Equatable {
    case full
    case orderOnly(String)
    case subscriptionsOnly(Set<MusicAccountPlatform>)
}
public struct MusicLibrarySyncConfirmation: Sendable, Equatable {
    public let token: String
    public let code: String
    public let count: Int
    public let platform: MusicAccountPlatform
    public let accountID: String
    public let accountScope: String
    public init(token: String, code: String, count: Int, platform: MusicAccountPlatform, accountID: String, accountScope: String) {
        self.token = token; self.code = code; self.count = count
        self.platform = platform; self.accountID = accountID; self.accountScope = accountScope
    }
}
public struct MusicLibrarySyncRequest: Sendable { public let id:UUID;public let selections:[MusicLibrarySyncSelection];public init(id:UUID=UUID(),selections:[MusicLibrarySyncSelection]){self.id=id;self.selections=selections} }
public struct MusicLibrarySyncIssue: Codable,Equatable,Sendable { public let platform:MusicAccountPlatform?;public let collectionID:String?;public let code:String;public init(platform:MusicAccountPlatform?=nil,collectionID:String?=nil,code:String){self.platform=platform;self.collectionID=collectionID;self.code=code};public var title:String {
 switch code {
 case "unmapped": return "部分歌曲未匹配"
 case "orderUnsupported": return "QQ 音乐远端排序不可用"
 case "readOnly": return "只读歌单，未回写"
 case "unconfirmed": return "远端写入待确认"
 case "incompletePage": return "平台歌单分页不完整"
 case "confirmationExpired": return "同步确认已过期，请重新预览"
 case "createUnconfirmed": return "远端新建歌单结果待确认"
 case "pendingTargetDisabled": return "待确认的同步目标当前未启用"
 case "accountRebindRequired": return "请先处理当前账号的歌单绑定"
 case "verificationRequired": return "平台需要验证"
 case "accountChanged": return "平台账号已变更"
 case "emptyRemote": return "远端歌单为空，需确认后同步"
 case "bulkRemoteDelete": return "远端大批量删除，需确认后同步"
 case "conflict": return "歌单已变更"
 case "cancelled": return "已取消"
 case "authRequired": return "账号待验证"
 case "sessionExpired": return "登录已失效，需要重新登录"
 case "limit": return "本轮同步已达上限"
 case "automaticBindingRequired": return "请确认当前账号后同步"
 case "automaticPreferencesChanged": return "同步设置已变更"
 case "deleteUnconfirmed": return "远端删除待确认"
 default: return MusicServiceError(rawValue: code)?.errorDescription ?? "同步失败"
 }
 } }
public struct MusicLibrarySyncState: Equatable, Sendable { public enum Phase:String,Codable,Equatable,Sendable{case idle,pulling,pushing,synced,partial,blocked,cancelled
 public var title:String { switch self { case .idle: return "未同步"; case .pulling: return "读取中"; case .pushing: return "同步中"; case .synced: return "已同步"; case .partial: return "部分完成"; case .blocked: return "同步待处理"; case .cancelled: return "已取消" } }
 };public let confirmation:MusicLibrarySyncConfirmation?;public let selections:[MusicLibrarySyncSelection];public let phase:Phase;public let pending:Int;public let unresolvedFences:Int;public let issues:[MusicLibrarySyncIssue];public var hasUnresolvedFences:Bool{unresolvedFences>0};public init(selections:[MusicLibrarySyncSelection]=[],phase:Phase = .idle,pending:Int=0,unresolvedFences:Int=0,issues:[MusicLibrarySyncIssue]=[],confirmation:MusicLibrarySyncConfirmation?=nil){self.confirmation=confirmation;self.selections=selections;self.phase=phase;self.pending=pending;self.unresolvedFences=unresolvedFences;self.issues=issues} }
public struct MusicAutomaticLibrarySyncPreferences: Equatable, Sendable { public let revision:Int;public let selections:[MusicLibrarySyncSelection];public init(revision:Int=0,selections:[MusicLibrarySyncSelection]=[]){self.revision=revision;self.selections=selections} }
public struct MusicAutomaticLibrarySyncSaveResult: Sendable { public let preferences:MusicAutomaticLibrarySyncPreferences;public let synchronization:Task<Result<MusicLibrarySyncState,MusicServiceError>,Never>;public init(preferences:MusicAutomaticLibrarySyncPreferences,synchronization:Task<Result<MusicLibrarySyncState,MusicServiceError>,Never>){self.preferences=preferences;self.synchronization=synchronization} }
public enum MusicAutomaticLibrarySyncEvent: Sendable { case localMutation, refreshed }
public struct MusicAutomaticLibrarySyncRequest: Sendable { public enum Reason:Sendable,Equatable{case foreground,interval,localMutation,manual};public let id:UUID;public let reason:Reason;public let preferenceRevision:Int?;public let authorization:MusicQueueAuthorization;public init(id:UUID=UUID(),reason:Reason,preferenceRevision:Int?=nil,authorization:MusicQueueAuthorization){self.id=id;self.reason=reason;self.preferenceRevision=preferenceRevision;self.authorization=authorization} }
