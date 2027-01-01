// SPDX-License-Identifier: Apache-2.0
// Native generic text timing adapted from iWebPlus lyric-timing.js.
import Foundation
import MeowDebug
import MeowMusicPlatform

public actor MusicLyricService {
    private let platformCatalog: MusicPlatformCatalog
    private let scripts: NativeMusicScriptService
    private let presentationCache: MusicNativePresentationCache
    private let songs: MusicSongService
    private let preferences: MusicPreferencesService
    private struct AutomaticRead {
        let policy: MusicLyricPolicy
        let access: MusicQueueAuthorization
        var consumer: MusicQueueAuthorization
        let task: Task<MusicLyricsResult, Error>
    }
    private var pending: [String: AutomaticRead] = [:]
    private var activeReads: Set<Task<MusicLyricsResult, Error>> = []
    private var inspections: Set<Task<[MusicLyricsResult], Error>> = []
    private var closed = false

    public init(platformCatalog: MusicPlatformCatalog, scripts: NativeMusicScriptService,
                presentationCache: MusicNativePresentationCache, songs: MusicSongService,
                preferences: MusicPreferencesService) {
        self.platformCatalog = platformCatalog
        self.scripts = scripts
        self.presentationCache = presentationCache
        self.songs = songs
        self.preferences = preferences
    }

    public func lyrics(songID: String, occurrenceID: String, activeSourceKey: String, consumer: MusicQueueAuthorization) async throws -> MusicLyricsResult {
        guard !closed else { throw MusicServiceError.closed }
        guard try preferences.playbackPreferencesSync().lyricsEnabled else {
            return .init(songID: songID, occurrenceID: occurrenceID, state: .disabled)
        }
        try consumer.check()
        let song = try songs.readSongSync(songID)
        let policy = try MusicLyricPolicy(order: preferences.metadataPreferencesSync().lyricPriorityOrder,
                                          origin: song.sources.first { $0.sourceKey == activeSourceKey }?.platform)
        let read: AutomaticRead
        if var current = pending[songID], current.access.isActive, current.policy == policy {
            current.consumer = consumer
            pending[songID] = current
            read = current
        } else {
            pending[songID]?.access.revoke()
            let access = MusicQueueAuthorization()
            let task = Task {
                try await automaticLyrics(song: song, activeSourceKey: activeSourceKey, policy: policy, access: access)
            }
            activeReads.insert(task)
            read = AutomaticRead(policy: policy, access: access, consumer: consumer, task: task)
            pending[songID] = read
        }
        let outcome = await read.task.result
        activeReads.remove(read.task)
        if pending[songID]?.access === read.access { pending[songID] = nil }
        await presentationCache.finishAutomaticRead(songID: songID, authorization: read.access)
        try consumer.check()
        var result = try outcome.get()
        try read.access.check()
        result.occurrenceID = occurrenceID
        return result
    }

    private func automaticLyrics(song: MusicSong, activeSourceKey: String, policy: MusicLyricPolicy,
                                 access: MusicQueueAuthorization) async throws -> MusicLyricsResult {
        let songID = song.songID
        if let cached = try await presentationCache.lyrics(songID: songID, authorization: access, policy: policy) {
            return cached
        }
        let matches = try await discover(song: song, activeSourceKey: activeSourceKey, order: policy.order, automatic: true, access: access)
        try access.check()
        guard let match = matches.first else { return MusicLyricsResult(songID: songID, state: .none) }
        try await presentationCache.storeLyrics(match, authorization: access, policy: policy)
        return match
    }

    public func candidates(songID: String, occurrenceID: String, activeSourceKey: String?, query: String?, access: MusicQueueAuthorization) async throws -> [MusicLyricsResult] {
        guard !closed else { throw MusicServiceError.closed }
        let song = try songs.readSongSync(songID)
        let order = try preferences.metadataPreferencesSync().lyricPriorityOrder
        let task = Task {
            try await discover(song: song, activeSourceKey: activeSourceKey, order: order,
                               automatic: false, query: query, access: access)
        }
        inspections.insert(task)
        defer { inspections.remove(task) }
        return try await task.value.map { match in
            var value = match
            value.occurrenceID = occurrenceID
            return value
        }
    }

    private struct Request: Sendable {
        let platform: MusicPlatformID
        let source: MusicSongSource
        let script: MusicScriptDeclaration?
        var title: String?
    }

    private func discover(song: MusicSong, activeSourceKey: String?, order: [MusicLyricPriority],
                          automatic: Bool, query: String? = nil,
                          access: MusicQueueAuthorization) async throws -> [MusicLyricsResult] {
        let songID = song.songID
        let origin = song.sources.first { $0.sourceKey == activeSourceKey }?.platform
        func mayStart() -> Bool {
            guard !closed, access.isActive else { return false }
            return !automatic || (pending[songID]?.access === access && pending[songID]?.consumer.isActive == true)
        }
        var requests: [Request] = []
        if let query {
            let platforms = try await preferences.searchPreferences().preferences.songs.platforms
            guard mayStart() else { throw CancellationError() }
            requests = await withTaskGroup(of: [Request].self) { group in
                for platform in platforms {
                    group.addTask { [platformCatalog] in
                        do {
                            let page = try await platformCatalog.search(platform: platform, query: query, page: 1, limit: 6)
                            return page.items.prefix(6).compactMap { item in
                                guard let source = item.sources.first(where: { $0.platform == platform.rawValue }) else { return nil }
                                return Request(platform: platform, source: source, script: nil,
                                               title: item.title + " · " + item.artistText)
                            }
                        } catch {
                            DebugRuntime.logError(.musicPlayback, sub: "lyrics", event: "search.failed", error: error)
                            return []
                        }
                    }
                }
                var result = [Request]()
                for await batch in group { result += batch }
                var seen = Set<String>()
                return result.filter { seen.insert($0.source.sourceKey).inserted }
            }
        } else {
            requests = song.sources.compactMap { source in
                MusicPlatformID(rawValue: source.platform).map { Request(platform: $0, source: source, script: nil) }
            }
            if automatic, order.first == .origin, let origin, mayStart() {
                let preferred = requests.filter { $0.platform.rawValue == origin }.sorted {
                    $0.source.sourceKey == activeSourceKey && $1.source.sourceKey != activeSourceKey
                }
                for row in preferred where mayStart() {
                    if let match = try await fetch(song: song, platform: row.platform, source: row.source, script: nil) {
                        return [match]
                    }
                }
                requests.removeAll { $0.platform.rawValue == origin }
            }
            if mayStart() {
                do {
                    let declarations = try await scripts.sources()
                    for source in song.sources {
                        guard let platform = MusicPlatformID(rawValue: source.platform) else { continue }
                        for script in declarations where script.item.enabled && [.idle, .starting, .ready].contains(script.item.state)
                            && script.capabilities.contains(where: { $0.siteID == source.platform && $0.actions.contains("lyric") }) {
                            requests.append(Request(platform: platform, source: source, script: script))
                        }
                    }
                } catch { DebugRuntime.logError(.musicPlayback, sub: "lyrics", event: "scripts.failed", error: error) }
            }
        }

        var matches = [(index: Int, value: MusicLyricsResult, score: Int)]()
        let jobs = requests
        await withTaskGroup(of: (Int, MusicLyricsResult?).self) { group in
            var cursor = 0, running = 0
            while true {
                while cursor < jobs.count && running < 4 && mayStart() {
                    let index = cursor, row = jobs[index]
                    cursor += 1
                    running += 1
                    group.addTask {
                        do {
                            var result = try await self.fetch(song: song, platform: row.platform, source: row.source, script: row.script)
                            if let title = row.title { result?.providerLabel = row.platform.title + " · " + title }
                            return (index, result)
                        } catch {
                            DebugRuntime.logError(.musicPlayback, sub: "lyrics", event: "read.failed", error: error)
                            return (index, nil)
                        }
                    }
                }
                guard let (index, result) = await group.next() else { break }
                running -= 1
                if let result {
                    let score = order.reduce(0) { partial, item in
                        let hit = switch item {
                        case .karaoke: result.hasKaraoke
                        case .translation: result.lines.contains { !$0.translation.isEmpty }
                        case .romanization: result.lines.contains { !$0.romanization.isEmpty }
                        case .origin: jobs[index].platform.rawValue == origin
                        }
                        return partial * 2 + (hit ? 1 : 0)
                    }
                    matches.append((index, result, score))
                }
            }
        }
        return matches.sorted { $0.score == $1.score ? $0.index < $1.index : $0.score > $1.score }.map(\.value)
    }

    private func fetch(song: MusicSong, platform: MusicPlatformID, source: MusicSongSource,
                       script: MusicScriptDeclaration?) async throws -> MusicLyricsResult? {
        do {
            let raw: MusicLyricsResult
            let key: String
            let label: String
            if let script {
                raw = try await scripts.lyrics(source: script, songSource: source)
                key = "script:\(script.item.id.utf8.count):\(script.item.id):\(source.sourceKey)"
                label = "\(script.item.name) · \(platform.title)"
            } else {
                raw = try await platformCatalog.lyrics(source)
                key = source.sourceKey
                label = platform.title
            }
            let lines = try MusicLyricParser.parse(raw, duration: song.durationSeconds)
            guard !lines.isEmpty else { return nil }
            return MusicLyricsResult(songID: song.songID, sourceKey: key, providerLabel: label, lines: lines)
        } catch {
            let failure = MusicServiceError.sanitized(error)
            guard script != nil || MusicSourceFailureClassifier.mayTryAnother(failure)
                    || MusicSourceFailureClassifier.isContentFailure(failure)
                    || failure.isAuthenticationFailure || failure == .verificationRequired
                    || [.invalidLyricResponse, .lyricFetchFailed, .lyricTimeout].contains(failure) else { throw error }
            DebugRuntime.logError(.musicPlayback, sub: "lyrics", event: script == nil ? "official.failed" : "script.failed", error: error)
            return nil
        }
    }

    public func select(_ result: MusicLyricsResult, access: MusicQueueAuthorization) async throws {
        guard !closed else { throw MusicServiceError.closed }
        try await presentationCache.storeLyrics(result, authorization: access, policy: nil)
    }

    public func close() async {
        closed = true
        let reads = activeReads
        let candidates = inspections
        for read in reads { _ = await read.result }
        for task in candidates { _ = await task.result }
    }
}

enum MusicLyricParser {
    struct Match {
        let values: [String]
        let range: NSRange
        subscript(_ i: Int) -> String { i < values.count ? values[i] : "" }
    }
    private static let xmlStartRegex = try! NSRegularExpression(pattern: #"^\s*<"#)
    private static let lyricContentAttrRegex = try! NSRegularExpression(pattern: #"\bLyricContent\s*=\s*(["'])([\s\S]*?)\1"#)
    private static let xmlEntityRegex = try! NSRegularExpression(pattern: #"&(amp|lt|gt|quot|apos|#\d+|#[xX][\da-fA-F]+);"#)
    private static let timedRegex = try! NSRegularExpression(pattern: #"\[(?:\d{1,3}:\d{2}(?:\.\d{1,3})?|\d+,\d+)\]"#)
    private static let offsetRegex = try! NSRegularExpression(pattern: #"\[offset:([+-]?\d+)\]"#, options: [.caseInsensitive])
    private static let yrcLineRegex = try! NSRegularExpression(pattern: #"^\[(\d+),(\d+)\](.*)$"#)
    private static let yrcWordPrefixRegex = try! NSRegularExpression(pattern: #"^\(\d+,\d+,\d+\)"#)
    private static let qrcWordSuffixRegex = try! NSRegularExpression(pattern: #"\(\d+,\d+\)$"#)
    private static let qrcWordRegex = try! NSRegularExpression(pattern: #"(.*?)\((\d+),(\d+)\)"#)
    private static let yrcWordRegex = try! NSRegularExpression(pattern: #"\((\d+),(\d+),\d+\)(.*?)(?=\(\d+,\d+,\d+\)|$)"#)
    private static let lrcLineRegex = try! NSRegularExpression(pattern: #"^((?:\[\d{1,3}:\d{2}(?:\.\d{1,3})?\])+)(.*)$"#)
    private static let lrcTagRegex = try! NSRegularExpression(pattern: #"\[(\d{1,3}):(\d{2}(?:\.\d{1,3})?)\]"#)
    private static let lrcWordMarkerRegex = try! NSRegularExpression(pattern: #"(?:\[\[(\d{1,3}):(\d{2}(?:\.\d{1,3})?)\]\]|<(\d{1,3}):(\d{2}(?:\.\d{1,3})?)>)"#)

    static func matches(_ re: NSRegularExpression, _ value: String) -> [Match] {
        let ns = value as NSString
        return re.matches(in: value, range: NSRange(location: 0, length: ns.length)).map { match in
            .init(values: (0..<match.numberOfRanges).map { match.range(at: $0).location == NSNotFound ? "" : ns.substring(with: match.range(at: $0)) }, range: match.range)
        }
    }
    private static func unwrapXML(_ value: String) -> String? {
        let ns = value as NSString
        guard xmlStartRegex.firstMatch(in: value, range: NSRange(location: 0, length: ns.length)) != nil else {
            return value
        }
        let attributes = matches(lyricContentAttrRegex, value)
        guard attributes.count == 1 else { return nil }
        return unescapeXMLEntities(attributes[0][2])
    }
    private static func unescapeXMLEntities(_ value: String) -> String {
        let ns = value as NSString
        let found = xmlEntityRegex.matches(in: value, range: NSRange(location: 0, length: ns.length))
        guard !found.isEmpty else { return value }
        var result = ""
        result.reserveCapacity(value.count)
        var cursor = 0
        for match in found {
            if match.range.location > cursor {
                result += ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            }
            let name = ns.substring(with: match.range(at: 1))
            if name.hasPrefix("#") {
                let hex = name.hasPrefix("#x") || name.hasPrefix("#X")
                let digits = String(name.dropFirst(hex ? 2 : 1))
                if let code = UInt32(digits, radix: hex ? 16 : 10),
                   code > 0, code <= 0x10FFFF, !(0xD800...0xDFFF).contains(code),
                   let scalar = UnicodeScalar(code) {
                    result.append(Character(scalar))
                } else {
                    result += ns.substring(with: match.range)
                }
            } else {
                switch name {
                case "amp": result.append("&")
                case "lt": result.append("<")
                case "gt": result.append(">")
                case "quot": result.append("\"")
                default: result.append("'")
                }
            }
            cursor = NSMaxRange(match.range)
        }
        if cursor < ns.length {
            result += ns.substring(from: cursor)
        }
        return result
    }
    static func timed(_ text: String) -> Bool {
        guard let unwrapped = unwrapXML(text) else { return false }
        let ns = unwrapped as NSString
        return timedRegex.firstMatch(in: unwrapped, range: NSRange(location: 0, length: ns.length)) != nil
    }
    static func clock(_ minute: String, _ second: String) -> Double { (Double(minute) ?? 0) * 60 + (Double(second) ?? 0) }
    static func parse(_ raw: MusicLyricsResult, duration: Double = 0) throws -> [MusicLyricLine] {
        return try lines(raw.text, translation: raw.translation, romanization: raw.romanization, duration: duration)
    }
    struct Word { var time: Double; var duration: Double?; let text: String }
    struct Line { var time: Double; var end: Double?; let text: String; var words: [Word]; let ordinal: Int }
    static func lines(_ raw: String, translation: String = "", romanization: String = "", duration: Double = 0) throws -> [MusicLyricLine] {
        guard let input = unwrapXML(raw) else { return [] }
        let rawOffset = (matches(offsetRegex, input).first.flatMap { Double($0[1]) } ?? 0) / 1000
        let offset = (rawOffset.isFinite && abs(rawOffset) <= 9_007_199_254_740) ? rawOffset : 0
        var output: [Line] = []
        for row in input.components(separatedBy: .newlines) {
            let text = row.trimmingCharacters(in: .whitespacesAndNewlines)
            if let head = matches(yrcLineRegex, text).first {
                let time = (Double(head[1]) ?? 0) / 1000, end = time + (Double(head[2]) ?? 0) / 1000, content = head[3]
                let contentRange = NSRange(location: 0, length: (content as NSString).length)
                let qrc = yrcWordPrefixRegex.firstMatch(in: content, range: contentRange) == nil &&
                    qrcWordSuffixRegex.firstMatch(in: content, range: contentRange) != nil
                let words: [Word]
                if qrc {
                    words = matches(qrcWordRegex, content).filter { !$0[1].isEmpty }.map {
                        .init(time: (Double($0[2]) ?? 0) / 1000 + offset, duration: (Double($0[3]) ?? 0) / 1000, text: $0[1])
                    }
                } else {
                    words = matches(yrcWordRegex, content).filter { !$0[3].isEmpty }.map {
                        .init(time: (Double($0[1]) ?? 0) / 1000 + offset, duration: (Double($0[2]) ?? 0) / 1000, text: $0[3])
                    }
                }
                let plain = words.isEmpty ? content.trimmingCharacters(in: .whitespaces) : words.map(\.text).joined()
                if !plain.isEmpty { output.append(.init(time: time + offset, end: end + offset, text: plain, words: words, ordinal: output.count)) }
            } else if let head = matches(lrcLineRegex, text).first {
                let content = head[2].trimmingCharacters(in: .whitespaces), ns = content as NSString
                if content.isEmpty { continue }
                for tag in matches(lrcTagRegex, head[1]) {
                    let time = clock(tag[1], tag[2])
                    let markers = matches(lrcWordMarkerRegex, content)
                    var words: [Word] = [], end: Double?
                    if let first = markers.first {
                        let before = ns.substring(to: first.range.location)
                        let relative = !first[1].isEmpty && clock(first[1], first[2]) < time - 1
                        let stamps = markers.map {
                            clock($0[1].isEmpty ? $0[3] : $0[1], $0[2].isEmpty ? $0[4] : $0[2]) + (relative ? time : 0) + offset
                        }
                        if !before.isEmpty {
                            words.append(.init(time: time + offset, duration: max(0, stamps[0] - time - offset), text: before))
                        }
                        for (i, marker) in markers.enumerated() {
                            let from = NSMaxRange(marker.range), to = i + 1 < markers.count ? markers[i + 1].range.location : ns.length
                            let word = ns.substring(with: NSRange(location: from, length: to - from))
                            if !word.isEmpty {
                                let length: Double? = i + 1 < stamps.count ? max(0, stamps[i + 1] - stamps[i]) : nil
                                words.append(.init(time: stamps[i], duration: length, text: word))
                            } else if i + 1 == markers.count { end = stamps[i] }
                        }
                    }
                    let plain = markers.isEmpty ? content : words.map(\.text).joined()
                    if !plain.isEmpty { output.append(.init(time: time + offset, end: end, text: plain, words: words, ordinal: output.count)) }
                }
            }
        }
        output.removeAll { !$0.time.isFinite || abs($0.time) > 9_007_199_254_740 }
        output.sort { $0.time == $1.time ? $0.ordinal < $1.ordinal : $0.time < $1.time }
        var translated: [Int64: [String]] = [:]
        if !translation.isEmpty {
            for line in try lines(translation) {
                let key = Int64((line.time * 1000).rounded())
                if !(translated[key] ?? []).contains(line.text) { translated[key, default: []].append(line.text) }
            }
        }
        var romanized: [Int64: [String]] = [:]
        if !romanization.isEmpty {
            for line in try lines(romanization) {
                let key = Int64((line.time * 1000).rounded())
                if !(romanized[key] ?? []).contains(line.text) { romanized[key, default: []].append(line.text) }
            }
        }
        var result: [MusicLyricLine] = []
        var nextPosition = 0
        for row in output {
            while nextPosition < output.count && output[nextPosition].time <= row.time { nextPosition += 1 }
            let next = nextPosition < output.count ? output[nextPosition].time : nil
            guard row.time.isFinite && abs(row.time) <= 9_007_199_254_740 else { continue }
            let time = max(0, row.time)
            let candidateEnd = row.end.flatMap { $0.isFinite ? $0 : nil }
                ?? next.flatMap { $0.isFinite ? $0 : nil }
                ?? (duration.isFinite && duration > time ? duration : time)
            let end = candidateEnd.isFinite ? max(time, candidateEnd) : time
            var words: [MusicLyricWord] = []
            for (j, word) in row.words.enumerated() {
                guard word.time.isFinite && abs(word.time) <= 9_007_199_254_740 else { continue }
                let wordTime = max(0, word.time)
                let boundary = j + 1 < row.words.count ? row.words[j + 1].time : row.end ?? next
                let rawLength: Double
                if let explicit = word.duration, explicit.isFinite {
                    rawLength = max(0, explicit)
                } else if let boundary, boundary.isFinite {
                    rawLength = max(0, boundary - wordTime)
                } else {
                    rawLength = 0
                }
                let length = rawLength.isFinite ? max(0, rawLength) : 0
                words.append(.init(time: wordTime, duration: length, text: word.text))
            }
            let timeKey = Int64((time * 1000).rounded())
            let texts = (translated[timeKey] ?? []).filter { $0 != row.text }
            let romaTexts = (romanized[timeKey] ?? []).filter { $0 != row.text }
            result.append(.init(index: result.count, time: time, end: end, text: row.text,
                translation: texts.joined(separator: "\n"),
                romanization: romaTexts.joined(separator: "\n"),
                words: words))
        }
        return result
    }
}
