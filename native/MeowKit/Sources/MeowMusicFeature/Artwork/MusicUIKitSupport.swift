#if os(iOS)
import MeowContracts
import MeowMusicNativeService
import MeowMusicPlatform
import UIKit
import MeowDebug
import MeowUI

@MainActor
public class MusicPageViewController: PageViewController {
    public let appearance: MusicAppearancePreferencesStore
    public init(appearance: MusicAppearancePreferencesStore, themeProvider: any PageThemeProviding) {
        self.appearance = appearance
        super.init(themeProvider: themeProvider)
    }
}

@MainActor
public final class MusicArtworkImages {
    private final class WeakArtworkView {
        weak var view: MusicArtworkView?
        init(_ view: MusicArtworkView) { self.view = view }
    }

    fileprivate let images: ArtworkImages
    let effects = MusicArtworkEffectsCache()
    private var sourceResolution: MusicSongService?
    private weak var services: MusicNativeApplication?
    private var coverDetails: [String: Task<Void, Error>] = [:]
    private var failedViews: [ObjectIdentifier: WeakArtworkView] = [:]

    public convenience init() {
        self.init(http: MusicArtworkHTTP())
    }

    init(http: MusicArtworkHTTP) {
        images = ArtworkImages(maximumBytes: 4 * 1_024 * 1_024) { try await http.read($0) }
    }

    func cached(_ url: URL, maxPixelSize: Int? = nil) -> UIImage? { images.cached(url, maxPixelSize: maxPixelSize) }
    var revision: UUID { images.revision }

    public func debugCacheStats() -> DebugJSONValue {
        .object([
            "images": images.debugCacheStats(),
            "effects": effects.debugStats(),
            "trackedFailedViews": .int(failedViews.count),
        ])
    }

    public func debugClearMemoryCache() {
        effects.clear()
        images.debugClearMemoryCache()
    }

    public func configure(byteCache: (any ArtworkByteCaching)?, sourceResolution: MusicSongService?) {
        images.setByteCache(byteCache)
        self.sourceResolution = sourceResolution
    }
    func bind(services: MusicNativeApplication) {
        self.services = services
        sourceResolution = services.songs
    }
    func resolveCover(songID: String, visible: () -> Bool) async throws -> URL? {
        guard let services else { return nil }
        var song = try await services.songs.readSong(songID)
        if let url = song.coverURL { return url }
        let policy = try await services.preferences.metadataPreferences()
        let enabled = policy.platforms.filter { policy.enabledPlatforms.contains($0) }
        var detailFailure: Error?
        for platform in enabled {
            for source in song.sources where source.platform == platform.rawValue && !source.nativeID.isEmpty {
                guard self.services === services, visible() else { throw CancellationError() }
                do {
                    try await fetchCoverDetail(source, platform: platform, services: services)
                } catch {
                    let failure = MusicServiceError.sanitized(error)
                    guard MusicSourceFailureClassifier.mayTryAnother(failure)
                            || MusicSourceFailureClassifier.isContentFailure(failure)
                            || failure == .verificationRequired || failure.isAuthenticationFailure else { throw error }
                    DebugRuntime.logError(.musicCatalog, sub: "artwork", event: "detail.failed", error: error)
                    detailFailure = error
                }
                song = try await services.songs.readSong(songID)
                if let url = song.coverURL { return url }
            }
        }
        for platform in enabled where !song.sources.contains(where: { $0.platform == platform.rawValue }) {
            guard self.services === services, visible() else { throw CancellationError() }
            _ = try await services.matcher.discover(song, platforms: [platform])
            song = try await services.songs.readSong(songID)
            if let url = song.coverURL { return url }
        }
        if let detailFailure { throw detailFailure }
        return nil
    }

    private func fetchCoverDetail(_ source: MusicSongSource, platform: MusicPlatformID,
                                  services: MusicNativeApplication) async throws {
        if let pending = coverDetails[source.sourceKey] { return try await pending.value }
        let task = Task {
            guard let detail = try await services.platformCatalog.song(platform: platform, id: source.nativeID),
                  let match = detail.sources.first(where: { $0.sourceKey == source.sourceKey }),
                  match.text("img") != source.text("img"),
                  MusicArtworkURL.normalized(match.text("img")) != nil else { return }
            let policy = try await services.preferences.metadataPreferences()
            try await services.songs.adoptSongs([detail], authoritative: true, metadataPolicy: policy)
        }
        coverDetails[source.sourceKey] = task
        defer { coverDetails[source.sourceKey] = nil }
        try await task.value
    }

    func read(_ url: URL) async throws -> (UIImage, Data?, URL) {
        let value = try await images.read(url)
        return (value.0, value.1, url)
    }
    func failed(songID: String, url: URL, attempted: Set<URL>) async throws -> URL? {
        try await sourceResolution?.failedArtwork(songID: songID, url: url)
    }
    func succeeded(songID: String, url: URL, replacing requested: URL) async throws {
        try await sourceResolution?.succeededArtwork(songID: songID, url: url)
    }

    fileprivate func registerFailed(_ view: MusicArtworkView) {
        failedViews[ObjectIdentifier(view)] = WeakArtworkView(view)
    }

    fileprivate func unregisterFailed(_ view: MusicArtworkView) {
        failedViews.removeValue(forKey: ObjectIdentifier(view))
    }

    /// Retries only currently-visible artwork views that recorded a retryable failure — zero `subviews` crawling.
    public func retryFailedVisible() {
        var stale: [ObjectIdentifier] = []
        let snapshot = Array(failedViews)
        for (id, box) in snapshot {
            guard let view = box.view else { stale.append(id); continue }
            if view.isEligibleForVisibleRetry {
                view.retryFailedLoad()
            }
        }
        for id in stale { failedViews.removeValue(forKey: id) }
    }

    public func close() async {
        services = nil
        for task in Array(coverDetails.values) { _ = await task.result }
        failedViews.removeAll()
        effects.clear()
        await images.close()
    }
}

/// A queue or history page keeps resolved URLs across cell reuse, including exhausted lookups.
@MainActor
final class MusicSongListArtwork {
    let images = ArtworkListImages()
    private var inputs: [String: URL] = [:]
    private var members = Set<String>()
    private var selections: [String: URL] = [:]
    private var exhausted = Set<String>()
    private var reads: [String: Task<URL?, Error>] = [:]
    private let visible = NSHashTable<MusicArtworkView>.weakObjects()

    func retain(_ songs: [MusicSong]) {
        let ids = Set(songs.map(\.songID))
        let urls = Dictionary(songs.compactMap { song in song.coverURL.map { (song.songID, $0) } },
                              uniquingKeysWith: { first, _ in first })
        let unchanged = ids.filter { inputs[$0] == urls[$0] }
        selections = selections.filter { unchanged.contains($0.key) }
        exhausted.formIntersection(unchanged)
        reads = reads.filter { unchanged.contains($0.key) }
        inputs = urls
        members = ids
        retainImages()
    }

    private func retainImages() { images.retain(Set(inputs.values).union(selections.values)) }

    func setVisible(_ view: MusicArtworkView, _ value: Bool) {
        if value { visible.add(view) } else { visible.remove(view) }
    }

    func selected(_ song: MusicSong) -> URL? {
        exhausted.contains(song.songID) ? nil : selections[song.songID] ?? song.coverURL
    }

    func resolve(_ id: String, failed: URL?, using owner: MusicArtworkImages) async throws -> URL? {
        if let read = reads[id] { return try await read.value }
        if failed == nil, exhausted.contains(id) || selections[id] != nil { return selections[id] }
        let task = Task<URL?, Error> { [weak self] in
            if let failed, let next = try await owner.failed(songID: id, url: failed, attempted: [failed]) {
                return next
            }
            return try await owner.resolveCover(songID: id) { [weak self] in
                self?.visible.allObjects.contains { $0.representedSongID == id } == true
            }
        }
        reads[id] = task
        defer { if reads[id] == task { reads[id] = nil } }
        let url = try await task.value
        if reads[id] == task, members.contains(id) {
            selections[id] = url
            if url == nil { exhausted.insert(id) } else { exhausted.remove(id) }
            retainImages()
        }
        return url
    }
}

@MainActor
final class MusicArtworkView: ArtworkView {
    private weak var sharedImages: MusicArtworkImages?
    fileprivate private(set) var representedSongID: String?
    weak var songList: MusicSongListArtwork? {
        didSet {
            guard oldValue !== songList else { return }
            oldValue?.setVisible(self, false)
            listImages = songList?.images
            defersLoadUntilListVisible = songList != nil
            if isListVisible { songList?.setVisible(self, true) }
        }
    }
    private var isListVisible = false

    override func setListVisible(_ visible: Bool) {
        guard visible != isListVisible else { return }
        isListVisible = visible
        songList?.setVisible(self, visible)
        super.setListVisible(visible)
        if visible, requestedURL == nil { resolveListArtwork(failed: nil) }
    }

    private func resolveListArtwork(failed: URL?) {
        guard let songList, let id = representedSongID, let sharedImages else { return }
        let input = inputURL
        selectionTask = Task { [weak self] in
            do {
                let next = try await songList.resolve(id, failed: failed, using: sharedImages)
                guard let self, representedSongID == id, inputURL == input, self.songList === songList else { return }
                requestedURL = next
                selectionOriginURL = next
                loadSelected(next, songID: id)
            } catch {
                if error is CancellationError {
                    if let self, representedSongID == id, inputURL == input, self.songList === songList {
                        requestedURL = nil
                    }
                } else {
                    DebugRuntime.logError(.musicCatalog, sub: "artwork", event: "resolve.failed", error: error)
                }
            }
        }
    }
    private var representedDisplayIdentity: String?
    private var inputURL: URL?
    private var requestedURL: URL?
    private var selectionOriginURL: URL?
    private var attempted: Set<URL> = []
    private var selectionTask: Task<Void, Never>?

    init(size: CGFloat = 48, images: MusicArtworkImages? = nil) {
        sharedImages = images
        super.init(size: size, images: images?.images)
        decodeMaxPixelSize = size > 0 ? max(1, Int(ceil(size * 3))) : nil
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func bind(images: MusicArtworkImages) {
        if sharedImages !== images {
            sharedImages?.unregisterFailed(self)
            sharedImages = images
            attachImages(images.images)
        }
    }

    func load(_ track: MusicSong, images: MusicArtworkImages? = nil) {
        if let images { bind(images: images) }
        if representedSongID == track.songID, inputURL == track.coverURL {
            loadSelected(requestedURL, songID: track.songID)
            return
        }
        sharedImages?.unregisterFailed(self)
        representedSongID = track.songID; inputURL = track.coverURL
        requestedURL = songList.map { $0.selected(track) } ?? track.coverURL
        representedDisplayIdentity = nil
        selectionOriginURL = requestedURL
        attempted.removeAll()
        super.load(requestedURL, displayIdentity: track.songID)
        if isListVisible, requestedURL == nil { resolveListArtwork(failed: nil) }
    }
    func load(_ url: URL?, images: MusicArtworkImages? = nil) {
        load(url, displayIdentity: nil, images: images)
    }
    func load(_ url: URL?, displayIdentity: String?, images: MusicArtworkImages? = nil) {
        if let images { bind(images: images) }
        if representedSongID == nil, representedDisplayIdentity == displayIdentity, inputURL == url {
            super.load(url, displayIdentity: displayIdentity)
            return
        }
        sharedImages?.unregisterFailed(self)
        representedSongID = nil; representedDisplayIdentity = displayIdentity; inputURL = url; requestedURL = url; selectionOriginURL = url; attempted.removeAll()
        super.load(url, displayIdentity: displayIdentity)
    }
    override func didLoadImage(_ image: UIImage, data: Data?) {
        sharedImages?.unregisterFailed(self)
        if let sharedImages, let songID = representedSongID, let url = requestedURL,
           let requested = selectionOriginURL, url != requested {
            selectionOriginURL = url
            selectionTask = Task { [sharedImages] in
                do { try await sharedImages.succeeded(songID: songID, url: url, replacing: requested) }
                catch { DebugRuntime.logError(.musicCatalog, sub: "artwork", event: "selection.failed", error: error) }
            }
        }
        super.didLoadImage(image, data: data)
    }
    override func didFailImage(_ url: URL) {
        if songList != nil {
            resolveListArtwork(failed: url)
            super.didFailImage(url)
            return
        }
        sharedImages?.registerFailed(self)
        guard let sharedImages, let songID = representedSongID, requestedURL == url else {
            super.didFailImage(url)
            return
        }
        attempted.insert(url)
        let attempted = attempted, images = sharedImages, origin = selectionOriginURL ?? url
        selectionTask = Task { [weak self] in
            do {
                let next = try await images.failed(songID: songID, url: origin, attempted: attempted.union([origin]))
                guard !Task.isCancelled, let self, self.representedSongID == songID, self.requestedURL == url else { return }
                self.requestedURL = next; self.loadSelected(next, songID: songID)
            } catch {
                if !(error is CancellationError) && !Task.isCancelled {
                    DebugRuntime.logError(.musicCatalog, sub: "artwork", event: "fallback.failed", error: error, level: .warn)
                }
            }
        }
        super.didFailImage(url)
    }
    override func didFailImage(_ url: URL, error: Error) {
        didFailImage(url)
    }
    private func loadSelected(_ url: URL?, songID: String) { super.load(url, displayIdentity: songID) }

    private var hasPendingRetryableFailure: Bool {
        hasRetryableFailure || (requestedURL == nil && !attempted.isEmpty && inputURL != nil && representedSongID != nil)
    }

    override func retryFailedLoad() {
        guard hasPendingRetryableFailure else { return }
        sharedImages?.unregisterFailed(self)
        if requestedURL == nil, !attempted.isEmpty, let inputURL, let songID = representedSongID {
            attempted.removeAll(); requestedURL = inputURL; selectionOriginURL = inputURL
            loadSelected(inputURL, songID: songID)
        } else {
            super.retryFailedLoad()
        }
    }

    var isEligibleForVisibleRetry: Bool {
        guard let window, !isHidden, alpha > 0,
              convert(bounds, to: window).intersects(window.bounds) else { return false }
        return true
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if songList == nil, hasPendingRetryableFailure, isEligibleForVisibleRetry {
            retryFailedLoad()
        }
    }

}

#endif
