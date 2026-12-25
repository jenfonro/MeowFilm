import Foundation
import MeowContracts

/// Session-owned parsed media receipts and bounded progressive-media byte files.
@MainActor
public final class ShortVideoEpisodeCache {
    private struct Entry {
        let payload: FilmPlayPayload
        var access: UInt64
    }
    private let root: URL
    private let fileManager: FileManager
    private var episodes: [String: Entry] = [:]
    private var clock: UInt64 = 0
    private var byteCount: Int64 = 0
    private var byteFiles: [String: (url: URL, size: Int64, access: UInt64)] = [:]

    public init(sessionID: UUID, temporaryDirectory: URL = FileManager.default.temporaryDirectory,
                fileManager: FileManager = .default) throws {
        self.fileManager = fileManager
        root = temporaryDirectory.appendingPathComponent("film-shortvideo-cache", isDirectory: true)
            .appendingPathComponent(sessionID.uuidString.lowercased(), isDirectory: true)
        try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
    }

    public func payload(for occurrenceID: String) -> FilmPlayPayload? {
        guard var entry = episodes[occurrenceID] else { return nil }
        clock &+= 1; entry.access = clock; episodes[occurrenceID] = entry
        return entry.payload
    }

    public func insert(_ payload: FilmPlayPayload, for occurrenceID: String) {
        clock &+= 1
        episodes[occurrenceID] = Entry(payload: payload, access: clock)
        while episodes.count > 24, let oldest = episodes.min(by: { $0.value.access < $1.value.access }) {
            episodes.removeValue(forKey: oldest.key)
        }
    }

    public func mediaBytes(for identity: String) throws -> Data? {
        guard let url = cachedMediaURL(for: identity) else { return nil }
        return try Data(contentsOf: url, options: .mappedIfSafe)
    }

    public func cachedMediaURL(for identity: String) -> URL? {
        guard var entry = byteFiles[identity] else { return nil }
        clock &+= 1; entry.access = clock; byteFiles[identity] = entry
        return entry.url
    }

    public func storeMediaBytes(_ data: Data, for identity: String) throws {
        let name = Data(identity.utf8).base64EncodedString().replacingOccurrences(of: "/", with: "_")
        let url = root.appendingPathComponent(name, isDirectory: false)
        try data.write(to: url, options: .atomic)
        if let old = byteFiles[identity] { byteCount -= old.size }
        clock &+= 1
        byteFiles[identity] = (url, Int64(data.count), clock)
        byteCount += Int64(data.count)
        while byteCount > 256 * 1024 * 1024,
              let oldest = byteFiles.min(by: { $0.value.access < $1.value.access }) {
            try fileManager.removeItem(at: oldest.value.url)
            byteCount -= oldest.value.size
            byteFiles.removeValue(forKey: oldest.key)
        }
    }

    public func cachedInput(for input: PlaybackVideoInput) throws -> PlaybackVideoInput {
        guard isProgressiveDirect(input), input.requestContext.headers.isEmpty else { return input }
        let key = input.resourceID + "\u{1f}" + input.url.absoluteString
        guard let url = cachedMediaURL(for: key) else { return input }
        return try PlaybackVideoInput(resourceID: input.resourceID, url: url, title: input.title,
            format: input.format, startPosition: input.startPosition, decryption: input.decryption)
    }

    public func cacheDirectMediaBytes(for input: PlaybackVideoInput) async throws {
        guard isProgressiveDirect(input), input.requestContext.headers.isEmpty,
              try mediaBytes(for: input.resourceID + "\u{1f}" + input.url.absoluteString) == nil else { return }
        let (download, response) = try await URLSession.shared.download(from: input.url)
        guard let response = response as? HTTPURLResponse, (200..<300).contains(response.statusCode),
              response.url?.scheme?.lowercased() == input.url.scheme?.lowercased(),
              response.url?.host?.lowercased() == input.url.host?.lowercased() else { return }
        let attributes = try fileManager.attributesOfItem(atPath: download.path)
        guard let size = attributes[.size] as? NSNumber, size.int64Value <= 256 * 1024 * 1024 else { return }
        let bytes = try Data(contentsOf: download, options: .mappedIfSafe)
        try storeMediaBytes(bytes, for: input.resourceID + "\u{1f}" + input.url.absoluteString)
    }

    private func isProgressiveDirect(_ input: PlaybackVideoInput) -> Bool {
        if input.format == .progressive { return true }
        guard input.format == .automatic else { return false }
        return ["mp4", "mkv", "webm"].contains(input.url.pathExtension.lowercased())
    }

    public func invalidate(occurrenceID: String) {
        episodes.removeValue(forKey: occurrenceID)
        let matching = byteFiles.filter { $0.key.hasPrefix(occurrenceID + "\u{1f}") }
        for (identity, entry) in matching {
            try? fileManager.removeItem(at: entry.url)
            byteCount -= entry.size
            byteFiles.removeValue(forKey: identity)
        }
    }

    public func close() throws {
        episodes.removeAll(); byteFiles.removeAll(); byteCount = 0
        if fileManager.fileExists(atPath: root.path) { try fileManager.removeItem(at: root) }
    }
}
