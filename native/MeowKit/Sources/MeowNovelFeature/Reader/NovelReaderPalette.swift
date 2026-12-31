#if os(iOS)
import UIKit
import MeowUI

/// Resolved colours for a reader surface. Custom overrides are intentionally
/// independent: a body/stage tint must never recolour text.
struct NovelReaderPalette {
    let stageColor: UIColor
    let paperColor: UIColor
    let popupColor: UIColor
    let inkColor: UIColor
    let isNight: Bool
    var hairlineColor: UIColor { inkColor.withAlphaComponent(isNight ? 0.14 : 0.10) }
    let sideButtonBackground: UIColor
    var sideButtonBorder: UIColor { isNight ? UIColor.white.withAlphaComponent(0.18) : inkColor.withAlphaComponent(0.20) }

    init(settings: NovelReadingSettings) {
        let preset = NovelReadingSettings.themes[settings.theme]
        let paperHex = settings.background.isEmpty ? preset.paper : settings.background
        stageColor = UIColor(novelHex: settings.bodyColor.isEmpty ? preset.stage : settings.bodyColor)
        paperColor = UIColor(novelHex: paperHex)
        popupColor = UIColor(novelHex: settings.popupColor.isEmpty ? paperHex : settings.popupColor)
        let inkHex = settings.foreground.isEmpty ? preset.foreground : settings.foreground
        inkColor = UIColor(novelHex: inkHex)
        isNight = settings.theme == 6
        let sideColor = isNight ? PageColor(novelHex: "#2C2F36") : PageColor(novelHex: paperHex).mixed(with: PageColor(novelHex: inkHex), ratio: 0.13)
        sideButtonBackground = UIColor(sideColor)
    }
}

@MainActor
func addNovelReaderHairline(to view: UIView, atTop: Bool = true) -> UIView {
    let line = UIView()
    line.isUserInteractionEnabled = false
    line.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(line)
    NSLayoutConstraint.activate([
        line.leadingAnchor.constraint(equalTo: view.leadingAnchor),
        line.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        line.heightAnchor.constraint(equalToConstant: 1 / max(1, UIScreen.main.scale)),
        atTop ? line.topAnchor.constraint(equalTo: view.topAnchor) : line.bottomAnchor.constraint(equalTo: view.bottomAnchor)
    ])
    return line
}
#endif
