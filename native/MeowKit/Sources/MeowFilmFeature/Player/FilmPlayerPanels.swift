#if os(iOS)
import UIKit
import MeowUI

@MainActor
extension FilmPlayerViewController {
    func configureSettings() {
        let owner = model.preferencesStore.danmaku
        func card(_ view: UIView) -> UIView {
            let stack = UIStackView(arrangedSubviews: [view])
            stack.isLayoutMarginsRelativeArrangement = true
            stack.directionalLayoutMargins = .init(top: 4, leading: 10, bottom: 4, trailing: 10)
            stack.backgroundColor = UIColor(PageTheme.neutralBlackDark.surface)
            stack.layer.cornerRadius = 14; stack.layer.cornerCurve = .continuous
            stack.layer.borderWidth = 1
            stack.layer.borderColor = UIColor(PageTheme.neutralBlackDark.border).cgColor
            return stack
        }
        func button(_ title: String, _ action: @escaping () -> Void) -> UIButton {
            let button = UIButton(type: .system)
            button.tintColor = .white
            button.setTitle(title, for: .normal)
            button.titleLabel?.font = .systemFont(ofSize: 15)
            button.heightAnchor.constraint(equalToConstant: 40).isActive = true
            button.addAction(UIAction { _ in action() }, for: .touchUpInside)
            return button
        }
        settingsDrawerContainer.isHidden = true
        settingsDrawerContainer.backgroundColor = .clear
        settingsDrawerContainer.accessibilityIdentifier = "film.player.settings-drawer"
        settingsDrawerContainer.translatesAutoresizingMaskIntoConstraints = false
        settingsDrawerGradient.colors = [
            UIColor.clear.cgColor,
            UIColor.black.withAlphaComponent(0.72).cgColor,
            UIColor.black.withAlphaComponent(0.90).cgColor,
            UIColor.black.withAlphaComponent(0.96).cgColor,
        ]
        settingsDrawerGradient.locations = [0, 0.22, 0.58, 1.0]
        settingsDrawerGradient.startPoint = CGPoint(x: 0, y: 0.5)
        settingsDrawerGradient.endPoint = CGPoint(x: 1, y: 0.5)
        settingsDrawerContainer.layer.addSublayer(settingsDrawerGradient)
        view.addSubview(settingsDrawerContainer)
        configure(block, title: "片源错误，换源", id: "block") { [weak self] in self?.confirmBlock() }
        scaleGrid.distribution = .fillEqually; scaleGrid.spacing = 1
        scaleGrid.backgroundColor = UIColor.white.withAlphaComponent(0.18)
        scaleGrid.heightAnchor.constraint(equalToConstant: 36).isActive = true
        let accent = UIColor(red: 0x4A/255, green: 0x4A/255, blue: 0x4A/255, alpha: 1)
        infoSwitch.onTintColor = accent
        infoSwitch.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            dispatch(.setInfo(infoSwitch.isOn))
        }, for: .valueChanged)
        defaultRateButton.tintColor = UIColor(PageTheme.neutralBlackDark.ink)
        defaultRateButton.setPageMenu(options: {
            PagePopupMenu.PresentationOptions(themeOverride: PageTheme.neutralBlackDark)
        }) { [weak self] in
            guard let self else { return nil }
            let prefs = self.model.playerPreferences
            let playbackModel = self.model
            return PageMenu(title: "默认倍速", items: FilmPlayerPreferences.defaultRates(for: prefs.engine).map { rate in
                PageMenuItem(title: "\(rate)x", isSelected: rate == prefs.defaultRate) {
                    Task { await playbackModel.preferencesStore.set(\.defaultRate, rate) }
                }
            })
        }
        updateDrawerValues.append { [weak self] in
            guard let self else { return }
            infoSwitch.isOn = interaction.showsInfo
            let prefs = model.playerPreferences
            let title = "\(prefs.defaultRate)x"
            if defaultRateButton.currentTitle != title {
                defaultRateButton.setTitle(title, for: .normal)

            }
        }
        let settings = button("弹幕设置  ›") { [weak self] in self?.showDanmakuPage(true) }
        let back = button("‹  弹幕设置") { [weak self] in self?.showDanmakuPage(false) }
        for row in [block, scaleGrid, settingRow("信息面板", infoSwitch), settings, settingRow("默认倍速", defaultRateButton)] as [UIView] {
            drawerMain.addArrangedSubview(card(row))
        }
        drawerDanmaku.addArrangedSubview(back)
        func choiceRow(title: String, values: [Int], selected: @escaping () -> Int,
                       change: @escaping (Int) -> Void) -> UIView {
            let label = UILabel(); label.text = title; label.textColor = .white
            label.font = .systemFont(ofSize: 14, weight: .regular)
            let current = UILabel(); current.textColor = UIColor(PageTheme.neutralBlackDark.muted)
            current.font = .systemFont(ofSize: 13, weight: .regular); current.textAlignment = .right
            let heading = UIStackView(arrangedSubviews: [label, current]); heading.axis = .horizontal
            heading.alignment = .center; heading.distribution = .equalSpacing
            let choices = UIStackView(); choices.axis = .horizontal; choices.distribution = .fillEqually; choices.spacing = 6
            for value in values {
                let item = UIButton(type: .system); item.setTitle("\(value)%", for: .normal)
                item.setTitleColor(UIColor(PageTheme.neutralBlackDark.ink), for: .normal)
                item.tintColor = UIColor(PageTheme.neutralBlackDark.ink)
                item.titleLabel?.font = .systemFont(ofSize: 13, weight: .regular)
                item.layer.cornerRadius = 10
                item.addAction(UIAction { _ in change(value) }, for: .touchUpInside)
                updateDrawerValues.append {
                    let active = selected() == value
                    item.backgroundColor = UIColor(active ? PageTheme.neutralBlackDark.chip : PageTheme.neutralBlackDark.surface)
                    item.layer.borderColor = UIColor(PageTheme.neutralBlackDark.border).cgColor
                    item.layer.borderWidth = 1
                    current.text = "\(selected())%"
                }
                choices.addArrangedSubview(item)
            }
            let stack = UIStackView(arrangedSubviews: [heading, choices]); stack.axis = .vertical; stack.spacing = 8
            return stack
        }
        let enabled = UISwitch(); enabled.onTintColor = accent
        enabled.addAction(UIAction { [weak enabled] _ in if let enabled { owner.change { $0.enabled = enabled.isOn } } }, for: .valueChanged)
        updateDrawerValues.append { enabled.isOn = owner.preferences.enabled }
        drawerDanmaku.addArrangedSubview(card(settingRow("开启弹幕", enabled)))
        drawerDanmaku.addArrangedSubview(card(choiceRow(title: "显示区域", values: [25, 50, 75, 100],
            selected: { owner.preferences.displayArea }, change: { value in owner.change { $0.displayArea = value } })))
        let opacityRow = UIStackView(); opacityRow.axis = .vertical; opacityRow.spacing = 6
        let opacityLabel = UILabel(); opacityLabel.textColor = .white; opacityLabel.font = .systemFont(ofSize: 14, weight: .regular)
        let opacity = UISlider(); opacity.minimumValue = 10; opacity.maximumValue = 100; opacity.minimumTrackTintColor = UIColor(PageTheme.neutralBlackDark.ink)
        var opacityPending = owner.preferences.opacity
        var opacitySaved = owner.preferences.opacity
        func commitOpacity() {
            guard opacityPending != opacitySaved else { return }
            opacitySaved = opacityPending
            let value = opacityPending
            owner.change { $0.opacity = value }
        }
        opacity.addAction(UIAction { [weak opacity] _ in
            guard let opacity else { return }
            opacityPending = max(10, min(100, Int((opacity.value / 5).rounded()) * 5))
            opacity.setValue(Float(opacityPending), animated: false)
            opacityLabel.text = "不透明度  \(opacityPending)%"
        }, for: .valueChanged)
        for event in [UIControl.Event.touchUpInside, .touchUpOutside, .touchCancel] {
            opacity.addAction(UIAction { _ in commitOpacity() }, for: event)
        }
        updateDrawerValues.append {
            if !opacity.isTracking {
                opacityPending = owner.preferences.opacity; opacitySaved = owner.preferences.opacity
                opacity.value = Float(owner.preferences.opacity)
            }
            opacityLabel.text = "不透明度  \(opacityPending)%"
        }
        opacityRow.addArrangedSubview(opacityLabel); opacityRow.addArrangedSubview(opacity)
        drawerDanmaku.addArrangedSubview(card(opacityRow))
        drawerDanmaku.addArrangedSubview(card(choiceRow(title: "字号", values: [75, 85, 100, 115, 130],
            selected: { owner.preferences.fontScale }, change: { value in owner.change { $0.fontScale = value } })))
        let blocked = UIStackView(); blocked.axis = .horizontal; blocked.distribution = .fillEqually; blocked.spacing = 6
        let types: [(String, String, WritableKeyPath<FilmDanmakuPreferences, Bool>)] = [
            ("固定", "pin", \.blockFixed), ("滚动", "arrow.left.arrow.right", \.blockScroll),
            ("彩色", "paintpalette", \.blockColor), ("高级", "sparkles", \.blockAdvanced),
            ("计数", "number", \.blockRepeatCount),
        ]
        for (title, symbol, path) in types {
            let button = UIButton(type: .system); button.tintColor = UIColor(PageColor(rgb: 0xA0A0A0))
            button.layer.cornerRadius = 10
            let image = UIImageView(image: UIImage(systemName: symbol)); image.tintColor = button.tintColor; image.contentMode = .scaleAspectFit
            let slash = UIView(); slash.backgroundColor = .white; slash.isUserInteractionEnabled = false
            slash.transform = CGAffineTransform(rotationAngle: -.pi / 4)
            image.addSubview(slash); slash.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([slash.centerXAnchor.constraint(equalTo: image.centerXAnchor), slash.centerYAnchor.constraint(equalTo: image.centerYAnchor), slash.widthAnchor.constraint(equalTo: image.widthAnchor, multiplier: 0.9), slash.heightAnchor.constraint(equalToConstant: 1.5)])
            button.addSubview(image); image.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([image.centerXAnchor.constraint(equalTo: button.centerXAnchor), image.topAnchor.constraint(equalTo: button.topAnchor, constant: 8), image.widthAnchor.constraint(equalToConstant: 20), image.heightAnchor.constraint(equalToConstant: 20)])
            let text = UILabel(); text.text = title; text.textColor = UIColor(PageColor(rgb: 0xA0A0A0)); text.font = .systemFont(ofSize: 11, weight: .regular); text.textAlignment = .center
            button.addSubview(text); text.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([text.leadingAnchor.constraint(equalTo: button.leadingAnchor), text.trailingAnchor.constraint(equalTo: button.trailingAnchor), text.bottomAnchor.constraint(equalTo: button.bottomAnchor, constant: -5)])
            button.heightAnchor.constraint(equalToConstant: 54).isActive = true
            button.accessibilityLabel = title
            button.addAction(UIAction { _ in owner.change { $0[keyPath: path].toggle() } }, for: .touchUpInside)
            updateDrawerValues.append {
                let isBlocked = owner.preferences[keyPath: path]
                button.backgroundColor = UIColor(PageColor(rgb: isBlocked ? 0x2E2E2E : 0x1C1C1C))
                button.layer.borderWidth = isBlocked ? 1 : 0
                button.layer.borderColor = UIColor(PageColor(rgb: 0x5A5A5A)).cgColor
                image.tintColor = isBlocked ? .white : UIColor(PageColor(rgb: 0xA0A0A0))
                text.textColor = isBlocked ? .white : UIColor(PageColor(rgb: 0xA0A0A0))
                slash.isHidden = !isBlocked
                button.accessibilityValue = isBlocked ? "已屏蔽" : "未屏蔽"
            }
            blocked.addArrangedSubview(button)
        }
        let blockTitle = UILabel(); blockTitle.text = "按弹幕类型屏蔽"
        blockTitle.textColor = UIColor(PageTheme.neutralBlackDark.ink)
        blockTitle.font = .systemFont(ofSize: 14, weight: .regular)
        let blockedSection = UIStackView(arrangedSubviews: [blockTitle, blocked])
        blockedSection.axis = .vertical; blockedSection.spacing = 8
        drawerDanmaku.addArrangedSubview(card(blockedSection))
        let mask = UISwitch(); mask.onTintColor = accent
        mask.addAction(UIAction { [weak mask] _ in if let mask { owner.setPersonMask(mask.isOn) } }, for: .valueChanged)
        updateDrawerValues.append { mask.isOn = owner.personMask }
        drawerDanmaku.addArrangedSubview(card(settingRow("人物防挡", mask)))
        let content = UIStackView(arrangedSubviews: [drawerMain, drawerDanmaku])
        for stack in [drawerMain, drawerDanmaku, content] { stack.axis = .vertical; stack.spacing = 8 }
        content.translatesAutoresizingMaskIntoConstraints = false
        settingsPanel.isHidden = false
        settingsPanel.showsVerticalScrollIndicator = false
        settingsPanel.accessibilityIdentifier = "film.player.settings-panel"
        settingsPanel.translatesAutoresizingMaskIntoConstraints = false
        settingsPanel.addSubview(content)
        settingsDrawerContainer.addSubview(settingsPanel)
        showDanmakuPage(false)
        NSLayoutConstraint.activate([
            settingsDrawerContainer.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            settingsDrawerContainer.topAnchor.constraint(equalTo: view.topAnchor),
            settingsDrawerContainer.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            settingsDrawerContainer.leadingAnchor.constraint(equalTo: settingsPanel.leadingAnchor, constant: -44),

            settingsPanel.trailingAnchor.constraint(equalTo: settingsDrawerContainer.safeAreaLayoutGuide.trailingAnchor, constant: -16),
            settingsPanel.widthAnchor.constraint(equalToConstant: 280),
            settingsPanel.bottomAnchor.constraint(equalTo: settingsDrawerContainer.safeAreaLayoutGuide.bottomAnchor, constant: -8),
            content.leadingAnchor.constraint(equalTo: settingsPanel.contentLayoutGuide.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: settingsPanel.contentLayoutGuide.trailingAnchor),
            content.topAnchor.constraint(equalTo: settingsPanel.contentLayoutGuide.topAnchor),
            content.bottomAnchor.constraint(equalTo: settingsPanel.contentLayoutGuide.bottomAnchor),
            content.widthAnchor.constraint(equalTo: settingsPanel.frameLayoutGuide.widthAnchor)
        ])
    }

    func setSettingsDrawerOpen(_ open: Bool, animated: Bool) {
        let wasOpen = settingsDrawerOpen
        settingsDrawerOpen = open
        view.setNeedsLayout()
        if open {
            updateDrawerValues.forEach { $0() }
            settingsDrawerContainer.layer.removeAllAnimations()
            settingsDrawerContainer.isHidden = false
            settingsDrawerContainer.isUserInteractionEnabled = true
            view.layoutIfNeeded()
            let width = max(340, settingsDrawerContainer.bounds.width)
            if animated && !wasOpen && !UIAccessibility.isReduceMotionEnabled {
                settingsDrawerContainer.transform = CGAffineTransform(translationX: width, y: 0)
                settingsDrawerContainer.alpha = 0
                UIView.animate(withDuration: 0.24, delay: 0, options: [.curveEaseOut, .beginFromCurrentState, .allowUserInteraction]) {
                    self.settingsDrawerContainer.transform = .identity
                    self.settingsDrawerContainer.alpha = 1
                }
            } else {
                settingsDrawerContainer.transform = .identity
                settingsDrawerContainer.alpha = 1
            }
        } else {
            settingsDrawerContainer.layer.removeAllAnimations()
            settingsDrawerContainer.isUserInteractionEnabled = false
            let width = max(340, settingsDrawerContainer.bounds.width)
            if animated && wasOpen && !UIAccessibility.isReduceMotionEnabled {
                UIView.animate(withDuration: 0.20, delay: 0, options: [.curveEaseIn, .beginFromCurrentState]) {
                    self.settingsDrawerContainer.transform = CGAffineTransform(translationX: width, y: 0)
                    self.settingsDrawerContainer.alpha = 0
                } completion: { [weak self] _ in
                    guard let self, !self.settingsDrawerOpen else { return }
                    self.settingsDrawerContainer.isHidden = true
                    self.settingsDrawerContainer.transform = .identity
                    self.settingsDrawerContainer.alpha = 1
                    self.showDanmakuPage(false)
                }
            } else {
                settingsDrawerContainer.isHidden = true
                settingsDrawerContainer.transform = .identity
                settingsDrawerContainer.alpha = 1
                showDanmakuPage(false)
            }
        }
    }

    func showDanmakuPage(_ secondary: Bool) {
        drawerMain.isHidden = secondary; drawerDanmaku.isHidden = !secondary
        settingsPanel.setContentOffset(.zero, animated: false)
    }

    func configureInfoPanel() {
        let heading = UILabel()
        heading.text = "统计信息"; heading.font = .systemFont(ofSize: 16, weight: .regular); heading.textColor = .white
        let close = UIButton(type: .system)
        close.setImage(PageIcon.image(.close, size: 13), for: .normal)
        close.tintColor = .white
        close.widthAnchor.constraint(equalToConstant: 44).isActive = true
        close.heightAnchor.constraint(equalToConstant: 44).isActive = true
        close.accessibilityLabel = "关闭"
        close.addAction(UIAction { [weak self] _ in
            self?.dispatch(.setInfo(false)); self?.showControls()
        }, for: .touchUpInside)
        let header = UIStackView(arrangedSubviews: [heading, UIView(), close]); header.axis = .horizontal
        let scroll = UIScrollView()
        infoRows.spacing = 16
        infoRows.alignment = .top
        infoRows.distribution = .fillEqually
        infoRows.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(infoRows)
        let technical = UIStackView(), business = UIStackView()
        for column in [technical, business] {
            column.axis = .vertical; column.spacing = 10
            infoRows.addArrangedSubview(column)
        }
        func addRow(_ name: String, value: UIView, to column: UIStackView) {
            let label = UILabel()
            label.text = name
            label.font = .systemFont(ofSize: 12)
            label.textColor = .lightGray
            column.addArrangedSubview(label)
            column.setCustomSpacing(3, after: label)
            column.addArrangedSubview(value)
        }
        for (index, entry) in model.statsRows.enumerated() {
            let value = UILabel()
            value.font = .systemFont(ofSize: 15)
            value.textColor = .white
            value.numberOfLines = 0
            statValues.append(value)
            addRow(entry.name, value: value, to: index < 5 ? technical : business)
            if index == 0 { addRow("Video url", value: videoAddress, to: technical) }
        }
        let content = UIStackView(arrangedSubviews: [header, scroll]); content.axis = .vertical; content.spacing = 12
        content.translatesAutoresizingMaskIntoConstraints = false
        infoPanel.backgroundColor = UIColor(red: 18/255, green: 18/255, blue: 18/255, alpha: 0.92)
        infoPanel.layer.cornerRadius = 14; infoPanel.layer.borderWidth = 1
        infoPanel.layer.borderColor = UIColor.white.withAlphaComponent(0.12).cgColor
        infoPanel.clipsToBounds = true; infoPanel.isHidden = true
        infoPanel.translatesAutoresizingMaskIntoConstraints = false
        infoPanel.addSubview(content); view.addSubview(infoPanel)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: infoPanel.leadingAnchor, constant: 12), content.trailingAnchor.constraint(equalTo: infoPanel.trailingAnchor, constant: -12),
            content.topAnchor.constraint(equalTo: infoPanel.topAnchor, constant: 8), content.bottomAnchor.constraint(equalTo: infoPanel.bottomAnchor, constant: -8),
            infoRows.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
            infoRows.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
            infoRows.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
            infoRows.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
            infoRows.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor),
        ])
        let safe = view.safeAreaLayoutGuide
        standalonePanels = [
            settingsPanel.topAnchor.constraint(equalTo: safe.topAnchor, constant: 10),
            infoPanel.topAnchor.constraint(equalTo: top.bottomAnchor, constant: 8),
            infoPanel.bottomAnchor.constraint(equalTo: bottom.topAnchor, constant: -4),
            infoPanel.leadingAnchor.constraint(equalTo: bottom.leadingAnchor, constant: 52),
            infoPanel.trailingAnchor.constraint(equalTo: bottom.trailingAnchor, constant: -52)
        ]
        horizontalPanels = [
            settingsPanel.topAnchor.constraint(equalTo: safe.topAnchor, constant: 10),
            infoPanel.topAnchor.constraint(equalTo: settingsPanel.topAnchor),
            infoPanel.bottomAnchor.constraint(equalTo: settingsPanel.bottomAnchor),
            infoPanel.leadingAnchor.constraint(equalTo: bottom.leadingAnchor, constant: 52),
            infoPanel.trailingAnchor.constraint(equalTo: settingsDrawerContainer.leadingAnchor, constant: -12)
        ]
        verticalPanels = [
            settingsPanel.topAnchor.constraint(equalTo: safe.centerYAnchor, constant: 6),
            infoPanel.topAnchor.constraint(equalTo: safe.topAnchor, constant: 10),
            infoPanel.bottomAnchor.constraint(equalTo: settingsPanel.topAnchor, constant: -12),
            infoPanel.leadingAnchor.constraint(equalTo: settingsPanel.leadingAnchor),
            infoPanel.trailingAnchor.constraint(equalTo: settingsPanel.trailingAnchor)
        ]
        NSLayoutConstraint.activate(standalonePanels)
    }

    func updateInfoPanel() {
        guard !infoPanel.isHidden else {
            videoAddress.address = nil
            return
        }
        for (label, entry) in zip(statValues, model.statsRows) where label.text != entry.value {
            label.text = entry.value
        }
        videoAddress.address = model.mediaState.activeURL?.absoluteString ?? "-"
    }
}
#endif
