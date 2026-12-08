// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import MeowRuntime
import MeowJSON
import MeowStorage

public enum MusicWireCodec {
    private static let maximumExpandedIntegerBytes = 8 * 1024 * 1024
    public static func quote(_ value: String) -> String {
        var out = "\""
        for c in value.unicodeScalars {
            switch c.value {
            case 34: out += "\\\""
            case 92: out += "\\\\"
            case 8: out += "\\b"
            case 9: out += "\\t"
            case 10: out += "\\n"
            case 12: out += "\\f"
            case 13: out += "\\r"
            case 0..<32: out += String(format: "\\u%04x", c.value)
            default: out.unicodeScalars.append(c)
            }
        }
        return out + "\""
    }

    private static func indexKey(_ key: String) -> UInt32? {
        guard let n = UInt32(key), n != UInt32.max, String(n).utf8.elementsEqual(key.utf8) else { return nil }
        return n
    }

    private static func enumerateFields(_ fields: [SQLiteTreeField]) -> [SQLiteTreeField] {
        let indices = fields.compactMap { row -> (UInt32, SQLiteTreeField)? in
            guard let n = indexKey(row.name) else { return nil }
            return (n, row)
        }.sorted { $0.0 < $1.0 }.map(\.1)
        return indices + fields.filter { indexKey($0.name) == nil }
    }

    public static func encodeTreeString(_ value: SQLiteTreeValue) -> String {
        switch value {
        case .null: return "null"
        case .boolean(let v): return v ? "true" : "false"
        case .text(let v): return quote(v)
        case .exactNumber(let token): return token
        case .number(let v):
            if v == 0 { return "0" }
            if v.rounded() == v && abs(v) <= 9_007_199_254_740_991 { return String(Int64(v)) }
            var s = String(v).replacingOccurrences(of: "e-0", with: "e-").replacingOccurrences(of: "e+0", with: "e+")
            if abs(v) >= 0.000001 && abs(v) < 1, s.contains("e"),
               let d = Decimal(string: s, locale: Locale(identifier: "en_US_POSIX")) {
                s = NSDecimalNumber(decimal: d).stringValue
            }
            return s.replacingOccurrences(of: ".0e", with: "e")
        case .array(let v):
            return "[" + v.map(encodeTreeString).joined(separator: ",") + "]"
        case .object(let v):
            return "{" + enumerateFields(v).map { quote($0.name) + ":" + encodeTreeString($0.value) }.joined(separator: ",") + "}"
        }
    }

    public static func encodeTree(_ value: SQLiteTreeValue) -> Data {
        Data(encodeTreeString(value).utf8)
    }

    public static func canonicalStrings(_ values: [String]) -> String {
        "[" + values.map(quote).joined(separator: ",") + "]"
    }

    public static func toRuntimeValue(_ value: SQLiteTreeValue) throws -> RuntimeValue {
        switch value {
        case .null: return .null
        case .boolean(let flag): return .bool(flag)
        case .number(let num):
            guard num.isFinite else { throw MusicServiceError.corruptStorage }
            return .number(num)
        case .exactNumber(let token):
            return try RuntimeJSON.decode(Data(token.utf8))
        case .text(let text): return .string(text)
        case .array(let items): return .array(try items.map(toRuntimeValue))
        case .object(let fields):
            var result: RuntimeObject = [:]
            for field in fields { result[field.name] = try toRuntimeValue(field.value) }
            return .object(result)
        }
    }

    // MARK: - Field Helpers on SQLiteTreeValue

    public static func field(_ name: String, in value: SQLiteTreeValue) -> SQLiteTreeValue? {
        guard case .object(let fields) = value else { return nil }
        return fields.first(where: { $0.name.utf8.elementsEqual(name.utf8) })?.value
    }

    public static func stringValue(_ value: SQLiteTreeValue?) -> String {
        if case .text(let s)? = value { return s }
        return ""
    }

    public static func numberValue(_ value: SQLiteTreeValue?) -> Double {
        guard let value else { return 0 }
        switch value {
        case .number(let v): return v
        case .exactNumber: return .nan
        case .text(let s):
            if let n = Double(s), n.isFinite { return n }
            return 0
        default: return 0
        }
    }

    public static func exactID(_ value: SQLiteTreeValue?) -> String {
        guard let value else { return "" }
        switch value {
        case .text(let s): return s
        case .number(let v):
            if v >= 0 && v <= 9_007_199_254_740_991 && v.rounded() == v, let intVal = Int(exactly: v) {
                return String(intVal)
            }
            return ""
        case .exactNumber(let token):
            return exactIntegerID(token) ?? ""
        default: return ""
        }
    }

    private static func exactIntegerID(_ token: String) -> String? {
        let negative = token.hasPrefix("-")
        let unsigned = negative ? token.dropFirst() : token[...]
        let parts = unsigned.split(whereSeparator: { $0 == "e" || $0 == "E" })
        let mantissa = parts[0]
        let fraction = mantissa.firstIndex(of: ".").map { mantissa.distance(from: mantissa.index(after: $0), to: mantissa.endIndex) } ?? 0
        let digits = mantissa.filter { $0 != "." }.drop(while: { $0 == "0" })
        if digits.isEmpty { return "0" }
        guard !negative, let exponent = parts.count == 2 ? Int(parts[1]) : 0 else { return nil }
        let (shift, overflow) = exponent.subtractingReportingOverflow(fraction)
        guard !overflow else { return nil }
        if shift >= 0 {
            guard digits.count <= maximumExpandedIntegerBytes, shift <= maximumExpandedIntegerBytes - digits.count else { return nil }
            return String(digits) + String(repeating: "0", count: shift)
        }
        guard shift > -digits.count, digits.suffix(-shift).allSatisfy({ $0 == "0" }) else { return nil }
        return String(digits.dropLast(-shift))
    }

    public static func decodeTree(_ data: Data) throws -> SQLiteTreeValue { fromRuntimeValue(try RuntimeJSON.decode(data)) }
    public static func fromRuntimeValue(_ value: RuntimeValue) -> SQLiteTreeValue {
        switch value {
        case .null: return .null
        case .bool(let flag): return .boolean(flag)
        case .number(let number): return .number(number)
        case .exactNumber(let number): return .exactNumber(number.literal)
        case .string(let text): return .text(text)
        case .array(let rows): return .array(rows.map(fromRuntimeValue))
        case .object(let fields): return .object(fields.map { SQLiteTreeField($0.key, fromRuntimeValue($0.value)) })
        }
    }
    public static func song(_ value: RuntimeValue, sourcePosition: Int? = nil) throws -> MusicSong {
        let sources = try value[music: "sources"].musicArray.map { row in
            try source(fromExternalInfo: fromRuntimeValue(row[music: "musicInfo"]),
                       platformOverride: row[music: "source"].musicText,
                       extraSourceFields: row.objectValue?.filter { !["source", "sourceKey", "musicInfo"].contains($0.key) }
                        .map { SQLiteTreeField($0.key, fromRuntimeValue($0.value)) } ?? [])
        }
        let first = sources.first
        let title = value[music: "title"].musicText
        let artist = value[music: "artist"].musicText
        let names: [String]
        if let rows = value[music: "artistNames"].arrayValue {
            names = rows.compactMap(\.stringValue)
        } else if case .array(let rows)? = first.flatMap({ field("artistNames", in: $0.musicInfo) }) {
            names = rows.compactMap { if case .text(let name) = $0 { return name }; return nil }
        } else { names = artist.isEmpty ? [] : [artist] }
        return .init(songID: "", title: title, artists: names, artistText: artist,
            album: value[music: "album"].musicText, durationSeconds: value[music: "duration"].musicNumber ?? 0,
            coverURL: MusicArtworkURL.normalized(value[music: "cover_url"].musicText),
            sources: sources, sourcePosition: sourcePosition)
    }
    public static func songs(_ value: RuntimeValue) throws -> [MusicSong] {
        let positions = value[music: "sourcePositions"].musicArray
        return try value[music: "items"].musicArray.enumerated().map { index, row in
            try song(row, sourcePosition: positions.indices.contains(index) ? positions[index].intValue : nil)
        }
    }
    public static func source(fromExternalInfo raw: SQLiteTreeValue, platformOverride: String? = nil,
                              extraSourceFields: [SQLiteTreeField] = []) throws -> MusicSongSource {
        guard case .object(var fields) = raw else { throw MusicServiceError.upstreamInvalid }
        if let platformOverride, !platformOverride.isEmpty { setField("source", .text(platformOverride), in: &fields) }
        let info = durableTree(.object(fields)), platform = stringValue(field("source", in: info))
        let key = try MusicSongIdentity.sourceKey(platform: platform, songmid: exactID(field("songmid", in: info)),
            hash: stringValue(field("hash", in: info)), albumAudioID: exactID(field("albumAudioId", in: info)))
        return .init(sourceKey: key, platform: platform, musicInfo: info,
            extras: extraSourceFields.isEmpty ? nil : .object(extraSourceFields))
    }
    public static func runtimeSource(_ source: MusicSongSource) throws -> RuntimeValue {
        var fields: RuntimeObject = [:]
        if case .object(let extras)? = source.extras {
            for field in extras { fields[field.name] = try toRuntimeValue(field.value) }
        }
        fields["sourceKey"] = .string(source.sourceKey)
        fields["source"] = .string(source.platform)
        fields["musicInfo"] = try toRuntimeValue(source.musicInfo)
        return .object(fields)
    }
    public static func runtimeSong(_ song: MusicSong) throws -> RuntimeValue {
        .object(["title": .string(song.title), "artist": .string(song.artistText),
            "artistNames": .array(song.artists.map(RuntimeValue.string)), "album": .string(song.album),
            "duration": .number(song.durationSeconds), "cover_url": .string(song.coverURL?.absoluteString ?? ""),
            "sources": .array(try song.sources.map(runtimeSource))])
    }
    public static func sourceSong(_ source: MusicSongSource) -> MusicSong {
        let artist = source.text("singer")
        let names: [String]
        if case .array(let rows)? = field("artistNames", in: source.musicInfo) {
            names = rows.compactMap { if case .text(let value) = $0 { return value }; return nil }
        } else { names = artist.isEmpty ? [] : [artist] }
        return .init(songID: "", title: source.text("name"), artists: names,
            artistText: artist, album: source.text("albumName"), durationSeconds: source.durationSeconds,
            coverURL: MusicArtworkURL.normalized(source.text("img")), sources: [source])
    }
    public static func setField(_ name: String, _ value: SQLiteTreeValue, in fields: inout [SQLiteTreeField]) {
        if let index = fields.firstIndex(where: { $0.name.utf8.elementsEqual(name.utf8) }) { fields[index] = .init(name, value) }
        else { fields.append(.init(name, value)) }
    }
    public static func mergeObjectTrees(_ base: SQLiteTreeValue?, adding incoming: SQLiteTreeValue?) -> SQLiteTreeValue? {
        guard let incoming else { return base }; guard let base else { return incoming }
        guard case .object(var fields) = base, case .object(let additions) = incoming else { return base }
        for entry in additions {
            if let index = fields.firstIndex(where: { $0.name.utf8.elementsEqual(entry.name.utf8) }) {
                switch fields[index].value {
                case .null, .text(""): fields[index] = entry
                case .object:
                    if case .object = entry.value, let merged = mergeObjectTrees(fields[index].value, adding: entry.value) {
                        fields[index] = .init(entry.name, merged)
                    }
                default: break
                }
            } else { fields.append(entry) }
        }
        return .object(fields)
    }
    private static let secretQuery = try! NSRegularExpression(
        pattern: "[?&](?:access_token|token|signature|sign|auth|expires|x-amz-[^=]*|x-goog-[^=]*)=", options: [.caseInsensitive])
    public static func durableString(_ value: String) -> String {
        if (value.lowercased().hasPrefix("http://") || value.lowercased().hasPrefix("https://") || value.hasPrefix("/")),
           secretQuery.firstMatch(in: value, range: NSRange(value.startIndex..<value.endIndex, in: value)) != nil { return "" }
        return value
    }
    public static func durableTree(_ value: SQLiteTreeValue) -> SQLiteTreeValue {
        switch value {
        case .text(let value): return .text(durableString(value))
        case .array(let rows): return .array(rows.map(durableTree))
        case .object(let rows): return .object(rows.map { .init($0.name, durableTree($0.value)) })
        default: return value
        }
    }
    public static func date(_ value: RuntimeValue) -> Date? { value.musicNumber.map { Date(timeIntervalSince1970: $0 / 1000) } }
}
public extension RuntimeValue {
    subscript(music key: String) -> RuntimeValue { self[key] }
    var musicText: String { stringValue ?? "" }
    var musicNumber: Double? { doubleValue }
    var musicBool: Bool { boolValue ?? false }
    var musicArray: [RuntimeValue] { arrayValue ?? [] }
    func musicRequiredText() throws -> String {
        guard let text = stringValue, !text.isEmpty else { throw MusicServiceError.upstreamInvalid }; return text
    }
    func musicRequiredArray() throws -> [RuntimeValue] {
        guard let rows = arrayValue else { throw MusicServiceError.upstreamInvalid }; return rows
    }
}
