#if os(iOS)
import UIKit

/// Neutral contract for a docked mini-player surface hosted by the root shell.
@MainActor
public protocol PageDockPlayerHosting: AnyObject {
    var dockView: UIView { get }
    var dockHeight: CGFloat { get }
    var isDockVisible: Bool { get }
    var onDockLayoutChange: (() -> Void)? { get set }
    func collapseDockIfExpanded()
}
#endif
