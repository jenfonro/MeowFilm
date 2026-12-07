import MeowUI
import MeowContracts
import MeowMusicNativeService
import MeowMusicPlatform
import Foundation

public enum MusicPlaybackDestination: Equatable, Sendable {
    case player, queue, sources
}
