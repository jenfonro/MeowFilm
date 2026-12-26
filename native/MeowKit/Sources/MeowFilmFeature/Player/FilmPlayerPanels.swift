#if os(iOS)
import UIKit
import MeowUI

@MainActor
extension FilmPlayerViewController {
    func configureSettings() {
        rateGrid.axis = .vertical
        rateGrid.spacing = 8
        rateGrid.distribution = .fillEqually
        scaleGrid.axis = .horizontal
        scaleGrid.spacing = 8
        scaleGrid.distribution = .fillEqually
        rateGrid.translatesAutoresizingMaskIntoConstraints = false
        rateGrid.heightAnchor.constraint(equalToConstant: 72).isActive = true
        for row in rateRows {
            row.axis = .horizontal
            row.spacing = 8
            row.distribution = .fillEqually
            row.translatesAutoresizingMaskIntoConstraints = false
            row.heightAnchor.constraint(equalToConstant: 32).isActive = true
            rateGrid.addArrangedSubview(row)
        }
        scaleGrid.translatesAutoresizingMaskIntoConstraints = false
        scaleGrid.heightAnchor.constraint(equalToConstant: 32).isActive = true
        let rateTitle = UILabel()
        rateTitle.text = "播放速度"
        rateTitle.font = .systemFont(ofSize: 12, weight: .regular)
        rateTitle.textColor = .lightGray
        let scaleTitle = UILabel()
        scaleTitle.text = "画面比例"
        scaleTitle.font = .systemFont(ofSize: 12, weight: .regular)
        scaleTitle.textColor = .lightGray
        volume.accessibilityIdentifier = "film.player.volume"
        volume.accessibilityLabel = "播放音量"
        volume.heightAnchor.constraint(equalToConstant: 44).isActive = true
        volume.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            model.setVolume(Double(volume.value))
        }, for: .valueChanged)
        configure(shortVideo, title: "短视频", id: "short-video", symbol: nil) { [weak self] in guard let self else { return }; self.dispatch(.setShortVideo(enabled: !self.isShortVideo)) }
        let content = UIStackView(arrangedSubviews: [
            rateTitle, rateGrid, scaleTitle, scaleGrid,
            settingRow("音量", volume), row([shortVideo], equal: true),
        ])
        content.axis = .vertical
        content.spacing = 8
        content.isLayoutMarginsRelativeArrangement = true
        content.directionalLayoutMargins = .init(top: 8, leading: 12, bottom: 8, trailing: 12)
        content.translatesAutoresizingMaskIntoConstraints = false
        settingsPanel.backgroundColor = UIColor(red: 18/255, green: 18/255, blue: 18/255, alpha: 0.92)
        settingsPanel.layer.cornerRadius = 14
        settingsPanel.layer.borderWidth = 1
        settingsPanel.layer.borderColor = UIColor.white.withAlphaComponent(0.12).cgColor
        settingsPanel.clipsToBounds = true
        settingsPanel.isHidden = true
        settingsPanel.accessibilityIdentifier = "film.player.settings-panel"
        settingsPanel.translatesAutoresizingMaskIntoConstraints = false
        settingsPanel.addSubview(content)
        view.addSubview(settingsPanel)
        let height = settingsPanel.heightAnchor.constraint(equalTo: content.heightAnchor)
        height.priority = .defaultHigh
        NSLayoutConstraint.activate([
            settingsPanel.topAnchor.constraint(greaterThanOrEqualTo: top.bottomAnchor, constant: 8),
            settingsPanel.trailingAnchor.constraint(equalTo: bottom.trailingAnchor),
            settingsPanel.widthAnchor.constraint(greaterThanOrEqualToConstant: 240),
            settingsPanel.widthAnchor.constraint(lessThanOrEqualToConstant: 300),
            settingsPanel.widthAnchor.constraint(lessThanOrEqualTo: view.safeAreaLayoutGuide.widthAnchor, constant: -24),
            settingsPanel.bottomAnchor.constraint(equalTo: bottom.topAnchor, constant: -4),
            height,
            content.leadingAnchor.constraint(equalTo: settingsPanel.contentLayoutGuide.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: settingsPanel.contentLayoutGuide.trailingAnchor),
            content.topAnchor.constraint(equalTo: settingsPanel.contentLayoutGuide.topAnchor),
            content.bottomAnchor.constraint(equalTo: settingsPanel.contentLayoutGuide.bottomAnchor),
            content.widthAnchor.constraint(equalTo: settingsPanel.frameLayoutGuide.widthAnchor),
        ])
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
            self?.dispatch(.closePanel); self?.showControls()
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
            infoPanel.trailingAnchor.constraint(equalTo: bottom.trailingAnchor), infoPanel.bottomAnchor.constraint(equalTo: bottom.topAnchor, constant: -4),
            infoPanel.topAnchor.constraint(equalTo: top.bottomAnchor, constant: 8),
            infoPanel.widthAnchor.constraint(equalTo: bottom.widthAnchor, multiplier: 0.9),
            infoRows.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
            infoRows.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
            infoRows.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
            infoRows.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
            infoRows.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor),
        ])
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
