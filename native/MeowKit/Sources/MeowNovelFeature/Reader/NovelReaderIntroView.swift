#if os(iOS)
import UIKit
import MeowUI

@MainActor
final class NovelReaderIntroView: UIScrollView, UIScrollViewDelegate {
    private var dragStartedNearBottom = false
    private var bottomOffset: CGFloat { max(0, contentSize.height - bounds.height) }
    private let cover = NovelCoverView()
    private let name = UILabel(), author = UILabel(), latest = UILabel()
    private let summary = UILabel(), kinds = UILabel(), shelf = UIButton(type: .system)
    private let start = UIButton(type: .system)
    private var isModal = false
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
        cover.layer.cornerRadius = 16
        for label in [name, author, kinds, latest] {
            label.font = .systemFont(ofSize: label === name ? 22 : (label === kinds ? 13 : 14))
            label.textAlignment = .center; label.numberOfLines = label === kinds ? 1 : 2
            stack.addArrangedSubview(label)
        }
        shelf.addAction(UIAction { [weak self] _ in self?.onShelf?() }, for: .touchUpInside)
        summary.font = .systemFont(ofSize: 15); summary.numberOfLines = 0; summary.textAlignment = .center
        stack.addArrangedSubview(summary)
        start.layer.cornerRadius = 22; start.setTitle("开始阅读", for: .normal)
        start.accessibilityIdentifier = "novel.reader.start"
        start.addAction(UIAction { [weak self] _ in self?.onStart?() }, for: .touchUpInside)
        let actions = UIStackView(arrangedSubviews: [shelf, start]); actions.spacing = 8; actions.distribution = .fillEqually; stack.addArrangedSubview(actions)
        shelf.titleLabel?.font = .systemFont(ofSize: 14); shelf.layer.cornerRadius = 22
        start.titleLabel?.font = .systemFont(ofSize: 14)
        actions.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: contentLayoutGuide.topAnchor, constant: 20),
            stack.bottomAnchor.constraint(equalTo: contentLayoutGuide.bottomAnchor, constant: -24),
            stack.leadingAnchor.constraint(equalTo: contentLayoutGuide.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: contentLayoutGuide.trailingAnchor, constant: -24),
            stack.widthAnchor.constraint(equalTo: frameLayoutGuide.widthAnchor, constant: -48),
            cover.widthAnchor.constraint(equalToConstant: 132), cover.heightAnchor.constraint(equalToConstant: 176),
            start.heightAnchor.constraint(equalToConstant: 44), shelf.heightAnchor.constraint(equalToConstant: 44)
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
        latest.text = book.latestChapterTitle.isEmpty ? session.chapters.last?.name : book.latestChapterTitle
        let rawKind = book.storedExtensions["kind"]?.string ?? ""
        let kindTokens = rawKind.split(whereSeparator: { ",，、;；|/ \t\n\r".contains($0) })
        kinds.text = kindTokens.isEmpty ? nil : kindTokens.joined(separator: "  ")
        summary.text = book.intro
        for label in [name, author, latest, kinds, summary] {
            label.textColor = ink; label.isHidden = label.text?.isEmpty != false
        }
        shelf.setTitle(session.shelfRetained ? "移出书架" : "加入书架", for: .normal)
        shelf.backgroundColor = session.shelfRetained ? UIColor.systemRed.withAlphaComponent(0.12) : ink.withAlphaComponent(0.08)
        shelf.setTitleColor(session.shelfRetained ? .systemRed : ink, for: .normal)
        start.isEnabled = !session.chapters.isEmpty && !session.loading
        var config = UIButton.Configuration.plain(); config.title = session.loading ? nil : "开始阅读"; config.showsActivityIndicator = session.loading
        config.baseForegroundColor = .white; config.titleTextAttributesTransformer = .init { value in var value = value; value.font = .systemFont(ofSize: 14); return value }; start.configuration = config
        tintColor = ink; start.backgroundColor = UIColor(white: 0.16, alpha: 1)
    }
    func useAsModal() { isModal = true; start.isHidden = true; contentInset.top = 8 }
}

@MainActor
final class NovelReaderIntroModal: UIView {
    let content = NovelReaderIntroView(frame: .zero)
    var onClose: (() -> Void)?
    init(surface: UIColor, ink: UIColor) {
        super.init(frame: .zero); backgroundColor = surface; layer.cornerRadius = 28; clipsToBounds = true
        content.useAsModal(); addSubview(content); content.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([content.leadingAnchor.constraint(equalTo: leadingAnchor), content.trailingAnchor.constraint(equalTo: trailingAnchor), content.topAnchor.constraint(equalTo: topAnchor, constant: 8), content.bottomAnchor.constraint(equalTo: bottomAnchor)])
        let close = UIButton(type: .system); close.setTitle("×", for: .normal); close.tintColor = ink; close.titleLabel?.font = .systemFont(ofSize: 24)
        close.addAction(UIAction { [weak self] _ in self?.onClose?() }, for: .touchUpInside); addSubview(close); close.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([close.topAnchor.constraint(equalTo: topAnchor, constant: 8), close.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12), close.widthAnchor.constraint(equalToConstant: 36), close.heightAnchor.constraint(equalToConstant: 36)])
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
}
#endif
