#if os(iOS)
import UIKit

/// Declarative trailing action for a primary shell header.
@MainActor
public struct PageHeaderAction {
    public let id: String
    public let icon: PageIcon.Kind
    public let accessibilityID: String
    public let accessibilityLabel: String
    public let isEnabled: Bool
    public let handler: @MainActor () -> Void

    public init(
        id: String,
        icon: PageIcon.Kind,
        accessibilityID: String,
        accessibilityLabel: String,
        isEnabled: Bool = true,
        handler: @escaping @MainActor () -> Void
    ) {
        self.id = id
        self.icon = icon
        self.accessibilityID = accessibilityID
        self.accessibilityLabel = accessibilityLabel
        self.isEnabled = isEnabled
        self.handler = handler
    }
}

/// Declarative shell header configuration consumed by the primary shell.
@MainActor
public struct PageHeaderDescriptor {
    public let title: String
    public let titleView: UIView?
    public let searchPlaceholder: String?
    public let searchAccessibilityID: String?
    public let onSearchTap: (@MainActor () -> Void)?
    public let trailingActions: [PageHeaderAction]

    public init(
        title: String = "",
        titleView: UIView? = nil,
        searchPlaceholder: String? = nil,
        searchAccessibilityID: String? = nil,
        onSearchTap: (@MainActor () -> Void)? = nil,
        trailingActions: [PageHeaderAction] = []
    ) {
        self.title = title
        self.titleView = titleView
        self.searchPlaceholder = searchPlaceholder
        self.searchAccessibilityID = searchAccessibilityID
        self.onSearchTap = onSearchTap
        self.trailingActions = trailingActions
    }
}
#endif
