#if os(iOS)
import UIKit

@MainActor public final class PlayingBarsView: UIView {
    public var barColor: UIColor = .label { didSet { bars.forEach { $0.backgroundColor = barColor.cgColor } } }
    private let bars = (0..<3).map { _ in CALayer() }
    private let heights: [CGFloat] = [5.85, 11.05, 8.06]
    private var wantsAnimation = false
    private var observers: [NSObjectProtocol] = []
    public override init(frame: CGRect) {
        super.init(frame: frame)
        for bar in bars { bar.anchorPoint = CGPoint(x: 0.5, y: 1); bar.backgroundColor = barColor.cgColor; bar.cornerRadius = 1.25; layer.addSublayer(bar) }
        observers = [UIApplication.didBecomeActiveNotification, UIApplication.willResignActiveNotification].map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.updateAnimation() } }
        }
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    nonisolated deinit {
        MainActor.assumeIsolated {
            for observer in observers {
                NotificationCenter.default.removeObserver(observer)
            }
        }
    }
    public override var intrinsicContentSize: CGSize { CGSize(width: 12, height: 13) }
    public func setAnimating(_ animating: Bool) { wantsAnimation = animating; updateAnimation() }
    public override var isHidden: Bool { didSet { updateAnimation() } }
    public override func didMoveToWindow() { super.didMoveToWindow(); updateAnimation() }
    public override func layoutSubviews() {
        super.layoutSubviews()
        for (index, bar) in bars.enumerated() { let x = CGFloat(index) * 4.5; bar.bounds = CGRect(x: 0, y: 0, width: 2.5, height: heights[index]); bar.position = CGPoint(x: x + 1.25, y: bounds.height) }
        updateAnimation()
    }
    private func updateAnimation() {
        let animate = wantsAnimation && window != nil && !isHidden && !UIAccessibility.isReduceMotionEnabled && UIApplication.shared.applicationState == .active
        for (index, bar) in bars.enumerated() {
            guard animate else { bar.removeAnimation(forKey: "bars"); bar.bounds.size.height = heights[index]; continue }
            guard bar.animation(forKey: "bars") == nil else { continue }
            let animation = CAKeyframeAnimation(keyPath: "bounds.size.height")
            animation.values = [heights[index] * 0.45, heights[index], heights[index] * 0.55, heights[index] * 0.45]
            animation.keyTimes = [0, 0.32, 0.68, 1]
            animation.duration = [0.62, 0.78, 0.70][index]
            animation.beginTime = CACurrentMediaTime() - Double(index) * 0.17
            animation.repeatCount = .infinity
            bar.add(animation, forKey: "bars")
        }
    }
}
#endif
