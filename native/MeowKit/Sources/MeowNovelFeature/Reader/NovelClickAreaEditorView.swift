#if os(iOS)
import UIKit

@MainActor
final class NovelClickAreaEditorView: UIView {
    private var draft: NovelReadingSettings
    var onSave: ((NovelReadingSettings) -> Void)?
    var onClose: (() -> Void)?
    init(settings: NovelReadingSettings, surface: UIColor, ink: UIColor) {
        draft = settings; super.init(frame: .zero); backgroundColor = UIColor.black.withAlphaComponent(0.6)
        let title = UILabel(); title.text = "点击区域设置"; title.textColor = .white; title.font = .systemFont(ofSize: 17)
        let close = UIButton(type: .system); close.setTitle("×", for: .normal); close.titleLabel?.font = .systemFont(ofSize: 28); close.tintColor = .white
        close.addAction(UIAction { [weak self] _ in self?.onClose?() }, for: .touchUpInside)
        let header = UIStackView(arrangedSubviews: [title, close]); header.backgroundColor = UIColor(white: 0.15, alpha: 0.8); header.layer.cornerRadius = 8
        header.isLayoutMarginsRelativeArrangement = true; header.directionalLayoutMargins = .init(top: 0, leading: 16, bottom: 0, trailing: 16)
        let grid = UIStackView(); grid.axis = .vertical; grid.distribution = .fillEqually; grid.spacing = 6
        addSubview(header); addSubview(grid); header.translatesAutoresizingMaskIntoConstraints = false; grid.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([header.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6), header.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6), header.topAnchor.constraint(equalTo: safeAreaLayoutGuide.topAnchor, constant: 6), header.heightAnchor.constraint(equalToConstant: 42), close.widthAnchor.constraint(equalToConstant: 36), grid.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6), grid.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6), grid.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 6), grid.bottomAnchor.constraint(equalTo: safeAreaLayoutGuide.bottomAnchor, constant: -6)])
        let columns = draft.clickAreaMode == .threeZone ? 1 : 3
        for row in 0..<3 {
            let stack = UIStackView(); stack.distribution = .fillEqually; stack.spacing = 6; grid.addArrangedSubview(stack)
            for column in 0..<columns {
                let index = row * columns + column, b = UIButton(type: .system)
                b.backgroundColor = UIColor(white: 0.15, alpha: 0.65); b.layer.cornerRadius = 6; b.tintColor = .white; b.titleLabel?.font = .systemFont(ofSize: 17)
                b.setTitle(Self.name(action(at: index)), for: .normal)
                b.addAction(UIAction { [weak self, weak b] _ in
                    guard let self else { return }
                    let options: [NovelClickZoneAction] = [.prev, .menu, .next, .none]
                    let choice = NovelReaderChoiceView(title: "选择操作", options: options.map(Self.name), selected: options.firstIndex(of: action(at: index))!, surface: UIColor(white: 0.15, alpha: 0.98), ink: .white) { [weak self, weak b] selected in
                        guard let self else { return }; let option = options[selected]
                        if draft.clickAreaMode == .threeZone { draft.threeZoneActions[index] = option } else { draft.nineGridActions[index] = option }
                        b?.setTitle(Self.name(option), for: .normal); onSave?(draft)
                    }
                    addSubview(choice); choice.translatesAutoresizingMaskIntoConstraints = false
                    NSLayoutConstraint.activate([choice.leadingAnchor.constraint(equalTo: leadingAnchor), choice.trailingAnchor.constraint(equalTo: trailingAnchor), choice.topAnchor.constraint(equalTo: topAnchor), choice.bottomAnchor.constraint(equalTo: bottomAnchor)])
                }, for: .touchUpInside)
                stack.addArrangedSubview(b)
            }
        }
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
    private func action(at index: Int) -> NovelClickZoneAction { draft.clickAreaMode == .threeZone ? draft.threeZoneActions[index] : draft.nineGridActions[index] }
    private static func name(_ action: NovelClickZoneAction) -> String { switch action { case .prev: return "上一页"; case .menu: return "显示菜单"; case .next: return "下一页"; case .none: return "无操作" } }
}
#endif
