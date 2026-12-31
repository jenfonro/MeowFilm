#if os(iOS)
import UIKit

@MainActor
final class NovelReaderAutoReadOverlayView: UIView {
    let panel = UIView()
    private let mode = UISegmentedControl(items: ["左右翻页", "上下滚屏"])
    private let speed = UISlider(), exit = UIButton(type: .system)
    private let slowLabel = UILabel(), fastLabel = UILabel()
    private lazy var hairline = addNovelReaderHairline(to: panel)
    private var panelVisible = false
    var onExit: (() -> Void)?
    var onMode: ((NovelAutoReadMode) -> Void)?
    var onSpeed: ((Double) -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        panel.layer.cornerRadius = 24
        panel.layer.cornerCurve = .continuous
        panel.layer.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
        panel.clipsToBounds = true
        panel.isHidden = true
        addSubview(panel)
        panel.translatesAutoresizingMaskIntoConstraints = false
        mode.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            onMode?(mode.selectedSegmentIndex == 0 ? .paged : .scroll)
        }, for: .valueChanged)
        speed.minimumValue = 1; speed.maximumValue = 10
        speed.accessibilityLabel = "自动阅读速度"
        speed.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            onSpeed?(Double(speed.value))
        }, for: .valueChanged)
        slowLabel.text = "慢"; fastLabel.text = "快"
        for label in [slowLabel, fastLabel] {
            label.font = .systemFont(ofSize: 12, weight: .regular)
            label.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        exit.setTitle("退出自动阅读", for: .normal)
        exit.titleLabel?.font = .systemFont(ofSize: 15, weight: .regular)
        exit.addAction(UIAction { [weak self] _ in self?.onExit?() }, for: .touchUpInside)
        let speedRow = UIStackView(arrangedSubviews: [slowLabel, speed, fastLabel])
        speedRow.alignment = .center
        speedRow.spacing = 12
        let rows = UIStackView(arrangedSubviews: [mode, speedRow, exit])
        rows.axis = .vertical
        rows.spacing = 16
        panel.addSubview(rows)
        rows.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            panel.leadingAnchor.constraint(equalTo: leadingAnchor), panel.trailingAnchor.constraint(equalTo: trailingAnchor),
            panel.bottomAnchor.constraint(equalTo: bottomAnchor),
            rows.leadingAnchor.constraint(equalTo: panel.safeAreaLayoutGuide.leadingAnchor, constant: 22),
            rows.trailingAnchor.constraint(equalTo: panel.safeAreaLayoutGuide.trailingAnchor, constant: -22),
            rows.topAnchor.constraint(equalTo: panel.topAnchor, constant: 16),
            rows.bottomAnchor.constraint(equalTo: safeAreaLayoutGuide.bottomAnchor, constant: -12),
            exit.heightAnchor.constraint(equalToConstant: 42)
        ])
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func showPanel(_ visible: Bool, animated: Bool = false) {
        guard visible != panelVisible else { return }
        panelVisible = visible
        panel.isUserInteractionEnabled = visible
        guard animated, !UIAccessibility.isReduceMotionEnabled else {
            panel.layer.removeAllAnimations()
            panel.transform = .identity
            panel.isHidden = !visible
            return
        }
        let slide = CGAffineTransform(translationX: 0, y: max(panel.bounds.height, 220))
        if visible {
            if panel.isHidden { panel.transform = slide }
            panel.isHidden = false
            UIView.animate(withDuration: 0.24, delay: 0, options: [.curveEaseOut, .beginFromCurrentState, .allowUserInteraction]) {
                self.panel.transform = .identity
            }
        } else {
            UIView.animate(withDuration: 0.20, delay: 0, options: [.curveEaseIn, .beginFromCurrentState]) {
                self.panel.transform = slide
            } completion: { [weak self] _ in
                guard let self, !panelVisible else { return }
                panel.isHidden = true
                panel.transform = .identity
            }
        }
    }
    func update(settings: NovelReadingSettings, palette: NovelReaderPalette) {
        let ink = palette.inkColor, surface = palette.popupColor
        let secondaryInk = ink.withAlphaComponent(0.72)
        mode.selectedSegmentIndex = settings.autoReadMode == .paged ? 0 : 1
        mode.overrideUserInterfaceStyle = palette.isNight ? .dark : .light
        mode.selectedSegmentTintColor = palette.isNight ? ink : .white
        mode.setTitleTextAttributes([.font: UIFont.systemFont(ofSize: 14), .foregroundColor: secondaryInk], for: .normal)
        mode.setTitleTextAttributes([.font: UIFont.systemFont(ofSize: 14), .foregroundColor: palette.isNight ? surface : ink], for: .selected)
        if !speed.isTracking { speed.value = Float(settings.automaticSpeed) }
        slowLabel.textColor = secondaryInk
        fastLabel.textColor = secondaryInk
        speed.minimumTrackTintColor = ink
        speed.maximumTrackTintColor = ink.withAlphaComponent(0.20)
        exit.setTitleColor(ink, for: .normal)
        panel.backgroundColor = surface
        hairline.backgroundColor = palette.hairlineColor
        tintColor = ink
    }
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let target = super.hitTest(point, with: event)
        return target === self ? nil : target
    }
}
#endif
