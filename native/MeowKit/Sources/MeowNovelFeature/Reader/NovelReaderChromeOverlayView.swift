#if os(iOS)
import UIKit
import MeowUI

@MainActor
final class NovelReaderChromeOverlayView: UIView {
    let introBackButton = UIButton(type: .system)
    let back = UIButton(type: .system), shelf = UIButton(type: .system), source = UIButton(type: .system), more = UIButton(type: .system)
    let intro = UIButton(type: .system), chapterTop = UIButton(type: .system), chapterBottom = UIButton(type: .system), refresh = UIButton(type: .system), night = UIButton(type: .system)
    let previous = UIButton(type: .system), nextChapter = UIButton(type: .system), progress = UISlider()
    let catalog = UIButton(type: .system), automatic = UIButton(type: .system), settings = UIButton(type: .system)
    let bottomBar = UIView()
    let topBar = UIView()
    private lazy var topHairline = addNovelReaderHairline(to: topBar, atTop: false)
    private lazy var bottomHairline = addNovelReaderHairline(to: bottomBar)
    private let header = UIStackView()
    private let chapterRow = UIStackView()
    private let tabsRow = UIStackView()
    private let sides = UIView(), footer = UIStackView()
    private(set) var isPresented = false
    private(set) var isCollapsedForBottomSheet = false
    var bottomBarTopAnchor: NSLayoutYAxisAnchor { bottomBar.topAnchor }
    var headerBarBottomAnchor: NSLayoutYAxisAnchor { topBar.bottomAnchor }
    var onBack: (() -> Void)?; var onShelf: (() -> Void)?; var onSource: (() -> Void)?; var onMore: (() -> Void)?
    var onIntro: (() -> Void)?; var onTop: (() -> Void)?; var onBottom: (() -> Void)?; var onRefresh: (() -> Void)?; var onNight: (() -> Void)?
    var onPrevious: (() -> Void)?; var onNext: (() -> Void)?; var onProgress: ((Double) -> Void)?
    var onCatalog: (() -> Void)?; var onAutomatic: (() -> Void)?; var onSettings: (() -> Void)?
    override init(frame: CGRect) {
        super.init(frame: frame)
        isHidden = true
        topBar.isHidden = true
        bottomBar.isHidden = true
        sides.isHidden = true
        introBackButton.isHidden = true
        introBackButton.setImage(PageIcon.image(.back, size: 18), for: .normal)
        introBackButton.accessibilityLabel = "返回"
        introBackButton.accessibilityIdentifier = "novel.reader.intro.back"
        introBackButton.layer.cornerRadius = 19
        introBackButton.layer.borderWidth = 0.5
        introBackButton.layer.shadowColor = UIColor.black.cgColor
        introBackButton.layer.shadowRadius = 8
        introBackButton.layer.shadowOffset = CGSize(width: 0, height: 3)
        introBackButton.addAction(UIAction { [weak self] _ in self?.onBack?() }, for: .touchUpInside)
        for view in [back, UIView(), shelf, source, more] { header.addArrangedSubview(view) }
        header.spacing = 4; header.alignment = .center
        topBar.addSubview(header); header.translatesAutoresizingMaskIntoConstraints = false
        let left = UIStackView(arrangedSubviews: [intro, chapterTop, chapterBottom]), right = UIStackView(arrangedSubviews: [refresh, night])
        for column in [left, right] { column.axis = .vertical; column.spacing = 12; sides.addSubview(column); column.translatesAutoresizingMaskIntoConstraints = false }
        for view in [previous, progress, nextChapter] { chapterRow.addArrangedSubview(view) }
        chapterRow.spacing = 12; chapterRow.alignment = .center
        chapterRow.isLayoutMarginsRelativeArrangement = true
        chapterRow.directionalLayoutMargins = .init(top: 0, leading: 20, bottom: 0, trailing: 20)
        for view in [catalog, automatic, settings] { tabsRow.addArrangedSubview(view) }
        tabsRow.distribution = .fillEqually
        tabsRow.isLayoutMarginsRelativeArrangement = true
        tabsRow.directionalLayoutMargins = .init(top: 0, leading: 8, bottom: 0, trailing: 8)
        footer.axis = .vertical; footer.spacing = 6; footer.addArrangedSubview(chapterRow); footer.addArrangedSubview(tabsRow)
        bottomBar.addSubview(footer); footer.translatesAutoresizingMaskIntoConstraints = false
        for section in [sides, topBar, bottomBar, introBackButton] { addSubview(section); section.translatesAutoresizingMaskIntoConstraints = false }
        let iconDefinitions: [(UIButton, PageIcon.Kind, String, String, CGFloat, (NovelReaderChromeOverlayView) -> Void)] = [
            (back, .back, "返回", "back", 44, { $0.onBack?() }),
            (more, .more, "更多", "more", 40, { $0.onMore?() })
        ]
        for (button, iconKind, label, id, width, invoke) in iconDefinitions {
            button.setImage(PageIcon.image(iconKind, size: 20), for: .normal)
            button.accessibilityLabel = label
            button.accessibilityIdentifier = "novel.reader." + id
            button.backgroundColor = .clear
            button.layer.cornerRadius = 0
            button.layer.borderWidth = 0
            button.widthAnchor.constraint(equalToConstant: width).isActive = true
            button.heightAnchor.constraint(equalToConstant: 44).isActive = true
            button.addAction(UIAction { [weak self] _ in guard let self else { return }; invoke(self) }, for: .touchUpInside)
        }
        let definitions: [(UIButton, String, String, (NovelReaderChromeOverlayView) -> Void)] = [
            (shelf, "加入书架", "shelf", { $0.onShelf?() }),
            (source, "换源", "sources", { $0.onSource?() }),
            (intro, "i", "intro", { $0.onIntro?() }), (chapterTop, "↑", "top", { $0.onTop?() }),
            (chapterBottom, "↓", "bottom", { $0.onBottom?() }), (refresh, "↻", "refresh", { $0.onRefresh?() }),
            (night, "☾", "theme", { $0.onNight?() }), (previous, "上一章", "previous", { $0.onPrevious?() }),
            (nextChapter, "下一章", "next", { $0.onNext?() }), (catalog, "目录", "catalog", { $0.onCatalog?() }),
            (automatic, "自动阅读", "automatic", { $0.onAutomatic?() }), (settings, "设置", "settings", { $0.onSettings?() })
        ]
        for (button, title, id, invoke) in definitions {
            button.setTitle(title, for: .normal); button.titleLabel?.font = .systemFont(ofSize: 14); button.accessibilityIdentifier = "novel.reader." + id
            button.addAction(UIAction { [weak self] _ in guard let self else { return }; invoke(self) }, for: .touchUpInside)
        }
        for button in [intro, chapterTop, chapterBottom, refresh, night] {
            button.widthAnchor.constraint(equalToConstant: 36).isActive = true
            button.heightAnchor.constraint(equalToConstant: 36).isActive = true
            button.layer.cornerRadius = 18
            button.layer.borderWidth = 0.5
            button.layer.shadowColor = UIColor.black.cgColor
            button.layer.shadowRadius = 6
            button.layer.shadowOffset = CGSize(width: 0, height: 2)
        }
        for button in [shelf, source] {
            var config = UIButton.Configuration.plain()
            config.background.backgroundColor = .clear
            config.background.cornerRadius = 0
            config.contentInsets = .init(top: 0, leading: 10, bottom: 0, trailing: 10)
            config.title = button.title(for: .normal)
            config.titleTextAttributesTransformer = .init { value in
                var value = value
                value.font = .systemFont(ofSize: 15)
                return value
            }
            button.configuration = config
            button.backgroundColor = .clear
            button.layer.cornerRadius = 0
            button.layer.borderWidth = 0
            button.heightAnchor.constraint(equalToConstant: 44).isActive = true
            button.setContentHuggingPriority(.required, for: .horizontal)
            button.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        for button in [previous, nextChapter] {
            button.heightAnchor.constraint(equalToConstant: 38).isActive = true
            button.setContentHuggingPriority(.required, for: .horizontal)
            button.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        for (button, icon, title) in [
            (catalog, PageIcon.image(.list, size: 19), "目录"),
            (automatic, PageIcon.system(.playCircle, pointSize: 19), "自动阅读"),
            (settings, PageIcon.image(.settings, size: 19), "设置")
        ] {
            var config = UIButton.Configuration.plain(); config.title = title; config.image = icon; config.imagePlacement = .top; config.imagePadding = 5; config.contentInsets = .zero
            config.titleTextAttributesTransformer = .init { value in var value = value; value.font = .systemFont(ofSize: 12); return value }
            button.configuration = config; button.heightAnchor.constraint(greaterThanOrEqualToConstant: 48).isActive = true
        }
        progress.accessibilityIdentifier = "novel.reader.progress"
        progress.addAction(UIAction { [weak self] _ in guard let self else { return }; onProgress?(Double(progress.value)) }, for: .valueChanged)
        NSLayoutConstraint.activate([
            introBackButton.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor, constant: 14),
            introBackButton.topAnchor.constraint(equalTo: safeAreaLayoutGuide.topAnchor, constant: 4),
            introBackButton.widthAnchor.constraint(equalToConstant: 38),
            introBackButton.heightAnchor.constraint(equalToConstant: 38),
            topBar.leadingAnchor.constraint(equalTo: leadingAnchor),
            topBar.trailingAnchor.constraint(equalTo: trailingAnchor),
            topBar.topAnchor.constraint(equalTo: topAnchor),
            header.topAnchor.constraint(equalTo: safeAreaLayoutGuide.topAnchor),
            header.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor, constant: 8),
            header.trailingAnchor.constraint(equalTo: safeAreaLayoutGuide.trailingAnchor, constant: -10),
            header.heightAnchor.constraint(equalToConstant: 44),
            header.bottomAnchor.constraint(equalTo: topBar.bottomAnchor),
            sides.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16), sides.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16), sides.bottomAnchor.constraint(equalTo: bottomBar.topAnchor, constant: -20), sides.heightAnchor.constraint(equalToConstant: 132),
            left.leadingAnchor.constraint(equalTo: sides.leadingAnchor), left.bottomAnchor.constraint(equalTo: sides.bottomAnchor), right.trailingAnchor.constraint(equalTo: sides.trailingAnchor), right.bottomAnchor.constraint(equalTo: sides.bottomAnchor),
            bottomBar.leadingAnchor.constraint(equalTo: leadingAnchor), bottomBar.trailingAnchor.constraint(equalTo: trailingAnchor), bottomBar.bottomAnchor.constraint(equalTo: bottomAnchor),
            chapterRow.heightAnchor.constraint(equalToConstant: 38),
            tabsRow.heightAnchor.constraint(equalToConstant: 50),
            footer.topAnchor.constraint(equalTo: bottomBar.topAnchor, constant: 10),
            footer.leadingAnchor.constraint(equalTo: bottomBar.leadingAnchor),
            footer.trailingAnchor.constraint(equalTo: bottomBar.trailingAnchor),
            footer.bottomAnchor.constraint(equalTo: safeAreaLayoutGuide.bottomAnchor, constant: -4)
        ])
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        if !introBackButton.isHidden {
            let buttonPoint = introBackButton.convert(point, from: self)
            if introBackButton.bounds.contains(buttonPoint) { return introBackButton }
        }
        guard isPresented else { return nil }
        let target = super.hitTest(point, with: event)
        if target is UIControl || target?.superview is UIControl { return target }
        if !topBar.isHidden, topBar.bounds.contains(topBar.convert(point, from: self)) {
            return topBar
        }
        if !bottomBar.isHidden, bottomBar.bounds.contains(bottomBar.convert(point, from: self)) {
            return bottomBar
        }
        return nil
    }
    func update(intro inIntro: Bool, retained: Bool, hasBottomSheet: Bool, showIntroBack: Bool, palette: NovelReaderPalette) {
        let nightMode = palette.isNight, surface = palette.popupColor, ink = palette.inkColor
        topHairline.backgroundColor = palette.hairlineColor
        bottomHairline.backgroundColor = palette.hairlineColor
        isCollapsedForBottomSheet = hasBottomSheet
        chapterRow.isHidden = hasBottomSheet || inIntro
        sides.isHidden = !isPresented || hasBottomSheet
        intro.isHidden = inIntro
        chapterTop.isHidden = inIntro
        chapterBottom.isHidden = inIntro
        automatic.isHidden = inIntro
        automatic.isEnabled = !inIntro
        back.isHidden = false
        shelf.isHidden = false
        source.isHidden = false
        more.isHidden = inIntro
        introBackButton.isHidden = !showIntroBack
        isHidden = !isPresented && introBackButton.isHidden
        topBar.backgroundColor = surface
        bottomBar.backgroundColor = surface
        tintColor = ink
        back.tintColor = ink
        more.tintColor = ink
        back.backgroundColor = .clear
        more.backgroundColor = .clear
        shelf.configuration?.title = retained ? "移出书架" : "加入书架"
        shelf.tintColor = retained ? .systemRed : ink
        shelf.configuration?.baseForegroundColor = retained ? .systemRed : ink
        shelf.backgroundColor = .clear
        source.configuration?.baseForegroundColor = ink
        source.backgroundColor = .clear
        let sideBorder = palette.sideButtonBorder.cgColor
        let sideShadow: Float = nightMode ? 0.28 : 0.08
        for button in [intro, chapterTop, chapterBottom, refresh, night] {
            button.backgroundColor = palette.sideButtonBackground
            button.layer.borderColor = sideBorder
            button.layer.shadowOpacity = sideShadow
        }
        introBackButton.tintColor = ink
        introBackButton.backgroundColor = palette.sideButtonBackground
        introBackButton.layer.borderColor = sideBorder
        introBackButton.layer.shadowOpacity = sideShadow
        for button in [catalog, automatic, settings] { button.configuration?.baseForegroundColor = ink }
        night.setTitle(nightMode ? "☀" : "☾", for: .normal)
    }
    func setPresented(_ presented: Bool, inIntro: Bool, animated: Bool) {
        let shouldAnimate = animated && !UIAccessibility.isReduceMotionEnabled
        if presented == isPresented {
            if presented {
                isHidden = false
                topBar.isHidden = false
                bottomBar.isHidden = false
                sides.isHidden = isCollapsedForBottomSheet
                if !shouldAnimate {
                    topBar.layer.removeAllAnimations()
                    bottomBar.layer.removeAllAnimations()
                    sides.layer.removeAllAnimations()
                    topBar.transform = .identity
                    bottomBar.transform = .identity
                    sides.alpha = 1
                }
            } else if !shouldAnimate {
                topBar.layer.removeAllAnimations()
                bottomBar.layer.removeAllAnimations()
                sides.layer.removeAllAnimations()
                topBar.transform = .identity
                bottomBar.transform = .identity
                sides.alpha = 1
                topBar.isHidden = true
                bottomBar.isHidden = true
                sides.isHidden = true
                isCollapsedForBottomSheet = false
                isHidden = introBackButton.isHidden
            }
            return
        }
        isPresented = presented
        topBar.layer.removeAllAnimations()
        bottomBar.layer.removeAllAnimations()
        sides.layer.removeAllAnimations()
        if presented {
            isHidden = false
            topBar.isHidden = false
            bottomBar.isHidden = false
            sides.isHidden = isCollapsedForBottomSheet
            if shouldAnimate {
                UIView.performWithoutAnimation {
                    layoutIfNeeded()
                    let topOffset = max(topBar.bounds.height, 110)
                    let bottomOffset = max(bottomBar.bounds.height, 140)
                    topBar.transform = CGAffineTransform(translationX: 0, y: -topOffset)
                    bottomBar.transform = CGAffineTransform(translationX: 0, y: bottomOffset)
                    sides.alpha = 0
                }
                UIView.animate(
                    withDuration: 0.24,
                    delay: 0,
                    options: [.curveEaseOut, .beginFromCurrentState, .allowUserInteraction]
                ) {
                    self.topBar.transform = .identity
                    self.bottomBar.transform = .identity
                    self.sides.alpha = 1
                }
            } else {
                topBar.transform = .identity
                bottomBar.transform = .identity
                sides.alpha = 1
            }
        } else {
            if shouldAnimate {
                let topOffset = max(topBar.bounds.height, 110)
                let bottomOffset = max(bottomBar.bounds.height, 140)
                UIView.animate(
                    withDuration: 0.20,
                    delay: 0,
                    options: [.curveEaseIn, .beginFromCurrentState]
                ) {
                    self.topBar.transform = CGAffineTransform(translationX: 0, y: -topOffset)
                    self.bottomBar.transform = CGAffineTransform(translationX: 0, y: bottomOffset)
                    self.sides.alpha = 0
                } completion: { [weak self] _ in
                    guard let self, !self.isPresented else { return }
                    self.topBar.isHidden = true
                    self.bottomBar.isHidden = true
                    self.sides.isHidden = true
                    self.topBar.transform = .identity
                    self.bottomBar.transform = .identity
                    self.sides.alpha = 1
                    self.isCollapsedForBottomSheet = false
                    self.isHidden = self.introBackButton.isHidden
                }
            } else {
                topBar.isHidden = true
                bottomBar.isHidden = true
                sides.isHidden = true
                topBar.transform = .identity
                bottomBar.transform = .identity
                sides.alpha = 1
                isCollapsedForBottomSheet = false
                isHidden = introBackButton.isHidden
            }
        }
    }
}
#endif
