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
            stack.backgroundColor = UIColor(white: 0.14, alpha: 0.62)
            stack.layer.cornerRadius = 14; stack.layer.cornerCurve = .continuous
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
        let accent = UIColor(PageBrandTokens.darkOverlayAccent)
        infoSwitch.onTintColor = accent
        infoSwitch.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            dispatch(.setInfo(infoSwitch.isOn))
        }, for: .valueChanged)
        defaultRateButton.tintColor = .white
        defaultRateButton.showsMenuAsPrimaryAction = true
        updateDrawerValues.append { [weak self] in
            guard let self else { return }
            infoSwitch.isOn = interaction.showsInfo
            let prefs = model.playerPreferences
            let title = "\(prefs.defaultRate)x"
            if defaultRateButton.currentTitle != title {
                defaultRateButton.setTitle(title, for: .normal)
                defaultRateButton.menu = UIMenu(children: FilmPlayerPreferences.defaultRates(for: prefs.engine).map { rate in
                    UIAction(title: "\(rate)x", state: rate == prefs.defaultRate ? .on : .off) { [weak model = self.model] _ in
                        Task { await model?.preferencesStore.set(\.defaultRate, rate) }
                    }
                })
            }
        }
        let settings = button("弹幕设置  ›") { [weak self] in self?.showDanmakuPage(true) }
        let back = button("‹  弹幕设置") { [weak self] in self?.showDanmakuPage(false) }
        for row in [block, scaleGrid, settingRow("信息面板", infoSwitch), settings, settingRow("默认倍速", defaultRateButton)] as [UIView] {
            drawerMain.addArrangedSubview(card(row))
        }
        drawerDanmaku.addArrangedSubview(back)
        for (_, title, path) in FilmDanmakuPreferencesStore.flags {
            let toggle = UISwitch()
            toggle.onTintColor = accent
            toggle.addAction(UIAction { [weak toggle] _ in
                guard let value = toggle?.isOn else { return }
                owner.change { $0[keyPath: path] = value }
            }, for: .valueChanged)
            updateDrawerValues.append { toggle.isOn = owner.preferences[keyPath: path] }
            drawerDanmaku.addArrangedSubview(card(settingRow(title, toggle)))
        }
        let mask = UISwitch()
        mask.onTintColor = accent
        mask.addAction(UIAction { [weak mask] _ in if let mask { owner.setPersonMask(mask.isOn) } }, for: .valueChanged)
        updateDrawerValues.append { mask.isOn = owner.personMask }
        drawerDanmaku.addArrangedSubview(card(settingRow("智能防挡人像", mask)))
        for (_, title, path, options) in FilmDanmakuPreferencesStore.choices {
            let choice = UIButton(type: .system)
            choice.tintColor = .white; choice.showsMenuAsPrimaryAction = true
            updateDrawerValues.append {
                let value = owner.preferences[keyPath: path]
                guard choice.currentTitle != "\(value)%" else { return }
                choice.setTitle("\(value)%", for: .normal)
                choice.menu = UIMenu(children: options.map { option in
                    UIAction(title: "\(option)%", state: option == value ? .on : .off) { _ in
                        owner.change { $0[keyPath: path] = option }
                    }
                })
            }
            drawerDanmaku.addArrangedSubview(card(settingRow(title, choice)))
        }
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
