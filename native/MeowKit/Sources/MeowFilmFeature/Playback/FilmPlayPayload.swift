import Foundation
import MeowContracts
import MeowRuntime

public struct FilmPlayAddress: Sendable {
    let label: String
    let url: URL
    let input: PlaybackVideoInput
    let upstreamURL: URL
}

struct FilmPreparedVideoInput: Sendable {
    let input: PlaybackVideoInput
    let displayURL: URL
}

public struct FilmPlayPayload: Sendable {
    let addresses: [FilmPlayAddress]
    let watchReport: Bool

    public init(value: RuntimeValue, occurrenceID: String, title: String, position: Double, paused: Bool) throws {
        guard case .object(let fields) = value else { throw FilmPlaybackError.invalidResponse }
        let format = Self.format(fields["format"] ?? fields["type"])
        let decryption = try Self.decryption(fields["drm"])
        let values = try Self.addresses(fields["url"] ?? fields["playUrl"] ?? fields["play_url"], topHeader: fields["header"], topHeaders: fields["headers"])
        guard !values.isEmpty else { throw FilmPlaybackError.invalidResponse }
        addresses = try values.enumerated().map { index, value in
            let cleanFormat = Self.cleanLoopbackFormat(value.url)
            let effectiveFormat = cleanFormat ?? (format != .automatic ? format : Self.inferredURLFormat(value.url)) ?? .automatic
            let context: PlaybackVideoRequestContext
            do { context = try PlaybackVideoRequestContext(headers: value.headers) }
            catch { throw FilmPlaybackError(code: "MEDIA_INVALID_HEADERS") }
            let input: PlaybackVideoInput
            do {
                input = try PlaybackVideoInput(resourceID: "\(occurrenceID):\(index)", url: value.url,
                    title: title, format: effectiveFormat, startPosition: position,
                    decryption: cleanFormat == nil ? decryption : nil,
                    requestContext: context)
            } catch { throw FilmPlaybackError(code: "INVALID_RESPONSE") }
            return FilmPlayAddress(label: value.label, url: value.url, input: input, upstreamURL: value.upstreamURL)
        }
        watchReport = fields["watchReport"] == .bool(true)
        _ = paused
    }

    var preparedInputs: [FilmPreparedVideoInput] { addresses.map { FilmPreparedVideoInput(input: $0.input, displayURL: $0.upstreamURL) } }

    private static func addresses(_ value: RuntimeValue?, topHeader: RuntimeValue?, topHeaders: RuntimeValue?) throws -> [(label: String, url: URL, upstreamURL: URL, headers: [String: String])] {
        guard let value else { throw FilmPlaybackError.invalidResponse }
        var rows: [(String, URL, URL, [String: String])] = []
        func add(_ label: String, _ raw: String, _ header: RuntimeValue? = nil, _ headers: RuntimeValue? = nil, _ upstream: RuntimeValue? = nil) throws {
            guard let url = URL(string: raw), ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
                  url.host?.isEmpty == false else { throw FilmPlaybackError.invalidResponse }
            let itemHeaders = try Self.headers(header, headers)
            let candidateHeaders: [String: String]
            if (header != nil || headers != nil) && itemHeaders.isEmpty {
                candidateHeaders = [:]
            } else {
                candidateHeaders = try Self.headers(topHeader, topHeaders, header, headers)
            }
            let upstreamURL: URL
            if let upstream {
                guard let raw = upstream.filmText, let parsed = URL(string: raw),
                      ["http", "https"].contains(parsed.scheme?.lowercased() ?? ""), parsed.host?.isEmpty == false else { throw FilmPlaybackError.invalidResponse }
                upstreamURL = parsed
            } else { upstreamURL = url }
            rows.append((label, url, upstreamURL, candidateHeaders))
        }
        switch value {
        case .string(let raw): try add("", raw)
        case .array(let values):
            if values.count > 0, values.count.isMultiple(of: 2), values.enumerated().allSatisfy({
                $0.offset.isMultiple(of: 2) ? $0.element.filmText != nil : $0.element.filmText != nil
            }), values.enumerated().allSatisfy({ pair in
                guard pair.offset.isMultiple(of: 2) else { return true }
                let label = pair.element.filmText ?? ""
                guard let url = URL(string: label) else { return true }
                return !(url.scheme?.lowercased() == "http" || url.scheme?.lowercased() == "https") || url.host?.isEmpty != false
            }) {
                for index in stride(from: 0, to: values.count, by: 2) {
                    try add(values[index].filmText ?? "", values[index + 1].filmText ?? "")
                }
            } else {
                for item in values {
                    if let raw = item.filmText { try add("", raw) }
                    else if let object = item.filmObject,
                            let raw = object["url"]?.filmText ?? object["playUrl"]?.filmText {
                        try add(object["name"]?.filmText ?? object["label"]?.filmText ?? "", raw, object["header"], object["headers"], object["upstreamUrl"])
                    } else { throw FilmPlaybackError.invalidResponse }
                }
            }
        case .object(let object):
            if object["url"] != nil || object["playUrl"] != nil {
                guard let raw = object["url"]?.filmText ?? object["playUrl"]?.filmText else {
                    throw FilmPlaybackError.invalidResponse
                }
                try add(object["name"]?.filmText ?? object["label"]?.filmText ?? "", raw, object["header"], object["headers"], object["upstreamUrl"])
            } else {
                for name in object.keys.sorted(by: { $0.utf8.lexicographicallyPrecedes($1.utf8) }) {
                    guard let raw = object[name]?.filmText else { throw FilmPlaybackError.invalidResponse }
                    try add(name, raw)
                }
            }
        default: throw FilmPlaybackError.invalidResponse
        }
        return rows
    }

    private static func headers(_ values: RuntimeValue?...) throws -> [String: String] {
        var sources: [[String: String]] = []
        for value in values.compactMap({ $0 }) {
            guard case .object(let fields) = value else { throw FilmPlaybackError.invalidResponse }
            var map: [String: String] = [:]
            for name in fields.keys.sorted(by: { $0.utf8.lexicographicallyPrecedes($1.utf8) }) {
                guard let text = fields[name]?.filmText else { throw FilmPlaybackError.invalidResponse }
                map[name] = text
            }
            sources.append(map)
        }
        do {
            return try PlaybackHTTPHeaderPolicy.normalize(sources)
        } catch {
            throw FilmPlaybackError(code: "MEDIA_INVALID_HEADERS")
        }
    }

    private static func format(_ value: RuntimeValue?) -> PlaybackVideoInput.Format {
        .init(runtimeValue: value?.filmText)
    }

    private static func cleanLoopbackFormat(_ url: URL) -> PlaybackVideoInput.Format? {
        guard url.scheme == "http", url.host == "127.0.0.1", url.port != nil,
              url.query == nil, url.fragment == nil else { return nil }
        let path = url.path
        if path.range(of: #"^/hls/[A-Za-z0-9_-]{32}/[A-Za-z0-9_-]{32}/(?:index\.m3u8|pl)$"#,
                      options: .regularExpression) != nil {
            return .hls
        }
        guard path.range(of: #"^/cenc/[A-Za-z0-9_-]{32}/[A-Za-z0-9_-]{32}/(?:stream\.mp4|manifest\.mpd)$"#,
                         options: .regularExpression) != nil else { return nil }
        return path.hasSuffix("/manifest.mpd") ? .dash : .progressive
    }

    private static func inferredURLFormat(_ url: URL) -> PlaybackVideoInput.Format? {
        switch url.pathExtension.lowercased() {
        case "m3u8": return .hls
        case "mpd": return .dash
        default: return nil
        }
    }

    private static func decryption(_ value: RuntimeValue?) throws -> PlaybackVideoDecryption? {
        guard let value = nonNull(value), !isEmpty(value) else { return nil }
        guard case .object(let fields) = value else { throw FilmPlaybackError(code: "MEDIA_DRM_UNSUPPORTED") }
        guard fields["type"]?.trimmedString?.lowercased() == "clearkey" ||
              fields["keySystem"]?.trimmedString?.lowercased() == "org.w3.clearkey" else {
            throw FilmPlaybackError(code: "MEDIA_DRM_UNSUPPORTED")
        }
        let invalid = FilmPlaybackError(code: "MEDIA_INPUT_INVALID")
        let clearKeys = nonNull(fields["clearKeys"])
        let jwkKeys = nonNull(fields["keys"])
        let drmKey = nonNull(fields["key"])
        var keys: [String: String] = [:]
        func add(_ rawKid: String, _ rawKey: String) throws {
            let kid = rawKid.trimmingCharacters(in: .whitespacesAndNewlines)
            let key = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
            guard keys[kid] == nil else { throw invalid }
            keys[kid] = key
        }
        func addJWK(_ rows: [RuntimeValue]) throws {
            for value in rows {
                guard let row = value.filmObject, row["kty"] == .string("oct"),
                      let kid = row["kid"]?.filmText, let key = row["k"]?.filmText else { throw invalid }
                try add(kid, key)
            }
        }
        switch (clearKeys, jwkKeys, drmKey) {
        case (.object(let map)?, nil, nil):
            for (kid, value) in map {
                guard let key = value.filmText else { throw invalid }
                try add(kid, key)
            }
        case (nil, .array(let rows)?, nil):
            try addJWK(rows)
        case (nil, nil, .string(let text)?):
            let raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if raw.hasPrefix("{") {
                let jwk: RuntimeValue
                do { jwk = try RuntimeJSON.decode(Data(raw.utf8)) }
                catch { throw invalid }
                guard let rows = jwk.filmObject?["keys"]?.filmArray else { throw invalid }
                try addJWK(rows)
            } else {
                for pair in raw.split(separator: ",", omittingEmptySubsequences: false) {
                    let parts = pair.split(separator: ":", omittingEmptySubsequences: false)
                    guard parts.count == 2 else { throw invalid }
                    try add(String(parts[0]), String(parts[1]))
                }
            }
        default: throw invalid
        }
        do { return try PlaybackVideoDecryption(clearKeys: keys) }
        catch { throw invalid }
    }

    private static func nonNull(_ value: RuntimeValue?) -> RuntimeValue? {
        guard let value, value != .null else { return nil }
        return value
    }

    private static func isEmpty(_ value: RuntimeValue) -> Bool {
        switch value {
        case .string(let text): text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .array(let values): values.isEmpty
        case .object(let fields): fields.isEmpty
        default: false
        }
    }
}
