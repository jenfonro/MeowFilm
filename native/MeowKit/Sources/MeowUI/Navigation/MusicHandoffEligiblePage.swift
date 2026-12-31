import Foundation

/// Neutral protocol for pages eligible to prompt cross-device music playback handoff.
/// Coordinators query this protocol instead of downcasting concrete feature controllers.
@MainActor
public protocol MusicHandoffEligiblePage: AnyObject {
    var isMusicHandoffEligible: Bool { get }
}
