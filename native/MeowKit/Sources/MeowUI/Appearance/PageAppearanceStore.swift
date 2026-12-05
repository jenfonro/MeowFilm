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
    @Published public private(set) var dynamicArtworkPalette: PagePalette?
    @Published public private(set) var animatesColorway: Bool

    private let changesSubject = PassthroughSubject<Void, Never>()
    private var onPersist: (@MainActor (PagePalette, ColorMode) async -> Void)?

    public var pagePalette: PagePalette { dynamicArtworkPalette ?? palette }
    public var animatesPageColorway: Bool { animatesColorway }
    public var pageThemeChanges: AnyPublisher<Void, Never> { changesSubject.eraseToAnyPublisher() }

    public init(
        palette: PagePalette = .preset(.lilac),
        colorMode: ColorMode = .system,
        animatesColorway: Bool = false,
        onPersist: (@MainActor (PagePalette, ColorMode) async -> Void)? = nil
    ) {
        self.palette = palette
        self.colorMode = colorMode
        self.animatesColorway = animatesColorway
        self.onPersist = onPersist
    }

    public func configurePersistence(_ handler: (@MainActor (PagePalette, ColorMode) async -> Void)?) {
        onPersist = handler
    }

    public func updatePalette(_ palette: PagePalette, animates: Bool = true, persist: Bool = true) {
        guard self.palette != palette || self.animatesColorway != animates else { return }
        self.palette = palette
        self.animatesColorway = animates
        changesSubject.send(())
        if persist, let onPersist {
            let mode = self.colorMode
            Task { @MainActor in
                await onPersist(palette, mode)
            }
        }
    }

    public func updateColorMode(_ mode: ColorMode, persist: Bool = true) {
        guard self.colorMode != mode else { return }
        self.colorMode = mode
        changesSubject.send(())
        if persist, let onPersist {
            let currentPalette = self.palette
            Task { @MainActor in
                await onPersist(currentPalette, mode)
            }
        }
    }

    public func setDynamicArtworkPalette(_ palette: PagePalette?, animates: Bool = true) {
        guard self.dynamicArtworkPalette != palette || self.animatesColorway != animates else { return }
        self.dynamicArtworkPalette = palette
        self.animatesColorway = animates
        changesSubject.send(())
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
