#if os(iOS)
import UIKit

/// Resolved colours for a reader surface. Custom overrides are intentionally
/// independent: a body/stage tint must never recolour text.
struct NovelReaderPalette {
    let stageColor: UIColor
    let paperColor: UIColor
    let popupColor: UIColor
    let inkColor: UIColor
    let isNight: Bool

    init(settings: NovelReadingSettings) {
        let preset = NovelReadingSettings.themes[settings.theme]
        let paperHex = settings.background.isEmpty ? preset.paper : settings.background
        stageColor = UIColor(novelHex: settings.bodyColor.isEmpty ? preset.stage : settings.bodyColor)
        paperColor = UIColor(novelHex: paperHex)
        popupColor = UIColor(novelHex: settings.popupColor.isEmpty ? paperHex : settings.popupColor)
        inkColor = UIColor(novelHex: settings.foreground.isEmpty ? preset.foreground : settings.foreground)
        isNight = settings.theme == 6
    }
}
#endif
