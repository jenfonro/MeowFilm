import Foundation

public struct ArtworkBytes: Sendable {
    public let data: Data
    public let expiresAt: Date?
    public init(data: Data, expiresAt: Date? = nil) {
        self.data = data
        self.expiresAt = expiresAt
    }
}

/// Optional persistence for the existing image loader. Revision is a local
/// clear/write fence, never an account or resource identity.
public protocol ArtworkByteCaching: Sendable {
    var revision: UUID { get }
    func read(_ url: URL) async -> ArtworkBytes?
    func store(_ data: Data, for url: URL, revision: UUID) async -> ArtworkBytes?
    func remove(_ url: URL, revision: UUID) async
    func read(resourceKey: String) async -> ArtworkBytes?
    func store(_ data: Data, forResourceKey resourceKey: String, revision: UUID) async -> ArtworkBytes?
    func remove(resourceKey: String, revision: UUID) async
}

public extension ArtworkByteCaching {
    func read(resourceKey: String) async -> ArtworkBytes? {
        guard let url = URL(string: resourceKey) else { return nil }
        return await read(url)
    }

    func store(_ data: Data, forResourceKey resourceKey: String, revision: UUID) async -> ArtworkBytes? {
        guard let url = URL(string: resourceKey) else { return nil }
        return await store(data, for: url, revision: revision)
    }

    func remove(resourceKey: String, revision: UUID) async {
        guard let url = URL(string: resourceKey) else { return }
        await remove(url, revision: revision)
    }
}
