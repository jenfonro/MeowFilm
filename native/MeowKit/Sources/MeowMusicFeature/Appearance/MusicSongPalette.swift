// SPDX-License-Identifier: GPL-3.0-only
import MeowContracts
import MeowMusicNativeService
import MeowMusicPlatform
import Foundation
import MeowUI

public enum MusicSongPalette {
    /// Vote by visible area, including dark and neutral regions in the denominator.
    public static func fromPixels(_ pixels: [UInt8]) -> PageColorway? {
        guard pixels.count >= 4 else { return nil }
        var bins = [Double](repeating: 0, count: 36)
        var visible = 0, chromatic = 0
        for offset in stride(from: 0, through: pixels.count - 4, by: 4) {
            if pixels[offset + 3] < 180 { continue }
            let r = Double(pixels[offset]) / 255, g = Double(pixels[offset + 1]) / 255
            let b = Double(pixels[offset + 2]) / 255
            let hi = max(r, g, b), lo = min(r, g, b), delta = hi - lo
            let light = (hi + lo) / 2
            visible += 1
            if light < 0.07 || light > 0.95 { continue }
            let denominator = 1 - abs(2 * light - 1)
            let saturation = delta / (denominator == 0 ? 1 : denominator)
            if saturation < 0.14 || delta < 0.05 { continue }
            let rawHue: Double
            if hi == r { rawHue = ((g - b) / delta).truncatingRemainder(dividingBy: 6) }
            else if hi == g { rawHue = (b - r) / delta + 2 }
            else { rawHue = (r - g) / delta + 4 }
            let hue = (rawHue * 60 + 360).truncatingRemainder(dividingBy: 360)
            bins[Int(floor(hue / 10))] += 1
            chromatic += 1
        }
        guard visible > 0 else { return nil }
        if Double(chromatic) < Double(visible) * 0.25 { return .silver }
        let smoothed = bins.indices.map { bins[$0] + 0.5 * (bins[($0 + 35) % 36] + bins[($0 + 1) % 36]) }
        var strongest = 0
        for index in 1..<36 where smoothed[index] > smoothed[strongest] { strongest = index }
        guard smoothed[strongest] >= 0.08 * Double(visible) else { return .silver }
        let hue = Double(strongest * 10 + 5)
        func distance(_ palette: PageColorway) -> Double { min(abs(palette.hue - hue), 360 - abs(palette.hue - hue)) }
        return PageColorway.allCases.filter { $0 != .silver }.reduce(PageColorway.lilac) { distance($0) <= distance($1) ? $0 : $1 }
    }
}
