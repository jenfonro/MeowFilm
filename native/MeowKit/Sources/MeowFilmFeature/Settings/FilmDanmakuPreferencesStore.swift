import Foundation
import Combine
import MeowStorage
import MeowContracts
import MeowJSON
import MeowRuntime

public struct FilmDanmakuPreferences: Equatable, Sendable {
    var enabled = true
    var displayArea = 50
    var opacity = 80
    var fontScale = 100
    var blockFixed = false
    var blockScroll = false
    var blockColor = false
    var blockAdvanced = false
    var blockRepeatCount = false
}

@MainActor
public final class FilmDanmakuPreferencesStore {
    @Published private(set) var preferences = FilmDanmakuPreferences()
    @Published private(set) var personMask = false
    @Published private(set) var failure: String?
    private unowned let player: FilmPlayerPreferencesStore
    private var database: SQLiteDatabase?
    private var tail: Task<Void, Never>?

    init(player: FilmPlayerPreferencesStore) {
        self.player = player
        player.$preferences.map(\.danmakuPersonMask).removeDuplicates().assign(to: &$personMask)
    }

    func bind(_ database: SQLiteDatabase) async {
        self.database = database
        do {
            preferences = try await database.read { db in
                try db.queryOne("""
                    SELECT enabled,display_area,opacity,font_scale,block_fixed,block_scroll,block_color,block_advanced,block_repeat_count
                    FROM film_danmaku_settings WHERE singleton=1
                    """, map: { c in
                    try FilmDanmakuPreferences(enabled: c.bool(0), displayArea: c.integer(1), opacity: c.integer(2),
                        fontScale: c.integer(3), blockFixed: c.bool(4), blockScroll: c.bool(5), blockColor: c.bool(6),
                        blockAdvanced: c.bool(7), blockRepeatCount: c.bool(8))
                }) ?? FilmDanmakuPreferences()
            }
        } catch { failure = error.localizedDescription }
    }

    func drain() async { await tail?.value }

    func setPersonMask(_ enabled: Bool) {
        Task {
            if !(await player.set(\.danmakuPersonMask, enabled)) { failure = player.persistenceError }
        }
    }

    func change(_ apply: @escaping (inout FilmDanmakuPreferences) -> Void) {
        let previous = tail
        tail = Task {
            await previous?.value
            var next = preferences
            apply(&next)
            do { try await save(next) } catch { failure = error.localizedDescription }
        }
    }

    private func save(_ p: FilmDanmakuPreferences) async throws {
        if let database {
            try await database.transaction { db in
                _ = try db.execute("""
                    INSERT OR REPLACE INTO film_danmaku_settings
                    (singleton,enabled,display_area,opacity,font_scale,block_fixed,block_scroll,block_color,block_advanced,block_repeat_count)
                    VALUES(1,?,?,?,?,?,?,?,?,?)
                    """, [.bool(p.enabled), .integer(p.displayArea), .integer(p.opacity), .integer(p.fontScale),
                          .bool(p.blockFixed), .bool(p.blockScroll), .bool(p.blockColor), .bool(p.blockAdvanced), .bool(p.blockRepeatCount)])
                try SyncOutboxWriter.recordUpsert(db, domain: "film_preferences", entityKey: "singleton")
            }
            SyncOutboxWriter.notifyReady(domain: "film_preferences")
        }
        preferences = p
        failure = nil
    }

    public func set(_ key: String, flag: Bool?, number: Int?) async throws -> Bool {
        await drain()
        var next = preferences
        switch key {
        case "enabled": guard let flag else { return false }; next.enabled = flag
        case "blockFixed": guard let flag else { return false }; next.blockFixed = flag
        case "blockScroll": guard let flag else { return false }; next.blockScroll = flag
        case "blockColor": guard let flag else { return false }; next.blockColor = flag
        case "blockAdvanced": guard let flag else { return false }; next.blockAdvanced = flag
        case "blockRepeatCount": guard let flag else { return false }; next.blockRepeatCount = flag
        case "displayArea": guard let number, [25,50,75,100].contains(number) else { return false }; next.displayArea = number
        case "opacity": guard let number, (10...100).contains(number) else { return false }; next.opacity = number
        case "fontScale": guard let number, [75,85,100,115,130].contains(number) else { return false }; next.fontScale = number
        default: return false
        }
        try await save(next)
        return true
    }

    public func exportTransferFields() -> [String: Any] {
        let p = preferences
        return ["enabled": p.enabled, "displayArea": p.displayArea, "opacity": p.opacity, "fontScale": p.fontScale,
                "blockFixed": p.blockFixed, "blockScroll": p.blockScroll, "blockColor": p.blockColor,
                "blockAdvanced": p.blockAdvanced, "blockRepeatCount": p.blockRepeatCount]
    }

    public func importTransferFields(_ fields: JSONObject.Fields) async throws -> SettingsTransferGroupResult {
        await drain()
        var next = preferences
        var invalid = 0
        func flag(_ key: String, _ path: WritableKeyPath<FilmDanmakuPreferences, Bool>) {
            guard let raw = fields[key] else { return }
            guard let value = JSONObject.bool(raw) else { invalid += 1; return }
            next[keyPath: path] = value
        }
        func number(_ key: String, _ path: WritableKeyPath<FilmDanmakuPreferences, Int>, _ values: [Int]) {
            guard let raw = fields[key] else { return }
            guard let value = JSONObject.int(raw), values.contains(value) else { invalid += 1; return }
            next[keyPath: path] = value
        }
        flag("enabled", \.enabled)
        number("displayArea", \.displayArea, [25,50,75,100])
        number("opacity", \.opacity, Array(10...100))
        number("fontScale", \.fontScale, [75,85,100,115,130])
        flag("blockFixed", \.blockFixed)
        flag("blockScroll", \.blockScroll)
        flag("blockColor", \.blockColor)
        flag("blockAdvanced", \.blockAdvanced)
        flag("blockRepeatCount", \.blockRepeatCount)
        let changed = next != preferences
        if changed { try await save(next) }
        return SettingsTransferGroupResult(domain: "film", group: "danmaku", applied: changed ? 1 : 0,
            unchanged: changed || invalid > 0 ? 0 : 1, unadopted: invalid, touched: changed)
    }
}
