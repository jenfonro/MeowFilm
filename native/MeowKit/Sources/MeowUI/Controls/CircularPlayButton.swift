#if os(iOS)
import UIKit

@MainActor
public final class CircularPlayButton: UIControl, PageThemeable {
    private let diameter: CGFloat
    private let iconSize: CGFloat
    private let circle = UIView()
    private let icon = UIImageView()
    private let titleLabel = UILabel()
    private let subtitleLabel = UILabel()
    private var playing = false
    private var theme = PageTheme()

    public override var isHighlighted: Bool {
        didSet {
            if oldValue != isHighlighted {
                alpha = isHighlighted ? 0.72 : 1
            }
        }
    }

    public init(diameter: CGFloat = 34, iconSize: CGFloat = 16, onTap: (() -> Void)? = nil) {
        self.diameter = diameter
        self.iconSize = iconSize
        super.init(frame: .zero)
        backgroundColor = .clear
        layer.cornerRadius = 0
        isAccessibilityElement = true
        accessibilityTraits = .button

        circle.isUserInteractionEnabled = false
        circle.layer.cornerRadius = diameter / 2
        circle.clipsToBounds = true
        icon.isUserInteractionEnabled = false
        icon.contentMode = .scaleAspectFit
        circle.addSubview(icon)

        titleLabel.isUserInteractionEnabled = false
        titleLabel.font = .systemFont(ofSize: 17, weight: .regular)
        titleLabel.lineBreakMode = .byTruncatingTail
        subtitleLabel.isUserInteractionEnabled = false
        subtitleLabel.font = .systemFont(ofSize: 12, weight: .regular)
        subtitleLabel.lineBreakMode = .byTruncatingTail

        addSubview(circle)
        addSubview(titleLabel)
        addSubview(subtitleLabel)
        if let onTap {
            addAction(UIAction { _ in onTap() }, for: .touchUpInside)
        }
        applyAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    public func configure(
        playing: Bool,
        title: String? = nil,
        subtitle: String? = nil,
        accessibilityLabel: String,
        theme: PageTheme
    ) {
        self.playing = playing
        self.theme = theme
        self.accessibilityLabel = accessibilityLabel
        titleLabel.text = title
        subtitleLabel.text = subtitle
        applyAppearance()
        invalidateIntrinsicContentSize()
        setNeedsLayout()
    }

    public func setPlaying(_ playing: Bool, accessibilityLabel: String? = nil) {
        self.playing = playing
        if let accessibilityLabel {
            self.accessibilityLabel = accessibilityLabel
        }
        applyAppearance()
    }

    public func applyTheme(_ theme: PageTheme) {
        self.theme = theme
        applyAppearance()
    }

    private func applyAppearance() {
        circle.backgroundColor = UIColor(theme.accent)
        icon.image = PageIcon.image(playing ? .pause : .play, size: iconSize)
        icon.tintColor = UIColor(theme.onAccent)
        titleLabel.textColor = UIColor(theme.ink)
        subtitleLabel.textColor = UIColor(theme.muted)
        titleLabel.isHidden = titleLabel.text == nil
        subtitleLabel.isHidden = subtitleLabel.text == nil
    }

    public override var intrinsicContentSize: CGSize {
        sizeThatFits(UIView.layoutFittingCompressedSize)
    }

    public override func sizeThatFits(_ size: CGSize) -> CGSize {
        let hasTitle = titleLabel.text != nil
        let hasSubtitle = subtitleLabel.text != nil
        guard hasTitle || hasSubtitle else {
            return CGSize(width: diameter, height: diameter)
        }
        let unconstrained = CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        let titleSize = hasTitle ? titleLabel.sizeThatFits(unconstrained) : .zero
        let subtitleSize = hasSubtitle ? subtitleLabel.sizeThatFits(unconstrained) : .zero
        let textWidth = max(ceil(titleSize.width), ceil(subtitleSize.width))
        let spacing: CGFloat = (hasTitle && hasSubtitle) ? 2 : 0
        let textHeight = (hasTitle ? ceil(titleSize.height) : 0) + (hasSubtitle ? ceil(subtitleSize.height) : 0) + spacing
        return CGSize(width: ceil(diameter + 10 + textWidth), height: ceil(max(diameter, textHeight)))
    }

    public override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        let dx = max(0, (PageIconMetrics.hitTarget - bounds.width) / 2)
        let dy = max(0, (PageIconMetrics.hitTarget - bounds.height) / 2)
        return bounds.insetBy(dx: -dx, dy: -dy).contains(point)
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        let circleY = (bounds.height - diameter) / 2
        circle.frame = CGRect(x: 0, y: circleY, width: diameter, height: diameter)
        circle.layer.cornerRadius = diameter / 2
        icon.frame = CGRect(
            x: (diameter - iconSize) / 2,
            y: (diameter - iconSize) / 2,
            width: iconSize,
            height: iconSize
        )

        let hasTitle = titleLabel.text != nil
        let hasSubtitle = subtitleLabel.text != nil
        guard hasTitle || hasSubtitle else {
            titleLabel.frame = .zero
            subtitleLabel.frame = .zero
            return
        }

        let tx = diameter + 10
        let textWidth = max(0, bounds.width - tx)
        let titleHeight = hasTitle ? ceil(titleLabel.font.lineHeight) : 0
        let subtitleHeight = hasSubtitle ? ceil(subtitleLabel.font.lineHeight) : 0
        let gap: CGFloat = (hasTitle && hasSubtitle) ? 2 : 0
        let totalHeight = titleHeight + gap + subtitleHeight
        var y = floor((bounds.height - totalHeight) / 2)
        if hasTitle {
            titleLabel.frame = CGRect(x: tx, y: y, width: textWidth, height: titleHeight)
            y += titleHeight + gap
        } else {
            titleLabel.frame = .zero
        }
        if hasSubtitle {
            subtitleLabel.frame = CGRect(x: tx, y: y, width: textWidth, height: subtitleHeight)
        } else {
            subtitleLabel.frame = .zero
        }
    }
}
#endif
