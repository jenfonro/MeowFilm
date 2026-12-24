#if os(iOS)
import UIKit
import PhotosUI
import MeowUI

@MainActor
final class NovelReaderSettingsSheet: NovelReaderSheet {
    private var draft: NovelReadingSettings
    private let pages: [NovelReaderPanel] = [.font, .background, .spacing, .more]
    private let fields = UIStackView()
    private lazy var tabs = PageUnderlineTabsView(fontSize: 16, defaultSpacing: 30) { [weak self] index in
        guard let self else { return }
        select(pages[index])
    }
    var onChange: ((NovelReadingSettings) -> Void)?
    var onPanel: ((NovelReaderPanel) -> Void)?
    var onPhoto: (() -> Void)?
    var onColor: ((String, String, @escaping (String) -> Void) -> Void)?
    var onAuto: ((Bool) -> Void)?
    var onTab: ((NovelReaderPanel) -> Void)?

    init(settings: NovelReadingSettings, panel: NovelReaderPanel, surface: UIColor, ink: UIColor) {
        draft = settings
        let automatic = panel == .automatic || panel == .paused
        super.init(title: automatic ? "自动阅读" : "阅读设置", surface: surface, ink: ink)
        fields.axis = .vertical; fields.spacing = 4
        if automatic {
            body.addArrangedSubview(fields)
            slider("速度", 1...10, value: draft.automaticSpeed) { $0.automaticSpeed = $1 }
            autoMode()
            let paused = panel == .paused
            header.insertArrangedSubview(button(paused ? "继续" : "暂停") { [weak self] in self?.onAuto?(paused) }, at: 1)
            return
        }
        tabs.titles = ["字体", "背景", "间距", "更多"]
        tabs.applyTheme(PageTheme(dark: settings.theme >= 6))
        body.addArrangedSubview(tabs)
        tabs.heightAnchor.constraint(equalToConstant: 40).isActive = true
        let scroll = UIScrollView()
        body.addArrangedSubview(scroll)
        scroll.addSubview(fields)
        fields.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            fields.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
            fields.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
            fields.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
            fields.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
            fields.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor)
        ])
        select(panel == .settings ? .font : panel)
    }

    private func select(_ panel: NovelReaderPanel) {
        guard let index = pages.firstIndex(of: panel) else { return }
        tabs.setPosition(CGFloat(index)); onTab?(panel)
        fields.arrangedSubviews.forEach { $0.removeFromSuperview() }
        switch panel {
        case .font:
            slider("字号", 8...48, value: draft.fontSize) { $0.fontSize = $1 }
            slider("字重", 100...900, value: Double(draft.fontWeight)) { $0.fontWeight = Int($1) }
            choice("字体", values: [""] + UIFont.familyNames.sorted().compactMap { UIFont.fontNames(forFamilyName: $0).first },
                   title: { $0.isEmpty ? "系统" : $0 }, key: \.fontName)
            choice("翻页模式", values: NovelReadingMode.allCases, title: { $0.title }, key: \.mode)
            choice("简繁转换", values: ["none", "simplified", "traditional"],
                   title: { $0 == "none" ? "原文" : $0 == "simplified" ? "简体" : "繁体" }, key: \.conversion)
        case .background:
            slider("亮度", 30...100, value: Double(draft.brightness)) { $0.brightness = Int($1) }
            let themes = NovelReadingSettings.themes
            for start in [0, 4] {
                let stack = UIStackView()
                stack.distribution = .fillEqually; stack.spacing = 6
                for i in start..<(start + 4) {
                    let theme = themes[i]
                    let item = button(theme.name) { [weak self] in
                        self?.update { $0.theme = i; $0.foreground = ""; $0.bodyColor = ""; $0.background = ""; $0.popupColor = ""; $0.backgroundImage = nil }
                    }
                    item.layer.cornerRadius = 10
                    item.backgroundColor = UIColor(novelHex: theme.background)
                    item.setTitleColor(UIColor(novelHex: theme.foreground), for: .normal)
                    stack.addArrangedSubview(item)
                }
                add(stack)
            }
            color("文字颜色", key: \.foreground)
            color("背景颜色", key: \.background)
            color("弹窗颜色", key: \.popupColor)
            let photo = button("背景图片") { [weak self] in self?.onPhoto?() }
            let clear = button("移除图片") { [weak self] in self?.update { $0.backgroundImage = nil } }
            add(UIStackView(arrangedSubviews: [photo, clear]))
        case .spacing:
            slider("行距", 0...36, value: draft.lineSpacing) { $0.lineSpacing = $1 }
            slider("段距", 0...60, value: draft.paragraphSpacing) { $0.paragraphSpacing = $1 }
            slider("上边距", 0...80, value: draft.topMargin) { $0.topMargin = $1 }
            slider("下边距", 0...80, value: draft.bottomMargin) { $0.bottomMargin = $1 }
            slider("左右边距", 0...90, value: draft.margin) { $0.margin = $1 }
            slider("正文宽度", 160...1024, value: draft.contentWidth) { $0.contentWidth = $1 }
        case .more:
            slider("动画毫秒", 0...500, value: Double(draft.animateDurationMs)) { $0.animateDurationMs = Int($1) }
            autoMode()
            slider("自动速度", 1...10, value: draft.automaticSpeed) { $0.automaticSpeed = $1 }
            add(button("点击区域设置") { [weak self] in self?.onPanel?(.click) })
        default: break
        }
    }
    private func autoMode() {
        choice("自动阅读模式", values: NovelAutoReadMode.allCases, title: { $0 == .scroll ? "滚屏" : "翻页" }, key: \.autoReadMode)
    }
    private func add(_ field: UIView) {
        fields.addArrangedSubview(field)
        field.heightAnchor.constraint(equalToConstant: 42).isActive = true
    }
    private func update(_ edit: (inout NovelReadingSettings) -> Void) {
        edit(&draft)
        onChange?(draft)
    }
    func setPhoto(_ data: Data) { update { $0.backgroundImage = data } }
    private func color(_ name: String, key: WritableKeyPath<NovelReadingSettings, String>) {
        let item = button(name) { [weak self] in
            guard let self else { return }
            onColor?(name, draft[keyPath: key]) { [weak self] value in
                self?.update {
                    $0[keyPath: key] = value
                    if key == \NovelReadingSettings.foreground { $0.bodyColor = "" }
                }
            }
        }
        add(item)
    }
    private func choice<Value: Equatable>(_ label: String, values: [Value], title: @escaping (Value) -> String,
                                          key: WritableKeyPath<NovelReadingSettings, Value>) {
        let item = UIButton(type: .system)
        item.setTitle(label + " · " + title(draft[keyPath: key]), for: .normal)
        item.setPageMenu { [weak self, weak item] in
            guard let self else { return nil }
            return PageMenu(items: values.map { value in
                PageMenuItem(title: title(value), isSelected: value == self.draft[keyPath: key]) { [weak self, weak item] in
                    item?.setTitle(label + " · " + title(value), for: .normal)
                    self?.update { $0[keyPath: key] = value }
                }
            })
        }
        add(item)
    }
    private func slider(_ label: String, _ range: ClosedRange<Float>, value: Double,
                        changed: @escaping (inout NovelReadingSettings, Double) -> Void) {
        let title = UILabel(), amount = UILabel(), slider = UISlider()
        title.text = label; amount.text = String(Int(value.rounded()))
        for text in [title, amount] { text.font = .systemFont(ofSize: 14); text.textColor = ink }
        title.widthAnchor.constraint(equalToConstant: 64).isActive = true
        amount.widthAnchor.constraint(equalToConstant: 40).isActive = true; amount.textAlignment = .right
        slider.minimumValue = range.lowerBound; slider.maximumValue = range.upperBound
        slider.value = Float(value); slider.accessibilityLabel = label
        slider.addAction(UIAction { [weak slider, weak amount, weak self] _ in
            guard let slider else { return }
            amount?.text = String(Int(slider.value.rounded()))
            if !slider.isTracking { self?.update { changed(&$0, Double(slider.value.rounded())) } }
        }, for: .valueChanged)
        slider.addAction(UIAction { [weak slider, weak self] _ in
            guard let slider else { return }
            self?.update { changed(&$0, Double(slider.value.rounded())) }
        }, for: [.touchUpInside, .touchUpOutside])
        let row = UIStackView(arrangedSubviews: [title, slider, amount])
        row.spacing = 8
        add(row)
    }
}

extension NovelReaderViewController: PHPickerViewControllerDelegate {
    func choosePhoto() {
        var config = PHPickerConfiguration()
        config.filter = .images; config.selectionLimit = 1
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = self; presentPageModal(picker)
    }
    public func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        dismissPageModal(picker)
        guard let item = results.first?.itemProvider else { return }
        item.loadObject(ofClass: UIImage.self) { [weak self] object, error in
            let data = (object as? UIImage)?.jpegData(compressionQuality: 0.9)
            Task { @MainActor [weak self] in
                guard let self, isPageActive else { return }
                guard let data else { enqueueError(error?.localizedDescription ?? "图片读取失败"); return }
                (sheet as? NovelReaderSettingsSheet)?.setPhoto(data)
            }
        }
    }
}
#endif
