// SPDX-License-Identifier: GPL-3.0-only
// Palette and gradient rules from iWebPlus app-colors.js; rendering values only.
public struct PageGradientStop: Equatable, Sendable {
    public let location: Double
    public let color: PageColor
}

public struct PageTheme: Equatable, Sendable {
    public static let scrim = PageColor(rgb: 0x000000, alpha: 82)
    public static let neutralBlackDark = PageTheme(
        palette: .custom(0x121212), dark: true,
        top: PageColor(rgb: 0x121212), bottom: PageColor(rgb: 0x0A0A0A), mid: PageColor(rgb: 0x0E0E0E),
        ink: PageColor(rgb: 0xF5F5F5), muted: PageColor(rgb: 0xA0A0A0), accent: PageColor(rgb: 0xFFFFFF),
        surface: PageColor(rgb: 0x121212), border: PageColor(rgb: 0x2E2E2E), chip: PageColor(rgb: 0x242424)
    )
    public let palette: PagePalette
    public let dark: Bool
    public let top, bottom, mid, ink, muted, accent, surface, border, chip: PageColor
    public var onAccent: PageColor { .init(rgb: dark ? 0x191724 : 0xffffff) }
    public var control: PageColor { .init(rgb: 0xffffff, alpha: dark ? 14 : 102) }
    public var buttonSurface: PageColor { .init(rgb: 0xffffff, alpha: dark ? 15 : 117) }
    public var buttonSelected: PageColor { .init(rgb: accent.rgb, alpha: dark ? 56 : 46) }
    public var buttonSelectedBorder: PageColor { .init(rgb: accent.rgb, alpha: dark ? 140 : 115) }
    public var buttonSelectedText: PageColor { accent.mixed(with: ink, ratio: dark ? 0.25 : 0.55) }
    public var panel: PageColor { .init(rgb: 0xffffff, alpha: dark ? 6 : 61) }

    private init(palette: PagePalette, dark: Bool, top: PageColor, bottom: PageColor, mid: PageColor,
                 ink: PageColor, muted: PageColor, accent: PageColor, surface: PageColor, border: PageColor, chip: PageColor) {
        self.palette = palette; self.dark = dark
        self.top = top; self.bottom = bottom; self.mid = mid; self.ink = ink; self.muted = muted
        self.accent = accent; self.surface = surface; self.border = border; self.chip = chip
    }

    public init(palette: PageColorway = .lilac, dark: Bool = false) {
        self.init(colors: .preset(palette), dark: dark)
    }

    public init(colors palette: PagePalette, dark: Bool = false) {
        self.palette = palette; self.dark = dark
        top = dark ? .hsl(palette.hue, saturation: palette.darkSaturation, lightness: 18) : palette.lightTop
        bottom = dark ? .hsl(palette.hue, saturation: palette.darkSaturation * 0.8, lightness: 11) : .init(rgb: 0xf6fbfe)
        mid = top.mixed(with: bottom, ratio: 0.68)
        accent = dark ? palette.lightAccent.mixed(with: .init(rgb: 0xffffff), ratio: 0.55) : palette.lightAccent
        ink = .init(rgb: dark ? 0xf3f1f8 : 0x39343e); muted = .init(rgb: dark ? 0xb4b2c0 : 0x7f7a7d)
        surface = top.mixed(with: .init(rgb: 0xffffff), ratio: dark ? 0.045 : 0.89)
        border = top.mixed(with: .init(rgb: dark ? 0xffffff : 0x75737d), ratio: dark ? 0.17 : 0.15)
        chip = dark ? top.mixed(with: .init(rgb: 0xffffff), ratio: 0.04) : top.mixed(with: bottom, ratio: 0.48)
    }

    /// app-colors.js replaces the CSS bootstrap's 32%/56% three-stop gradient.
    /// The safe top band stays the exact top color, never separately darkened.
    public func gradientStops(safeTopFraction: Double = 0) -> [PageGradientStop] {
        let safeTop = safeTopFraction.isFinite ? min(1, max(0, safeTopFraction)) : 0
        let stops: [(Double, Double)] = [(0, 0), (0.144, 0.42), (0.216, 0.62), (0.288, 0.75),
                                         (0.36, 0.85), (0.432, 0.95), (0.504, 1), (1, 1)]
        return stops.map { .init(location: max(safeTop, $0.0), color: top.mixed(with: bottom, ratio: $0.1)) }
    }
}
