import Foundation
import MeowMusicPlatform
import MeowStorage
import MeowDebug

public final class MusicHomeSnapshotStore: Sendable {
    private let database: SQLiteDatabase
    public init(cacheDatabase: SQLiteDatabase) { database = cacheDatabase }
    public func read() async throws -> (source: MusicPlatformID, page: MusicPublicBrowsePage)? {
        guard database.isAvailable else { return nil }
        return try await database.snapshot { try Self.read($0) }
    }
    public func write(_ page: MusicPublicBrowsePage, source: MusicPlatformID) async throws {
        guard database.isAvailable else { return }
        guard Self.estimatedBytes(page) <= 8 * 1024 * 1024 else { throw MusicServiceError.limit }
        try await database.transaction { try Self.write($0, page: page, source: source) }
    }
    public func clear() async throws {
        guard database.isAvailable else { return }
        try await database.transaction { try Self.clear($0) }
    }
    public func clear(platform: MusicAccountPlatform) async throws {
        guard database.isAvailable else { return }
        try await database.transaction { db in
            guard let source = try db.queryOne("SELECT source FROM ios_music_home_state WHERE singleton=1", map: { try $0.text(0) }),
                  source == platform.rawValue else { return }
            try Self.clear(db)
        }
    }
    public func debugStats() async throws -> DebugJSONValue {
        guard database.isAvailable else {
            return .object(["available": .bool(false), "hasSnapshot": .bool(false), "sectionCount": .int(0),
                "itemCount": .int(0), "maximumBytes": .int(8 * 1024 * 1024)])
        }
        return try await database.read { db in
            let sections = try db.queryOne("SELECT count(*) FROM ios_music_home_sections") { try $0.integer(0) }!
            let items = try db.queryOne("SELECT count(*) FROM ios_music_home_items") { try $0.integer(0) }!
            return .object(["hasSnapshot": .bool(sections > 0), "sectionCount": .int(sections),
                "itemCount": .int(items), "maximumBytes": .int(8 * 1024 * 1024)])
        }
    }
    private static let itemColumns = [
        "item_uid", "section_id", "tab_id", "item_id", "position",
        "title", "subtitle", "artwork", "cover_label",
        "requires_account", "kind", "label", "context_text", "play_count", "presentation",
        "cover_ref_platform", "cover_ref_kind", "cover_ref_id",
        "ranking_song_artwork", "ranking_update_frequency",
        "content_kind", "content_record",
        "content_col_platform", "content_col_native_id", "content_col_kind",
        "content_col_title", "content_col_creator", "content_col_artwork",
        "content_col_count", "content_col_play_count",
        "content_chan_id", "content_chan_title", "content_chan_kind",
        "content_chan_page_code", "content_chan_platform",
        "action_type", "action_provider", "action_mode", "action_submode",
        "action_entry", "action_rule_id", "action_tab_tag_id",
        "action_source_name", "action_source_type", "action_branch", "action_song_id"
    ]

    private static let itemInsertSQL: String = {
        let placeholders = Array(repeating: "?", count: itemColumns.count).joined(separator: ",")
        return "INSERT INTO ios_music_home_items(\(itemColumns.joined(separator: ","))) VALUES(\(placeholders))"
    }()

    private static let itemSelectSQL: String =
        "SELECT " + itemColumns.joined(separator: ",") +
        " FROM ios_music_home_items ORDER BY section_id,tab_id,position"

    static func clear(_ db: SQLiteConnection) throws {
        try db.execute("DELETE FROM ios_music_home_state")
        // Cascades to avatars, filters, tabs, items, item_lists, item_previews.
        try db.execute("DELETE FROM ios_music_home_sections")
    }

    static func read(_ db: SQLiteConnection) throws -> (source: MusicPlatformID, page: MusicPublicBrowsePage)? {
        guard let sourceRaw = try db.queryOne(
            "SELECT source FROM ios_music_home_state WHERE singleton=1",
            map: { try $0.text(0) }
        ), let source = MusicPlatformID(rawValue: sourceRaw) else {
            return nil
        }

        let sectionRows = try db.query(
            "SELECT section_id,title,layout,selected_filter,selected_tab," +
            "channel_id,channel_title,channel_kind,channel_page_code,channel_platform FROM ios_music_home_sections ORDER BY position"
        ) { c in
            (id: try c.text(0), title: try c.text(1), layoutRaw: try c.text(2),
             selectedFilter: try c.optionalText(3), selectedTab: try c.optionalText(4),
             channelID: try c.optionalText(5), channelTitle: try c.optionalText(6),
             channelKindRaw: try c.optionalText(7), channelPageCode: try c.optionalText(8),
             channelPlatformRaw: try c.optionalText(9))
        }

        var avatarsBySection: [String: [URL]] = [:]
        try db.scan("SELECT section_id,avatar_url FROM ios_music_home_section_avatars ORDER BY section_id,position") { c in
            let sectionID = try c.text(0)
            if let url = URL(string: try c.text(1)) { avatarsBySection[sectionID, default: []].append(url) }
        }
        var filtersBySection: [String: [MusicPublicBrowseFilter]] = [:]
        try db.scan("SELECT section_id,filter_id,title,group_name FROM ios_music_home_section_filters ORDER BY section_id,position") { c in
            filtersBySection[try c.text(0), default: []].append(
                MusicPublicBrowseFilter(id: try c.text(1), title: try c.text(2), group: try c.optionalText(3) ?? "")
            )
        }
        var tabsBySection: [String: [(id: String, title: String)]] = [:]
        try db.scan("SELECT section_id,tab_id,title FROM ios_music_home_section_tabs ORDER BY section_id,position") { c in
            tabsBySection[try c.text(0), default: []].append((try c.text(1), try c.text(2)))
        }
        var invalidItems: Set<String> = []
        var listsByItem: [String: [String: [String]]] = [:]
        try db.scan("SELECT item_uid,list_kind,item_value FROM ios_music_home_item_lists ORDER BY item_uid,list_kind,position") { c in
            let uid = try c.text(0)
            do {
                listsByItem[uid, default: [:]][try c.text(1), default: []].append(try c.text(2))
            } catch SQLiteStorageError.invalidValue {
                invalidItems.insert(uid)
            }
        }

        var displayPreviewsByItem: [String: [MusicSong]] = [:]
        var rankingPreviewsByItem: [String: [MusicPublicBrowseRanking.Entry]] = [:]
        try db.scan(
            "SELECT item_uid,preview_kind,preview_id,title,artist,album,artwork,duration,rank,last_rank " +
            "FROM ios_music_home_item_previews ORDER BY item_uid,preview_kind,position"
        ) { c in
            let uid = try c.text(0)
            do {
                let kind = try c.text(1)
                let artwork = (try c.optionalText(6)).flatMap(URL.init(string:))
                if kind == "displayOnly" {
                    displayPreviewsByItem[uid, default: []].append(MusicSong(
                        songID: try c.optionalText(2) ?? "", title: try c.text(3), artistText: try c.text(4), album: try c.optionalText(5) ?? "",
                        durationSeconds: try c.optionalDouble(7) ?? 0, coverURL: artwork
                    ))
                } else {
                    rankingPreviewsByItem[uid, default: []].append(MusicPublicBrowseRanking.Entry(
                        id: try c.optionalText(2) ?? "", title: try c.text(3), artist: try c.text(4),
                        artwork: artwork, rank: try c.optionalInteger(8), lastRank: try c.optionalInteger(9)
                    ))
                }
            } catch SQLiteStorageError.invalidValue {
                invalidItems.insert(uid)
            }
        }

        struct ParentKey: Hashable { let sectionID: String; let tabID: String? }
        var itemsByParent: [ParentKey: [MusicPublicBrowseItem]] = [:]
        try db.scan(itemSelectSQL) { c in
            do {
                let uid = try c.text(0), sectionID = try c.text(1), tabID = try c.optionalText(2)
                guard !invalidItems.contains(uid) else { return }
                let lists = listsByItem[uid] ?? [:]
                let content = try decodeContent(c, lists: lists)
                let kind = (try c.optionalText(10)).flatMap(MusicPublicBrowseItem.Kind.init(rawValue:))
                let coverRef: MusicPublicBrowseItem.CoverReference? = if let refPlatform = try c.optionalText(15),
                    let refKind = try c.optionalText(16), let refID = try c.optionalText(17),
                    let platform = MusicPlatformID(rawValue: refPlatform),
                    let colKind = MusicPublicBrowseCollection.Kind(rawValue: refKind) {
                    MusicPublicBrowseItem.CoverReference(platform: platform, kind: colKind, id: refID)
                } else { nil }

                let rankingPreviews = rankingPreviewsByItem[uid] ?? []
                let rankingSongArtwork = (try c.optionalText(18)).flatMap(URL.init(string:))
                let rankingUpdateFrequency = try c.optionalText(19)
                let ranking: MusicPublicBrowseRanking? = (rankingUpdateFrequency != nil || rankingSongArtwork != nil || !rankingPreviews.isEmpty)
                    ? MusicPublicBrowseRanking(preview: rankingPreviews, songArtwork: rankingSongArtwork, updateFrequency: rankingUpdateFrequency ?? "")
                    : nil
                let displayPreviews = displayPreviewsByItem[uid] ?? []
                itemsByParent[ParentKey(sectionID: sectionID, tabID: tabID), default: []].append(MusicPublicBrowseItem(
                    id: try c.text(3), title: try c.text(5), subtitle: try c.optionalText(6) ?? "",
                    artwork: (try c.optionalText(7)).flatMap(URL.init(string:)), content: content, ranking: ranking,
                    previewSongs: displayPreviews, coverLabel: try c.optionalText(8) ?? "",
                    requiresAccount: try c.optionalBool(9) ?? false, kind: kind, label: try c.optionalText(11) ?? "",
                    presentation: try c.optionalText(14) ?? "", coverRef: coverRef,
                    contextText: try c.optionalText(12) ?? "", playCount: try c.optionalInteger(13)
                ))
            } catch SQLiteStorageError.invalidValue {
                // A malformed display item is a local cache miss. Query failures still propagate.
                return
            }
        }

        var sections: [MusicPublicBrowseSection] = []
        sections.reserveCapacity(sectionRows.count)
        for row in sectionRows {
            guard let layout = MusicPublicBrowseSection.Layout(rawValue: row.layoutRaw) else { continue }
            let channel: MusicPublicBrowseChannel? = if let chID = row.channelID,
                let chKindRaw = row.channelKindRaw, let chKind = MusicPublicBrowseChannel.Kind(rawValue: chKindRaw),
                let chPlatformRaw = row.channelPlatformRaw, let chPlatform = MusicPlatformID(rawValue: chPlatformRaw) {
                MusicPublicBrowseChannel(id: chID, title: row.channelTitle ?? "", kind: chKind,
                                         pageCode: row.channelPageCode ?? "", platform: chPlatform)
            } else { nil }
            let tabs = (tabsBySection[row.id] ?? []).map { tab in
                MusicPublicBrowseSectionTab(id: tab.id, title: tab.title,
                                                  items: itemsByParent[ParentKey(sectionID: row.id, tabID: tab.id)] ?? [])
            }
            sections.append(MusicPublicBrowseSection(
                id: row.id, title: row.title, items: itemsByParent[ParentKey(sectionID: row.id, tabID: nil)] ?? [],
                layout: layout, avatars: avatarsBySection[row.id] ?? [], channel: channel,
                filters: filtersBySection[row.id] ?? [], selectedFilter: row.selectedFilter ?? "",
                tabs: tabs, selectedTab: row.selectedTab ?? ""
            ))
        }
        return (source, MusicPublicBrowsePage(sections: sections))
    }

    static func write(_ db: SQLiteConnection,
                      page: MusicPublicBrowsePage,
                      source: MusicPlatformID) throws {
        try clear(db)
        try db.upsert(
            "ios_music_home_state",
            columns: ["singleton", "source"],
            values: [.integer(1), .text(source.rawValue)],
            key: ["singleton"]
        )

        var seenSections = Set<String>()
        for (secIndex, section) in page.sections.enumerated() {
            guard seenSections.insert(section.id).inserted else { continue }
            try db.execute(
                "INSERT INTO ios_music_home_sections(" +
                "section_id,position,title,layout,selected_filter,selected_tab," +
                "channel_id,channel_title,channel_kind,channel_page_code,channel_platform" +
                ") VALUES(?,?,?,?,?,?,?,?,?,?,?)",
                [
                    .text(section.id),
                    .integer(secIndex),
                    .text(section.title),
                    .text(section.layout.rawValue),
                    section.selectedFilter.isEmpty ? .null : .text(section.selectedFilter),
                    section.selectedTab.isEmpty ? .null : .text(section.selectedTab),
                    .optional(section.channel?.id),
                    .optional(section.channel?.title),
                    .optional(section.channel?.kind.rawValue),
                    .optional(section.channel?.pageCode),
                    .optional(section.channel?.platform.rawValue)
                ]
            )

            for (idx, avatar) in section.avatars.enumerated() {
                let safe = MusicWireCodec.durableString(avatar.absoluteString)
                guard !safe.isEmpty else { continue }
                try db.execute(
                    "INSERT INTO ios_music_home_section_avatars(section_id,position,avatar_url) VALUES(?,?,?)",
                    [.text(section.id), .integer(idx), .text(safe)]
                )
            }

            var seenFilters = Set<String>()
            for (idx, filter) in section.filters.enumerated() {
                guard seenFilters.insert(filter.id).inserted else { continue }
                try db.execute(
                    "INSERT INTO ios_music_home_section_filters(section_id,filter_id,position,title,group_name) VALUES(?,?,?,?,?)",
                    [
                        .text(section.id), .text(filter.id), .integer(idx),
                        .text(filter.title), filter.group.isEmpty ? .null : .text(filter.group)
                    ]
                )
            }

            var seenTabs = Set<String>()
            for (tabIdx, tab) in section.tabs.enumerated() {
                guard seenTabs.insert(tab.id).inserted else { continue }
                try db.execute(
                    "INSERT INTO ios_music_home_section_tabs(section_id,tab_id,position,title) VALUES(?,?,?,?)",
                    [.text(section.id), .text(tab.id), .integer(tabIdx), .text(tab.title)]
                )
                for (itemIdx, item) in tab.items.enumerated() {
                    try writeItem(db, sectionID: section.id, secIndex: secIndex, tabID: tab.id, tabIndex: tabIdx, itemIndex: itemIdx, item: item)
                }
            }

            for (itemIdx, item) in section.items.enumerated() {
                try writeItem(db, sectionID: section.id, secIndex: secIndex, tabID: nil, tabIndex: nil, itemIndex: itemIdx, item: item)
            }
        }
    }

    static func estimatedBytes(_ page: MusicPublicBrowsePage) -> Int {
        var size = 64
        func itemBytes(_ item: MusicPublicBrowseItem) -> Int {
            var n = 256 + item.id.utf8.count + item.title.utf8.count + item.subtitle.utf8.count
            n += item.artwork?.absoluteString.utf8.count ?? 0
            n += item.coverLabel.utf8.count + item.label.utf8.count + item.contextText.utf8.count + item.presentation.utf8.count
            n += item.previewSongs.reduce(0) { $0 + 128 + $1.title.utf8.count + $1.artistText.utf8.count }
            if let ranking = item.ranking {
                n += 64 + ranking.updateFrequency.utf8.count + ranking.preview.count * 128
            }
            return n
        }
        for section in page.sections {
            size += 128 + section.id.utf8.count + section.title.utf8.count
            size += section.avatars.reduce(0) { $0 + $1.absoluteString.utf8.count + 16 }
            size += section.filters.reduce(0) { $0 + $1.id.utf8.count + $1.title.utf8.count + $1.group.utf8.count + 32 }
            size += section.items.reduce(0) { $0 + itemBytes($1) }
            for tab in section.tabs {
                size += 64 + tab.id.utf8.count + tab.title.utf8.count
                size += tab.items.reduce(0) { $0 + itemBytes($1) }
            }
        }
        return size
    }

    private static func writeItem(_ db: SQLiteConnection,
                                  sectionID: String,
                                  secIndex: Int,
                                  tabID: String?,
                                  tabIndex: Int?,
                                  itemIndex: Int,
                                  item: MusicPublicBrowseItem) throws {
        let uid = "\(secIndex):\(tabIndex ?? -1):\(itemIndex)"
        let title: String
        let subtitle: String
        let artwork: String?
        if case .track = item.content, item.kind == nil {
            title = item.title
            subtitle = item.subtitle
            artwork = item.artwork.map { MusicWireCodec.durableString($0.absoluteString) }
        } else {
            title = item.title
            subtitle = item.subtitle
            let sanitized = MusicWireCodec.durableString(item.artwork?.absoluteString ?? "")
            artwork = sanitized.isEmpty ? nil : sanitized
        }

        var contentKind = "unavailable"
        var contentRecord: String?
        var colPlatform: String?, colNativeID: String?, colKind: String?, colTitle: String?
        var colCreator: String?, colArtwork: String?, colCount: Int?, colPlayCount: Int?
        var chanID: String?, chanTitle: String?, chanKind: String?, chanPageCode: String?, chanPlatform: String?
        var actionType: String?, actionProvider: String?, actionMode: String?, actionSubmode: String?
        var actionEntry: String?, actionRuleID: String?, actionTabTagID: String?
        var actionSourceName: String?, actionSourceType: String?, actionBranch: String?, actionSongID: String?
        var actionSourceIDs: [String] = []
        var actionIDs: [String] = []

        switch item.content {
        case .collection(let col):
            contentKind = "collection"
            colPlatform = col.platform.rawValue
            colNativeID = col.nativeID
            colKind = col.kind.rawValue
            colTitle = col.title
            colCreator = col.creator
            let safeArt = MusicWireCodec.durableString(col.artwork?.absoluteString ?? "")
            colArtwork = safeArt.isEmpty ? nil : safeArt
            colCount = col.count
            colPlayCount = col.playCount
        case .track(let song):
            contentKind = "record"
            contentRecord = song.songID
        case .channel(let ch):
            contentKind = "channel"
            chanID = ch.id
            chanTitle = ch.title
            chanKind = ch.kind.rawValue
            chanPageCode = ch.pageCode
            chanPlatform = ch.platform.rawValue
        case .daily(let platform):
            contentKind = "daily"
            colPlatform = platform.rawValue
        case .unavailable:
            contentKind = "unavailable"
        case .action(let action):
            contentKind = "action"
            switch action {
            case .fm(let mode, let submode, let entry):
                actionType = "fm"
                actionMode = mode.rawValue
                actionSubmode = submode
                actionEntry = entry?.rawValue
            case .ruleFM(let ruleID, let tabTagID, let sourceName):
                actionType = "fm"
                actionProvider = "rule"
                actionRuleID = ruleID
                actionTabTagID = tabTagID
                actionSourceName = sourceName
            case .similar(let sourceIDs, let sourceName):
                actionType = "similar"
                actionSourceType = "song"
                actionSourceName = sourceName.isEmpty ? nil : sourceName
                actionSourceIDs = sourceIDs
            case .similarArtist(let sourceIDs, let sourceName):
                actionType = "similar"
                actionSourceType = "artist"
                actionSourceName = sourceName.isEmpty ? nil : sourceName
                actionSourceIDs = sourceIDs
            case .daily(let branch):
                actionType = "daily"
                actionBranch = branch.rawValue
            case .heartbeat:
                actionType = "heartbeat"
            case .heartbeatSong(let songID):
                actionType = "heartbeat"
                actionSongID = songID
            case .songCollection(let ids):
                actionType = "song-collection"
                actionIDs = ids
            }
        }

        let rankingSongArtwork: String?
        if let raw = item.ranking?.songArtwork?.absoluteString {
            let safe = MusicWireCodec.durableString(raw)
            rankingSongArtwork = safe.isEmpty ? nil : safe
        } else {
            rankingSongArtwork = nil
        }

        let values: [SQLiteValue] = [
            .text(uid), .text(sectionID), .optional(tabID), .text(item.id), .integer(itemIndex),
            .text(title), subtitle.isEmpty ? .null : .text(subtitle), .optional(artwork),
            item.coverLabel.isEmpty ? .null : .text(item.coverLabel),
            .bool(item.requiresAccount), .optional(item.kind?.rawValue),
            item.label.isEmpty ? .null : .text(item.label),
            item.contextText.isEmpty ? .null : .text(item.contextText),
            .optional(item.playCount),
            item.presentation.isEmpty ? .null : .text(item.presentation),
            .optional(item.coverRef?.platform.rawValue),
            .optional(item.coverRef?.kind.rawValue),
            .optional(item.coverRef?.id),
            .optional(rankingSongArtwork),
            .optional(item.ranking?.updateFrequency),
            .text(contentKind), .optional(contentRecord),
            .optional(colPlatform), .optional(colNativeID), .optional(colKind),
            .optional(colTitle), .optional(colCreator), .optional(colArtwork),
            .optional(colCount), .optional(colPlayCount),
            .optional(chanID), .optional(chanTitle), .optional(chanKind),
            .optional(chanPageCode), .optional(chanPlatform),
            .optional(actionType), .optional(actionProvider), .optional(actionMode), .optional(actionSubmode),
            .optional(actionEntry), .optional(actionRuleID), .optional(actionTabTagID),
            .optional(actionSourceName), .optional(actionSourceType), .optional(actionBranch), .optional(actionSongID)
        ]
        try db.execute(itemInsertSQL, values)

        func insertList(_ kind: String, _ values: [String]) throws {
            for (idx, val) in values.enumerated() {
                try db.execute("INSERT INTO ios_music_home_item_lists(item_uid,list_kind,position,item_value) VALUES(?,?,?,?)",
                               [.text(uid), .text(kind), .integer(idx), .text(val)])
            }
        }

        try insertList("actionSourceIds", actionSourceIDs)
        try insertList("actionIds", actionIDs)

        for (idx, display) in item.previewSongs.enumerated() {
            let safeArt = MusicWireCodec.durableString(display.coverURL?.absoluteString ?? "")
            try db.execute(
                "INSERT INTO ios_music_home_item_previews(" +
                "item_uid,preview_kind,position,preview_id,title,artist,album,artwork,duration,rank,last_rank" +
                ") VALUES(?,?,?,?,?,?,?,?,?,?,?)",
                [
                    .text(uid), .text("displayOnly"), .integer(idx), .text(display.songID),
                    .text(display.title), .text(display.artistText), .text(display.album),
                    safeArt.isEmpty ? .null : .text(safeArt), .real(display.durationSeconds), .null, .null
                ]
            )
        }
        if let ranking = item.ranking {
            for (idx, entry) in ranking.preview.enumerated() {
                let safeArt = MusicWireCodec.durableString(entry.artwork?.absoluteString ?? "")
                try db.execute(
                    "INSERT INTO ios_music_home_item_previews(" +
                    "item_uid,preview_kind,position,preview_id,title,artist,album,artwork,duration,rank,last_rank" +
                    ") VALUES(?,?,?,?,?,?,?,?,?,?,?)",
                    [
                        .text(uid), .text("ranking"), .integer(idx), .text(entry.id),
                        .text(entry.title), .text(entry.artist), .null,
                        safeArt.isEmpty ? .null : .text(safeArt), .null,
                        .optional(entry.rank), .optional(entry.lastRank)
                    ]
                )
            }
        }
    }

    private static func decodeContent(_ c: SQLiteCursor, lists: [String: [String]]) throws -> MusicPublicBrowseContent {
        switch try c.optionalText(20) ?? "unavailable" {
        case "collection":
            guard let platformRaw = try c.optionalText(22),
                  let platform = MusicPlatformID(rawValue: platformRaw),
                  let nativeID = try c.optionalText(23),
                  let colKindRaw = try c.optionalText(24),
                  let colKind = MusicPublicBrowseCollection.Kind(rawValue: colKindRaw) else {
                return .unavailable
            }
            return .collection(MusicPublicBrowseCollection(
                platform: platform, nativeID: nativeID, kind: colKind,
                title: try c.optionalText(25) ?? "", creator: try c.optionalText(26) ?? "",
                artwork: (try c.optionalText(27)).flatMap(URL.init(string:)),
                count: try c.optionalInteger(28), playCount: try c.optionalInteger(29)
            ))
        case "record":
            return .track(.init(songID: try c.optionalText(21) ?? "", title: try c.text(5), artistText: try c.optionalText(6) ?? "", coverURL: try c.optionalText(7).flatMap(URL.init(string:))))
        case "channel":
            guard let chID = try c.optionalText(30),
                  let chKindRaw = try c.optionalText(32),
                  let chKind = MusicPublicBrowseChannel.Kind(rawValue: chKindRaw),
                  let chPlatformRaw = try c.optionalText(34),
                  let chPlatform = MusicPlatformID(rawValue: chPlatformRaw) else {
                return .unavailable
            }
            return .channel(MusicPublicBrowseChannel(
                id: chID, title: try c.optionalText(31) ?? "", kind: chKind,
                pageCode: try c.optionalText(33) ?? "", platform: chPlatform
            ))
        case "daily":
            guard let platform = MusicAccountPlatform(rawValue: try c.optionalText(22) ?? "") else { return .unavailable }
            return .daily(platform)
        case "action":
            return (try decodeAction(c, lists: lists)).map(MusicPublicBrowseContent.action) ?? .unavailable
        default:
            return .unavailable
        }
    }

    private static func decodeAction(_ c: SQLiteCursor, lists: [String: [String]]) throws -> MusicHomeAction? {
        switch try c.optionalText(35) ?? "" {
        case "fm":
            let provider = try c.optionalText(36) ?? ""
            if provider == "rule" {
                guard let ruleID = try c.optionalText(40), let tabTagID = try c.optionalText(41) else { return nil }
                return .ruleFM(ruleID: ruleID, tabTagID: tabTagID, sourceName: try c.optionalText(42) ?? "")
            }
            guard provider.isEmpty, let modeRaw = try c.optionalText(37),
                  let mode = MusicHomeAction.FMMode(rawValue: modeRaw) else { return nil }
            let entry = (try c.optionalText(39)).flatMap(MusicHomeAction.FMEntry.init(rawValue:))
            return .fm(mode: mode, submode: try c.optionalText(38) ?? "", entry: entry)
        case "similar":
            let ids = lists["actionSourceIds"] ?? [], name = try c.optionalText(42) ?? ""
            switch try c.optionalText(43) ?? "" {
            case "song": return .similar(sourceIDs: ids, sourceName: name)
            case "artist": return .similarArtist(sourceIDs: ids, sourceName: name)
            default: return nil
            }
        case "daily":
            guard let raw = try c.optionalText(44), let branch = MusicHomeAction.DailyBranch(rawValue: raw) else { return nil }
            return .daily(branch: branch)
        case "heartbeat":
            return (try c.optionalText(45)).map { .heartbeatSong(songID: $0) } ?? .heartbeat
        case "song-collection":
            return .songCollection(ids: lists["actionIds"] ?? [])
        default:
            return nil
        }
    }
}
