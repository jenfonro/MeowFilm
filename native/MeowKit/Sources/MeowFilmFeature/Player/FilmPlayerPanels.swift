#if os(iOS)
import UIKit
import MeowContracts
import MeowUI

@MainActor
extension FilmPlayerViewController {
    func configureDrawerMenuButton(_ button: UIButton, id: String) {
        button.tintColor = .white
        button.setTitleColor(.white, for: .normal)
        button.setTitleColor(UIColor(PageColor(rgb: 0xA0A0A0)), for: .disabled)
        button.titleLabel?.font = .systemFont(ofSize: 14, weight: .regular)
        button.titleLabel?.lineBreakMode = .byTruncatingTail
        button.titleLabel?.numberOfLines = 1
        button.contentHorizontalAlignment = .trailing
        button.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        button.heightAnchor.constraint(equalToConstant: 44).isActive = true
        button.accessibilityIdentifier = "film.player.\(id)"
    }

    static func trackDisplayTitle(_ track: PlaybackVideoTrack, index: Int) -> String {
        let name = track.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let codec = track.codec.trimmingCharacters(in: .whitespacesAndNewlines)
        let language = track.language?.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty {
            let nameHasResolution = name.contains(where: { $0 == "x" || $0 == "×" })
                || name.range(of: #"\d{3,4}p"#, options: .regularExpression) != nil
            if track.kind == .video, !codec.isEmpty, codec.lowercased().hasPrefix(name.lowercased()), !nameHasResolution,
               let match = codec.range(of: #"(\d{3,4})\s*[x×]\s*(\d{3,4})"#, options: .regularExpression) {
                let height = codec[match].split(whereSeparator: { $0 == "x" || $0 == "×" }).last.map(String.init) ?? ""
                return "\(height)p · \(name)"
            }
            return name
        }
        if let language, !language.isEmpty { return language }
        if !codec.isEmpty { return codec }
        return "轨道 \(index + 1)"
    }

    static func trackMenuSubtitle(_ track: PlaybackVideoTrack, title: String) -> String? {
        let parts = [track.language, track.codec].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        let subtitle = parts.joined(separator: " · ")
        return subtitle.isEmpty || subtitle == title ? nil : subtitle
    }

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
            button.titleLabel?.font = .systemFont(ofSize: 14, weight: .regular)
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
        block.setTitle("片源错误，换源", for: .normal)
        block.setTitleColor(.white, for: .normal)
        block.titleLabel?.font = .systemFont(ofSize: 14, weight: .regular)
        block.accessibilityIdentifier = "film.player.block"
        block.heightAnchor.constraint(equalToConstant: 40).isActive = true
        block.addAction(UIAction { [weak self] _ in self?.confirmBlock() }, for: .touchUpInside)
        scaleGrid.axis = .vertical; scaleGrid.alignment = .fill; scaleGrid.spacing = 6
        scaleGrid.backgroundColor = .clear
        for row in [scaleRowTop, scaleRowBottom] {
            row.axis = .horizontal; row.distribution = .fillEqually; row.spacing = 6
            row.heightAnchor.constraint(equalToConstant: 34).isActive = true
            scaleGrid.addArrangedSubview(row)
        }
        let accent = UIColor(red: 0x4A/255, green: 0x4A/255, blue: 0x4A/255, alpha: 1)
        infoSwitch.onTintColor = accent
        infoSwitch.changed = { [weak self] isOn in
            self?.dispatch(.setInfo(isOn))
        }
        for (button, id) in [(defaultRateButton, "default-rate"), (videoTrackButton, "video-track"), (audioTrackButton, "audio-track"), (engineButton, "engine")] {
            configureDrawerMenuButton(button, id: id)
        }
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
        videoTrackButton.setPageMenu(options: {
            PagePopupMenu.PresentationOptions(themeOverride: PageTheme.neutralBlackDark)
        }) { [weak self] in
            guard let self else { return nil }
            let tracks = self.model.mediaState.tracks.filter { $0.kind == .video }
            guard self.model.actualEngine == .ksplayer, self.model.canControlPlayback, tracks.count > 1 else { return nil }
            return PageMenu(title: "视频轨", items: tracks.enumerated().map { index, track in
                let title = Self.trackDisplayTitle(track, index: index)
                return PageMenuItem(title: title, subtitle: Self.trackMenuSubtitle(track, title: title), isSelected: track.isEnabled) { [weak self] in
                    guard !track.isEnabled, let self else { return }
                    Task { @MainActor in
                        do { try await self.model.selectTrack(id: track.id, kind: .video) }
                        catch { self.model.reportMediaControlError(FilmPlaybackError.from(error)) }
                    }
                }
            })
        }
        audioTrackButton.setPageMenu(options: {
            PagePopupMenu.PresentationOptions(themeOverride: PageTheme.neutralBlackDark)
        }) { [weak self] in
            guard let self else { return nil }
            let tracks = self.model.mediaState.tracks.filter { $0.kind == .audio }
            guard self.model.canControlPlayback, tracks.count > 1 else { return nil }
            return PageMenu(title: "音频轨", items: tracks.enumerated().map { index, track in
                let title = Self.trackDisplayTitle(track, index: index)
                return PageMenuItem(title: title, subtitle: Self.trackMenuSubtitle(track, title: title), isSelected: track.isEnabled) { [weak self] in
                    guard !track.isEnabled, let self else { return }
                    Task { @MainActor in
                        do { try await self.model.selectTrack(id: track.id, kind: .audio) }
                        catch { self.model.reportMediaControlError(FilmPlaybackError.from(error)) }
                    }
                }
            })
        }
        engineButton.setPageMenu(options: {
            PagePopupMenu.PresentationOptions(themeOverride: PageTheme.neutralBlackDark)
        }) { [weak self] in
            guard let self else { return nil }
            guard self.model.switchingEngine == nil, !self.model.preferencesStore.hasLoadError else { return nil }
            let active = self.model.canControlPlayback ? self.model.actualEngine : self.model.playerPreferences.engine
            let playbackModel = self.model
            return PageMenu(title: "播放内核", items: PlaybackVideoEngine.allCases.map { engine in
                PageMenuItem(title: engine.title, isSelected: engine == active) {
                    Task { await playbackModel.switchEngine(to: engine) }
                }
            })
        }
        updateDrawerValues.append { [weak self] in
            guard let self else { return }
            infoSwitch.isOn = interaction.showsInfo
            let model = self.model
            let tracks = model.mediaState.tracks
            let videos = tracks.filter { $0.kind == .video }
            let audios = tracks.filter { $0.kind == .audio }
            let busyText = model.playbackStatus.busy ? "加载中" : "无"
            let videoTitle: String
            let videoEnabled: Bool
            if (model.canControlPlayback ? model.actualEngine : model.playerPreferences.engine) == .aether {
                videoTitle = "当前内核不支持"; videoEnabled = false
            } else if !model.canControlPlayback { videoTitle = busyText; videoEnabled = false }
            else if videos.isEmpty { videoTitle = "无"; videoEnabled = false }
            else { videoTitle = Self.trackDisplayTitle(videos.first(where: \.isEnabled) ?? videos[0], index: videos.firstIndex(where: \.isEnabled) ?? 0); videoEnabled = videos.count > 1 }
            let audioTitle: String
            let audioEnabled: Bool
            if !model.canControlPlayback { audioTitle = busyText; audioEnabled = false }
            else if audios.isEmpty { audioTitle = "无"; audioEnabled = false }
            else { audioTitle = Self.trackDisplayTitle(audios.first(where: \.isEnabled) ?? audios[0], index: audios.firstIndex(where: \.isEnabled) ?? 0); audioEnabled = audios.count > 1 }
            if videoTrackButton.currentTitle != videoTitle { videoTrackButton.setTitle(videoTitle, for: .normal) }
            if videoTrackButton.isEnabled != videoEnabled { videoTrackButton.isEnabled = videoEnabled }
            if audioTrackButton.currentTitle != audioTitle { audioTrackButton.setTitle(audioTitle, for: .normal) }
            if audioTrackButton.isEnabled != audioEnabled { audioTrackButton.isEnabled = audioEnabled }
            let active = model.canControlPlayback ? model.actualEngine : model.playerPreferences.engine
            let engineTitle = model.switchingEngine == nil ? active.title : "切换中…"
            let engineEnabled = model.switchingEngine == nil && !model.preferencesStore.hasLoadError
            if engineButton.currentTitle != engineTitle { engineButton.setTitle(engineTitle, for: .normal) }
            if engineButton.isEnabled != engineEnabled { engineButton.isEnabled = engineEnabled }
            let prefs = model.playerPreferences
            let title = "\(prefs.defaultRate)x"
            if defaultRateButton.currentTitle != title { defaultRateButton.setTitle(title, for: .normal) }
        }
        let settings = button("弹幕设置  ›") { [weak self] in self?.showDanmakuPage(true) }
        settings.heightAnchor.constraint(equalToConstant: 40).isActive = true
        let back = button("‹  弹幕设置") { [weak self] in self?.showDanmakuPage(false) }
        back.accessibilityIdentifier = "film.player.danmaku-back"
        back.contentHorizontalAlignment = .left
        danmakuHeader.translatesAutoresizingMaskIntoConstraints = false
        danmakuHeader.addSubview(back)
        back.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([back.leadingAnchor.constraint(equalTo: danmakuHeader.leadingAnchor), back.trailingAnchor.constraint(equalTo: danmakuHeader.trailingAnchor), back.topAnchor.constraint(equalTo: danmakuHeader.topAnchor), back.bottomAnchor.constraint(equalTo: danmakuHeader.bottomAnchor)])
        let headerHeight = danmakuHeader.heightAnchor.constraint(equalToConstant: 40)
        headerHeight.priority = UILayoutPriority(999)
        headerHeight.isActive = true
        for row in [block, scaleGrid, settingRow("信息面板", infoSwitch), settings, settingRow("默认倍速", defaultRateButton), settingRow("视频轨", videoTrackButton), settingRow("音频轨", audioTrackButton), settingRow("播放内核", engineButton)] as [UIView] {
            drawerMain.addArrangedSubview(card(row))
        }
        func choiceRow(title: String, values: [Int], selected: @escaping () -> Int,
                       change: @escaping (Int) -> Void) -> UIView {
            let label = UILabel(); label.text = title; label.textColor = .white
            label.font = .systemFont(ofSize: 14, weight: .regular)
            let current = UILabel(); current.textColor = .white
            current.font = .systemFont(ofSize: 13, weight: .regular); current.textAlignment = .right
            let heading = UIStackView(arrangedSubviews: [label, current]); heading.axis = .horizontal
            heading.alignment = .center; heading.distribution = .equalSpacing
            let choices = UIStackView(); choices.axis = .horizontal; choices.distribution = .fillEqually; choices.spacing = 6
            for value in values {
                let item = UIButton(type: .system)
                var config = UIButton.Configuration.plain()
                config.title = "\(value)%"
                config.cornerStyle = .capsule
                config.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 4, bottom: 0, trailing: 4)
                config.titleLineBreakMode = .byClipping
                config.background.strokeWidth = 0
                config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
                    var next = attributes
                    next.font = .systemFont(ofSize: title == "显示区域" ? 13 : 12, weight: .regular)
                    return next
                }
                item.configuration = config
                item.titleLabel?.numberOfLines = 1
                item.heightAnchor.constraint(equalToConstant: 32).isActive = true
                item.configurationUpdateHandler = { item in
                    guard var config = item.configuration else { return }
                    config.baseForegroundColor = .white
                    config.background.backgroundColor = selected() == value
                        ? UIColor(PageColor(rgb: 0x2E2E2E)) : UIColor(PageColor(rgb: 0x1A1A1A))
                    item.configuration = config
                }
                item.addAction(UIAction { _ in change(value) }, for: .touchUpInside)
                updateDrawerValues.append {
                    item.setNeedsUpdateConfiguration()
                    current.text = "\(selected())%"
                }
                choices.addArrangedSubview(item)
            }
            let stack = UIStackView(arrangedSubviews: [heading, choices]); stack.axis = .vertical; stack.spacing = 8
            return stack
        }
        let enabled = CompactSettingsSwitch(); enabled.onTintColor = accent
        enabled.changed = { value in owner.change { $0.enabled = value } }
        updateDrawerValues.append { enabled.isOn = owner.preferences.enabled }
        drawerDanmaku.addArrangedSubview(card(settingRow("开启弹幕", enabled)))
        drawerDanmaku.addArrangedSubview(card(choiceRow(title: "显示区域", values: [25, 50, 75, 100],
            selected: { owner.preferences.displayArea }, change: { value in owner.change { $0.displayArea = value } })))
        let opacityRow = UIStackView(); opacityRow.axis = .vertical; opacityRow.spacing = 6
        let opacityLabel = UILabel(); opacityLabel.textColor = .white; opacityLabel.font = .systemFont(ofSize: 14, weight: .regular)
        let opacity = UISlider(); opacity.minimumValue = 10; opacity.maximumValue = 100; opacity.minimumTrackTintColor = .white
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
            let button = UIButton(type: .system); button.tintColor = .white
            button.layer.cornerRadius = 10
            let image = UIImageView(image: UIImage(systemName: symbol)); image.tintColor = button.tintColor; image.contentMode = .scaleAspectFit
            let slash = UIView(); slash.backgroundColor = .white; slash.isUserInteractionEnabled = false
            slash.transform = CGAffineTransform(rotationAngle: -.pi / 4)
            image.addSubview(slash); slash.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([slash.centerXAnchor.constraint(equalTo: image.centerXAnchor), slash.centerYAnchor.constraint(equalTo: image.centerYAnchor), slash.widthAnchor.constraint(equalTo: image.widthAnchor, multiplier: 0.9), slash.heightAnchor.constraint(equalToConstant: 1.5)])
            button.addSubview(image); image.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([image.centerXAnchor.constraint(equalTo: button.centerXAnchor), image.topAnchor.constraint(equalTo: button.topAnchor, constant: 8), image.widthAnchor.constraint(equalToConstant: 20), image.heightAnchor.constraint(equalToConstant: 20)])
            let text = UILabel(); text.text = title; text.textColor = .white; text.font = .systemFont(ofSize: 11, weight: .regular); text.textAlignment = .center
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
        blockTitle.textColor = .white
        blockTitle.font = .systemFont(ofSize: 14, weight: .regular)
        let blockedSection = UIStackView(arrangedSubviews: [blockTitle, blocked])
        blockedSection.axis = .vertical; blockedSection.spacing = 8
        let mask = CompactSettingsSwitch(); mask.onTintColor = accent
        mask.changed = { value in owner.setPersonMask(value) }
        updateDrawerValues.append { mask.isOn = owner.personMask }
        drawerDanmaku.addArrangedSubview(card(settingRow("人物防挡", mask)))
        drawerDanmaku.addArrangedSubview(card(blockedSection))
        let content = UIStackView(arrangedSubviews: [drawerMain, drawerDanmaku])
        for stack in [drawerMain, drawerDanmaku, content] { stack.axis = .vertical; stack.spacing = 8 }
        content.translatesAutoresizingMaskIntoConstraints = false
        settingsPanel.isHidden = false
        settingsPanel.showsVerticalScrollIndicator = false
        settingsPanel.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        settingsPanel.accessibilityIdentifier = "film.player.settings-panel"
        settingsPanel.translatesAutoresizingMaskIntoConstraints = false
        settingsPanel.addSubview(content)
        drawerContentStack.axis = .vertical; drawerContentStack.spacing = 0; drawerContentStack.alignment = .fill
        drawerContentStack.translatesAutoresizingMaskIntoConstraints = false
        drawerContentStack.addArrangedSubview(danmakuHeader)
        drawerContentStack.addArrangedSubview(settingsPanel)
        settingsDrawerContainer.addSubview(drawerContentStack)
        showDanmakuPage(false)
        let settingsPanelWidth = settingsPanel.widthAnchor.constraint(equalToConstant: 280)
        settingsPanelWidth.priority = UILayoutPriority(999)
        NSLayoutConstraint.activate([
            settingsPanelWidth,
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
        danmakuHeader.isHidden = !secondary
        settingsPanel.contentInsetAdjustmentBehavior = .never
        settingsPanel.setContentOffset(.zero, animated: false)
        view.setNeedsLayout()
    }

    func updateSettingsDrawerAppearance(landscape: Bool) {
        settingsDrawerGradient.isHidden = !landscape
        settingsDrawerContainer.backgroundColor = landscape
            ? .clear : UIColor(red: 14/255, green: 14/255, blue: 14/255, alpha: 0.94)
        settingsDrawerContainer.layer.cornerRadius = landscape ? 0 : 18
        settingsDrawerContainer.layer.cornerCurve = .continuous
        settingsDrawerContainer.layer.borderWidth = landscape ? 0 : 1
        settingsDrawerContainer.layer.borderColor = UIColor.white.withAlphaComponent(0.12).cgColor
        settingsDrawerContainer.clipsToBounds = !landscape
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
            value.font = .systemFont(ofSize: 14, weight: .regular)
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
        func landscapeDrawer() -> [NSLayoutConstraint] {
            [
                settingsDrawerContainer.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                settingsDrawerContainer.topAnchor.constraint(equalTo: view.topAnchor),
                settingsDrawerContainer.bottomAnchor.constraint(equalTo: view.bottomAnchor),
                settingsDrawerContainer.leadingAnchor.constraint(equalTo: drawerContentStack.leadingAnchor, constant: -44),
                drawerContentStack.trailingAnchor.constraint(equalTo: settingsDrawerContainer.safeAreaLayoutGuide.trailingAnchor, constant: -16),
                drawerContentStack.topAnchor.constraint(equalTo: safe.topAnchor, constant: 10),
                drawerContentStack.bottomAnchor.constraint(equalTo: safe.bottomAnchor, constant: -8)
            ]
        }
        func standaloneInfo() -> [NSLayoutConstraint] {
            [
                infoPanel.topAnchor.constraint(equalTo: top.bottomAnchor, constant: 8),
                infoPanel.bottomAnchor.constraint(equalTo: bottom.topAnchor, constant: -4),
                infoPanel.leadingAnchor.constraint(equalTo: bottom.leadingAnchor, constant: 52),
                infoPanel.trailingAnchor.constraint(equalTo: bottom.trailingAnchor, constant: -52)
            ]
        }
        landscapeStandalonePanels = landscapeDrawer() + standaloneInfo()
        landscapeHorizontalPanels = landscapeDrawer() + [
            infoPanel.topAnchor.constraint(equalTo: drawerContentStack.topAnchor),
            infoPanel.bottomAnchor.constraint(equalTo: drawerContentStack.bottomAnchor),
            infoPanel.leadingAnchor.constraint(equalTo: bottom.leadingAnchor, constant: 52),
            infoPanel.trailingAnchor.constraint(equalTo: settingsDrawerContainer.leadingAnchor, constant: -12)
        ]

        let settingsPanelContentHeight = settingsPanel.frameLayoutGuide.heightAnchor.constraint(equalTo: settingsPanel.contentLayoutGuide.heightAnchor)
        settingsPanelContentHeight.priority = .defaultHigh
        let portraitHeightLimit = settingsDrawerContainer.heightAnchor.constraint(lessThanOrEqualTo: safe.heightAnchor, multiplier: 0.72)
        portraitHeightLimit.priority = UILayoutPriority(999)
        func portraitDrawer() -> [NSLayoutConstraint] {
            [
                settingsDrawerContainer.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -12),
                settingsDrawerContainer.leadingAnchor.constraint(greaterThanOrEqualTo: safe.leadingAnchor, constant: 12),
                settingsDrawerContainer.bottomAnchor.constraint(lessThanOrEqualTo: safe.bottomAnchor, constant: -16),
                drawerContentStack.leadingAnchor.constraint(equalTo: settingsDrawerContainer.leadingAnchor, constant: 12),
                drawerContentStack.trailingAnchor.constraint(equalTo: settingsDrawerContainer.trailingAnchor, constant: -12),
                drawerContentStack.topAnchor.constraint(equalTo: settingsDrawerContainer.topAnchor, constant: 12),
                drawerContentStack.bottomAnchor.constraint(equalTo: settingsDrawerContainer.bottomAnchor, constant: -12),
                settingsPanelContentHeight
            ]
        }
        portraitStandalonePanels = portraitDrawer() + standaloneInfo() + [
            settingsDrawerContainer.topAnchor.constraint(equalTo: safe.topAnchor, constant: 10),
            portraitHeightLimit
        ]
        portraitVerticalPanels = portraitDrawer() + [
            infoPanel.topAnchor.constraint(equalTo: safe.topAnchor, constant: 10),
            infoPanel.bottomAnchor.constraint(equalTo: safe.centerYAnchor, constant: -6),
            infoPanel.leadingAnchor.constraint(equalTo: settingsDrawerContainer.leadingAnchor),
            infoPanel.trailingAnchor.constraint(equalTo: settingsDrawerContainer.trailingAnchor),
            settingsDrawerContainer.topAnchor.constraint(equalTo: infoPanel.bottomAnchor, constant: 12)
        ]
        NSLayoutConstraint.activate(landscapeStandalonePanels)
    }

    func updateInfoPanel() {
        guard !infoPanel.isHidden else {
            videoAddress.address = nil
            return
        }
        for (label, entry) in zip(statValues, model.statsRows) where label.text != entry.value {
            label.text = entry.value
        }
        videoAddress.address = model.mediaState.displayURL?.absoluteString ?? "-"
    }
}
#endif
