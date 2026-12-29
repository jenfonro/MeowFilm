// SPDX-License-Identifier: GPL-3.0-only
import MeowContracts
import MeowMusicNativeService
import MeowMusicPlatform
import Foundation
import MeowJSON
import MeowDebug
import MeowUI
import MeowStorage

// Reference: iWebPlus:
// - browse-settings.js:229-266 / account-settings.js:3-19: grid, starlight,
//   song/lilac, lockLyric=true. Only starlight is registered in player-theme.js.
// - player-layout.js:153-176 / player-layout.css:119,147-167: local translation
//   and background switches default on; neither is visible in record preview.
// - app-colors.js:11-35,126-182: retain last palette, 128 ordered cache entries,
//   fallback before cover decode, invalidate late covers on song/mode changes.
// Device-local appearance preferences and song-color cache. Consumers observe
// the shared preference document and published palette changes.

public enum MusicPlaylistAppearance: String, Codable, CaseIterable, Sendable {
    case grid, list
    public var title: String { self == .grid ? "封面网格" : "封面列表" }
}

public enum MusicPlayerAppearance: String, Codable, CaseIterable, Sendable {
    case starlight
    public var title: String { "星光" }
}

public enum MusicColorMode: String, Codable, CaseIterable, Sendable {
    case song, fixed
    public var title: String { self == .song ? "灵动模式" : "固定颜色" }
}

public struct MusicAppearancePreferences: Codable, Equatable, Sendable {
    public var playlistView: MusicPlaylistAppearance
    public var playerTheme: MusicPlayerAppearance
    public var colorMode: MusicColorMode
    public var colorPalette: PagePalette
    public var lockLyric: Bool
    public var lyricTranslation: Bool
    public var lyricBackground: Bool

    public init(playlistView: MusicPlaylistAppearance = .grid, playerTheme: MusicPlayerAppearance = .starlight,
                colorMode: MusicColorMode = .song, colorPalette: PagePalette = .preset(.sky),
                lockLyric: Bool = true, lyricTranslation: Bool = true, lyricBackground: Bool = true) {
        self.playlistView = playlistView; self.playerTheme = playerTheme
        self.colorMode = colorMode; self.colorPalette = colorPalette; self.lockLyric = lockLyric
        self.lyricTranslation = lyricTranslation; self.lyricBackground = lyricBackground
    }

    private enum CodingKeys: String, CodingKey {
        case playlistView, playerTheme, colorMode, colorPalette, lockLyric, lyricTranslation, lyricBackground
    }
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        playlistView = try values.decode(MusicPlaylistAppearance.self, forKey: .playlistView)
        playerTheme = try values.decode(MusicPlayerAppearance.self, forKey: .playerTheme)
        colorMode = try values.decode(MusicColorMode.self, forKey: .colorMode)
        colorPalette = try values.decode(PagePalette.self, forKey: .colorPalette)
        lockLyric = try values.decode(Bool.self, forKey: .lockLyric)
        lyricTranslation = try values.decode(Bool.self, forKey: .lyricTranslation)
        lyricBackground = try values.decode(Bool.self, forKey: .lyricBackground)
    }

    /// Display only. Never clears parsed lines, rebuilds a queue, seeks or refetches lyrics.
    public func translation(_ text: String, expanded: Bool) -> String? {
        expanded && lyricTranslation && !text.isEmpty ? text : nil
    }
    public func lyricAccessibilityLabel(text: String, translation: String,
                                        romanization: String = "", expanded: Bool) -> String {
        var parts = [text]
        if let translated = self.translation(translation, expanded: expanded) {
            parts.append(translated)
        }
        if expanded && !romanization.isEmpty {
            parts.append(romanization)
        }
        return parts.joined(separator: "\n")
    }
    public func showsLyricBackground(expanded: Bool) -> Bool { expanded && lyricBackground }
    public var translationActionLabel: String { lyricTranslation ? "隐藏翻译歌词" : "显示翻译歌词" }
    public var backgroundActionLabel: String { lyricBackground ? "隐藏歌词背景" : "显示歌词背景" }

    /// Feed the existing shared system-session owner; do not create another
    /// MPNowPlayingInfoCenter writer. Original utils.js:423-440 uses the lyric
    /// as title, never the translation. Keep the song and artist on the second line.
    public func lockScreenMetadata(songTitle: String, songArtist: String, lyric: String?,
                                   isFavorite: Bool) -> MusicLockScreenMetadata {
        let title = songTitle + (isFavorite ? " ♡︎" : "")
        if lockLyric, let lyric, !lyric.isEmpty {
            return .init(title: lyric, artist: songArtist.isEmpty ? title : title + " / " + songArtist,
                         album: "我的曲库")
        }
        return .init(title: title, artist: songArtist, album: "我的曲库")
    }
}

public struct MusicLockScreenMetadata: Equatable, Sendable {
    public let title: String
    public let artist: String
    public let album: String
}

public struct MusicArtworkIdentity: Equatable, Sendable {
    public let songKey: String
    public let artworkID: String
}

#if os(iOS)
import Combine

/// One owner is injected into the music root, settings and player. No singleton,
/// notification bus or another persistence authority.
@MainActor public final class MusicAppearancePreferencesStore: ObservableObject {
    @Published public private(set) var preferences = MusicAppearancePreferences()
    @Published public private(set) var effectivePalette: PagePalette = .preset(.sky)
    @Published public private(set) var persistenceError: String?
    @Published public private(set) var hasLoadError = false
    let nowPlayingArtwork = MusicSystemArtworkState()
    public private(set) var animatesPaletteChanges = false
    private var database: SQLiteDatabase?
    private var cacheDatabase: SQLiteDatabase?
    private var closed = false
    private var pendingColors: [Data: (key: String, palette: PageColorway)] = [:]
    private var pendingLast: PageColorway?
    private var savedLast: PageColorway?
    private var colorWriter: Task<Void, Never>?
    private var cache = MusicSongColorCache()
    private var songKey = ""
    private var artworkID: String?
    private var previewPalette: PagePalette?

    public init(database: SQLiteDatabase? = nil, cacheDatabase: SQLiteDatabase? = nil) {
        self.database = database
        self.cacheDatabase = cacheDatabase
    }
    public func bind(database: SQLiteDatabase, cacheDatabase: SQLiteDatabase) async throws {
        guard self.database == nil || self.database === database, !closed else { return }
        let loadedPreferences: MusicAppearancePreferences
        do {
            loadedPreferences = try await database.snapshot { try MusicAppearanceRepository.loadPreferences($0) }
        } catch {
            hasLoadError = true
            persistenceError = "音乐偏好读取失败"
            throw error
        }
        let loadedColors: MusicSongColorCache
        if cacheDatabase.isAvailable {
            do {
                loadedColors = try await cacheDatabase.snapshot { try MusicAppearanceRepository.loadColors($0) }
            } catch {
                loadedColors = MusicSongColorCache()
                persistenceError = "歌曲配色读取失败"
            }
        } else {
            loadedColors = MusicSongColorCache()
        }
        guard !closed else { return }
        self.database = database
        self.cacheDatabase = cacheDatabase
        cache = loadedColors; savedLast = cache.last
        publishPreferences(loadedPreferences)
    }

    /// Call on foreground if another native preferences owner was used.
    /// A palette read is not a cache touch; matches the reference Map order.
    public func reload() async {
        guard !closed, !hasLoadError, let database else { return }
        do {
            let next = try await database.read { try MusicAppearanceRepository.loadPreferences($0) }
            guard !closed else { return }
            publishPreferences(next); persistenceError = nil
        } catch {
            if !closed {
                hasLoadError = true
                persistenceError = "音乐偏好读取失败"
            }
        }
    }
    private func publishPreferences(_ next: MusicAppearancePreferences) {
        let colorChanged = next.colorMode != preferences.colorMode || next.colorPalette != preferences.colorPalette
        if colorChanged {
            if next.colorMode == .song, !songKey.isEmpty {
                cache.last = cache.color(for: songKey) ?? MusicSongPalette.fallback(for: songKey)
            }
        }
        preferences = next
        publishPalette(animated: false)
    }

    @discardableResult public func set<Value>(_ keyPath: WritableKeyPath<MusicAppearancePreferences, Value>,
                                              _ value: Value) async -> Bool {
        // Rebase a field edit; a stale settings page must not overwrite another
        // page's unrelated native preference. No remote/server write is made.
        await edit { $0[keyPath: keyPath] = value }
    }

    @discardableResult public func selectFixedPalette(_ palette: PagePalette) async -> Bool {
        await edit { $0.colorMode = .fixed; $0.colorPalette = palette }
    }

    public static func encodePalette(_ palette: PagePalette) -> String {
        MusicAppearanceRepository.encodePalette(palette)
    }

    public static func decodePalette(_ text: String) throws -> PagePalette {
        try MusicAppearanceRepository.decodePalette(text)
    }

    public func previewFixedColor(_ rgb: UInt32) {
        guard !hasLoadError else { return }
        previewPalette = .custom(rgb)
        publishPalette(animated: false)
    }

    public func endColorPreview() {
        previewPalette = nil
        publishPalette(animated: false)
    }

    /// Explicit recovery only; never removes the original export or library.
    public func resetPreferences() async {
        guard !closed, !hasLoadError else { return }
        do {
            if let database {
                try await database.transaction { try MusicAppearanceRepository.resetPreferences($0) }
            }
            if !closed { publishPreferences(.init()); persistenceError = nil }
        } catch {
            if !closed { persistenceError = "音乐偏好保存失败" }
        }
    }

    /// Stable song identity, never queue occurrence. Multiple views
    /// of the same current song do not invalidate each other's pending cover.
    /// nil keeps the last color while invalidating the preceding song's cover.
    public func selectSong(_ identity: MusicAppearanceSongIdentity?) {
        let nextKey = identity?.stableKey ?? ""
        guard !songKey.utf16.elementsEqual(nextKey.utf16) else { return }
        artworkID = nil
        songKey = nextKey
        if !songKey.isEmpty {
            cache.last = cache.color(for: songKey) ?? MusicSongPalette.fallback(for: songKey)
        }
        publishPalette(animated: true); persistColors()
    }

    public func beginCover(for identity: MusicAppearanceSongIdentity, artworkID: String,
                           isPlaceholder: Bool = false) -> MusicArtworkIdentity? {
        guard !closed, preferences.colorMode == .song, !isPlaceholder, !artworkID.isEmpty,
              !songKey.isEmpty, songKey == identity.stableKey else { return nil }
        self.artworkID = artworkID
        return .init(songKey: songKey, artworkID: artworkID)
    }
    func accepts(_ identity: MusicArtworkIdentity) -> Bool {
        !closed && preferences.colorMode == .song && songKey == identity.songKey && artworkID == identity.artworkID
    }
    @discardableResult public func applyCover(rgba: [UInt8], identity: MusicArtworkIdentity) -> Bool {
        guard accepts(identity), let found = MusicSongPalette.fromPixels(rgba) else { return false }
        if cache.color(for: songKey) != found { pendingColors[Data(songKey.utf8)] = (songKey, found) }
        cache.insert(found, for: songKey); cache.last = found
        publishPalette(animated: true); persistColors()
        return true
    }

    @discardableResult private func edit(_ change: @escaping @Sendable (inout MusicAppearancePreferences) -> Void) async -> Bool {
        guard !closed, !hasLoadError else { return false }
        persistenceError = nil
        do {
            let next: MusicAppearancePreferences
            if let database {
                next = try await database.transaction { db in
                    var updated = try MusicAppearanceRepository.loadPreferences(db)
                    change(&updated)
                    try MusicAppearanceRepository.savePreferences(updated, db)
                    return updated
                }
            } else {
                var local = preferences; change(&local); next = local
            }
            if !closed { publishPreferences(next); persistenceError = nil; persistColors() }
            return true
        } catch {
            if !closed { persistenceError = "音乐偏好保存失败" }
            return false
        }
    }
    private func publishPalette(animated: Bool) {
        animatesPaletteChanges = animated
        let next = previewPalette ?? (preferences.colorMode == .fixed ? preferences.colorPalette : .preset(cache.last))
        if effectivePalette != next { effectivePalette = next }
    }
    private func persistColors() {
        guard !closed, !hasLoadError else { return }
        if cache.last != savedLast { pendingLast = cache.last }
        // Retain only the latest bounded palette cache, not every sampled cover.
        let retained = Set(cache.colors.map { Data($0[0].utf8) })
        pendingColors = pendingColors.filter { retained.contains($0.key) }
        guard colorWriter == nil, let cacheDatabase, cacheDatabase.isAvailable, pendingLast != nil || !pendingColors.isEmpty else { return }
        colorWriter = Task {
            while pendingLast != nil || !pendingColors.isEmpty {
                let last = pendingLast
                let colors = cache.colors.compactMap { pendingColors[Data($0[0].utf8)] }
                pendingLast = nil; pendingColors.removeAll()
                do {
                    try await cacheDatabase.transaction { db in
                        try MusicAppearanceRepository.saveColors(colors, last: last, db)
                    }
                    if let last { savedLast = last }
                } catch { persistenceError = "歌曲配色保存失败" }
            }
            colorWriter = nil
        }
    }
    public func close() async throws {
        closed = true
        await colorWriter?.value
        if let cacheDatabase, cacheDatabase.isAvailable {
            try await cacheDatabase.flush()
        }
        if let database, database.isAvailable, !hasLoadError {
            try await database.flush()
        }
    }

    public func clearSongPalettes() async throws {
        guard !hasLoadError else { throw SQLiteStorageError.corrupt }
        cache = MusicSongColorCache()
        while let writer = colorWriter {
            pendingColors.removeAll()
            pendingLast = nil
            await writer.value
        }
        pendingColors.removeAll()
        pendingLast = nil
        savedLast = nil
        if let cacheDatabase, cacheDatabase.isAvailable {
            try await cacheDatabase.transaction { try MusicAppearanceRepository.clearColors($0) }
        }
        publishPalette(animated: false)
    }

    public func debugPaletteStats() async throws -> DebugJSONValue {
        let dbCount: Int
        if let cacheDatabase, cacheDatabase.isAvailable {
            dbCount = try await cacheDatabase.read { try MusicAppearanceRepository.colorCount($0) }
        } else {
            dbCount = cache.colors.count
        }
        return .object([
            "entryCount": .int(dbCount),
            "memoryEntryCount": .int(cache.colors.count),
            "pendingWrites": .int(pendingColors.count),
            "maximumEntries": .int(128)
        ])
    }
}
#endif

#if os(iOS)
extension MusicAppearancePreferencesStore {
    public func exportTransferFields() -> (appearance: [String: Any], extras: [String: Any]) {
        let value = preferences
        return (["playlistView": value.playlistView.rawValue, "playerTheme": value.playerTheme.rawValue,
            "colorMode": value.colorMode.rawValue, "colorPalette": Self.encodePalette(value.colorPalette)],
            ["lockLyric": value.lockLyric, "lyricTranslation": value.lyricTranslation, "lyricBackground": value.lyricBackground])
    }
    public func importTransferFields(_ fields: JSONObject.Fields?, extras: JSONObject.Fields?) async throws -> SettingsTransferGroupResult {
        guard fields != nil || extras != nil else { return SettingsTransferGroupResult(domain: "music", group: "appearance") }
        var invalid = 0
        let pvRaw = fields?["playlistView"]
        let ptRaw = fields?["playerTheme"]
        let cmRaw = fields?["colorMode"]
        let cpRaw = fields?["colorPalette"]
        let pv = fields.flatMap { JSONObject.str($0["playlistView"]) }.flatMap(MusicPlaylistAppearance.init(rawValue:))
        let pt = fields.flatMap { JSONObject.str($0["playerTheme"]) }.flatMap(MusicPlayerAppearance.init(rawValue:))
        let cm = fields.flatMap { JSONObject.str($0["colorMode"]) }.flatMap(MusicColorMode.init(rawValue:))
        let cp = fields.flatMap { JSONObject.str($0["colorPalette"]) }.flatMap(MusicAppearanceRepository.parsePalette)
        invalid += [pvRaw != nil && pv == nil, ptRaw != nil && pt == nil, cmRaw != nil && cm == nil, cpRaw != nil && cp == nil].filter { $0 }.count
        let lockRaw = extras?["lockLyric"], transRaw = extras?["lyricTranslation"], bgRaw = extras?["lyricBackground"]
        let lockLyric = extras.flatMap { JSONObject.bool($0["lockLyric"]) }
        let lyricTrans = extras.flatMap { JSONObject.bool($0["lyricTranslation"]) }
        let lyricBg = extras.flatMap { JSONObject.bool($0["lyricBackground"]) }
        invalid += [lockRaw, transRaw, bgRaw].filter { $0 != nil }.count - [lockLyric, lyricTrans, lyricBg].filter { $0 != nil }.count
        let before = preferences
        var after = before
        if let pv { after.playlistView = pv }; if let pt { after.playerTheme = pt }
        if let cm { after.colorMode = cm }; if let cp { after.colorPalette = cp }
        if let lockLyric { after.lockLyric = lockLyric }; if let lyricTrans { after.lyricTranslation = lyricTrans }
        if let lyricBg { after.lyricBackground = lyricBg }
        guard after != before else { return SettingsTransferGroupResult(domain: "music", group: "appearance", unchanged: invalid == 0 ? 1 : 0, unadopted: invalid) }
        try await importPreferences { $0 = after }
        return SettingsTransferGroupResult(domain: "music", group: "appearance", applied: 1, unadopted: invalid, touched: true)
    }
    private func importPreferences(_ change: @escaping @Sendable (inout MusicAppearancePreferences) -> Void) async throws {
        guard !closed else { throw SQLiteStorageError.closed }
        guard !hasLoadError else { throw SQLiteStorageError.corrupt }
        let next: MusicAppearancePreferences
        if let database {
            next = try await database.transaction { db in
                var value = try MusicAppearanceRepository.loadPreferences(db)
                change(&value)
                try MusicAppearanceRepository.savePreferences(value, db)
                return value
            }
        } else { var value = preferences; change(&value); next = value }
        guard next != preferences else { return }
        publishPreferences(next); persistenceError = nil; persistColors()
    }
}
#endif

public struct MusicAppearanceSongIdentity: Equatable, Sendable {
    public let stableKey: String
    public init(songID: String) { stableKey = songID }
    public init(track: MusicSong) { stableKey = track.songID }
}

#if os(iOS)
struct MusicSystemArtwork: Equatable {
    let identity: MusicArtworkIdentity
    let data: Data
    func matches(_ track: MusicSong) -> Bool { identity.songKey == track.songID }
}

@MainActor
final class MusicSystemArtworkState: ObservableObject {
    @Published private(set) var displayedArtwork: MusicSystemArtwork?
    @Published private(set) var systemArtworkTarget: MusicArtworkIdentity?
    @Published private(set) var systemArtworkEnabled = true
    func select(_ track: MusicSong) {
        let identity = MusicArtworkIdentity(songKey: track.songID, artworkID: track.coverURL?.absoluteString ?? "")
        if systemArtworkTarget != identity {
            systemArtworkTarget = identity
            displayedArtwork = nil
        }
        setEnabled(true)
    }
    func setEnabled(_ enabled: Bool) {
        systemArtworkEnabled = enabled
        if !enabled { displayedArtwork = nil }
    }
    func accepts(_ identity: MusicArtworkIdentity) -> Bool { systemArtworkEnabled && systemArtworkTarget == identity }
    @discardableResult func apply(_ data: Data, identity: MusicArtworkIdentity) -> Bool {
        guard accepts(identity) else { return false }
        displayedArtwork = .init(identity: identity, data: data)
        return true
    }
}
#endif
