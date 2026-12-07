// SPDX-License-Identifier: GPL-3.0-only
// iWebPlus b900c259 app-colors.js cover()/prime(): sample the actual display
// image, never initiate a second fetch for a palette. The native mount gate
// obtains its cover ticket BEFORE AsyncImage exists. Request identity separates
// old phases; preference changes re-sample the retained successful Image.
import MeowContracts
import MeowMusicNativeService
import MeowMusicPlatform
import Foundation
import MeowUI
#if os(iOS) || os(macOS)
import Combine

struct MusicNowPlayingArtworkRequest: Hashable {
    let identity: MusicAppearanceSongIdentity?
    let url: URL?
    var artworkID: String { url?.absoluteString ?? "" }

    init(track: MusicRemoteTrack?) {
        identity = track.map { MusicAppearanceSongIdentity(track: $0) }
        url = track?.artwork
    }
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.identity == rhs.identity && lhs.artworkID.utf16.elementsEqual(rhs.artworkID.utf16)
    }
    func hash(into hasher: inout Hasher) {
        hasher.combine(identity.map { Data($0.stableKey.utf8) })
        hasher.combine(Data(artworkID.utf8))
    }
}

struct MusicSystemArtwork: Equatable {
    let identity: MusicArtworkIdentity
    let data: Data
    func matches(_ track: MusicRemoteTrack) -> Bool {
        identity.songKey == MusicAppearanceSongIdentity(track: track).stableKey
    }
}

@MainActor final class MusicSystemArtworkState: ObservableObject {
    @Published private(set) var displayedArtwork: MusicSystemArtwork?
    @Published private(set) var systemArtworkTarget: MusicArtworkIdentity?
    @Published private(set) var systemArtworkEnabled = true
    private(set) var displayArtworkID: String?

    func select(_ track: MusicRemoteTrack) {
        let identity = MusicArtworkIdentity(songKey: MusicAppearanceSongIdentity(track: track).stableKey,
                                           artworkID: track.artwork?.absoluteString ?? "")
        if systemArtworkTarget != identity {
            systemArtworkTarget = identity; displayArtworkID = identity.artworkID
            displayedArtwork = nil
        }
        setEnabled(true)
    }
    func setEnabled(_ enabled: Bool) {
        guard systemArtworkEnabled != enabled else { return }
        systemArtworkEnabled = enabled
        if !enabled { displayedArtwork = nil }
    }
    func accepts(_ identity: MusicArtworkIdentity) -> Bool {
        systemArtworkEnabled && systemArtworkTarget == identity
    }
    func apply(_ data: Data, identity: MusicArtworkIdentity) -> Bool {
        guard accepts(identity), !data.isEmpty else { return false }
        let next = MusicSystemArtwork(identity: identity, data: data)
        if displayedArtwork != next { displayedArtwork = next }
        return true
    }
}

@MainActor final class MusicNowPlayingArtworkState {
    private(set) var isReady = false
    private(set) var samplingRevision: MusicArtworkIdentity?
    var artworkRevision: MusicArtworkIdentity? { identity }
    private var rendering = false
    private var sampled = false
    private var request: MusicNowPlayingArtworkRequest?
    private weak var appearance: MusicAppearancePreferencesStore?

    @discardableResult func activate(_ request: MusicNowPlayingArtworkRequest,
                                    appearance: MusicAppearancePreferencesStore?, rendering: Bool = true) -> Bool {
        guard self.request != request || self.appearance !== appearance || !isReady else { return false }
        self.request = request; self.appearance = appearance; self.rendering = rendering
        appearance?.selectSong(request.identity)
        sampled = false; isReady = true; preferencesChanged()
        return true
    }
    func preferencesChanged() {
        guard isReady, let request, let identity = request.identity else { samplingRevision = nil; return }
        let next = appearance?.beginCover(for: identity, artworkID: request.artworkID)
        if samplingRevision != next { sampled = false; samplingRevision = next }
    }
    func becameActive() { rendering = true }
    func suspendRendering() { rendering = false }
    func artworkContextChanged() { preferencesChanged() }
    func deactivate() { isReady = false; rendering = false; sampled = false; samplingRevision = nil; request = nil }
    private var identity: MusicArtworkIdentity? {
        guard let request, let identity = request.identity else { return nil }
        return .init(songKey: identity.stableKey, artworkID: request.artworkID)
    }
    func needsArtwork(revision: MusicArtworkIdentity?) -> Bool {
        guard isReady, let identity, let appearance else { return false }
        return appearance.nowPlayingArtwork.accepts(identity) && appearance.nowPlayingArtwork.displayedArtwork?.identity != identity
    }
    func needsPalette(revision: MusicArtworkIdentity?) -> Bool {
        isReady && rendering && !sampled && revision == samplingRevision && revision != nil
    }
    @discardableResult func sample(revision: MusicArtworkIdentity?, pixels: () -> [UInt8]?) -> Bool {
        guard needsPalette(revision: revision), let revision, let rgba = pixels() else { return false }
        sampled = true
        return appearance?.applyCover(rgba: rgba, identity: revision) == true
    }
    @discardableResult func captureArtwork(revision: MusicArtworkIdentity?, encode: () -> Data?) -> Bool {
        guard needsArtwork(revision: revision), let identity, let data = encode() else { return false }
        return appearance?.nowPlayingArtwork.apply(data, identity: identity) == true
    }
}
#endif
