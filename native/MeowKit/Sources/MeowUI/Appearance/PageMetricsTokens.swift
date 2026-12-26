// SPDX-License-Identifier: GPL-3.0-only
import Foundation

/// Shared brand and layout values for native page components.
public enum PageBrandTokens {
    public static let defaultAccentRGB: UInt32 = 0x2563EB
    private static let brand = PageColor(rgb: defaultAccentRGB)
    public static let darkOverlayAccent = brand
    public static let darkOverlayAccentText = PageColor(rgb: 0xFFFFFF)
    public static let darkOverlayAccentSurface = brand.mixed(with: PageColor(rgb: 0x000000), ratio: 0.68)
    public static let darkOverlayAccentBorder = brand.mixed(with: PageColor(rgb: 0xFFFFFF), ratio: 0.25)
    public static let darkOverlayTheme = SettingsTheme(dark: true)
}

public enum PageTypography {
    public static let size10: CGFloat = 10
    public static let size11: CGFloat = 11
    public static let size12: CGFloat = 12
    public static let size13: CGFloat = 13
    public static let size14: CGFloat = 14
    public static let size15: CGFloat = 15
    public static let size16: CGFloat = 16
    public static let size17: CGFloat = 17
    public static let size18: CGFloat = 18
    public static let size20: CGFloat = 20
    public static let size22: CGFloat = 22
    public static let size24: CGFloat = 24
    public static let size32: CGFloat = 32
}

public enum PageCornerRadius {
    public static let xs: CGFloat = 4
    public static let sm: CGFloat = 6
    public static let card: CGFloat = 8
    public static let md: CGFloat = 10
    public static let lg: CGFloat = 12
    public static let row: CGFloat = 14
    public static let xl: CGFloat = 16
    public static let sheet: CGFloat = 18
    public static let floatingCard: CGFloat = 24
    public static let modal: CGFloat = 28
}
