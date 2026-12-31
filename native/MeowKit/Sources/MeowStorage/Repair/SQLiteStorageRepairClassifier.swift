import Foundation

enum SQLiteStorageRepairClassifier {
    private static let musicKeywords: Set<String> = [
        "music", "song", "songs", "track", "tracks", "playlist", "playlists",
        "lyric", "lyrics", "audio", "chorus", "singer", "artist", "album",
        "netease", "kugou", "kuwo", "qqmusic", "migu", "lx", "fm"
    ]

    private static let filmKeywords: Set<String> = [
        "film", "video", "videos", "movie", "movies", "tv", "drama",
        "episode", "episodes", "cat", "catvod", "tmdb", "douban", "danmaku",
        "pan", "quark", "uc", "aliyun", "aliyundrive", "baidu", "pikpak",
        "vod", "cinema", "subtitle", "mpv", "ksplayer", "aether"
    ]

    private static let novelKeywords: Set<String> = [
        "novel", "book", "books", "bookshelf", "chapter", "chapters",
        "reader", "legado", "booksource", "toc", "purify"
    ]

    private static let commonKeywords: Set<String> = [
        "app", "setting", "settings", "config", "preference", "preferences",
        "theme", "appearance", "window", "shortcut", "shortcuts", "hotkey",
        "sync", "search", "volume", "cache", "image", "images", "artwork",
        "cover", "storage", "sqlite", "meowfilm"
    ]

    private static let commonExactTables: Set<String> = [
        "storage_identity", "owner_revisions", "playback_volume",
        "images", "search_history", "file_grants"
    ]

    static func classifyPath(_ relativePath: String) -> SQLiteStorageRepairCategory {
        let normalized = relativePath
            .replacingOccurrences(of: "\\", with: "/")
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))

        if normalized == "resources-v1/music-audio"
            || normalized.hasPrefix("resources-v1/music-audio/")
            || normalized == "music"
            || normalized.hasPrefix("music/") {
            return .music
        }
        if normalized == "resources-v1/film-video"
            || normalized.hasPrefix("resources-v1/film-video/")
            || normalized == "cat"
            || normalized.hasPrefix("cat/") {
            return .film
        }
        if normalized == "resources-v1/artwork" || normalized.hasPrefix("resources-v1/artwork/") {
            return .common
        }
        if normalized == "storage-v1/meowfilm-data.sqlite3" || normalized == "storage-v1/meowfilm-cache.sqlite3" {
            return .common
        }

        let stripped: String
        if normalized.hasPrefix("storage-v1/") {
            stripped = String(normalized.dropFirst("storage-v1/".count))
        } else if normalized.hasPrefix("resources-v1/") {
            stripped = String(normalized.dropFirst("resources-v1/".count))
        } else {
            stripped = normalized
        }
        return classifyTokens(tokenize(stripped))
    }

    static func classifyTable(_ tableName: String) -> SQLiteStorageRepairCategory {
        if let exact = classifyTablePrefix(tableName) {
            return exact
        }
        return classifyTokens(tokenize(tableName))
    }

    static func classifyColumn(table: String, column: String) -> SQLiteStorageRepairCategory {
        let tableCategory = classifyTable(table)
        if tableCategory != .unknown {
            return tableCategory
        }
        var tokens = tokenize(table)
        tokens.append(contentsOf: tokenize(column))
        return classifyTokens(tokens)
    }

    private static func classifyTablePrefix(_ tableName: String) -> SQLiteStorageRepairCategory? {
        var norm = tableName.lowercased()
        let leadingPrefixes = ["ios_", "windows_", "cached_"]
        var strippedAny = true
        while strippedAny {
            strippedAny = false
            for prefix in leadingPrefixes where norm.hasPrefix(prefix) {
                norm = String(norm.dropFirst(prefix.count))
                strippedAny = true
            }
        }

        if norm == "music" || norm.hasPrefix("music_") {
            return .music
        }
        if norm.hasPrefix("film_")
            || norm.hasPrefix("cat_")
            || norm.hasPrefix("tmdb_")
            || norm.hasPrefix("douban_")
            || norm.hasPrefix("pan_")
            || norm.hasPrefix("metadata_cache_") {
            return .film
        }
        if norm.hasPrefix("novel_")
            || norm.hasPrefix("source_private_")
            || norm.hasPrefix("source_reader_") {
            return .novel
        }
        if commonExactTables.contains(norm)
            || norm.hasPrefix("app_")
            || norm.hasPrefix("sync_") {
            return .common
        }
        return nil
    }

    private static func classifyTokens(_ tokens: [String]) -> SQLiteStorageRepairCategory {
        let set = Set(tokens)
        if !set.isDisjoint(with: musicKeywords) { return .music }
        if !set.isDisjoint(with: filmKeywords) { return .film }
        if !set.isDisjoint(with: novelKeywords) { return .novel }
        if !set.isDisjoint(with: commonKeywords) { return .common }
        return .unknown
    }

    static func tokenize(_ raw: String) -> [String] {
        var result: [String] = []
        let scalars = Array(raw.unicodeScalars)
        var current: [UnicodeScalar] = []

        func flush() {
            guard !current.isEmpty else { return }
            result.append(String(String.UnicodeScalarView(current)).lowercased())
            current.removeAll(keepingCapacity: true)
        }

        func isSeparator(_ s: UnicodeScalar) -> Bool {
            s == "_" || s == "-" || s == "." || s == "/" || s == "\\" || CharacterSet.whitespacesAndNewlines.contains(s)
        }

        func isUpper(_ s: UnicodeScalar) -> Bool {
            CharacterSet.uppercaseLetters.contains(s)
        }

        func isLower(_ s: UnicodeScalar) -> Bool {
            CharacterSet.lowercaseLetters.contains(s)
        }

        for index in scalars.indices {
            let scalar = scalars[index]
            if isSeparator(scalar) {
                flush()
                continue
            }
            if !current.isEmpty && isUpper(scalar) {
                let prev = current[current.count - 1]
                let nextIsLower = (index + 1 < scalars.count) && isLower(scalars[index + 1])
                if isLower(prev) || (isUpper(prev) && nextIsLower) {
                    flush()
                }
            }
            current.append(scalar)
        }
        flush()
        return result
    }
}
