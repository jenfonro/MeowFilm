#if os(iOS)
import UIKit
import MeowDebug
import MeowUI

@MainActor
final class NovelCoverView: UIImageView, DebugImageInspectable, PageThemeable {
    private nonisolated(unsafe) var task: Task<Void, Never>?
    private var key: NovelImageStore.Key?
    private var failed = false
    private let placeholder = UIImageView(image: UIImage(systemName: "book.closed", withConfiguration: UIImage.SymbolConfiguration(pointSize: 20, weight: .regular)))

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

    func configure(book: NovelBook, source: NovelSource?, images: NovelImageStore, load: Bool) {
        let next = source.map { NovelImageStore.Key(source: $0, bookUrl: book.bookUrl, url: book.coverUrl, kind: "cover") }
        if key == next {
            if image != nil || task != nil || failed || !load { return }
        } else {
            prepareForReuse()
            key = next
        }
        accessibilityLabel = book.name + "封面"
        guard let source, !book.coverUrl.isEmpty else { return }
        if let cached = images.cached(source: source, bookUrl: book.bookUrl, url: book.coverUrl, kind: "cover") {
            image = cached; placeholder.isHidden = true; return
        }
        guard load else { return }
        task = Task { [weak self] in
            do {
                let result = try await images.read(source: source, book: book, url: book.coverUrl, kind: "cover")
                guard !Task.isCancelled, let self, self.key == next else { return }
                self.image = result; self.placeholder.isHidden = true; self.task = nil
            } catch {
                guard !Task.isCancelled, let self, self.key == next else { return }
                self.failed = true; self.task = nil
            }
        }
    }
    func cancelPendingLoad() { task?.cancel(); task = nil; failed = false }
    func prepareForReuse() { task?.cancel(); task = nil; image = nil; placeholder.isHidden = false; failed = false; key = nil }
    func applyTheme(_ theme: PageTheme) { placeholder.tintColor = UIColor(theme.muted); backgroundColor = UIColor(theme.surface) }
    func debugDescribeImage() -> DebugImageSnapshot {
        DebugImageSnapshot(state: task != nil ? "loading" : failed ? "failed" : image != nil ? "loaded" : "idle", address: key?.url ?? "", slot: nil, admitted: image != nil, hasSource: key != nil, pixelWidth: image?.cgImage?.width, pixelHeight: image?.cgImage?.height, canRetry: failed, errorCode: failed ? "IMAGE_LOAD_FAILED" : nil)
    }
    nonisolated deinit { task?.cancel() }
}
#endif
