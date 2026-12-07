import MeowMusicPlatform
import MeowMusicNativeService
import MeowContracts
import MeowUI
/// Mirrors b900c259 audio-quality.js / orderedSettings: a checked toggle is
/// locked when removing it would leave no effective quality. An enabled
/// spatial category with no enabled, recognized subtype is not effective.
enum MusicQualityTogglePolicy {
    static let categories = MusicSourceQualityPolicy.groups
    static let spatialTypes = MusicSourceQualityPolicy.spatialTypes

    static func ordered(_ stored: [String], spatial: Bool) -> [String] {
        let allowed = spatial ? spatialTypes : categories
        var seen = Set<String>()
        return (stored + allowed).filter { allowed.contains($0) && seen.insert($0).inserted }
    }
}
