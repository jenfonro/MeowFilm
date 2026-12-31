import MeowContracts
import MeowMusicNativeService
import MeowMusicPlatform
import MeowUI

struct MusicLyricColors: Equatable {
    static let artworkOpacity = 0.24
    let normal: PageColor
    let unsung: PageColor
    let highlight: PageColor
    let secondaryHighlight: PageColor
    let dark: Bool

    init(palette: PagePalette, backgrounds: [PageColor], dark: Bool, artwork: Bool) {
        let black = PageColor(rgb: 0x000000), white = PageColor(rgb: 0xffffff)
        // Cover pixels and the selected row's translucent surface can darken
        // any part of the viewport. Check the composed bounds, not the cover hue.
        let bounds = backgrounds.flatMap { color -> [PageColor] in
            let covered = artwork ? color.mixed(with: black, ratio: Self.artworkOpacity) : color
            return [color, covered, covered.mixed(with: black, ratio: 0.08)]
        }
        func contrast(_ color: PageColor) -> Double {
            bounds.map { color.contrastRatio(with: $0) }.min() ?? 1
        }
        let ink = contrast(black) >= contrast(white) ? black : white
        let midpoint = backgrounds.first ?? (dark ? PageColor(rgb: 0x151922) : white)
        normal = ink.mixed(with: midpoint, ratio: dark ? 0.52 : 0.50)
        unsung = dark ? PageColor(rgb: 0x9298A5) : ink.mixed(with: midpoint, ratio: 0.42)
        let base = palette.baseColor
        let saturation = max(base.red, max(base.green, base.blue)) - min(base.red, min(base.green, base.blue))
        let warm = (20...85).contains(palette.hue)
        let candidate: PageColor
        if dark {
            candidate = warm || saturation < 36 ? .init(rgb: 0x49EDFF)
                : .hsl(palette.hue, saturation: 94, lightness: 73)
        } else if warm || saturation < 36 {
            candidate = .init(rgb: warm && palette.hue < 43 ? 0x004F68 : 0x233797)
        } else {
            candidate = palette.lightAccent
        }
        highlight = candidate
        secondaryHighlight = candidate.mixed(with: ink, ratio: 0.08)
        self.dark = dark
    }
}
