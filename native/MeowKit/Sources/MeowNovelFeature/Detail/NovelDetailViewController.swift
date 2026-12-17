#if os(iOS)
import UIKit
import Combine
import MeowUI

@MainActor
public final class NovelDetailViewController: PageViewController {
    public var onRead: ((NovelBook) -> Void)?
    let feature: NovelFeature
    var book: NovelBook
    private let titleLabel = UILabel(), author = UILabel(), intro = UILabel(), latest = UILabel()
    private let cover = UIImageView(), coverPlaceholder = UIImageView()
    private let shelf = UIButton(type: .system), read = UIButton(type: .system)
    private var metadataLoaded = false
    private var coverURL: String?
    private var coverTask: Task<Void, Never>?
    public init(book: NovelBook, feature: NovelFeature, themeProvider: any PageThemeProviding) {
        self.book = book; self.feature = feature; super.init(themeProvider: themeProvider)
    }
    deinit { coverTask?.cancel() }
    public override func viewDidLoad() {
        pageTitle = "书籍详情"; super.viewDidLoad(); view.accessibilityIdentifier = "novel.detail"
        titleLabel.font = .preferredFont(forTextStyle: .title1); titleLabel.numberOfLines = 0
        author.font = .preferredFont(forTextStyle: .subheadline)
        intro.numberOfLines = 0; intro.font = .preferredFont(forTextStyle: .body)
        latest.font = .preferredFont(forTextStyle: .footnote); latest.numberOfLines = 0
        cover.contentMode = .scaleAspectFill; cover.clipsToBounds = true; cover.layer.cornerRadius = 10
        cover.translatesAutoresizingMaskIntoConstraints = false
        coverPlaceholder.image = UIImage(systemName: "book.closed")
        coverPlaceholder.contentMode = .center; coverPlaceholder.translatesAutoresizingMaskIntoConstraints = false
        cover.addSubview(coverPlaceholder)
        for label in [titleLabel, author, intro, latest] { label.adjustsFontForContentSizeCategory = true }
        read.accessibilityIdentifier = "novel.detail.read"
        read.addAction(UIAction { [weak self] _ in guard let self else { return }; onRead?(book) }, for: .touchUpInside)
        shelf.accessibilityIdentifier = "novel.detail.shelf"
        shelf.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            runPageTask(key: "shelf") { [weak self] in
                guard let self else { return }
                try await feature.setShelf(book, present: !onShelf)
                render()
            }
        }, for: .touchUpInside)
        let meta = UIStackView(arrangedSubviews: [titleLabel, author, latest]); meta.axis = .vertical; meta.spacing = 8
        let header = UIStackView(arrangedSubviews: [cover, meta]); header.axis = .horizontal; header.alignment = .top; header.spacing = 16
        let buttons = UIStackView(arrangedSubviews: [shelf, read]); buttons.distribution = .fillEqually
        let stack = UIStackView(arrangedSubviews: [header, buttons, intro]); stack.axis = .vertical; stack.spacing = 20
        let scroll = UIScrollView(); view.addSubview(scroll); scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(stack); stack.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: contentTopAnchor), scroll.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor), scroll.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
            stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 24),
            stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -24),
            stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -24),
            stack.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor, constant: -48),
            buttons.heightAnchor.constraint(equalToConstant: 48),
            cover.widthAnchor.constraint(equalToConstant: 96), cover.heightAnchor.constraint(equalToConstant: 136),
            coverPlaceholder.centerXAnchor.constraint(equalTo: cover.centerXAnchor),
            coverPlaceholder.centerYAnchor.constraint(equalTo: cover.centerYAnchor)])
        observeDistinct(feature.$local.eraseToAnyPublisher(), whenVisible: true) { [weak self] _ in self?.render() }; render()
    }
    public override func pageDidBecomeVisible() {
        feature.web.resume()
        render()
        guard !metadataLoaded else { return }
        runPageTask(key: "detail") { [weak self] in
            guard let self else { return }
            let source = try feature.source(for: book)
            let result = try await feature.sourcesClient.detail(book, source: source)
            guard !Task.isCancelled, feature.accepts(source) else { return }
            book = result; metadataLoaded = true; render()
        }
    }
    public override func pageDidBecomeInactive() {
        feature.web.suspend(); cancelObservationTask(key: "detail")
        coverTask?.cancel(); coverTask = nil
    }
    public override func pageDidBecomeHidden() {
        guard !isCoveredByOwnedNovelWeb(feature) else { return }
        if navigationController?.topViewController !== self || UIApplication.shared.applicationState != .active {
            feature.web.suspend()
            cancelObservationTask(key: "detail")
        }
    }
    public override func applyTheme() {
        super.applyTheme()
        guard isViewLoaded else { return }
        for label in [titleLabel, intro] { label.textColor = UIColor(theme.ink) }
        for label in [author, latest] { label.textColor = UIColor(theme.muted) }
        cover.backgroundColor = UIColor(theme.surface)
        coverPlaceholder.tintColor = UIColor(theme.muted)
        shelf.tintColor = UIColor(theme.ink)
        read.tintColor = UIColor(theme.accent)
    }
    private var matchingEntry: NovelLibraryEntry? {
        feature.local.entries.first { $0.id == book.id || $0.book.installationId == book.installationId && $0.book.bookUrl == book.bookUrl }
    }
    private var onShelf: Bool { matchingEntry?.onShelf == true }
    private func render() {
        titleLabel.text = book.name; author.text = book.author; intro.text = book.intro; latest.text = book.latestChapterTitle
        shelf.setTitle(onShelf ? "移出书架" : "加入书架", for: .normal)
        read.setTitle(matchingEntry?.anchor != nil ? "继续阅读" : "开始阅读", for: .normal)
        let nextCover = book.coverUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedCover = nextCover.isEmpty ? nil : nextCover
        if coverURL != normalizedCover {
            coverTask?.cancel(); coverTask = nil
            coverURL = normalizedCover
            cover.image = nil; coverPlaceholder.isHidden = false
            if let url = normalizedCover, let source = try? feature.source(for: book) {
                let currentBook = book
                coverTask = Task { [weak self, images = feature.images] in
                    let image = try? await images.read(source: source, book: currentBook, url: url, kind: "cover")
                    guard let self, !Task.isCancelled, self.coverURL == url else { return }
                    self.cover.image = image
                    self.coverPlaceholder.isHidden = image != nil
                }
            }
        }
    }
}

#endif
