// SPDX-License-Identifier: GPL-3.0-only
#if os(iOS)
import UIKit

public enum PageIconMetrics {
    public enum Size {
        public static let pageHeader: CGFloat = 20
        public static let list: CGFloat = 18
        public static let menu: CGFloat = 16
        public static let inline: CGFloat = 14
        public static let hero: CGFloat = 28
    }
    public static let hitTarget: CGFloat = 44
    public static let compactHitTarget: CGFloat = 36
}
#endif
