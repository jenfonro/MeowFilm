#if os(iOS)
import UIKit
import MeowUI

@MainActor
final class NovelClickAreaEditorView: NovelReaderSheet {
    private var draft: NovelReadingSettings
    private let grid = UIStackView()
    var onSave: ((NovelReadingSettings) -> Void)?

    init(settings: NovelReadingSettings, surface: UIColor, ink: UIColor) {
        draft = settings
        super.init(title: "点击区域设置", surface: surface, ink: ink)
        header.insertArrangedSubview(button("保存") { [weak self] in
            guard let self else { return }
            onSave?(draft)
        }, at: 1)
        let modes = UISegmentedControl(items: ["三段式", "九宫格"])
        modes.selectedSegmentIndex = draft.clickAreaMode == .threeZone ? 0 : 1
        modes.setTitleTextAttributes([.font: UIFont.systemFont(ofSize: 14)], for: .normal)
        modes.setTitleTextAttributes([.font: UIFont.systemFont(ofSize: 14)], for: .selected)
        modes.addAction(UIAction { [weak self, weak modes] _ in
            self?.draft.clickAreaMode = modes?.selectedSegmentIndex == 0 ? .threeZone : .nineGrid
            self?.build()
        }, for: .valueChanged)
        body.addArrangedSubview(modes)
        grid.axis = .vertical; grid.distribution = .fillEqually; grid.spacing = 6
        body.addArrangedSubview(grid); build()
    }

    private func build() {
        grid.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let columns = draft.clickAreaMode == .threeZone ? 1 : 3
        for row in 0..<3 {
            let stack = UIStackView()
            stack.distribution = .fillEqually; stack.spacing = 6
            grid.addArrangedSubview(stack)
            for column in 0..<columns {
                let index = row * columns + column
                let zone = UIButton(type: .system)
                zone.backgroundColor = ink.withAlphaComponent(0.09)
                zone.layer.cornerRadius = 12
                stack.addArrangedSubview(zone)
                configure(zone, index: index)
            }
        }
    }
    private func configure(_ button: UIButton, index: Int) {
        let selected = draft.clickAreaMode == .threeZone ? draft.threeZoneActions[index] : draft.nineGridActions[index]
        let options: [(NovelClickZoneAction, String)] = [(.prev, "上一页"), (.menu, "菜单"), (.next, "下一页"), (.none, "无")]
        button.setTitle(options.first { $0.0 == selected }?.1, for: .normal)
        button.setPageMenu(PageMenu(items: options.map { action, title in
            PageMenuItem(title: title, isSelected: selected == action) { [weak self, weak button] in
                guard let self, let button else { return }
                if draft.clickAreaMode == .threeZone { draft.threeZoneActions[index] = action }
                else { draft.nineGridActions[index] = action }
                configure(button, index: index)
            }
        }))
    }
}
#endif
