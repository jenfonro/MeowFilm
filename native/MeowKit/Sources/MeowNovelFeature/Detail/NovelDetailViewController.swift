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
    public init(book: NovelBook, feature: NovelFeature, themeProvider: any PageThemeProviding) {
        self.book = book; self.feature = feature; super.init(themeProvider: themeProvider)
    }
    public override func viewDidLoad() {
        pageTitle = "书籍详情"; super.viewDidLoad(); view.accessibilityIdentifier = "novel.detail"
        titleLabel.font = .preferredFont(forTextStyle: .title1); titleLabel.numberOfLines = 0
        author.font = .preferredFont(forTextStyle: .subheadline)
        intro.numberOfLines = 0; intro.font = .preferredFont(forTextStyle: .body)
        latest.font = .preferredFont(forTextStyle: .footnote); latest.numberOfLines = 0
        cover.contentMode = .scaleAspectFill; cover.clipsToBounds = true; cover.layer.cornerRadius = 10
        cover.backgroundColor = UIColor.secondarySystemBackground
        coverPlaceholder.image = UIImage(systemName: "book.closed"); coverPlaceholder.tintColor = .secondaryLabel
        coverPlaceholder.contentMode = .center; cover.addSubview(coverPlaceholder)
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
        let buttons = UIStackView(arrangedSubviews: [shelf, read]); buttons.distribution = .fillEqually
        let stack = UIStackView(arrangedSubviews: [cover, titleLabel, author, latest, buttons, intro]); stack.axis = .vertical; stack.spacing = 20
        cover.translatesAutoresizingMaskIntoConstraints = false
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
            buttons.heightAnchor.constraint(equalToConstant: 48), cover.widthAnchor.constraint(equalToConstant: 96), cover.heightAnchor.constraint(equalToConstant: 136)])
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
    public override func pageDidBecomeInactive() { feature.web.suspend(); cancelPageTask(key: "detail") }
    public override func pageDidBecomeHidden() {
        guard !isCoveredByOwnedNovelWeb(feature) else { return }
        if navigationController?.topViewController !== self || UIApplication.shared.applicationState != .active {
            feature.web.suspend()
            cancelPageTask(key: "detail")
        }
    }
    public override func applyTheme() {
        super.applyTheme()
        guard isViewLoaded else { return }
        for label in [titleLabel, intro] { label.textColor = UIColor(theme.ink) }
        for label in [author, latest] { label.textColor = UIColor(theme.muted) }
        shelf.tintColor = UIColor(theme.ink)
        read.tintColor = UIColor(theme.accent)
    }
    private var onShelf: Bool { feature.local.entries.contains { ($0.id == book.id || $0.book.installationId == book.installationId && $0.book.bookUrl == book.bookUrl) && $0.onShelf } }
    private func render() {
        titleLabel.text = book.name; author.text = book.author; intro.text = book.intro; latest.text = book.latestChapterTitle
        shelf.setTitle(onShelf ? "移出书架" : "加入书架", for: .normal)
        read.setTitle(feature.local.entries.first(where: { $0.book.installationId == book.installationId && $0.book.bookUrl == book.bookUrl })?.anchor != nil ? "继续阅读" : "开始阅读", for: .normal)
        if coverURL != book.coverURL {
            cancelPageTask(key: "cover"); coverURL = book.coverURL; cover.image = nil
            if let url = book.coverURL, !url.isEmpty, let source = try? feature.source(for: book) {
                runPageTask(key: "cover") { [weak self] in
                    guard let self else { return }
                    let image = try await feature.images.read(source: source, book: book, url: url, kind: "cover")
                    guard !Task.isCancelled, coverURL == url else { return }; cover.image = image
                }
            }
        }
    }
}

#endif
