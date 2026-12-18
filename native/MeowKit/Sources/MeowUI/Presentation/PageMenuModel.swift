#if os(iOS)
import UIKit

/// Pure UIKit menu item descriptor rendered by `PagePopupMenu`.
@MainActor
public struct PageMenuItem {
    public let id: String
    public let title: String
    public let subtitle: String?
    public let icon: UIImage?
    public let isSelected: Bool
    public let isEnabled: Bool
    public let isDestructive: Bool
    public let submenu: PageMenu?
    public let accessibilityIdentifier: String?
    public let action: (@MainActor () -> Void)?

    public init(
        title: String,
        subtitle: String? = nil,
        icon: UIImage? = nil,
        id: String? = nil,
        isSelected: Bool = false,
        isEnabled: Bool = true,
        isDestructive: Bool = false,
        submenu: PageMenu? = nil,
        accessibilityIdentifier: String? = nil,
        action: (@MainActor () -> Void)? = nil
    ) {
        self.id = id ?? accessibilityIdentifier ?? title
        self.title = title
        self.subtitle = subtitle
        self.icon = icon
        self.isSelected = isSelected
        self.isEnabled = isEnabled
        self.isDestructive = isDestructive
        self.submenu = submenu
        self.accessibilityIdentifier = accessibilityIdentifier
        self.action = action
    }

    var signature: String {
        let sub = submenu.map { "[" + $0.signature.joined(separator: ",") + "]" } ?? ""
        return "\(id)|\(title)|\(subtitle ?? "")|\(isSelected ? 1 : 0)|\(isEnabled ? 1 : 0)|\(isDestructive ? 1 : 0)|\(sub)"
    }
}

@MainActor
public struct PageMenuSection {
    public let title: String?
    public let items: [PageMenuItem]

    public init(title: String? = nil, items: [PageMenuItem]) {
        self.title = title
        self.items = items
    }
}

@MainActor
public struct PageMenu {
    public let title: String?
    public let sections: [PageMenuSection]

    public init(title: String? = nil, sections: [PageMenuSection]) {
        self.title = title
        self.sections = sections.filter { !$0.items.isEmpty }
    }

    public init(title: String? = nil, items: [PageMenuItem]) {
        self.title = title
        self.sections = items.isEmpty ? [] : [PageMenuSection(items: items)]
    }

    public var isEmpty: Bool { sections.allSatisfy { $0.items.isEmpty } }

    public var allItems: [PageMenuItem] { sections.flatMap(\.items) }

    public var signature: [String] {
        sections.flatMap { section in
            let prefix = section.title.map { ["#\($0)"] } ?? []
            return prefix + section.items.map(\.signature)
        }
    }
}

@MainActor
public struct PageReorderableMenuItem: Equatable {
    public let id: String
    public let title: String
    public let subtitle: String?
    public let isSelected: Bool
    public let isReorderable: Bool
    public let accessibilityIdentifier: String?

    public init(
        id: String,
        title: String,
        subtitle: String? = nil,
        isSelected: Bool = false,
        isReorderable: Bool = true,
        accessibilityIdentifier: String? = nil
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.isSelected = isSelected
        self.isReorderable = isReorderable
        self.accessibilityIdentifier = accessibilityIdentifier
    }
}
#endif
