#if os(iOS)
import UIKit

@MainActor
final class NovelReaderAutoReadOverlayView: UIView {
    let capsule = UIButton(type: .system), panel = UIView(), mode = UISegmentedControl(items: ["左右翻页", "上下滚屏"]), speed = UISlider(), exit = UIButton(type: .system)
    var onExpand: (() -> Void)?; var onExit: (() -> Void)?
    var onMode: ((NovelAutoReadMode) -> Void)?; var onSpeed: ((Double) -> Void)?
    override init(frame: CGRect) {
        super.init(frame: frame); backgroundColor = .clear; isUserInteractionEnabled = true
        capsule.setTitle("设置自动阅读 ︿", for: .normal); capsule.titleLabel?.font = .systemFont(ofSize: 14); capsule.backgroundColor = UIColor.secondarySystemFill; capsule.layer.cornerRadius = 18; capsule.addAction(UIAction { [weak self] _ in self?.onExpand?() }, for: .touchUpInside); addSubview(capsule)
        panel.backgroundColor = UIColor.secondarySystemBackground; panel.layer.cornerRadius = 24; panel.isHidden = true; addSubview(panel)
        mode.selectedSegmentIndex = 0; mode.setTitleTextAttributes([.font: UIFont.systemFont(ofSize: 14)], for: .normal)
        mode.addAction(UIAction { [weak self] _ in guard let self else { return }; onMode?(mode.selectedSegmentIndex == 0 ? .paged : .scroll) }, for: .valueChanged)
        panel.addSubview(mode); speed.minimumValue = 1; speed.maximumValue = 10
        speed.addAction(UIAction { [weak self] _ in guard let self else { return }; onSpeed?(Double(speed.value)) }, for: [.valueChanged, .touchUpInside, .touchUpOutside, .touchCancel])
        panel.addSubview(speed); exit.setTitle("退出自动阅读", for: .normal); exit.titleLabel?.font = .systemFont(ofSize: 14); exit.addAction(UIAction { [weak self] _ in self?.onExit?() }, for: .touchUpInside); panel.addSubview(exit)
        for (text, leading) in [("慢", true), ("快", false)] {
            let label = UILabel(); label.text = text; label.font = .systemFont(ofSize: 12); panel.addSubview(label); label.translatesAutoresizingMaskIntoConstraints = false
            label.centerYAnchor.constraint(equalTo: speed.centerYAnchor).isActive = true
            if leading { label.leadingAnchor.constraint(equalTo: panel.leadingAnchor, constant: 16).isActive = true }
            else { label.trailingAnchor.constraint(equalTo: panel.trailingAnchor, constant: -16).isActive = true }
        }
        capsule.translatesAutoresizingMaskIntoConstraints = false; panel.translatesAutoresizingMaskIntoConstraints = false; mode.translatesAutoresizingMaskIntoConstraints = false; speed.translatesAutoresizingMaskIntoConstraints = false; exit.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([capsule.centerXAnchor.constraint(equalTo: centerXAnchor), capsule.bottomAnchor.constraint(equalTo: safeAreaLayoutGuide.bottomAnchor, constant: -16), capsule.heightAnchor.constraint(equalToConstant: 36), capsule.widthAnchor.constraint(equalToConstant: 156), panel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 24), panel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -24), panel.bottomAnchor.constraint(equalTo: safeAreaLayoutGuide.bottomAnchor, constant: -8), panel.heightAnchor.constraint(equalToConstant: 180), mode.topAnchor.constraint(equalTo: panel.topAnchor, constant: 20), mode.leadingAnchor.constraint(equalTo: panel.leadingAnchor, constant: 22), mode.trailingAnchor.constraint(equalTo: panel.trailingAnchor, constant: -22), speed.topAnchor.constraint(equalTo: mode.bottomAnchor, constant: 20), speed.leadingAnchor.constraint(equalTo: panel.leadingAnchor, constant: 48), speed.trailingAnchor.constraint(equalTo: panel.trailingAnchor, constant: -48), exit.leadingAnchor.constraint(equalTo: panel.leadingAnchor, constant: 22), exit.trailingAnchor.constraint(equalTo: panel.trailingAnchor, constant: -22), exit.bottomAnchor.constraint(equalTo: panel.bottomAnchor, constant: -16), exit.heightAnchor.constraint(equalToConstant: 42)])
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
    func showPanel(_ visible: Bool) { panel.isHidden = !visible; capsule.isHidden = visible }
    func update(settings: NovelReadingSettings, surface: UIColor, ink: UIColor) {
        mode.selectedSegmentIndex = settings.autoReadMode == .paged ? 0 : 1
        if !speed.isTracking { speed.value = Float(settings.automaticSpeed) }
        panel.backgroundColor = surface; capsule.backgroundColor = surface.withAlphaComponent(0.9); tintColor = ink
    }
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let target = super.hitTest(point, with: event)
        return target === self ? nil : target
    }
}
#endif
