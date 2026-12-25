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
        unsung = ink.mixed(with: midpoint, ratio: dark ? 0.24 : 0.30)
        let fallback = dark ? PageColorway.sky.lightAccent.mixed(with: white, ratio: 0.42) : PageColorway.sky.lightAccent
        var candidate = palette.baseColor
        let saturation = max(candidate.red, max(candidate.green, candidate.blue)) - min(candidate.red, min(candidate.green, candidate.blue))
        if saturation < 36 { candidate = fallback }
        else { candidate = dark ? palette.lightAccent.mixed(with: white, ratio: 0.42) : palette.lightAccent }
        while contrast(candidate) < (dark ? 4.8 : 4.5) { candidate = candidate.mixed(with: ink, ratio: 0.04) }
        highlight = candidate
        secondaryHighlight = candidate.mixed(with: ink, ratio: 0.12)
        self.dark = dark
    }
}
