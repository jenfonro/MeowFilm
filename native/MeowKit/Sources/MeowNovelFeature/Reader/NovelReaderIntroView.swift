#if os(iOS)
import UIKit
import MeowUI

@MainActor
final class NovelReaderIntroView: UIScrollView {
    private let cover = NovelCoverView()
    private let name = UILabel(), author = UILabel(), latest = UILabel()
    private let summary = UILabel(), kinds = UILabel(), shelf = UIButton(type: .custom)
    private let start = UIButton(type: .custom)
    private let startSpinner = UIActivityIndicatorView(style: .medium)
    private var isModal = false
    private var embeddedInScrollStream = false
    private var topInset: CGFloat = 24
    private var bottomInset: CGFloat = 24
    private var stackView: UIStackView?
    private var topConstraint: NSLayoutConstraint!
    private var bottomConstraint: NSLayoutConstraint!
    var onStart: (() -> Void)?
    var onShelf: (() -> Void)?
    var onPanel: ((NovelReaderPanel) -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        accessibilityIdentifier = "novel.reader.intro"
        contentInsetAdjustmentBehavior = .never
        alwaysBounceVertical = true
        let stack = UIStackView()
        stackView = stack
        stack.axis = .vertical; stack.spacing = 12; stack.alignment = .center
        addSubview(stack); stack.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(cover)
        cover.layer.cornerRadius = 16
        for label in [name, author, kinds, latest] {
            label.font = .systemFont(ofSize: label === name ? 22 : (label === kinds ? 13 : 14))
            label.textAlignment = .center; label.numberOfLines = label === kinds ? 1 : 2
            stack.addArrangedSubview(label)
        }
        shelf.clipsToBounds = true
        shelf.layer.cornerRadius = 22
        shelf.layer.cornerCurve = .continuous
        shelf.titleLabel?.font = .systemFont(ofSize: 14)
        shelf.addAction(UIAction { [weak self] _ in self?.onShelf?() }, for: .touchUpInside)
        summary.font = .systemFont(ofSize: 15); summary.numberOfLines = 0; summary.textAlignment = .center
        stack.addArrangedSubview(summary)
        start.clipsToBounds = true
        start.layer.cornerRadius = 22
        start.layer.cornerCurve = .continuous
        start.titleLabel?.font = .systemFont(ofSize: 14)
        start.setTitle("开始阅读", for: .normal)
        start.setTitle("开始阅读", for: .disabled)
        start.setTitle("开始阅读", for: .highlighted)
        start.setTitleColor(.white, for: .normal)
        start.setTitleColor(UIColor.white.withAlphaComponent(0.82), for: .highlighted)
        start.setTitleColor(UIColor.white.withAlphaComponent(0.75), for: .disabled)
        start.accessibilityIdentifier = "novel.reader.start"
        start.accessibilityLabel = "开始阅读"
        start.addAction(UIAction { [weak self] _ in self?.onStart?() }, for: .touchUpInside)
        startSpinner.color = .white
        startSpinner.hidesWhenStopped = true
        startSpinner.isUserInteractionEnabled = false
        start.addSubview(startSpinner)
        startSpinner.translatesAutoresizingMaskIntoConstraints = false
        let actions = UIStackView(arrangedSubviews: [shelf, start]); actions.spacing = 8; actions.distribution = .fillEqually; stack.addArrangedSubview(actions)
        actions.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        topConstraint = stack.topAnchor.constraint(equalTo: contentLayoutGuide.topAnchor, constant: topInset)
        bottomConstraint = stack.bottomAnchor.constraint(equalTo: contentLayoutGuide.bottomAnchor, constant: -bottomInset)
        NSLayoutConstraint.activate([
            topConstraint,
            bottomConstraint,
            stack.leadingAnchor.constraint(equalTo: contentLayoutGuide.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: contentLayoutGuide.trailingAnchor, constant: -24),
            stack.widthAnchor.constraint(equalTo: frameLayoutGuide.widthAnchor, constant: -48),
            cover.widthAnchor.constraint(equalToConstant: 132), cover.heightAnchor.constraint(equalToConstant: 176),
            start.heightAnchor.constraint(equalToConstant: 44), shelf.heightAnchor.constraint(equalToConstant: 44),
            startSpinner.centerXAnchor.constraint(equalTo: start.centerXAnchor),
            startSpinner.centerYAnchor.constraint(equalTo: start.centerYAnchor)
        ])
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func setEmbeddedInScrollStream(_ embedded: Bool) {
        guard embeddedInScrollStream != embedded else { return }
        embeddedInScrollStream = embedded
        isScrollEnabled = !embedded
        alwaysBounceVertical = !embedded
        showsVerticalScrollIndicator = !embedded
        if embedded { contentOffset = .zero }
        setNeedsLayout()
    }

    func measuredHeight(forWidth width: CGFloat, minimumHeight: CGFloat) -> CGFloat {
        guard let stackView, width > 0 else { return max(1, minimumHeight) }
        let size = stackView.systemLayoutSizeFitting(
            CGSize(width: max(0, width - 48), height: UIView.layoutFittingCompressedSize.height),
            withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel)
        return max(minimumHeight, ceil(size.height + 48))
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard !isModal, let stackView, bounds.width > 0 else { return }
        let size = stackView.systemLayoutSizeFitting(
            CGSize(width: max(0, bounds.width - 48), height: UIView.layoutFittingCompressedSize.height),
            withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel)
        let nextTop: CGFloat, nextBottom: CGFloat
        if size.height + 48 <= bounds.height {
            nextTop = floor((bounds.height - size.height) / 2)
            nextBottom = nextTop
        } else {
            nextTop = 24; nextBottom = 24
        }
        guard topInset != nextTop || bottomInset != nextBottom else { return }
        topInset = nextTop; bottomInset = nextBottom
        topConstraint.constant = nextTop; bottomConstraint.constant = -nextBottom
    }

    func update(session: NovelReadingSession, theme: PageTheme, ink: UIColor, isNight: Bool = false, visible: Bool,
                isStarting: Bool = false, canRetry: Bool = false) {
        let book = session.book
        cover.applyTheme(theme)
        cover.configure(book: book, source: session.contentSource, fallback: session.fallbackCover,
                        images: session.feature.images, load: visible)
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
        shelf.backgroundColor = session.shelfRetained ? UIColor.systemRed.withAlphaComponent(isNight ? 0.22 : 0.12) : ink.withAlphaComponent(0.08)
        shelf.setTitleColor(session.shelfRetained ? .systemRed : ink, for: .normal)
        let baseFill = isNight ? UIColor(white: 0.26, alpha: 1) : UIColor(red: 0.13, green: 0.13, blue: 0.14, alpha: 1)
        let isBusy = session.loading || isStarting
        let shouldRetry = canRetry && session.chapters.isEmpty
        if !isBusy && session.introNoAvailableSource {
            startSpinner.stopAnimating()
            start.setTitle("暂无书源", for: .normal)
            start.setTitle("暂无书源", for: .disabled)
            start.setTitle("暂无书源", for: .highlighted)
            start.accessibilityLabel = "暂无书源"
            start.isEnabled = false
            start.backgroundColor = baseFill.withAlphaComponent(0.55)
        } else if isBusy {
            start.setTitle("", for: .normal)
            start.setTitle("", for: .disabled)
            start.setTitle("", for: .highlighted)
            start.accessibilityLabel = "开始阅读"
            start.isEnabled = false
            start.backgroundColor = baseFill.withAlphaComponent(0.55)
            startSpinner.startAnimating()
        } else {
            startSpinner.stopAnimating()
            let title = shouldRetry ? "重新加载" : "开始阅读"
            start.setTitle(title, for: .normal)
            start.setTitle(title, for: .disabled)
            start.setTitle(title, for: .highlighted)
            start.accessibilityLabel = title
            let canStart = !session.chapters.isEmpty || shouldRetry
            start.isEnabled = canStart
            start.backgroundColor = canStart ? baseFill : baseFill.withAlphaComponent(0.55)
        }
        setNeedsLayout()
    }
    func useAsModal() {
        isModal = true
        setEmbeddedInScrollStream(false)
        start.isHidden = true
        contentInset.top = 8
    }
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
