/// Settings controls use stable semantic colors. The surrounding window and
/// page header continue to use PageTheme's selected or song-derived palette.
public struct SettingsTheme: Equatable, Sendable {
    public let ink, muted, accent, onAccent, surface, border, separator: PageColor
    public let input, inputBorder, selected, danger, success, warning: PageColor
    public let info: PageColor

    public init(dark: Bool) {
        ink = .init(rgb: dark ? 0xf5f5f7 : 0x1c1c1e)
        muted = .init(rgb: dark ? 0xb8bac0 : 0x53565c)
        let brand = PageColor(rgb: PageBrandTokens.defaultAccentRGB)
        accent = dark ? brand.mixed(with: PageColor(rgb: 0xffffff), ratio: 0.4) : brand
        onAccent = .init(rgb: 0xffffff)
        surface = .init(rgb: dark ? 0x242426 : 0xffffff)
        border = .init(rgb: dark ? 0x62646b : 0xaeb4bf)
        separator = .init(rgb: dark ? 0x4a4a50 : 0xd7dadf)
        input = .init(rgb: dark ? 0x1b1b1e : 0xffffff)
        inputBorder = .init(rgb: dark ? 0x858892 : 0x858b95)
        selected = .init(rgb: dark ? 0x33445a : 0xe7eef8)
        danger = .init(rgb: dark ? 0xff8f96 : 0xb4232c)
        success = .init(rgb: dark ? 0x7fd6a4 : 0x1f7046)
        warning = .init(rgb: dark ? 0xe8bb70 : 0x8a5600)
        info = .init(rgb: dark ? 0x60A5FA : 0x2563EB)
    }
}

public extension PageTheme {
    var settings: SettingsTheme { SettingsTheme(dark: dark) }
}

#if os(iOS)
import UIKit

@MainActor
public extension SettingsTheme {
    func apply(to field: UITextField) {
        field.textColor = UIColor(ink)
        field.tintColor = UIColor(accent)
        if let input = field as? SettingsTextField { input.applyInputTheme(self) }
        else {
            field.backgroundColor = UIColor(self.input)
            field.layer.cornerRadius = min(field.bounds.width, field.bounds.height) / 2
            field.layer.borderWidth = SettingsVisualMetrics.cardBorderWidth
            field.layer.borderColor = UIColor(self.inputBorder).cgColor
        }
        if let placeholder = field.placeholder {
            field.attributedPlaceholder = NSAttributedString(string: placeholder,
                attributes: [.foregroundColor: UIColor(muted)])
        }
    }

    func apply(to field: UITextView) {
        field.textColor = UIColor(ink)
        field.tintColor = UIColor(accent)
        (field as? SettingsTextView)?.applyInputTheme(self)
    }
}
#endif
