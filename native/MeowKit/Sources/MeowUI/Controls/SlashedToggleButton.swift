#if os(iOS)
import UIKit

public final class SlashedToggleButton: UIButton {
    private let slash = CAShapeLayer()
    public var isOn = true {
        didSet {
            slash.isHidden = isOn
            accessibilityValue = isOn ? "已开启" : "已关闭"
        }
    }

    public override init(frame: CGRect) {
        super.init(frame: frame)
        slash.lineWidth = 2
        slash.lineCap = .round
        slash.zPosition = 1
        slash.isHidden = true
        layer.addSublayer(slash)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    public override func layoutSubviews() {
        super.layoutSubviews()
        let path = UIBezierPath()
        path.move(to: CGPoint(x: bounds.midX - 10, y: bounds.midY - 10))
        path.addLine(to: CGPoint(x: bounds.midX + 10, y: bounds.midY + 10))
        slash.path = path.cgPath
        slash.strokeColor = tintColor.cgColor
    }

    public override func tintColorDidChange() {
        super.tintColorDidChange()
        slash.strokeColor = tintColor.cgColor
    }
}
#endif
