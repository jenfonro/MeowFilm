import Foundation
import MeowContracts

/// Bounded HTTP Range probe over the leading audio bytes.
///
/// The probe rejects dead links (4xx/5xx, HTML error pages) and short preview-only
/// stubs, and derives a measured `MusicAudioDelivery` from the container header it
/// can read. Formats without a binary header (for example an HLS playlist) are valid
/// streams and yield `nil` delivery instead of throwing.
public enum MusicAudioHeaderProbe: Sendable {
    public static let rangeLimit = 65_536
    public static let minimumDuration: Double = 10
    private static let timeout: TimeInterval = 6
    private static let managedHeaders: Set<String> = ["host", "content-length", "accept-encoding", "range", "accept"]

    private final class RedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        let origin: URL
        init(origin: URL) { self.origin = origin }
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            guard let destination = request.url else { completionHandler(nil); return }
            func port(_ url: URL) -> Int? {
                if let p = url.port { return p }
                return url.scheme?.lowercased() == "https" ? 443 : url.scheme?.lowercased() == "http" ? 80 : nil
            }
            let same = origin.scheme?.lowercased() == destination.scheme?.lowercased()
                && origin.host?.lowercased() == destination.host?.lowercased()
                && port(origin) == port(destination)
            var next = request
            if !same {
                for name in ["Cookie", "Authorization", "Proxy-Authorization"] { next.setValue(nil, forHTTPHeaderField: name) }
                if var components = URLComponents(url: destination, resolvingAgainstBaseURL: false) {
                    components.user = nil; components.password = nil; next.url = components.url
                }
            }
            completionHandler(next)
        }
    }

    private struct Header {
        let codec: String
        let lossless: Bool
        let sampleRate: Int
        let bitDepth: Int
        let channels: Int
        let bitrate: Int64
        let duration: Double?
    }

    /// `true` when the input already carries a measured or upstream-confirmed quality.
    public static func isMeasured(_ delivery: MusicAudioDelivery?) -> Bool {
        guard let delivery else { return false }
        return !delivery.quality.isEmpty
    }

    /// Probes the leading bytes of `url` and returns the derived delivery, or `nil`
    /// for a live stream whose format has no binary header.
    public static func probe(url: URL, headers: [String: String] = [:]) async throws -> MusicAudioDelivery? {
        guard let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = url.host, !host.isEmpty else { throw MusicServiceError.invalidMediaCandidate }
        let request = makeRequest(url: url, headers: headers)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout * 2
        let delegate = RedirectDelegate(origin: url)
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        let bytes: URLSession.AsyncBytes
        let response: URLResponse
        do {
            (bytes, response) = try await session.bytes(for: request)
        } catch {
            throw MusicServiceError.sanitized(error)
        }
        guard let http = response as? HTTPURLResponse else { throw MusicServiceError.upstreamInvalid }
        try validateStatus(http.statusCode)

        let mime = String((http.value(forHTTPHeaderField: "Content-Type") ?? "").split(separator: ";", maxSplits: 1).first ?? "")
            .trimmingCharacters(in: .whitespaces).lowercased()
        if mime == "text/html" || mime == "application/xhtml+xml" {
            throw MusicServiceError.invalidMediaCandidate
        }
        if mime.contains("mpegurl") || ["m3u8", "m3u"].contains(url.pathExtension.lowercased()) {
            return nil
        }

        var data = Data()
        data.reserveCapacity(rangeLimit)
        do {
            for try await byte in bytes {
                if data.count >= rangeLimit { break }
                data.append(byte)
            }
        } catch {
            if data.isEmpty { throw MusicServiceError.sanitized(error) }
        }
        guard !data.isEmpty else { throw MusicServiceError.invalidMediaCandidate }

        let encoding = (http.value(forHTTPHeaderField: "Content-Encoding") ?? "").trimmingCharacters(in: .whitespaces).lowercased()
        if !encoding.isEmpty && encoding != "identity" { return nil }
        if looksLikeHTML(data) { throw MusicServiceError.invalidMediaCandidate }
        if looksLikePlaylist(data) { return nil }

        var containerData = data
        if let mdatEnd = mdatEndOffset(data), mdatEnd > Int64(data.count), mdatEnd <= 256 * 1024 * 1024 {
            var tailRequest = makeRequest(url: url, headers: headers)
            tailRequest.setValue("bytes=\(mdatEnd)-\(mdatEnd + Int64(rangeLimit) - 1)", forHTTPHeaderField: "Range")
            let pair = try await session.bytes(for: tailRequest)
            if let tailHTTP = pair.1 as? HTTPURLResponse, tailHTTP.statusCode == 206 {
                var tailData = Data(); tailData.reserveCapacity(rangeLimit)
                for try await byte in pair.0 { if tailData.count >= rangeLimit { break }; tailData.append(byte) }
                if !tailData.isEmpty, !looksLikeHTML(tailData) { containerData = tailData }
            }
        } else if let tagEnd = id3v2End(data), tagEnd >= data.count, tagEnd <= 4_194_304 {
            var tailRequest = makeRequest(url: url, headers: headers)
            tailRequest.setValue("bytes=\(tagEnd)-\(tagEnd + rangeLimit - 1)", forHTTPHeaderField: "Range")
            do {
                let pair = try await session.bytes(for: tailRequest)
                let tail = pair.0
                let tailHTTP = pair.1 as? HTTPURLResponse
                if tailHTTP?.statusCode == 206 {
                    var tailData = Data()
                    tailData.reserveCapacity(rangeLimit)
                    do {
                        for try await byte in tail {
                            if tailData.count >= rangeLimit { break }
                            tailData.append(byte)
                        }
                    } catch { }
                    if !tailData.isEmpty, !looksLikeHTML(tailData) { containerData = tailData }
                }
            } catch { }
        }

        let totalBytes = totalSize(http)
        if containerData != data {
            if let header = parse([UInt8](containerData), totalBytes: totalBytes) {
                return try finish(header, totalBytes: totalBytes)
            }
            return nil
        }
        if let header = parse([UInt8](data), totalBytes: totalBytes) {
            return try finish(header, totalBytes: totalBytes)
        }
        return nil
    }

    private static func finish(_ header: Header, totalBytes: Int64?) throws -> MusicAudioDelivery? {
        if let duration = header.duration, duration < minimumDuration { throw MusicServiceError.previewOnly }
        let measured = AudioMeasuredStreamInfo(codec: header.codec, lossless: header.lossless,
            sampleRate: header.sampleRate, bitDepth: header.bitDepth, channels: header.channels,
            bitrate: header.bitrate, duration: header.duration)
        let delivery = MusicAudioQualityClassifier.apply(existing: nil, stream: measured, totalBytes: totalBytes,
            fallbackDuration: header.duration)
        if let seconds = delivery?.duration, seconds < minimumDuration { throw MusicServiceError.previewOnly }
        return delivery
    }

    private static func makeRequest(url: URL, headers: [String: String]) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: timeout)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.setValue("audio/*, application/octet-stream, application/mp4, */*", forHTTPHeaderField: "Accept")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.setValue("bytes=0-\(rangeLimit - 1)", forHTTPHeaderField: "Range")
        for (name, value) in headers {
            let key = name.trimmingCharacters(in: .whitespaces).lowercased()
            if key.isEmpty || managedHeaders.contains(key) ||
                value.utf8.contains(where: { $0 == 0 || $0 == 10 || $0 == 13 }) { continue }
            request.setValue(value, forHTTPHeaderField: key)
        }
        return request
    }

    private static func validateStatus(_ status: Int) throws {
        switch status {
        case 200, 206: return
        case 429: throw MusicServiceError.rateLimited
        case 404, 410: throw MusicServiceError.invalidMediaCandidate
        case 400...499: throw MusicServiceError.requestRejected
        default: throw MusicServiceError.upstreamFailed
        }
    }

    private static func totalSize(_ response: HTTPURLResponse) -> Int64? {
        if let range = response.value(forHTTPHeaderField: "Content-Range"),
           let total = totalFromContentRange(range) { return total }
        guard response.statusCode == 200,
              let raw = response.value(forHTTPHeaderField: "Content-Length")?.trimmingCharacters(in: .whitespaces),
              let length = Int64(raw), length > 0 else { return nil }
        return length
    }

    private static func totalFromContentRange(_ raw: String) -> Int64? {
        let text = raw.trimmingCharacters(in: .whitespaces)
        guard text.lowercased().hasPrefix("bytes ") else { return nil }
        let parts = text.dropFirst(6).split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let size = String(parts[1]).trimmingCharacters(in: .whitespaces)
        guard size != "*", let total = Int64(size), total > 0 else { return nil }
        return total
    }

    private static func looksLikeHTML(_ data: Data) -> Bool {
        let head = data.prefix(512)
        let text = String(decoding: head, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return text.hasPrefix("<html") || text.hasPrefix("<!doctype")
    }

    private static func looksLikePlaylist(_ data: Data) -> Bool {
        String(decoding: data.prefix(7), as: UTF8.self).hasPrefix("#EXTM3U")
    }

    // MARK: - Container parsing

    private static func id3v2End(_ data: Data) -> Int? {
        let bytes = Array(data.prefix(10))
        guard bytes.count == 10, bytes[0] == 0x49, bytes[1] == 0x44, bytes[2] == 0x33,
              bytes[3] <= 3, bytes[4] <= 3,
              bytes[6] < 0x80, bytes[7] < 0x80, bytes[8] < 0x80, bytes[9] < 0x80 else { return nil }
        let size = (Int(bytes[6]) << 21) | (Int(bytes[7]) << 14) | (Int(bytes[8]) << 7) | Int(bytes[9])
        let footer = (bytes[5] & 0x10) != 0 ? 10 : 0
        return 10 + size + footer
    }

    private static func parse(_ bytes: [UInt8], totalBytes: Int64?) -> Header? {
        guard !bytes.isEmpty else { return nil }
        var offset = 0
        while offset + 10 <= bytes.count, bytes[offset] == 0x49, bytes[offset + 1] == 0x44, bytes[offset + 2] == 0x33 {
            let flags = bytes[offset + 5]
            let size = (Int(bytes[offset + 6]) << 21) | (Int(bytes[offset + 7]) << 14) |
                (Int(bytes[offset + 8]) << 7) | Int(bytes[offset + 9])
            let footer = (flags & 0x10) != 0 ? 10 : 0
            offset += 10 + size + footer
        }
        guard offset < bytes.count else { return nil }
        if fourCC(bytes, offset) == "fLaC" { return parseFLAC(bytes, offset: offset + 4, totalBytes: totalBytes) }
        if fourCC(bytes, offset) == "OggS" { return parseOGG(bytes, offset: offset, totalBytes: totalBytes) }
        if fourCC(bytes, offset) == "RIFF", fourCC(bytes, offset + 8) == "WAVE" {
            return parseWAV(bytes, offset: offset, totalBytes: totalBytes)
        }
        if offset + 8 <= bytes.count, ["ftyp", "moov"].contains(fourCC(bytes, offset + 4) ?? "") {
            return parseMP4(bytes, offset: offset, totalBytes: totalBytes)
        }
        if let mp3 = parseMP3(bytes, offset: offset, totalBytes: totalBytes) { return mp3 }
        return parseADTS(bytes, offset: offset, totalBytes: totalBytes)
    }

    private static func parseFLAC(_ bytes: [UInt8], offset: Int, totalBytes: Int64?) -> Header? {
        guard offset + 4 <= bytes.count else { return nil }
        let blockHeader = bytes[offset]
        let type = blockHeader & 0x7F
        let length = (Int(bytes[offset + 1]) << 16) | (Int(bytes[offset + 2]) << 8) | Int(bytes[offset + 3])
        guard type == 0, length >= 34, offset + 4 + 34 <= bytes.count else { return nil }
        let base = offset + 4
        let sampleRate = (Int(bytes[base + 10]) << 12) | (Int(bytes[base + 11]) << 4) | (Int(bytes[base + 12]) >> 4)
        let channels = ((Int(bytes[base + 12]) >> 1) & 0x07) + 1
        let bitDepth = (((Int(bytes[base + 12]) & 0x01) << 4) | (Int(bytes[base + 13]) >> 4)) + 1
        let totalSamples = (UInt64(bytes[base + 13] & 0x0F) << 32) | (UInt64(bytes[base + 14]) << 24) |
            (UInt64(bytes[base + 15]) << 16) | (UInt64(bytes[base + 16]) << 8) | UInt64(bytes[base + 17])
        guard sampleRate > 0, channels > 0, bitDepth > 0 else { return nil }
        let duration: Double? = totalSamples > 0 ? Double(totalSamples) / Double(sampleRate) : nil
        return Header(codec: "flac", lossless: true, sampleRate: sampleRate, bitDepth: bitDepth,
                      channels: channels, bitrate: 0, duration: duration)
    }

    private static func parseMP3(_ bytes: [UInt8], offset: Int, totalBytes: Int64?) -> Header? {
        guard offset + 4 <= bytes.count else { return nil }
        let b0 = bytes[offset], b1 = bytes[offset + 1], b2 = bytes[offset + 2], b3 = bytes[offset + 3]
        guard b0 == 0xFF, (b1 & 0xE0) == 0xE0 else { return nil }
        let versionBits = (b1 >> 3) & 0x03
        let layerBits = (b1 >> 1) & 0x03
        guard versionBits != 1, layerBits != 0 else { return nil }
        let bitrateIndex = Int((b2 >> 4) & 0x0F)
        let sampleIndex = Int((b2 >> 2) & 0x03)
        guard bitrateIndex > 0, bitrateIndex < 15, sampleIndex != 3 else { return nil }
        let padding = Int((b2 >> 1) & 0x01)
        let channelMode = (b3 >> 6) & 0x03
        let channels = channelMode == 3 ? 1 : 2
        let isMPEG1 = versionBits == 3
        let kbps = mp3BitrateKbps(version: Int(versionBits), layer: Int(layerBits), index: bitrateIndex)
        let sampleRate = mp3SampleRate(version: Int(versionBits), index: sampleIndex)
        guard kbps > 0, sampleRate > 0 else { return nil }
        let coefficient = (isMPEG1 || layerBits == 2) ? 144 : 72
        let frameLength = layerBits == 3
            ? (12 * kbps * 1000 / sampleRate + padding) * 4
            : coefficient * kbps * 1000 / sampleRate + padding
        guard frameLength > 0 else { return nil }
        let samplesPerFrame: Int
        switch layerBits {
        case 3: samplesPerFrame = 384
        case 2: samplesPerFrame = 1152
        default: samplesPerFrame = isMPEG1 ? 1152 : 576
        }

        var frames: Int?
        var streamBytes: Int?
        let crcBytes = (b1 & 0x01) == 0 ? 2 : 0
        if layerBits == 1 {
            let sideInfo = isMPEG1 ? (channels == 1 ? 17 : 32) : (channels == 1 ? 9 : 17)
            let xing = offset + 4 + crcBytes + sideInfo
            if xing + 8 <= bytes.count, let tag = fourCC(bytes, xing), tag == "Xing" || tag == "Info" {
                let flags = be32(bytes, xing + 4)
                var cursor = xing + 8
                if flags & 0x01 != 0, cursor + 4 <= bytes.count { frames = Int(be32(bytes, cursor)); cursor += 4 }
                if flags & 0x02 != 0, cursor + 4 <= bytes.count { streamBytes = Int(be32(bytes, cursor)); cursor += 4 }
            }
            let vbri = offset + 4 + 32
            if frames == nil, vbri + 18 <= bytes.count, fourCC(bytes, vbri) == "VBRI" {
                streamBytes = Int(be32(bytes, vbri + 10))
                frames = Int(be32(bytes, vbri + 14))
            }
        }

        if let frames, frames > 0 {
            let duration = Double(frames) * Double(samplesPerFrame) / Double(sampleRate)
            let bitrate = streamBytes.map { Double($0) * 8 / max(duration, 0.001) } ?? Double(kbps * 1000)
            return Header(codec: "mp3", lossless: false, sampleRate: sampleRate, bitDepth: 0,
                          channels: channels, bitrate: Int64(bitrate), duration: duration)
        }
        let bitrate = Double(kbps * 1000)
        var duration: Double?
        if let totalBytes, totalBytes > Int64(offset) {
            let id3 = id3v2End(Data(bytes)) ?? offset
            duration = Double(max(0, totalBytes - Int64(max(offset, id3)))) * 8 / bitrate
        }
        return Header(codec: "mp3", lossless: false, sampleRate: sampleRate, bitDepth: 0,
                      channels: channels, bitrate: Int64(bitrate), duration: duration)
    }

    private static func mp3BitrateKbps(version: Int, layer: Int, index: Int) -> Int {
        let mpeg1: [Int]
        let mpeg2: [Int]
        switch layer {
        case 3: // Layer I
            mpeg1 = [0, 32, 64, 96, 128, 160, 192, 224, 256, 288, 320, 352, 384, 416, 448, 0]
            mpeg2 = [0, 32, 48, 56, 64, 80, 96, 112, 128, 144, 160, 176, 192, 224, 256, 0]
        case 2: // Layer II
            mpeg1 = [0, 32, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 384, 0]
            mpeg2 = [0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160, 0]
        default: // Layer III
            mpeg1 = [0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 0]
            mpeg2 = [0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160, 0]
        }
        let table = version == 3 ? mpeg1 : mpeg2
        guard table.indices.contains(index) else { return 0 }
        return table[index]
    }

    private static func mp3SampleRate(version: Int, index: Int) -> Int {
        let table: [Int]
        switch version {
        case 3: table = [44100, 48000, 32000]
        case 2: table = [22050, 24000, 16000]
        default: table = [11025, 12000, 8000]
        }
        guard table.indices.contains(index) else { return 0 }
        return table[index]
    }

    private static func parseADTS(_ bytes: [UInt8], offset: Int, totalBytes: Int64?) -> Header? {
        guard offset + 7 <= bytes.count else { return nil }
        let b0 = bytes[offset], b1 = bytes[offset + 1], b2 = bytes[offset + 2]
        let b3 = bytes[offset + 3], b4 = bytes[offset + 4], b5 = bytes[offset + 5]
        guard b0 == 0xFF, (b1 & 0xF0) == 0xF0, (b1 & 0x06) == 0x00 else { return nil }
        let sampleIndex = Int((b2 >> 2) & 0x0F)
        let rates = [96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350]
        guard sampleIndex < rates.count else { return nil }
        let sampleRate = rates[sampleIndex]
        let channelConfig = Int(((b2 & 0x01) << 2) | ((b3 >> 6) & 0x03))
        let channels = channelConfig == 0 ? 2 : (channelConfig == 7 ? 8 : channelConfig)
        let frameLength = (Int(b3 & 0x03) << 11) | (Int(b4) << 3) | (Int(b5 >> 5) & 0x07)
        guard frameLength > 0 else { return nil }
        let bitrate = Double(frameLength) * 8 * Double(sampleRate) / 1024
        var duration: Double?
        if let totalBytes, bitrate > 0 { duration = Double(totalBytes) * 8 / bitrate }
        return Header(codec: "aac", lossless: false, sampleRate: sampleRate, bitDepth: 0,
                      channels: max(1, channels), bitrate: Int64(bitrate), duration: duration)
    }

    private static func parseWAV(_ bytes: [UInt8], offset: Int, totalBytes: Int64?) -> Header? {
        var cursor = offset + 12
        var format = 0
        var channels = 0
        var sampleRate = 0
        var byteRate = 0
        var bits = 0
        var dataBytes: Int64?
        while cursor + 8 <= bytes.count {
            guard let id = fourCC(bytes, cursor) else { break }
            let size = Int(le32(bytes, cursor + 4))
            let body = cursor + 8
            if id == "fmt ", size >= 16, body + 16 <= bytes.count {
                format = le16(bytes, body)
                channels = le16(bytes, body + 2)
                sampleRate = Int(le32(bytes, body + 4))
                byteRate = Int(le32(bytes, body + 8))
                bits = le16(bytes, body + 14)
            } else if id == "data" {
                dataBytes = Int64(size)
                break
            }
            let next = Int64(body) + Int64(size) + Int64(size & 1)
            guard next > Int64(cursor), next <= Int64(bytes.count) else { break }
            cursor = Int(next)
        }
        guard sampleRate > 0, channels > 0 else { return nil }
        let duration: Double?
        if let capacity = dataBytes ?? totalBytes, capacity > 0, byteRate > 0 {
            duration = Double(capacity) / Double(byteRate)
        } else {
            duration = nil
        }
        let bitrate: Int64 = byteRate > 0 ? Int64(byteRate) * 8 : 0
        let lossless = format == 1
        return Header(codec: lossless ? "pcm" : "wav", lossless: lossless, sampleRate: sampleRate,
                      bitDepth: bits, channels: channels, bitrate: bitrate, duration: duration)
    }

    private static func parseOGG(_ bytes: [UInt8], offset: Int, totalBytes: Int64?) -> Header? {
        guard offset + 27 <= bytes.count else { return nil }
        let segments = Int(bytes[offset + 26])
        let payload = offset + 27 + segments
        guard payload + 10 <= bytes.count else { return nil }
        if bytes[payload] == 0x01, payload + 24 <= bytes.count,
           String(bytes: bytes[payload + 1..<payload + 7], encoding: .ascii) == "vorbis" {
            let channels = Int(bytes[payload + 11])
            let sampleRate = Int(le32(bytes, payload + 12))
            let nominal = Int(le32(bytes, payload + 20))
            guard channels > 0, sampleRate > 0 else { return nil }
            let bitrate: Int64 = nominal > 0 ? Int64(nominal) : 0
            var duration: Double?
            if let totalBytes, nominal > 0 { duration = Double(totalBytes) * 8 / Double(nominal) }
            return Header(codec: "vorbis", lossless: false, sampleRate: sampleRate, bitDepth: 0,
                          channels: channels, bitrate: bitrate, duration: duration)
        }
        if String(bytes: bytes[payload..<payload + 8], encoding: .ascii) == "OpusHead" {
            let channels = Int(bytes[payload + 9])
            return Header(codec: "opus", lossless: false, sampleRate: 48_000, bitDepth: 0,
                          channels: max(1, channels), bitrate: 0, duration: nil)
        }
        return nil
    }

    private static func parseMP4(_ bytes: [UInt8], offset: Int, totalBytes: Int64?) -> Header? {
        let top = boxes(bytes, start: offset, end: bytes.count)
        guard let moov = top.first(where: { $0.type == "moov" }) else { return nil }
        var duration: Double?
        let children = boxes(bytes, start: moov.start, end: moov.end)
        if let mvhd = children.first(where: { $0.type == "mvhd" }), mvhd.end - mvhd.start >= 20 {
            let version = bytes[mvhd.start]
            let timescale: UInt32
            let units: UInt64
            if version == 1, mvhd.end - mvhd.start >= 32 {
                timescale = be32(bytes, mvhd.start + 20)
                units = (UInt64(be32(bytes, mvhd.start + 24)) << 32) | UInt64(be32(bytes, mvhd.start + 28))
            } else {
                timescale = be32(bytes, mvhd.start + 12)
                units = UInt64(be32(bytes, mvhd.start + 16))
            }
            if timescale > 0, units > 0 { duration = Double(units) / Double(timescale) }
        }
        guard let stsd = findBox(bytes, start: moov.start, end: moov.end, type: "stsd"), stsd.end - stsd.start >= 16 else {
            return nil
        }
        let entryStart = stsd.start + 8
        guard let format = fourCC(bytes, entryStart + 4) else { return nil }
        let payloadStart = entryStart + 8
        guard payloadStart + 28 <= stsd.end else { return nil }
        var channels = be16(bytes, payloadStart + 16)
        let sampleSize = be16(bytes, payloadStart + 18)
        let sampleRate = Int(be32(bytes, payloadStart + 24) >> 16)
        guard sampleRate > 0 else { return nil }
        if channels <= 0 { channels = 2 }
        var bitDepth = 0
        let lossless: Bool
        let codec: String
        switch format.lowercased() {
        case "alac":
            codec = "alac"; lossless = true
            bitDepth = max(sampleSize, 16)
            let config = payloadStart + 28
            if config + 12 <= stsd.end, fourCC(bytes, config + 4) == "alac", config + 12 + 24 <= stsd.end {
                let base = config + 12
                let configDepth = Int(bytes[base + 5])
                let configChannels = Int(bytes[base + 9])
                let configRate = Int(be32(bytes, base + 20))
                if configDepth > 0 { bitDepth = configDepth }
                if configChannels > 0 { channels = configChannels }
                if configRate > 0 { return Header(codec: codec, lossless: true, sampleRate: configRate,
                                                  bitDepth: bitDepth, channels: channels, bitrate: 0, duration: duration) }
            }
        case "mp4a":
            codec = "aac"; lossless = false
        case "opus":
            codec = "opus"; lossless = false
        default:
            codec = format.lowercased(); lossless = format.lowercased() == "alac"
        }
        return Header(codec: codec, lossless: lossless, sampleRate: sampleRate, bitDepth: bitDepth,
                      channels: channels, bitrate: 0, duration: duration)
    }

    private struct Box { let type: String; let start: Int; let end: Int }

    private static func mdatEndOffset(_ data: Data) -> Int64? {
        let bytes = [UInt8](data)
        guard bytes.count >= 16, fourCC(bytes, 4) == "ftyp" else { return nil }
        var p = 0
        while p + 8 <= bytes.count {
            let size = be32(bytes, p)
            guard let type = fourCC(bytes, p + 4) else { return nil }
            if type == "mdat" {
                if size == 1, p + 16 <= bytes.count {
                    let large = (UInt64(be32(bytes, p + 8)) << 32) | UInt64(be32(bytes, p + 12))
                    return large > 0 ? Int64(p) + Int64(large) : nil
                }
                return size > 0 ? Int64(p) + Int64(size) : nil
            }
            if size < 8 { return nil }
            p += Int(size)
            if p > bytes.count { break }
        }
        return nil
    }

    private static func boxes(_ bytes: [UInt8], start: Int, end: Int) -> [Box] {
        var result: [Box] = []
        var p = start
        while p + 8 <= end {
            let size32 = be32(bytes, p)
            var header = 8
            var size = Int(size32)
            if size == 1 {
                guard p + 16 <= end else { break }
                let large = (UInt64(be32(bytes, p + 8)) << 32) | UInt64(be32(bytes, p + 12))
                guard large <= UInt64(Int.max) else { break }
                size = Int(large); header = 16
            } else if size == 0 {
                size = end - p
            }
            guard size >= header, p + size <= end, let type = fourCC(bytes, p + 4) else { break }
            result.append(Box(type: type, start: p + header, end: p + size))
            p += size
        }
        return result
    }

    private static func findBox(_ bytes: [UInt8], start: Int, end: Int, type: String, depth: Int = 0) -> Box? {
        guard depth < 8 else { return nil }
        for box in boxes(bytes, start: start, end: end) {
            if box.type == type { return box }
            if ["moov", "trak", "mdia", "minf", "stbl"].contains(box.type),
               let found = findBox(bytes, start: box.start, end: box.end, type: type, depth: depth + 1) { return found }
        }
        return nil
    }

    private static func fourCC(_ bytes: [UInt8], _ offset: Int) -> String? {
        guard offset >= 0, offset + 4 <= bytes.count else { return nil }
        guard let text = String(bytes: bytes[offset..<offset + 4], encoding: .ascii), !text.isEmpty else { return nil }
        return text
    }

    private static func be16(_ bytes: [UInt8], _ i: Int) -> Int {
        (Int(bytes[i]) << 8) | Int(bytes[i + 1])
    }

    private static func be32(_ bytes: [UInt8], _ i: Int) -> UInt32 {
        (UInt32(bytes[i]) << 24) | (UInt32(bytes[i + 1]) << 16) | (UInt32(bytes[i + 2]) << 8) | UInt32(bytes[i + 3])
    }

    private static func le16(_ bytes: [UInt8], _ i: Int) -> Int {
        Int(bytes[i]) | (Int(bytes[i + 1]) << 8)
    }

    private static func le32(_ bytes: [UInt8], _ i: Int) -> UInt32 {
        UInt32(bytes[i]) | (UInt32(bytes[i + 1]) << 8) | (UInt32(bytes[i + 2]) << 16) | (UInt32(bytes[i + 3]) << 24)
    }
}
