import Foundation
#if os(iOS) || os(macOS)
import Combine

/// Pure UI appearance state source (zero `MeowStorage` dependency).
/// Persistence and artwork color sampling are injected by the composition root.
@MainActor
public final class PageAppearanceStore: ObservableObject, PageThemeProviding {
    public enum ColorMode: String, Codable, Sendable, CaseIterable {
        case system
        case light
        case dark
    }

    @Published public private(set) var palette: PagePalette
    @Published public private(set) var colorMode: ColorMode
    @Published public private(set) var animatesColorway: Bool

    private let changesSubject = PassthroughSubject<Void, Never>()

    public var pagePalette: PagePalette { palette }
    public var animatesPageColorway: Bool { animatesColorway }
    public var pageThemeChanges: AnyPublisher<Void, Never> { changesSubject.eraseToAnyPublisher() }

    public init(
        palette: PagePalette = .preset(.lilac),
        colorMode: ColorMode = .system,
        animatesColorway: Bool = false
    ) {
        self.palette = palette
        self.colorMode = colorMode
        self.animatesColorway = animatesColorway
    }

    public func applySnapshot(palette: PagePalette, colorMode: ColorMode, animates: Bool = false) {
        let changed = self.palette != palette || self.colorMode != colorMode || self.animatesColorway != animates
        self.palette = palette
        self.colorMode = colorMode
        self.animatesColorway = animates
        if changed {
            changesSubject.send(())
        }
    }
}
#endif
