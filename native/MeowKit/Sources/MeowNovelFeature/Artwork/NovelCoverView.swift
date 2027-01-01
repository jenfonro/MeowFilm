#if os(iOS)
import UIKit
import MeowDebug
import MeowUI

@MainActor
final class NovelCoverView: UIImageView, DebugImageInspectable, PageThemeable {
    private nonisolated(unsafe) var task: Task<Void, Never>?
    private var key: NovelImageStore.Key?
    private var fallbackKey: NovelImageStore.Key?
    private var failed = false
    private var representedBookIdentity: String?
    private let placeholder = UIImageView(image: PageIcon.system(.bookClosed, pointSize: 20))

    override init(frame: CGRect = .zero) {
        super.init(frame: frame)
        contentMode = .scaleAspectFill
        clipsToBounds = true
        placeholder.contentMode = .scaleAspectFit
        addSubview(placeholder)
        placeholder.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            placeholder.centerXAnchor.constraint(equalTo: centerXAnchor),
            placeholder.centerYAnchor.constraint(equalTo: centerYAnchor),
            placeholder.widthAnchor.constraint(equalToConstant: 26),
            placeholder.heightAnchor.constraint(equalToConstant: 26)
        ])
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(book: NovelBook, source: NovelSource?, fallback: (book: NovelBook, source: NovelSource)?,
                   images: NovelImageStore, load: Bool) {
        let nextBookIdentity = "\(book.installationId)\u{1F}\(book.bookUrl)"
        let sameBook = representedBookIdentity == nextBookIdentity
        let primary = source.flatMap { book.coverUrl.isEmpty ? nil : (book, $0) }
        let fallback = fallback.flatMap { $0.book.coverUrl.isEmpty ? nil : $0 }
        let next = primary.map { NovelImageStore.Key(source: $0.1, bookUrl: $0.0.bookUrl, url: $0.0.coverUrl, kind: "cover") }
        let nextFallback = fallback.map { NovelImageStore.Key(source: $0.source, bookUrl: $0.book.bookUrl, url: $0.book.coverUrl, kind: "cover") }
        if sameBook, key == next, fallbackKey == nextFallback, image != nil || task != nil || failed || !load { return }
        task?.cancel(); task = nil
        representedBookIdentity = nextBookIdentity
        key = next; fallbackKey = nextFallback; failed = false
        accessibilityLabel = book.name + "封面"
        let candidates = [primary, fallback].compactMap { $0 }
        for (candidate, candidateSource) in candidates {
            if let cached = images.cached(source: candidateSource, bookUrl: candidate.bookUrl, url: candidate.coverUrl, kind: "cover") {
                if image !== cached { image = cached }; placeholder.isHidden = true; return
            }
        }
        if candidates.isEmpty || !sameBook { image = nil; placeholder.isHidden = false }
        guard !candidates.isEmpty, load else { return }
        task = Task { [weak self] in
            for (candidate, candidateSource) in candidates {
                do {
                    let result = try await images.read(source: candidateSource, book: candidate, url: candidate.coverUrl, kind: "cover")
                    guard !Task.isCancelled, let self, self.key == next, self.fallbackKey == nextFallback else { return }
                    self.image = result; self.placeholder.isHidden = true; self.task = nil
                    return
                } catch {
                    guard !Task.isCancelled, let self, self.key == next, self.fallbackKey == nextFallback else { return }
                }
            }
            guard !Task.isCancelled, let self, self.key == next, self.fallbackKey == nextFallback else { return }
            self.failed = true; self.task = nil
        }
    }

    func cancelPendingLoad() { task?.cancel(); task = nil; failed = false }
    func prepareForReuse() { task?.cancel(); task = nil; image = nil; placeholder.isHidden = false; failed = false; key = nil; fallbackKey = nil; representedBookIdentity = nil }
    func applyTheme(_ theme: PageTheme) { placeholder.tintColor = UIColor(theme.muted); backgroundColor = UIColor(theme.surface) }
    func debugDescribeImage() -> DebugImageSnapshot {
        DebugImageSnapshot(state: task != nil ? "loading" : failed ? "failed" : image != nil ? "loaded" : "idle", address: key?.url ?? "", slot: nil, admitted: image != nil, hasSource: key != nil, pixelWidth: image?.cgImage?.width, pixelHeight: image?.cgImage?.height, canRetry: failed, errorCode: failed ? "IMAGE_LOAD_FAILED" : nil)
    }
    nonisolated deinit { task?.cancel() }
}
#endif
