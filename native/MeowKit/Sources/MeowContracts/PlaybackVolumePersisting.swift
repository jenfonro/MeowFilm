import Foundation

public enum PlaybackVolumeOwner: String, CaseIterable, Codable, Sendable {
    case music = "music"
    case film = "film"
}

@MainActor
public protocol PlaybackVolumePersisting: AnyObject {
    var persistenceError: String? { get }
    func volume(for owner: String) -> Double
    func saveVolume(_ volume: Double, for owner: String)
    func exportedVolumes() -> [String: Double]
    func close() async
}
