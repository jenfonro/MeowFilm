#if os(iOS)
import UIKit

@MainActor
final class NovelReaderChromeOverlayView: UIView {
    let back = UIButton(type: .system), shelf = UIButton(type: .system), source = UIButton(type: .system), more = UIButton(type: .system)
    let intro = UIButton(type: .system), chapterTop = UIButton(type: .system), chapterBottom = UIButton(type: .system), refresh = UIButton(type: .system), night = UIButton(type: .system)
    let previous = UIButton(type: .system), nextChapter = UIButton(type: .system), progress = UISlider()
    let catalog = UIButton(type: .system), automatic = UIButton(type: .system), settings = UIButton(type: .system)
    private let sides = UIView(), footer = UIStackView()
    var onBack: (() -> Void)?; var onShelf: (() -> Void)?; var onSource: (() -> Void)?; var onMore: (() -> Void)?
    var onIntro: (() -> Void)?; var onTop: (() -> Void)?; var onBottom: (() -> Void)?; var onRefresh: (() -> Void)?; var onNight: (() -> Void)?
    var onPrevious: (() -> Void)?; var onNext: (() -> Void)?; var onProgress: ((Double) -> Void)?
    var onCatalog: (() -> Void)?; var onAutomatic: (() -> Void)?; var onSettings: (() -> Void)?
    override init(frame: CGRect) {
        super.init(frame: frame)
        let header = UIStackView(arrangedSubviews: [back, UIView(), shelf, source, more]); header.spacing = 8; header.alignment = .center
        let left = UIStackView(arrangedSubviews: [intro, chapterTop, chapterBottom]), right = UIStackView(arrangedSubviews: [refresh, night])
        for column in [left, right] { column.axis = .vertical; column.spacing = 12; sides.addSubview(column); column.translatesAutoresizingMaskIntoConstraints = false }
        let chapter = UIStackView(arrangedSubviews: [previous, progress, nextChapter]); chapter.spacing = 12; chapter.alignment = .center
        let tabs = UIStackView(arrangedSubviews: [catalog, automatic, settings]); tabs.distribution = .fillEqually
        footer.axis = .vertical; footer.spacing = 8; footer.addArrangedSubview(chapter); footer.addArrangedSubview(tabs)
        for section in [header, sides, footer] { addSubview(section); section.translatesAutoresizingMaskIntoConstraints = false }
        let definitions: [(UIButton, String, String, (NovelReaderChromeOverlayView) -> Void)] = [
            (back, "‹", "back", { $0.onBack?() }), (shelf, "加入书架", "shelf", { $0.onShelf?() }),
            (source, "换源", "sources", { $0.onSource?() }), (more, "⋯", "more", { $0.onMore?() }),
            (intro, "i", "intro", { $0.onIntro?() }), (chapterTop, "↑", "top", { $0.onTop?() }),
            (chapterBottom, "↓", "bottom", { $0.onBottom?() }), (refresh, "↻", "refresh", { $0.onRefresh?() }),
            (night, "☾", "theme", { $0.onNight?() }), (previous, "上一章", "previous", { $0.onPrevious?() }),
            (nextChapter, "下一章", "next", { $0.onNext?() }), (catalog, "目录", "catalog", { $0.onCatalog?() }),
            (automatic, "自动阅读", "automatic", { $0.onAutomatic?() }), (settings, "设置", "settings", { $0.onSettings?() })
        ]
        for (button, title, id, invoke) in definitions {
            button.setTitle(title, for: .normal); button.titleLabel?.font = .systemFont(ofSize: 14); button.accessibilityIdentifier = "novel.reader." + id
            button.addAction(UIAction { [weak self] _ in guard let self else { return }; invoke(self) }, for: .touchUpInside)
            if ![catalog, automatic, settings].contains(button) { button.heightAnchor.constraint(equalToConstant: 38).isActive = true }
        }
        for button in [back, more, intro, chapterTop, chapterBottom, refresh, night] { button.widthAnchor.constraint(equalToConstant: 36).isActive = true; button.layer.cornerRadius = 18 }
        for button in [shelf, source] {
            var config = UIButton.Configuration.plain(); config.contentInsets = .init(top: 0, leading: 14, bottom: 0, trailing: 14); config.title = button.title(for: .normal)
            config.titleTextAttributesTransformer = .init { value in var value = value; value.font = .systemFont(ofSize: 14); return value }; button.configuration = config; button.layer.cornerRadius = 19
        }
        for (button, symbol, title) in [(catalog, "list.bullet", "目录"), (automatic, "play.circle", "自动阅读"), (settings, "gearshape", "设置")] {
            var config = UIButton.Configuration.plain(); config.title = title; config.image = UIImage(systemName: symbol); config.imagePlacement = .top; config.imagePadding = 5; config.contentInsets = .zero
            config.titleTextAttributesTransformer = .init { value in var value = value; value.font = .systemFont(ofSize: 12); return value }; button.configuration = config; button.heightAnchor.constraint(greaterThanOrEqualToConstant: 48).isActive = true
        }
        progress.accessibilityIdentifier = "novel.reader.progress"
        progress.addAction(UIAction { [weak self] _ in guard let self else { return }; onProgress?(Double(progress.value)) }, for: .valueChanged)
        NSLayoutConstraint.activate([
            header.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16), header.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16), header.topAnchor.constraint(equalTo: safeAreaLayoutGuide.topAnchor, constant: 4),
            sides.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16), sides.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16), sides.bottomAnchor.constraint(equalTo: footer.topAnchor, constant: -28), sides.heightAnchor.constraint(equalToConstant: 132),
            left.leadingAnchor.constraint(equalTo: sides.leadingAnchor), left.bottomAnchor.constraint(equalTo: sides.bottomAnchor), right.trailingAnchor.constraint(equalTo: sides.trailingAnchor), right.bottomAnchor.constraint(equalTo: sides.bottomAnchor),
            footer.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 24), footer.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -24), footer.bottomAnchor.constraint(equalTo: safeAreaLayoutGuide.bottomAnchor, constant: -8)
        ])
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let target = super.hitTest(point, with: event)
        return target is UIControl || target?.superview is UIControl ? target : nil
    }
    func update(intro inIntro: Bool, retained: Bool, nightMode: Bool, surface: UIColor, ink: UIColor) {
        sides.isHidden = inIntro; footer.isHidden = inIntro; tintColor = ink; shelf.configuration?.title = retained ? "移出书架" : "加入书架"; shelf.tintColor = retained ? .systemRed : ink
        for button in [back, shelf, source, more, intro, chapterTop, chapterBottom, refresh, night] { button.backgroundColor = surface.withAlphaComponent(0.9) }
        night.setTitle(nightMode ? "☀" : "☾", for: .normal)
    }
}
#endif
