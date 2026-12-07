#if os(iOS)
import MeowContracts
import MeowMusicNativeService
import MeowMusicPlatform
import UIKit
import MeowUI

/// Each player presentation paints its complete local, opaque background.
@MainActor
class MusicPlayerBackgroundView: UIView {
    enum Style { case card, full }
    private let gradient = CAGradientLayer()
    private let style: Style
    private var colors: [CGColor] = []

    init(style: Style, palette: PagePalette, dark: Bool = false) {
        self.style = style
        super.init(frame: .zero)
        isOpaque = true
        clipsToBounds = true
        layer.insertSublayer(gradient, at: 0)
        apply(palette: palette, dark: dark, animated: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func apply(palette: PagePalette, dark: Bool = false, animated: Bool) {
        let next = Self.backgroundColors(palette: palette, style: style, dark: dark).map(\.cgColor)
        guard next != colors else { return }
        let previous = gradient.presentation()?.colors ?? gradient.colors
        colors = next
        backgroundColor = next.last.map(UIColor.init(cgColor:)) ?? UIColor(PageTheme(colors: palette, dark: dark).surface)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        gradient.removeAnimation(forKey: "player.palette")
        gradient.colors = next
        gradient.locations = [0, style == .card ? 0.82 : 1]
        gradient.startPoint = CGPoint(x: 0.5, y: 0)
        gradient.endPoint = CGPoint(x: 0.5, y: 1)
        if animated, let previous, !UIAccessibility.isReduceMotionEnabled {
            let animation = CABasicAnimation(keyPath: "colors")
            animation.fromValue = previous
            animation.toValue = next
            animation.duration = 0.3
            animation.beginTime = gradient.convertTime(CACurrentMediaTime(), from: nil)
            gradient.add(animation, forKey: "player.palette")
        }
        CATransaction.commit()
    }

    static func backgroundColors(palette: PagePalette, style: Style, dark: Bool = false) -> [UIColor] {
        if dark {
            let theme = PageTheme(colors: palette, dark: true)
            let head = UIColor(theme.top.mixed(with: theme.surface, ratio: style == .full ? 0.2 : 0.35))
            let tail = UIColor(style == .full ? theme.bottom.mixed(with: theme.surface, ratio: 0.65) : theme.surface)
            return [head, tail]
        }
        var hue: CGFloat = 0, saturation: CGFloat = 0, brightness: CGFloat = 0, alpha: CGFloat = 0
        UIColor(palette.lightTop).getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &alpha)
        let chroma = saturation < 0.06 ? saturation : min(0.25, max(0.10, saturation))
        let top = UIColor(hue: hue, saturation: chroma,
                          brightness: min(0.94, max(0.86, brightness)), alpha: 1)
        let pale = UIColor(PageColor(rgb: 0xffffff))
        let amount: CGFloat = style == .card ? 0.44 : 0.10
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0
        top.getRed(&r, green: &g, blue: &b, alpha: &alpha)
        let head = UIColor(red: r + (1 - r) * amount, green: g + (1 - g) * amount,
                           blue: b + (1 - b) * amount, alpha: 1)
        return [head, pale]
    }

    static func lyricColors(palette: PagePalette, dark: Bool, artwork: Bool) -> MusicLyricColors {
        let backgrounds = backgroundColors(palette: palette, style: .full, dark: dark).map { color -> PageColor in
            var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
            color.getRed(&red, green: &green, blue: &blue, alpha: &alpha)
            return PageColor(rgb: UInt32((red * 255).rounded()) << 16 |
                UInt32((green * 255).rounded()) << 8 | UInt32((blue * 255).rounded()))
        }
        return MusicLyricColors(backgrounds: backgrounds, accent: PageTheme(colors: palette, dark: dark).accent, artwork: artwork)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        gradient.frame = bounds
        CATransaction.commit()
    }
}
#endif
