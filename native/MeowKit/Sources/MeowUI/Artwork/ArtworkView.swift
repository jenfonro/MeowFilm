#if os(iOS)
import UIKit
import MeowDebug

/// A list retains its own displayed thumbnails independently of reusable cells
/// and the process-wide decoded image budget. Each owner uses a single size.
@MainActor
public final class ArtworkListImages {
    private var resources = Set<URL>()
    private var thumbnails: [URL: UIImage] = [:]
    public init() {}

    public func retain(_ urls: Set<URL>) {
        resources = urls
        thumbnails = thumbnails.filter { urls.contains($0.key) }
    }

    fileprivate func cached(_ url: URL) -> UIImage? { thumbnails[url] }
    fileprivate func keep(_ image: UIImage, for url: URL) {
        if resources.contains(url) { thumbnails[url] = image }
    }
}

@MainActor
open class ArtworkView: UIImageView, DebugImageInspectable, PageThemeable {
    public func debugDescribeImage() -> DebugImageSnapshot {
        let state = task != nil ? "loading" : failure != nil ? "failed" : image != nil ? "loaded" : "idle"
        return DebugImageSnapshot(
            state: state,
            address: representedURL?.absoluteString ?? "",
            slot: nil,
            admitted: image != nil,
            hasSource: representedURL != nil,
            pixelWidth: image?.cgImage?.width ?? 0,
            pixelHeight: image?.cgImage?.height ?? 0,
            canRetry: failure == .retryable,
            errorCode: failure == nil ? nil : "IMAGE_LOAD_FAILED"
        )
    }

    public var decodeMaxPixelSize: Int?
    public var crossfadesOnImageChange: Bool = false
    public var onImage: ((UIImage, Data?) -> Void)?
    public var onFailure: ((URL) -> Void)?
    public var portraitCropFocus: Bool = false {
        didSet { updateContentsRect() }
    }
    public weak var listImages: ArtworkListImages?
    private var displaying = false
    open func setListVisible(_ visible: Bool) {
        displaying = visible
        if visible, let representedURL { load(representedURL, displayIdentity: displayIdentity) }
    }

    private var images: ArtworkImages?
    private var task: Task<Void, Never>?
    private var representedURL: URL?
    private var displayIdentity: String?
    private var completed = false
    private enum Failure { case retryable, deterministic }
    private var failure: Failure?
    private var focalCache: (imageID: ObjectIdentifier, y: CGFloat)?
    private var computingFocalID: ObjectIdentifier?
    private var focalTask: Task<Void, Never>?
    private static let defaultFocalY: CGFloat = 0.24

    public override var image: UIImage? {
        didSet {
            if image == nil { updateContentsRect() }
        }
    }

    public init(size: CGFloat = 48, images: ArtworkImages? = nil) {
        self.images = images
        super.init(frame: .zero)
        contentMode = .scaleAspectFill
        clipsToBounds = true
        layer.cornerRadius = max(8, size * 0.14)
        backgroundColor = .secondarySystemFill
        if size > 0 {
            NSLayoutConstraint.activate([
                widthAnchor.constraint(equalToConstant: size),
                heightAnchor.constraint(equalToConstant: size),
            ])
        }
    }

    @available(*, unavailable)
    required public init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    open func applyTheme(_ theme: PageTheme) {
        backgroundColor = UIColor(theme.chip)
    }

    public func attachImages(_ images: ArtworkImages) {
        self.images = images
    }

    public func load(_ url: URL?, displayIdentity: String? = nil, cachedData: Data? = nil) {
        if self.displayIdentity == displayIdentity, representedURL == url, task != nil || completed || failure != nil { return }
        let retainImage = displayIdentity != nil && self.displayIdentity == displayIdentity
        task = nil
        representedURL = url
        self.displayIdentity = displayIdentity
        completed = false
        failure = nil
        if !retainImage { image = nil }
        guard let url else { completed = true; return }
        guard let images, listImages == nil || displaying else { return }
        let target = decodeMaxPixelSize ?? (bounds.width > 0 && bounds.height > 0
            ? Int((max(bounds.width, bounds.height) * max(traitCollection.displayScale, 2)).rounded())
            : ArtworkImages.DecodeBucket.card.rawValue)
        if cachedData == nil, let cached = listImages?.cached(url) ?? images.cached(url, maxPixelSize: target) {
            listImages?.keep(cached, for: url)
            image = cached
            completed = true
            didLoadImage(cached, data: nil)
            return
        }
        var request: Task<Void, Never>?
        request = Task { [weak self, weak listImages] in
            do {
                let (value, data) = try await images.read(url, cachedData: cachedData, maxPixelSize: target)
                listImages?.keep(value, for: url)
                guard let self, self.task == request, self.representedURL == url else { return }
                if self.crossfadesOnImageChange && !UIAccessibility.isReduceMotionEnabled && self.image !== value {
                    UIView.transition(with: self, duration: 0.22, options: [.transitionCrossDissolve, .allowUserInteraction]) { self.image = value }
                } else { self.image = value }
                self.task = nil
                self.completed = true
                self.failure = nil
                self.didLoadImage(value, data: data)
            } catch {
                guard !Task.isCancelled, let self, self.task == request, self.representedURL == url else { return }
                self.task = nil
                if error is CancellationError || (error as? URLError)?.code == .cancelled { return }
                if let loadError = error as? ArtworkLoadError {
                    self.failure = loadError.isDeterministic ? .deterministic : .retryable
                } else {
                    switch (error as? URLError)?.code {
                    case .badURL, .unsupportedURL, .cannotDecodeRawData, .cannotDecodeContentData,
                         .dataLengthExceedsMaximum:
                        self.failure = .deterministic
                    default:
                        self.failure = .retryable
                    }
                }
                self.didFailImage(url, error: error)
            }
        }
        task = request
    }

    open func didLoadImage(_ image: UIImage, data: Data?) {
        updateContentsRect()
        onImage?(image, data)
    }
    open func didFailImage(_ url: URL) { onFailure?(url) }
    open func didFailImage(_ url: URL, error: Error) { didFailImage(url) }

    open func retryFailedLoad() {
        guard failure == .retryable, let representedURL else { return }
        failure = nil
        load(representedURL, displayIdentity: displayIdentity)
    }

    public var hasRetryableFailure: Bool { failure == .retryable }

    public override func layoutSubviews() {
        super.layoutSubviews()
        updateContentsRect()
    }

    private func updateContentsRect() {
        guard portraitCropFocus,
              let image,
              bounds.width > 0, bounds.height > 0,
              bounds.width > bounds.height * 1.15,
              image.size.height > image.size.width * 1.05 else {
            layer.contentsRect = CGRect(x: 0, y: 0, width: 1, height: 1)
            computingFocalID = nil
            focalTask?.cancel()
            focalTask = nil
            return
        }
        let rawHeight = (bounds.height / bounds.width) * (image.size.width / image.size.height)
        let height = min(0.999, max(0, rawHeight))
        let id = ObjectIdentifier(image)
        let focal: CGFloat
        if let cached = focalCache, cached.imageID == id {
            focal = cached.y
        } else {
            focal = Self.defaultFocalY
            if computingFocalID != id {
                computingFocalID = id
                startFocalComputation(for: image, id: id)
            }
        }
        let y = max(0, min(1 - height, focal - height * 0.5))
        layer.contentsRect = CGRect(x: 0, y: y, width: 1, height: height)
    }

    private func startFocalComputation(for image: UIImage, id: ObjectIdentifier) {
        focalTask?.cancel()
        focalTask = Task { [weak self] in
            let focal = await Task.detached(priority: .utility) { portraitFocalY(for: image) }.value
            guard let self, let focal, !Task.isCancelled,
                  let current = self.image, ObjectIdentifier(current) == id else { return }
            self.computingFocalID = nil
            self.focalCache = (id, focal)
            self.updateContentsRect()
        }
    }
}

/// Downsampled 32×48 edge-energy centroid biased toward the upper third so a
/// portrait poster shown in a landscape frame keeps its subject in view.
private func portraitFocalY(for image: UIImage) -> CGFloat? {
    guard let cgImage = image.cgImage else { return nil }
    let width = 32, height = 48
    guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
    var bytes = [UInt8](repeating: 0, count: width * height * 4)
    let rendered = bytes.withUnsafeMutableBytes { storage -> Bool in
        guard let context = CGContext(
            data: storage.baseAddress, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: width * 4, space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        ) else { return false }
        context.interpolationQuality = .low
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        return true
    }
    guard rendered else { return nil }
    func luminance(_ offset: Int) -> Double {
        0.2126 * Double(bytes[offset]) + 0.7152 * Double(bytes[offset + 1]) + 0.0722 * Double(bytes[offset + 2])
    }
    var weighted = 0.0
    var total = 0.0
    for row in 1..<height {
        var energy = 0.0
        for column in 0..<width {
            let offset = (row * width + column) * 4
            energy += abs(luminance(offset) - luminance(offset - width * 4))
        }
        weighted += energy * (Double(row) + 0.5) / Double(height)
        total += energy
    }
    guard total > 0 else { return nil }
    return min(0.34, max(0.18, CGFloat(weighted / total)))
}
#endif
