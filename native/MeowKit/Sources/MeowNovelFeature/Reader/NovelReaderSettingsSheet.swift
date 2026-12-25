#if os(iOS)
import UIKit

@MainActor
final class NovelReaderSettingsSheet: UIView {
    private var draft: NovelReadingSettings
    private var pages: [NovelReaderPanel: (scroll: UIScrollView, rows: UIStackView)] = [:]
    private var contentHeightConstraint: NSLayoutConstraint?
    private var refreshers: [() -> Void] = []
    var onChange: ((NovelReadingSettings) -> Void)?
    var onPanel: ((NovelReaderPanel) -> Void)?
    var onPhoto: (() -> Void)?
    var onColor: ((String, String, @escaping (String) -> Void) -> Void)?
    var onTab: ((NovelReaderPanel) -> Void)?
    private static let fonts: [(String, String)] = {
        let available = UIFont.familyNames.flatMap { UIFont.fontNames(forFamilyName: $0) }
        let entries: [(String, [String])] = [
            ("系统字体", []),
            ("黑体", ["STHeitiSC-Light", "PingFangSC-Regular"]),
            ("楷体", ["STKaitiSC-Regular", "Kaiti"]),
            ("宋体", ["STSongti-SC-Regular", "HiraMinProN-W3"]),
            ("仿宋", ["STFangsong", "FangSong"])
        ]
        let fallbacks = ["黑体": "Heiti", "楷体": "Kaiti", "宋体": "Songti", "仿宋": "FangSong"]
        return entries.compactMap { title, candidates in
            if candidates.isEmpty { return (title, "") }
            if let matched = candidates.first(where: { UIFont(name: $0, size: 16) != nil }) {
                return (title, matched)
            }
            guard let token = fallbacks[title],
                  let name = available.first(where: { $0.localizedCaseInsensitiveContains(token) }) else { return nil }
            return (title, name)
        }
    }()
    init(settings: NovelReadingSettings, panel: NovelReaderPanel, surface: UIColor, ink: UIColor) {
        draft = settings
        super.init(frame: .zero)
        clipsToBounds = true
        layer.cornerRadius = 24
        layer.cornerCurve = .continuous
        layer.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
        layer.borderWidth = 0
        buildMain(); buildFont(); buildBackground(); buildSpacing(); buildMore()
        show(panel); refresh()
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
    func show(_ panel: NovelReaderPanel) {
        for (key, entry) in pages { entry.scroll.isHidden = key != panel }
        contentHeightConstraint?.isActive = false
        if let entry = pages[panel] {
            let constraint = safeAreaLayoutGuide.heightAnchor.constraint(equalTo: entry.rows.heightAnchor, constant: 34)
            constraint.priority = .defaultHigh
            constraint.isActive = true
            contentHeightConstraint = constraint
        } else {
            contentHeightConstraint = nil
        }
        accessibilityIdentifier = "novel.reader." + panel.rawValue; onTab?(panel)
    }
    func update(_ settings: NovelReadingSettings) { draft = settings; refresh() }
    private func change(_ edit: (inout NovelReadingSettings) -> Void) {
        edit(&draft); refresh(); onChange?(draft)
    }
    private func refresh() {
        let palette = NovelReaderPalette(settings: draft)
        backgroundColor = palette.popupColor; tintColor = palette.inkColor
        refreshers.forEach { $0() }
    }
    private func page(_ panel: NovelReaderPanel, title: String? = nil) -> UIStackView {
        let scroll = UIScrollView(); scroll.showsVerticalScrollIndicator = false; addSubview(scroll); scroll.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 20),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -20),
            scroll.topAnchor.constraint(equalTo: topAnchor, constant: 18),
            scroll.bottomAnchor.constraint(equalTo: safeAreaLayoutGuide.bottomAnchor, constant: -16)
        ])
        let rows = UIStackView(); rows.axis = .vertical; rows.spacing = 12; scroll.addSubview(rows); rows.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([rows.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor), rows.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor), rows.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor), rows.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor), rows.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor)])
        pages[panel] = (scroll, rows)
        if let title { let header = UIStackView(arrangedSubviews: [button("‹") { [weak self] in self?.show(.settings) }, label(title), UIView()]); header.spacing = 8; rows.addArrangedSubview(header) }
        return rows
    }
    private func label(_ text: String) -> UILabel {
        let item = UILabel(); item.text = text; item.font = .systemFont(ofSize: 14); item.numberOfLines = 2
        refreshers.append { [weak self, weak item] in guard let self else { return }; item?.textColor = NovelReaderPalette(settings: draft).inkColor }
        return item
    }
    private func button(_ title: String, action: @escaping () -> Void) -> UIButton {
        let item = UIButton(type: .system); item.setTitle(title, for: .normal); item.titleLabel?.font = .systemFont(ofSize: 14)
        item.layer.cornerRadius = 19; item.heightAnchor.constraint(greaterThanOrEqualToConstant: 38).isActive = true
        item.addAction(UIAction { _ in action() }, for: .touchUpInside)
        refreshers.append { [weak self, weak item] in guard let self else { return }; item?.backgroundColor = NovelReaderPalette(settings: draft).inkColor.withAlphaComponent(0.08) }
        return item
    }
    private func row(_ rows: UIStackView, _ title: String, _ controls: UIView) {
        let name = label(title); name.widthAnchor.constraint(equalToConstant: 48).isActive = true
        let row = UIStackView(arrangedSubviews: [name, controls]); row.spacing = 8; row.alignment = .center; row.heightAnchor.constraint(greaterThanOrEqualToConstant: 42).isActive = true
        rows.addArrangedSubview(row)
    }
    private func horizontal(_ items: [UIView], equal: Bool = false) -> UIStackView {
        let stack = UIStackView(arrangedSubviews: items); stack.spacing = 8; stack.alignment = .center
        if equal { stack.distribution = .fillEqually }; return stack
    }
    private func scroller(_ content: UIView) -> UIScrollView {
        let scroll = UIScrollView(); scroll.showsHorizontalScrollIndicator = false; scroll.addSubview(content); content.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([content.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor), content.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor), content.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor), content.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor), content.heightAnchor.constraint(equalTo: scroll.frameLayoutGuide.heightAnchor), scroll.heightAnchor.constraint(equalToConstant: 44)])
        return scroll
    }
    private func buildMain() {
        let rows = page(.settings)
        let slider = UISlider(); slider.minimumValue = 30; slider.maximumValue = 100
        slider.addAction(UIAction { [weak self, weak slider] _ in
            guard let self, let slider else { return }
            let value = Int(slider.value.rounded()); slider.value = Float(value); self.change { $0.brightness = value }
        }, for: [.valueChanged, .touchUpInside, .touchUpOutside, .touchCancel])
        refreshers.append { [weak self, weak slider] in guard let self, let slider, !slider.isTracking else { return }; slider.value = Float(draft.brightness) }
        row(rows, "亮度", slider)
        let size = label(""); size.textAlignment = .center; size.widthAnchor.constraint(equalToConstant: 38).isActive = true
        refreshers.append { [weak self, weak size] in size?.text = self.map { String(Int($0.draft.fontSize)) } }
        let decrease = button("A⁻") { [weak self] in self?.change { $0.fontSize = max(8, $0.fontSize - 1) } }
        let increase = button("A⁺") { [weak self] in self?.change { $0.fontSize = min(48, $0.fontSize + 1) } }
        for b in [decrease, increase] { b.widthAnchor.constraint(equalToConstant: 38).isActive = true }
        row(rows, "字体", horizontal([decrease, size, increase, button("字体设置 ›") { [weak self] in self?.show(.font) }]))
        let colors = horizontal([])
        for (index, preset) in NovelReadingSettings.themes.enumerated() {
            let b = colorDot(preset.paper, name: preset.name) { [weak self] in self?.change { value in value.theme = index; value.foreground = ""; value.bodyColor = ""; value.background = ""; value.popupColor = "" } }
            b.accessibilityIdentifier = "novel.reader.theme.\(index)"
            refreshers.append { [weak self, weak b] in b?.layer.borderWidth = self?.draft.theme == index ? 3 : 0.5; b?.setTitle(self?.draft.theme == index ? "✓" : "", for: .normal) }
            colors.addArrangedSubview(b)
        }
        row(rows, "颜色", scroller(colors))
        let empty = button("") { [weak self] in self?.change { $0.backgroundImage = nil } }; empty.accessibilityLabel = "空背景"
        let photo = button("") { [weak self] in self?.show(.background) }; photo.accessibilityLabel = "背景图片"
        let custom = button("+\n自定义") { [weak self] in self?.show(.background) }
        custom.titleLabel?.numberOfLines = 2
        custom.titleLabel?.textAlignment = .center
        custom.titleLabel?.font = .systemFont(ofSize: 12)
        for preview in [empty, photo, custom] {
            preview.widthAnchor.constraint(equalToConstant: 76).isActive = true
            preview.heightAnchor.constraint(equalToConstant: 42).isActive = true
            preview.layer.cornerRadius = 9
        }
        refreshers.append { [weak self, weak empty, weak photo] in
            guard let self else { return }; empty?.backgroundColor = NovelReaderPalette(settings: draft).paperColor
            empty?.layer.borderColor = tintColor.cgColor; empty?.layer.borderWidth = draft.backgroundImage == nil ? 2 : 0.5
            photo?.isHidden = draft.backgroundImage == nil; photo?.setBackgroundImage(draft.backgroundImage.flatMap { UIImage(data: $0) }, for: .normal); photo?.clipsToBounds = true
        }
        row(rows, "背景", horizontal([empty, photo, custom, UIView()]))
        let modes: [NovelReadingMode] = [.cover, .slide, .scroll, .instant]
        let segmented = UISegmentedControl(items: ["覆盖", "平移", "上下", "无动画"])
        segmented.setTitleTextAttributes([.font: UIFont.systemFont(ofSize: 14)], for: .normal)
        segmented.addAction(UIAction { [weak self, weak segmented] _ in guard let self, let segmented else { return }; change { $0.mode = modes[segmented.selectedSegmentIndex] } }, for: .valueChanged)
        refreshers.append { [weak self, weak segmented] in
            guard let self, let segmented else { return }
            let palette = NovelReaderPalette(settings: draft)
            segmented.selectedSegmentIndex = modes.firstIndex(of: draft.mode)!
            segmented.overrideUserInterfaceStyle = palette.isNight ? .dark : .light
            segmented.selectedSegmentTintColor = palette.isNight ? palette.inkColor : .white
            segmented.setTitleTextAttributes([.font: UIFont.systemFont(ofSize: 14), .foregroundColor: palette.inkColor.withAlphaComponent(0.72)], for: .normal)
            segmented.setTitleTextAttributes([.font: UIFont.systemFont(ofSize: 14), .foregroundColor: palette.isNight ? palette.popupColor : palette.inkColor], for: .selected)
        }
        row(rows, "翻页", segmented)
        row(rows, "其他", horizontal([button("间距设置") { [weak self] in self?.show(.spacing) }, button("更多 ›") { [weak self] in self?.show(.more) }], equal: true))
    }
    private func buildFont() {
        let rows = page(.font, title: "字体设置"), fonts = horizontal([])
        for (title, name) in Self.fonts {
            let b = button(title) { [weak self] in self?.change { $0.fontName = name } }
            b.widthAnchor.constraint(greaterThanOrEqualToConstant: 72).isActive = true
            refreshers.append { [weak self, weak b] in b?.layer.borderWidth = self?.draft.fontName == name ? 1 : 0; b?.layer.borderColor = self?.tintColor.cgColor }
            fonts.addArrangedSubview(b)
        }
        row(rows, "正文字体", scroller(fonts))
        stepper(rows, "字体大小", key: \.fontSize, range: 8...48, step: 1)
        integerStepper(rows, "字体粗细", key: \.fontWeight, range: 100...900, step: 100)
        let colors = horizontal([])
        for hex in ["#F6F5EF", "#DED8BF", "#DFF0D8", "#DCE9F0", "#111111", "#333333", "#555555"] {
            let b = colorDot(hex, name: hex) { [weak self] in
                guard let self else { return }; change { $0.foreground = hex }
            }
            b.tintColor = ["#111111", "#333333", "#555555"].contains(hex) ? .white : .darkGray
            refreshers.append { [weak self, weak b] in b?.layer.borderWidth = self?.draft.foreground == hex ? 3 : 0.5; b?.setTitle(self?.draft.foreground == hex ? "✓" : "", for: .normal) }
            colors.addArrangedSubview(b)
        }
        row(rows, "字体颜色", scroller(colors))
    }
    private func buildBackground() {
        let rows = page(.background, title: "背景设置")
        for (title, key) in [("页面背景", \NovelReadingSettings.bodyColor), ("阅读背景", \NovelReadingSettings.background), ("浮窗背景", \NovelReadingSettings.popupColor)] {
            let b = button("") { [weak self] in
                guard let self else { return }; onColor?(title, draft[keyPath: key]) { [weak self] value in self?.change { $0[keyPath: key] = value } }
            }; b.widthAnchor.constraint(equalToConstant: 64).isActive = true; b.layer.borderWidth = 2
            refreshers.append { [weak self, weak b] in
                guard let self else { return }; let p = NovelReaderPalette(settings: draft)
                b?.backgroundColor = title == "页面背景" ? p.stageColor : title == "阅读背景" ? p.paperColor : p.popupColor; b?.layer.borderColor = p.inkColor.withAlphaComponent(0.35).cgColor
            }
            let item = horizontal([label(title), UIView(), b]); rows.addArrangedSubview(item)
        }
        rows.addArrangedSubview(button("上传背景图片 ›") { [weak self] in self?.onPhoto?() })
    }
    private func buildSpacing() {
        let rows = page(.spacing, title: "间距设置")
        stepper(rows, "段落行高", key: \.lineSpacing, range: 1.2...4, step: 0.1, decimal: true)
        stepper(rows, "段落间距", key: \.paragraphSpacing, range: 0...60, step: 2)
        stepper(rows, "左右边距", key: \.margin, range: 0...120, step: 2)
        stepper(rows, "顶部边距", key: \.topMargin, range: 0...120, step: 2)
        stepper(rows, "底部边距", key: \.bottomMargin, range: 0...120, step: 2)
    }
    private func buildMore() {
        let rows = page(.more, title: "更多设置")
        let conversionValues = ["none", "traditional", "simplified"], conversionTitles = ["原文", "繁体", "简体"]
        let conversion = button("") { [weak self] in
            guard let self else { return }
            self.presentChoice(title: "简繁体设置", options: conversionTitles, selected: conversionValues.firstIndex(of: draft.conversion)!) { [weak self] index in
                self?.change { $0.conversion = conversionValues[index] }
            }
        }
        let zoneTitles = ["三段式", "九宫格"]
        let mode = button("") { [weak self] in
            guard let self else { return }
            self.presentChoice(title: "点击区域模式", options: zoneTitles, selected: draft.clickAreaMode == .threeZone ? 0 : 1) { [weak self] index in
                self?.change { $0.clickAreaMode = index == 0 ? .threeZone : .nineGrid }
            }
        }
        let zones = button("") { [weak self] in self?.onPanel?(.click) }
        refreshers.append { [weak self, weak conversion, weak mode, weak zones] in
            guard let self else { return }; conversion?.setTitle("简繁体设置                       " + conversionTitles[conversionValues.firstIndex(of: draft.conversion)!] + " ›", for: .normal)
            let title = draft.clickAreaMode == .threeZone ? zoneTitles[0] : zoneTitles[1]
            mode?.setTitle("点击区域模式                       " + title + " ›", for: .normal); zones?.setTitle("点击区域设置                       " + title + " ›", for: .normal)
        }
        for b in [conversion, mode, zones] { rows.addArrangedSubview(b) }
        integerStepper(rows, "动画时长", key: \.animateDurationMs, range: 0...500, step: 50)
    }
    private func colorDot(_ hex: String, name: String, action: @escaping () -> Void) -> UIButton {
        let b = UIButton(type: .system); b.backgroundColor = UIColor(novelHex: hex); b.accessibilityLabel = name; b.layer.cornerRadius = 20; b.layer.borderWidth = 0.5
        b.layer.borderColor = UIColor.gray.withAlphaComponent(0.5).cgColor; b.tintColor = .darkGray; b.titleLabel?.font = .systemFont(ofSize: 16)
        b.widthAnchor.constraint(equalToConstant: 40).isActive = true; b.heightAnchor.constraint(equalToConstant: 40).isActive = true
        b.addAction(UIAction { _ in action() }, for: .touchUpInside); return b
    }
    private func stepper(_ rows: UIStackView, _ title: String, key: WritableKeyPath<NovelReadingSettings, Double>, range: ClosedRange<Double>, step: Double, decimal: Bool = false) {
        let value = label(""); value.textAlignment = .center; value.widthAnchor.constraint(equalToConstant: 44).isActive = true
        refreshers.append { [weak self, weak value] in guard let self else { return }; value?.text = String(format: decimal ? "%.1f" : "%.0f", draft[keyPath: key]) }
        let minus = button("−") { [weak self] in self?.change { $0[keyPath: key] = max(range.lowerBound, $0[keyPath: key] - step) } }
        let plus = button("+") { [weak self] in self?.change { $0[keyPath: key] = min(range.upperBound, $0[keyPath: key] + step) } }
        for b in [minus, plus] { b.widthAnchor.constraint(equalToConstant: 38).isActive = true }
        rows.addArrangedSubview(horizontal([label(title), UIView(), minus, value, plus]))
    }
    private func integerStepper(_ rows: UIStackView, _ title: String, key: WritableKeyPath<NovelReadingSettings, Int>, range: ClosedRange<Int>, step: Int) {
        let value = label(""); value.textAlignment = .center; value.widthAnchor.constraint(equalToConstant: 44).isActive = true
        refreshers.append { [weak self, weak value] in guard let self else { return }; value?.text = String(draft[keyPath: key]) }
        let minus = button("−") { [weak self] in self?.change { $0[keyPath: key] = max(range.lowerBound, $0[keyPath: key] - step) } }
        let plus = button("+") { [weak self] in self?.change { $0[keyPath: key] = min(range.upperBound, $0[keyPath: key] + step) } }
        for b in [minus, plus] { b.widthAnchor.constraint(equalToConstant: 38).isActive = true }
        rows.addArrangedSubview(horizontal([label(title), UIView(), minus, value, plus]))
    }
    private func presentChoice(title: String, options: [String], selected: Int, select: @escaping (Int) -> Void) {
        let palette = NovelReaderPalette(settings: draft)
        let choice = NovelReaderChoiceView(title: title, options: options, selected: selected, surface: palette.popupColor, ink: palette.inkColor, select: select)
        addSubview(choice)
        choice.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            choice.leadingAnchor.constraint(equalTo: leadingAnchor),
            choice.trailingAnchor.constraint(equalTo: trailingAnchor),
            choice.topAnchor.constraint(equalTo: topAnchor),
            choice.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }
}

/// Reader-owned choice card; no system sheet or extra confirmation action.
@MainActor
final class NovelReaderChoiceView: UIControl {
    init(title: String, options: [String], selected: Int, surface: UIColor, ink: UIColor, select: @escaping (Int) -> Void) {
        super.init(frame: .zero); backgroundColor = UIColor.black.withAlphaComponent(0.35)
        addAction(UIAction { [weak self] _ in self?.removeFromSuperview() }, for: .touchUpInside)
        let card = UIStackView(); card.axis = .vertical; card.spacing = 2; card.backgroundColor = surface
        card.layer.cornerRadius = 24
        card.layer.cornerCurve = .continuous
        card.layer.borderWidth = 0.5
        card.layer.borderColor = ink.withAlphaComponent(0.12).cgColor
        card.isLayoutMarginsRelativeArrangement = true; card.directionalLayoutMargins = .init(top: 16, leading: 12, bottom: 16, trailing: 12)
        let name = UILabel(); name.text = title; name.font = .systemFont(ofSize: 14); name.textColor = ink; card.addArrangedSubview(name)
        for (index, option) in options.enumerated() {
            let b = UIButton(type: .system)
            b.setTitle(option, for: .normal)
            b.titleLabel?.font = .systemFont(ofSize: 15)
            b.tintColor = ink
            b.contentHorizontalAlignment = .left
            b.layer.cornerRadius = 13
            b.backgroundColor = index == selected ? ink.withAlphaComponent(0.14) : .clear
            b.heightAnchor.constraint(equalToConstant: 42).isActive = true
            if index == selected {
                let check = UILabel()
                check.text = "✓"
                check.font = .systemFont(ofSize: 15)
                check.textColor = ink
                check.textAlignment = .right
                check.isUserInteractionEnabled = false
                b.addSubview(check)
                check.translatesAutoresizingMaskIntoConstraints = false
                NSLayoutConstraint.activate([
                    check.trailingAnchor.constraint(equalTo: b.trailingAnchor, constant: -14),
                    check.centerYAnchor.constraint(equalTo: b.centerYAnchor)
                ])
            }
            b.addAction(UIAction { [weak self] _ in select(index); self?.removeFromSuperview() }, for: .touchUpInside)
            card.addArrangedSubview(b)
        }
        addSubview(card); card.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([card.centerXAnchor.constraint(equalTo: centerXAnchor), card.centerYAnchor.constraint(equalTo: centerYAnchor), card.widthAnchor.constraint(equalTo: widthAnchor, constant: -48)])
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
}
#endif
