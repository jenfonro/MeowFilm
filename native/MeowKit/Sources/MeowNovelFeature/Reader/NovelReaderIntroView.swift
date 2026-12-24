#if os(iOS)
import UIKit
import MeowUI

@MainActor
final class NovelReaderIntroView: UIScrollView, UIScrollViewDelegate {
    private var dragStartedNearBottom = false
    private var bottomOffset: CGFloat { max(0, contentSize.height - bounds.height) }
    private let cover = NovelCoverView()
    private let name = UILabel(), author = UILabel(), source = UILabel(), latest = UILabel()
    private let summary = UILabel(), shelf = UIButton(type: .system)
    private let start = UIButton(type: .system)
    private let details = UIButton(type: .system)
    var onStart: (() -> Void)?
    var onShelf: (() -> Void)?
    var onPanel: ((NovelReaderPanel) -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        accessibilityIdentifier = "novel.reader.intro"
        contentInsetAdjustmentBehavior = .never
        alwaysBounceVertical = true
        delegate = self
        let stack = UIStackView()
        stack.axis = .vertical; stack.spacing = 12; stack.alignment = .center
        addSubview(stack); stack.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(cover)
        cover.layer.cornerRadius = 8
        for label in [name, author, source, latest] {
            label.font = .systemFont(ofSize: label === name ? 22 : 14)
            label.textAlignment = .center; label.numberOfLines = 2
            stack.addArrangedSubview(label)
        }
        let change = UIButton(type: .system), catalog = UIButton(type: .system)
        let actions = UIStackView(arrangedSubviews: [shelf, change, catalog])
        actions.distribution = .fillEqually
        change.setTitle("换源", for: .normal); catalog.setTitle("目录", for: .normal)
        change.addAction(UIAction { [weak self] _ in self?.onPanel?(.sources) }, for: .touchUpInside)
        catalog.addAction(UIAction { [weak self] _ in self?.onPanel?(.catalog) }, for: .touchUpInside)
        shelf.addAction(UIAction { [weak self] _ in self?.onShelf?() }, for: .touchUpInside)
        stack.addArrangedSubview(actions)
        summary.font = .systemFont(ofSize: 15); summary.numberOfLines = 4
        stack.addArrangedSubview(summary)
        details.setTitle("简介", for: .normal)
        details.addAction(UIAction { [weak self] _ in self?.onPanel?(.intro) }, for: .touchUpInside)
        stack.addArrangedSubview(details)
        start.layer.cornerRadius = 22; start.setTitle("开始阅读", for: .normal)
        start.accessibilityIdentifier = "novel.reader.start"
        start.addAction(UIAction { [weak self] _ in self?.onStart?() }, for: .touchUpInside)
        stack.addArrangedSubview(start)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: contentLayoutGuide.topAnchor, constant: 20),
            stack.bottomAnchor.constraint(equalTo: contentLayoutGuide.bottomAnchor, constant: -24),
            stack.leadingAnchor.constraint(equalTo: contentLayoutGuide.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: contentLayoutGuide.trailingAnchor, constant: -24),
            stack.widthAnchor.constraint(equalTo: frameLayoutGuide.widthAnchor, constant: -48),
            cover.widthAnchor.constraint(equalToConstant: 120), cover.heightAnchor.constraint(equalToConstant: 160),
            actions.widthAnchor.constraint(equalTo: stack.widthAnchor), actions.heightAnchor.constraint(equalToConstant: 44),
            start.widthAnchor.constraint(equalTo: stack.widthAnchor), start.heightAnchor.constraint(equalToConstant: 44)
        ])
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        dragStartedNearBottom = !isDecelerating && abs(bottomOffset - contentOffset.y) <= 24
    }
    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        defer { dragStartedNearBottom = false }
        guard dragStartedNearBottom, contentOffset.y - bottomOffset >= 56, start.isEnabled else { return }
        onStart?()
    }
    func update(session: NovelReadingSession, theme: PageTheme, ink: UIColor, visible: Bool) {
        let book = session.book
        cover.applyTheme(theme)
        cover.configure(book: book, source: session.contentSource, images: session.feature.images, load: visible)
        name.text = book.name; author.text = book.author
        source.text = session.contentSource?.name
        latest.text = book.latestChapterTitle.isEmpty ? session.chapters.last?.name : book.latestChapterTitle
        summary.text = book.intro
        for label in [name, author, source, latest, summary] {
            label.textColor = ink; label.isHidden = label.text?.isEmpty != false
        }
        details.isHidden = book.intro.isEmpty
        shelf.setTitle(session.shelfRetained ? "移出书架" : "加入书架", for: .normal)
        start.isEnabled = !session.chapters.isEmpty && !session.loading
        tintColor = ink; start.backgroundColor = UIColor(theme.accent); start.setTitleColor(UIColor(theme.onAccent), for: .normal)
    }
}
#endif
