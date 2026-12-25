#if os(iOS)
import UIKit

@MainActor
final class NovelReaderAutoReadOverlayView: UIView {
    let capsule = UIButton(type: .system), panel = UIView(), mode = UISegmentedControl(items: ["左右翻页", "上下滚屏"]), speed = UISlider(), exit = UIButton(type: .system)
    private let slowLabel = UILabel(), fastLabel = UILabel()
    private var panelVisible = false
    private var panelAnimationRevision = 0
    var onExpand: (() -> Void)?; var onExit: (() -> Void)?
    var onMode: ((NovelAutoReadMode) -> Void)?; var onSpeed: ((Double) -> Void)?
    override init(frame: CGRect) {
        super.init(frame: frame); backgroundColor = .clear; isUserInteractionEnabled = true
        capsule.setTitle("设置自动阅读 ︿", for: .normal); capsule.titleLabel?.font = .systemFont(ofSize: 14); capsule.backgroundColor = .secondarySystemBackground; capsule.layer.cornerRadius = 18; capsule.layer.borderWidth = 0.5; capsule.layer.shadowColor = UIColor.black.cgColor; capsule.layer.shadowOpacity = 0.12; capsule.layer.shadowRadius = 8; capsule.layer.shadowOffset = CGSize(width: 0, height: 3); capsule.addAction(UIAction { [weak self] _ in self?.onExpand?() }, for: .touchUpInside); addSubview(capsule)
        panel.backgroundColor = UIColor.secondarySystemBackground; panel.layer.cornerRadius = 24; panel.isHidden = true; addSubview(panel)
        mode.selectedSegmentIndex = 0; mode.setTitleTextAttributes([.font: UIFont.systemFont(ofSize: 14)], for: .normal)
        mode.addAction(UIAction { [weak self] _ in guard let self else { return }; onMode?(mode.selectedSegmentIndex == 0 ? .paged : .scroll) }, for: .valueChanged)
        panel.addSubview(mode); speed.minimumValue = 1; speed.maximumValue = 10
        speed.addAction(UIAction { [weak self] _ in guard let self else { return }; onSpeed?(Double(speed.value)) }, for: [.valueChanged, .touchUpInside, .touchUpOutside, .touchCancel])
        panel.addSubview(speed); exit.setTitle("退出自动阅读", for: .normal); exit.titleLabel?.font = .systemFont(ofSize: 14); exit.addAction(UIAction { [weak self] _ in self?.onExit?() }, for: .touchUpInside); panel.addSubview(exit)
        for (label, text, leading) in [(slowLabel, "慢", true), (fastLabel, "快", false)] {
            label.text = text; label.font = .systemFont(ofSize: 12); panel.addSubview(label); label.translatesAutoresizingMaskIntoConstraints = false
            label.centerYAnchor.constraint(equalTo: speed.centerYAnchor).isActive = true
            if leading { label.leadingAnchor.constraint(equalTo: panel.leadingAnchor, constant: 16).isActive = true }
            else { label.trailingAnchor.constraint(equalTo: panel.trailingAnchor, constant: -16).isActive = true }
        }
        capsule.translatesAutoresizingMaskIntoConstraints = false; panel.translatesAutoresizingMaskIntoConstraints = false; mode.translatesAutoresizingMaskIntoConstraints = false; speed.translatesAutoresizingMaskIntoConstraints = false; exit.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([capsule.centerXAnchor.constraint(equalTo: centerXAnchor), capsule.bottomAnchor.constraint(equalTo: safeAreaLayoutGuide.bottomAnchor, constant: -16), capsule.heightAnchor.constraint(equalToConstant: 36), capsule.widthAnchor.constraint(equalToConstant: 156), panel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12), panel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12), panel.bottomAnchor.constraint(equalTo: safeAreaLayoutGuide.bottomAnchor, constant: -8), panel.heightAnchor.constraint(equalToConstant: 180), mode.topAnchor.constraint(equalTo: panel.topAnchor, constant: 20), mode.leadingAnchor.constraint(equalTo: panel.leadingAnchor, constant: 22), mode.trailingAnchor.constraint(equalTo: panel.trailingAnchor, constant: -22), speed.topAnchor.constraint(equalTo: mode.bottomAnchor, constant: 20), speed.leadingAnchor.constraint(equalTo: panel.leadingAnchor, constant: 48), speed.trailingAnchor.constraint(equalTo: panel.trailingAnchor, constant: -48), exit.leadingAnchor.constraint(equalTo: panel.leadingAnchor, constant: 22), exit.trailingAnchor.constraint(equalTo: panel.trailingAnchor, constant: -22), exit.bottomAnchor.constraint(equalTo: panel.bottomAnchor, constant: -16), exit.heightAnchor.constraint(equalToConstant: 42)])
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
    func showPanel(_ visible: Bool, animated: Bool = false) {
        let shouldAnimate = animated && !UIAccessibility.isReduceMotionEnabled
        if visible == panelVisible {
            if !shouldAnimate {
                panelAnimationRevision += 1
                panel.layer.removeAllAnimations()
                panel.transform = .identity
                panel.isHidden = !visible
                capsule.isHidden = visible
            }
            return
        }
        panelAnimationRevision += 1
        let revision = panelAnimationRevision
        panelVisible = visible
        panel.layer.removeAllAnimations()
        if visible {
            capsule.isHidden = true
            panel.isHidden = false
            if shouldAnimate {
                panel.transform = CGAffineTransform(translationX: 0, y: 210)
                UIView.animate(
                    withDuration: 0.24,
                    delay: 0,
                    options: [.curveEaseOut, .beginFromCurrentState, .allowUserInteraction]
                ) {
                    self.panel.transform = .identity
                }
            } else {
                panel.transform = .identity
            }
        } else {
            capsule.isHidden = false
            if shouldAnimate, !panel.isHidden {
                UIView.animate(
                    withDuration: 0.20,
                    delay: 0,
                    options: [.curveEaseIn, .beginFromCurrentState]
                ) {
                    self.panel.transform = CGAffineTransform(translationX: 0, y: 210)
                } completion: { [weak self] _ in
                    guard let self, self.panelAnimationRevision == revision, !self.panelVisible else { return }
                    self.panel.isHidden = true
                    self.panel.transform = .identity
                }
            } else {
                panel.isHidden = true
                panel.transform = .identity
            }
        }
    }
    func update(settings: NovelReadingSettings, surface: UIColor, ink: UIColor) {
        let isNight = settings.theme == 6
        let secondaryInk = ink.withAlphaComponent(0.72)
        mode.selectedSegmentIndex = settings.autoReadMode == .paged ? 0 : 1
        mode.overrideUserInterfaceStyle = isNight ? .dark : .light
        mode.selectedSegmentTintColor = isNight ? ink : .white
        mode.setTitleTextAttributes([.font: UIFont.systemFont(ofSize: 14), .foregroundColor: secondaryInk], for: .normal)
        mode.setTitleTextAttributes([.font: UIFont.systemFont(ofSize: 14), .foregroundColor: isNight ? surface : ink], for: .selected)
        if !speed.isTracking { speed.value = Float(settings.automaticSpeed) }
        slowLabel.textColor = secondaryInk
        fastLabel.textColor = secondaryInk
        speed.minimumTrackTintColor = ink
        speed.maximumTrackTintColor = ink.withAlphaComponent(0.20)
        capsule.setTitleColor(ink, for: .normal)
        exit.setTitleColor(ink, for: .normal)
        panel.backgroundColor = surface
        capsule.backgroundColor = surface
        capsule.layer.borderColor = ink.withAlphaComponent(0.12).cgColor
        tintColor = ink
    }
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let target = super.hitTest(point, with: event)
        return target === self ? nil : target
    }
}
#endif
