// SPDX-License-Identifier: GPL-3.0-only
// Artwork adapted from iWebPlus starlight/disc.svg and generate-starlight-assets.mjs.
// Theme-colored default cover follows static/utils.js and app-colors.css.
#if os(iOS)
import MeowContracts
import MeowMusicPlatform
import UIKit
import MeowUI

@MainActor
final class MusicRecordTextureCache {
    private struct SizeKey: Hashable {
        let width: Int
        let height: Int
        let scale: Int
    }

    private struct DefaultCoverKey: Hashable {
        let size: Int
        let scale: Int
        let dark: Bool
        let top: UInt32
        let bottom: UInt32
        let accent: UInt32
    }

    private var ringCache: [SizeKey: UIImage] = [:]
    private var defaultCoverCache: [DefaultCoverKey: UIImage] = [:]

    func cachedGlassRing(size: CGSize, scale: CGFloat) -> UIImage? {
        let effectiveScale = max(1, scale)
        let key = SizeKey(
            width: Int(size.width.rounded()),
            height: Int(size.height.rounded()),
            scale: Int((effectiveScale * 10).rounded())
        )
        if let cached = ringCache[key] { return cached }
        if ringCache.count >= 4 { ringCache.removeAll(keepingCapacity: true) }
        let format = UIGraphicsImageRendererFormat()
        format.scale = effectiveScale
        format.opaque = false
        let image = UIGraphicsImageRenderer(size: size, format: format).image { renderer in
            let context = renderer.cgContext
            context.saveGState()
            context.scaleBy(x: size.width / 1_000, y: size.height / 1_000)
            context.addEllipse(in: CGRect(x: 1, y: 1, width: 998, height: 998))
            context.addEllipse(in: CGRect(x: 220, y: 220, width: 560, height: 560))
            context.clip(using: .evenOdd)

            let glass = zip([UInt32(0xa0a9b4), 0xc1c8d0, 0xd4dce5, 0xe1e8ef, 0xf8ffff, 0xcfc4e8],
                            [CGFloat(0.12), 0.16, 0.15, 0.12, 0.17, 0.05])
                .map { UIColor(PageColor(rgb: $0)).withAlphaComponent($1).cgColor }
            if let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                                         colors: glass as CFArray, locations: [0.53, 0.6, 0.76, 0.86, 0.96, 1]) {
                context.drawRadialGradient(gradient, startCenter: CGPoint(x: 500, y: 500), startRadius: 0,
                                           endCenter: CGPoint(x: 500, y: 500), endRadius: 499,
                                           options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
            }

            context.saveGState()
            context.addEllipse(in: CGRect(x: 4, y: 4, width: 992, height: 992))
            context.clip()
            let pearl = [UIColor.white.withAlphaComponent(0.24), UIColor.white.withAlphaComponent(0.04),
                         UIColor(PageColor(rgb: 0xd7c3ec)).withAlphaComponent(0.12),
                         UIColor.white.withAlphaComponent(0.20), UIColor.white.withAlphaComponent(0.03)]
            if let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                                         colors: pearl.map(\.cgColor) as CFArray,
                                         locations: [0, 0.22, 0.53, 0.79, 1]) {
                context.drawLinearGradient(gradient, start: CGPoint(x: 4, y: 4),
                                           end: CGPoint(x: 996, y: 996), options: [])
            }
            context.restoreGState()

            let radii: [CGFloat] = [291, 305, 328, 349, 373, 400, 428, 456, 481, 498]
            for (index, radius) in radii.enumerated() {
                let colored = index.isMultiple(of: 3)
                let color = colored ? UIColor(PageColor(rgb: 0xc5b5db)).withAlphaComponent(0.22)
                    : UIColor.white.withAlphaComponent(0.30)
                context.setStrokeColor(color.cgColor)
                context.setLineWidth(colored ? 1 : 1.5)
                context.strokeEllipse(in: CGRect(x: 500 - radius, y: 500 - radius,
                                                 width: radius * 2, height: radius * 2))
            }
            for fleck in MusicRecordRotorView.flecks {
                context.setFillColor(fleck.color.cgColor)
                context.fillEllipse(in: fleck.rect)
            }
            context.restoreGState()
        }
        ringCache[key] = image
        return image
    }

    func cachedDefaultCover(size: CGFloat, scale: CGFloat, theme: PageTheme) -> UIImage? {
        guard size > 0 else { return nil }
        let effectiveScale = max(1, scale)
        let key = DefaultCoverKey(
            size: Int(size.rounded()),
            scale: Int((effectiveScale * 10).rounded()),
            dark: theme.dark,
            top: theme.top.rgba,
            bottom: theme.bottom.rgba,
            accent: theme.accent.rgba
        )
        if let cached = defaultCoverCache[key] { return cached }
        if defaultCoverCache.count >= 6 { defaultCoverCache.removeAll(keepingCapacity: true) }
        let format = UIGraphicsImageRendererFormat()
        format.scale = effectiveScale
        format.opaque = true
        let image = UIGraphicsImageRenderer(size: CGSize(width: size, height: size), format: format).image { renderer in
            drawDefaultCover(in: CGRect(x: 0, y: 0, width: size, height: size), theme: theme, context: renderer.cgContext)
        }
        defaultCoverCache[key] = image
        return image
    }

    func drawDefaultCover(in cover: CGRect, theme: PageTheme, context: CGContext) {
        context.saveGState()
        context.translateBy(x: cover.minX, y: cover.minY)
        context.scaleBy(x: cover.width / 320, y: cover.height / 320)
        let base = theme.dark ? theme.top.mixed(with: theme.accent, ratio: 0.23)
            : theme.top.mixed(with: theme.surface, ratio: 0.20)
        let body = theme.dark ? theme.top.mixed(with: theme.accent, ratio: 0.16)
            : theme.top.mixed(with: theme.accent, ratio: 0.08)
        let edge = theme.dark ? theme.bottom.mixed(with: theme.accent, ratio: 0.12)
            : theme.top.mixed(with: theme.accent, ratio: 0.28)
        let space = CGColorSpace(name: CGColorSpace.sRGB)
        if let gradient = CGGradient(colorsSpace: space,
                                     colors: [UIColor(base).cgColor, UIColor(body).cgColor,
                                              UIColor(edge).cgColor] as CFArray,
                                     locations: [0, 0.48, 1]) {
            // CSS 145deg gradient endpoints are the corner projections onto its axis.
            let angle: CGFloat = 145 * .pi / 180
            let dx = sin(angle), dy = -cos(angle)
            let extent = 160 * (abs(dx) + abs(dy))
            context.drawLinearGradient(gradient,
                                       start: CGPoint(x: 160 - dx * extent, y: 160 - dy * extent),
                                       end: CGPoint(x: 160 + dx * extent, y: 160 + dy * extent),
                                       options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        }

        // Rasterize the native conic reflection only when artwork/theme/size changes.
        // Its pixels belong to the rotor, unlike the fixed outer lighting layer.
        let reflection = CAGradientLayer()
        reflection.frame = CGRect(x: 0, y: 0, width: 320, height: 320)
        reflection.type = .conic
        reflection.startPoint = CGPoint(x: 0.5, y: 0.5)
        let angle: CGFloat = -35 * .pi / 180
        reflection.endPoint = CGPoint(x: 0.5 + sin(angle) * 0.5, y: 0.5 - cos(angle) * 0.5)
        let clearWhite = UIColor.white.withAlphaComponent(0).cgColor
        reflection.colors = [
            clearWhite, UIColor.white.withAlphaComponent(0.32).cgColor, clearWhite,
            UIColor(theme.accent).withAlphaComponent(0.06).cgColor,
            clearWhite, UIColor.white.withAlphaComponent(0.24).cgColor, clearWhite, clearWhite
        ]
        reflection.locations = [0, 0.12, 0.27, 0.43, 0.56, 0.67, 0.82, 1]
        reflection.render(in: context)

        let light = [UIColor.white.withAlphaComponent(0.18).cgColor, clearWhite]
        if let gradient = CGGradient(colorsSpace: space, colors: light as CFArray,
                                     locations: [0, 1]) {
            let origin = CGPoint(x: 96, y: 64)
            context.drawRadialGradient(gradient, startCenter: origin, startRadius: 0,
                                       endCenter: origin, endRadius: 240,
                                       options: [.drawsAfterEndLocation])
        }
        // Separate the recorded bands with quiet run-outs, rather than drawing a
        // uniform target from the spindle to the edge. Thin paired edges catch light.
        let bands: [ClosedRange<CGFloat>] = [52...73, 80...101, 108...126, 134...149]
        for (index, band) in bands.enumerated() {
            for radius in stride(from: band.lowerBound, through: band.upperBound, by: 3) {
                let groove = CGRect(x: 160 - radius, y: 160 - radius,
                                    width: radius * 2, height: radius * 2)
                context.setStrokeColor(UIColor(theme.accent)
                    .withAlphaComponent(index.isMultiple(of: 2) ? 0.18 : 0.14).cgColor)
                context.setLineWidth(0.65)
                context.strokeEllipse(in: groove)
                context.setStrokeColor(UIColor.white.withAlphaComponent(0.30).cgColor)
                context.setLineWidth(0.55)
                context.strokeEllipse(in: groove.insetBy(dx: -0.7, dy: -0.7))
            }
        }

        // A small pressed hub retains the surface reflection; it is not an opaque label.
        let hub = [UIColor.white.withAlphaComponent(0.16).cgColor, clearWhite,
                   UIColor(theme.accent).withAlphaComponent(0.08).cgColor]
        if let gradient = CGGradient(colorsSpace: space, colors: hub as CFArray,
                                     locations: [0, 0.78, 1]) {
            context.drawRadialGradient(gradient, startCenter: CGPoint(x: 160, y: 160), startRadius: 0,
                                       endCenter: CGPoint(x: 160, y: 160), endRadius: 44, options: [])
        }
        for radius: CGFloat in [28, 44, 155] {
            let rim = CGRect(x: 160 - radius, y: 160 - radius, width: radius * 2, height: radius * 2)
            context.setStrokeColor(UIColor(theme.accent).withAlphaComponent(0.18).cgColor)
            context.setLineWidth(0.7)
            context.strokeEllipse(in: rim)
            context.setStrokeColor(UIColor.white.withAlphaComponent(0.50).cgColor)
            context.setLineWidth(0.8)
            context.strokeEllipse(in: rim.insetBy(dx: -0.8, dy: -0.8))
        }
        context.setFillColor(UIColor.white.withAlphaComponent(0.75).cgColor)
        context.fillEllipse(in: CGRect(x: 156, y: 156, width: 8, height: 8))
        context.restoreGState()
    }
    private struct MaskKey: Hashable {
        let width: Int
        let height: Int
        let scale: Int
    }
    private var maskCache: [MaskKey: CGImage] = [:]

    func cachedRingMask(bounds: CGRect, scale: CGFloat) -> CGImage? {
        let effectiveScale = max(1, scale)
        let key = MaskKey(
            width: Int(bounds.width.rounded()),
            height: Int(bounds.height.rounded()),
            scale: Int((effectiveScale * 10).rounded())
        )
        if let cached = maskCache[key] { return cached }
        if maskCache.count >= 4 { maskCache.removeAll(keepingCapacity: true) }
        let format = UIGraphicsImageRendererFormat()
        format.scale = effectiveScale
        format.opaque = false
        let mask = UIGraphicsImageRenderer(size: bounds.size, format: format).image { renderer in
            let context = renderer.cgContext
            let rect = CGRect(origin: .zero, size: bounds.size)
            context.addEllipse(in: rect)
            context.clip()
            let colors = [UIColor.clear.cgColor, UIColor.black.cgColor]
            if let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                                         colors: colors as CFArray, locations: [0.39, 0.40]) {
                let center = CGPoint(x: rect.midX, y: rect.midY)
                context.drawRadialGradient(gradient, startCenter: center, startRadius: 0,
                                           endCenter: center, endRadius: rect.width / sqrt(2),
                                           options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
            }
        }
        guard let cg = mask.cgImage else { return nil }
        maskCache[key] = cg
        return cg
    }

}

@MainActor
fileprivate final class MusicRecordRotorView: UIView {
    var textures = MusicRecordTextureCache()
    private var theme = PageTheme()
    private var image: UIImage?

    fileprivate struct Fleck {
        let rect: CGRect
        let color: UIColor
    }

    fileprivate static let flecks: [Fleck] = {
        var seed: UInt32 = 0x51a711
        func random() -> Double {
            seed = seed &* 1_664_525 &+ 1_013_904_223
            return Double(seed) / 4_294_967_296
        }
        func rounded(_ value: Double) -> CGFloat { CGFloat((value * 100).rounded() / 100) }
        let colors: [UInt32] = [0xffffff, 0xffffff, 0xfffdf1, 0xeadcfe]
        return (0..<340).map { _ in
            let angle = random() * .pi * 2
            let radius = sqrt(300 * 300 + random() * (486 * 486 - 300 * 300))
            let size = rounded(0.65 + random() * 1.4)
            let color = UIColor(PageColor(rgb: colors[Int(random() * 4)]))
                .withAlphaComponent(rounded(0.28 + random() * 0.65))
            return Fleck(rect: CGRect(x: rounded(500 + cos(angle) * radius) - size,
                                      y: rounded(500 + sin(angle) * radius) - size,
                                      width: size * 2, height: size * 2), color: color)
        }
    }()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        isUserInteractionEnabled = false
        contentMode = .redraw
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(theme: PageTheme, image: UIImage?) {
        guard self.theme != theme || self.image !== image else { return }
        self.theme = theme
        self.image = image
        setNeedsDisplay()
    }

    override func draw(_ rect: CGRect) {
        guard bounds.width > 0, bounds.height > 0, let context = UIGraphicsGetCurrentContext() else { return }
        if let ring = textures.cachedGlassRing(size: bounds.size, scale: traitCollection.displayScale) {
            ring.draw(in: bounds)
        }
        drawCover(in: context)
    }

    private func drawCover(in context: CGContext) {
        let size = bounds.width * 0.548
        let cover = CGRect(x: (bounds.width - size) / 2, y: (bounds.height - size) / 2,
                           width: size, height: size)
        context.saveGState()
        context.addRect(bounds)
        context.addEllipse(in: cover)
        context.clip(using: .evenOdd)
        context.setShadow(offset: CGSize(width: 0, height: 3), blur: 12,
                          color: UIColor(PageColor(rgba: theme.dark ? 0x09061144 : 0x68547724)).cgColor)
        context.setFillColor(UIColor(PageColor(rgba: theme.dark ? 0xffffff22 : 0xffffff55)).cgColor)
        context.fillEllipse(in: cover.insetBy(dx: -10, dy: -10))
        context.setShadow(offset: .zero, blur: 0, color: nil)
        context.setFillColor(UIColor(PageColor(rgba: theme.dark ? 0xb7a1c514 : 0xb7a1c526)).cgColor)
        context.fillEllipse(in: cover.insetBy(dx: -9, dy: -9))
        context.restoreGState()

        context.saveGState()
        context.addEllipse(in: cover)
        context.clip()
        if let image, image.size.width > 0, image.size.height > 0 {
            context.interpolationQuality = .high
            let scale = max(size / image.size.width, size / image.size.height)
            let width = image.size.width * scale, height = image.size.height * scale
            image.draw(in: CGRect(x: cover.midX - width / 2, y: cover.midY - height / 2,
                                  width: width, height: height))
        } else {
            if let fallback = textures.cachedDefaultCover(size: cover.width, scale: traitCollection.displayScale, theme: theme) {
                fallback.draw(in: cover)
            }
        }
        context.setStrokeColor(UIColor(PageColor(rgba: theme.dark ? 0xdfd0ed55 : 0xffffff99)).cgColor)
        context.setLineWidth(1)
        context.strokeEllipse(in: cover.insetBy(dx: 0.5, dy: 0.5))
        context.restoreGState()
    }

}

@MainActor
final class MusicRecordDiscView: UIView {
    private let outerShadow = CALayer()
    private let shadowMask = CAShapeLayer()
    private let coverHost = MusicRecordRotorView()
    var textures = MusicRecordTextureCache() { didSet { coverHost.textures = textures } }
    private let sheen = CAGradientLayer()
    private let sheenMask = CALayer()
    private let glintsLayer = CALayer()
    private let glintsMask = CALayer()
    private struct Star {
        let layer: CALayer
        let halo: CAGradientLayer
        let shape: CAShapeLayer
    }
    private var stars: [Star] = []
    private var twinkling = false
    private var theme = PageTheme()
    private var rotating = false
    private var suspended = false
    private var rotationStartTime: CFTimeInterval?
    private var rotationStartAngle: CGFloat = 0
    private static let rotationDuration: CFTimeInterval = 32
    private static let twinkleKeyTimes: [NSNumber] = [0.0, 0.22, 0.45, 0.68, 1.0]

    /// Staggered quiet baseline for a paused disc, so the 24 glints never sit at
    /// equal brightness at once.
    private static func baselineOpacity(_ index: Int, dark: Bool) -> Double {
        let low = dark ? 0.16 : 0.18
        let span = dark ? 0.42 : 0.44
        return low + Double((index * 7) % 12) * (span / 11)
    }

    override var isHidden: Bool {
        didSet { updateRotation() }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        isUserInteractionEnabled = false
        contentMode = .redraw
        layer.addSublayer(outerShadow)
        outerShadow.mask = shadowMask
        shadowMask.fillRule = .evenOdd
        addSubview(coverHost)
        layer.addSublayer(sheen)
        // Glints ride on the rotor so they turn with the record; sheen and the
        // outer shadow stay fixed on the stationary disc surface.
        coverHost.layer.addSublayer(glintsLayer)
        glintsLayer.mask = glintsMask
        stars = (0..<24).map { index in
            let star = CALayer()
            star.opacity = Float(Self.baselineOpacity(index, dark: theme.dark))
            let halo = CAGradientLayer()
            halo.type = .radial
            halo.startPoint = CGPoint(x: 0.5, y: 0.5)
            halo.endPoint = CGPoint(x: 1, y: 1)
            halo.colors = [UIColor.white.withAlphaComponent(0.38).cgColor,
                           UIColor.white.withAlphaComponent(0.10).cgColor,
                           UIColor.white.withAlphaComponent(0).cgColor]
            halo.locations = [0, 0.45, 1]
            star.addSublayer(halo)
            let shape = CAShapeLayer()
            shape.fillColor = UIColor(PageColor(rgb: 0xffffef)).cgColor
            shape.shadowColor = UIColor(PageColor(rgb: 0xffffdf)).cgColor
            shape.shadowOpacity = 0.28
            shape.shadowRadius = 2
            shape.shadowOffset = .zero
            star.addSublayer(shape)
            glintsLayer.addSublayer(star)
            return Star(layer: star, halo: halo, shape: shape)
        }

        sheen.type = .conic
        sheen.startPoint = CGPoint(x: 0.5, y: 0.5)
        sheen.endPoint = CGPoint(x: 0.78, y: 0.08)
        sheen.mask = sheenMask

        coverHost.layer.speed = 0
        NotificationCenter.default.addObserver(
            self, selector: #selector(suspendRotation),
            name: UIApplication.willResignActiveNotification, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(resumeRotation),
            name: UIApplication.didBecomeActiveNotification, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(updateMotionPreference),
            name: UIAccessibility.reduceMotionStatusDidChangeNotification, object: nil)
        configure(theme: theme, image: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    private var configuredTheme: PageTheme?
    private var lastLayoutSize: CGSize = .zero
    private var lastShadowRadius: CGFloat = -1
    private var lastDisplayScale: CGFloat = 0

    func configure(theme: PageTheme, image: UIImage?) {
        if configuredTheme != theme {
            configuredTheme = theme
            self.theme = theme
            setNeedsDisplay()
            let material = MusicRecordMaterials(colors: theme.palette, dark: theme.dark)
            let reflect = UIColor(material.reflect)
            let sheenAngle = 36 * Double.pi / 180
            let highlight = theme.dark ? UIColor(PageColor(rgba: 0xe8deff30))
                : UIColor.white.withAlphaComponent(0.20)
            // Preserve the highlight's RGB at transparent stops. Transparent black
            // introduces dark bands when Core Animation interpolates the color channels.
            let clearHighlight = highlight.withAlphaComponent(0).cgColor
            let shadowRadius: CGFloat = theme.dark ? 16 : 12
            let shadowChanged = outerShadow.shadowRadius != shadowRadius
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            sheen.endPoint = CGPoint(x: 0.5 + CGFloat(sin(sheenAngle)) * 0.5,
                                     y: 0.5 - CGFloat(cos(sheenAngle)) * 0.5)
            sheen.colors = theme.dark
                ? [clearHighlight, highlight.cgColor, clearHighlight,
                   clearHighlight, highlight.cgColor, clearHighlight]
                : [clearHighlight, highlight.cgColor, reflect.cgColor, reflect.withAlphaComponent(0).cgColor,
                   clearHighlight, highlight.cgColor, clearHighlight]
            sheen.locations = theme.dark ? [0.04, 0.12, 0.24, 0.51, 0.60, 0.70]
                : [0.04, 0.12, 0.18, 0.27, 0.51, 0.60, 0.72]
            outerShadow.shadowColor = UIColor(PageColor(rgba: theme.dark ? 0x00000022 : 0x9183ae0a)).cgColor
            outerShadow.shadowOpacity = 1
            outerShadow.shadowRadius = shadowRadius
            outerShadow.shadowOffset = CGSize(width: 0, height: 8)
            let accentOpaque = PageColor(rgb: theme.accent.rgb)
            let toneOpaque = PageColor(rgb: material.tone.rgb)
            let reflectOpaque = PageColor(rgb: material.reflect.rgb)
            let primary: PageColor
            let secondary: PageColor
            let haloBase: PageColor
            let haloAlphas: [CGFloat]
            let shadowColor: CGColor
            let shadowOpacity: Float
            let glintShadowRadius: CGFloat
            if theme.dark {
                primary = PageColor(rgb: 0xfbf8ff).mixed(with: accentOpaque, ratio: 0.42)
                secondary = PageColor(rgb: 0xfff8e8).mixed(with: reflectOpaque, ratio: 0.35)
                haloBase = accentOpaque.mixed(with: PageColor(rgb: 0xffffff), ratio: 0.25)
                haloAlphas = [0.48, 0.16, 0]
                shadowColor = UIColor(haloBase).cgColor
                shadowOpacity = 0.40
                glintShadowRadius = 3.0
            } else {
                let lightRingRef = PageColor(rgb: 0xeef3f7)
                var lightPrimary = accentOpaque.mixed(with: toneOpaque, ratio: 0.25).mixed(with: PageColor(rgb: 0xffffff), ratio: 0.12)
                if lightPrimary.contrastRatio(with: lightRingRef) < 2.2 {
                    lightPrimary = lightPrimary.mixed(with: PageColor(rgb: theme.ink.rgb), ratio: 0.28)
                }
                var lightSecondary = accentOpaque.mixed(with: reflectOpaque, ratio: 0.42).mixed(with: PageColor(rgb: 0xffffff), ratio: 0.24)
                if lightSecondary.contrastRatio(with: lightRingRef) < 1.85 {
                    lightSecondary = lightSecondary.mixed(with: lightPrimary, ratio: 0.35)
                }
                primary = lightPrimary
                secondary = lightSecondary
                haloBase = accentOpaque.mixed(with: reflectOpaque, ratio: 0.38)
                haloAlphas = [0.42, 0.14, 0]
                shadowColor = UIColor(primary).cgColor
                shadowOpacity = 0.34
                glintShadowRadius = 2.6
            }
            let primaryColor = UIColor(primary).cgColor
            let secondaryColor = UIColor(secondary).cgColor
            let haloUIColor = UIColor(haloBase)
            let haloColors = haloAlphas.map { haloUIColor.withAlphaComponent($0).cgColor }
            for (index, glint) in stars.enumerated() {
                glint.layer.opacity = Float(Self.baselineOpacity(index, dark: theme.dark))
                glint.shape.fillColor = index.isMultiple(of: 3) ? secondaryColor : primaryColor
                glint.shape.shadowColor = shadowColor
                glint.shape.shadowOpacity = shadowOpacity
                glint.shape.shadowRadius = glintShadowRadius
                glint.halo.colors = haloColors
                glint.halo.locations = [0, 0.48, 1]
            }
            CATransaction.commit()
            if twinkling && coverHost.layer.speed > 0 {
                applyTwinkleAnimations()
            }
            if shadowChanged { setNeedsLayout() }
        }
        coverHost.configure(theme: theme, image: image)
    }

    func setRotating(_ value: Bool) {
        guard rotating != value else { return }
        rotating = value
        updateRotation()
    }

    /// The owner calls this only after the outgoing disc has completely left.
    /// Entering, cancellation, artwork updates and visibility changes never reset it.
    func resetAfterDeparture() {
        rotating = false
        setTwinkling(false)
        freezeRotation()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        coverHost.layer.transform = CATransform3DIdentity
        coverHost.layer.beginTime = 0
        coverHost.layer.timeOffset = 0
        CATransaction.commit()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        updateRotation()
    }

    @objc private func suspendRotation() {
        suspended = true
        updateRotation()
    }

    @objc private func resumeRotation() {
        suspended = false
        updateRotation()
    }

    @objc private func updateMotionPreference() { updateRotation() }

    private func setTwinkling(_ enabled: Bool) {
        if !enabled {
            guard twinkling else { return }
            twinkling = false
            for glint in stars {
                glint.layer.removeAnimation(forKey: "record.star")
            }
            return
        }
        let missingAnimation = stars.first?.layer.animation(forKey: "record.star") == nil
        guard !twinkling || missingAnimation else { return }
        twinkling = true
        applyTwinkleAnimations()
    }

    private func applyTwinkleAnimations() {
        let keyTimes = Self.twinkleKeyTimes
        let base: Double = theme.dark ? 0.14 : 0.16
        let peak: Double = theme.dark ? 0.88 : 0.92
        let opacityValues = [base, base, peak, base, base].map { NSNumber(value: $0) }
        let scaleValues = [0.62, 0.62, 1.15, 0.62, 0.62].map { NSNumber(value: $0) }
        for (index, glint) in stars.enumerated() {
            let star = glint.layer
            star.removeAnimation(forKey: "record.star")
            let scale = CAKeyframeAnimation(keyPath: "transform.scale")
            scale.values = scaleValues
            scale.keyTimes = keyTimes
            let opacity = CAKeyframeAnimation(keyPath: "opacity")
            opacity.values = opacityValues
            opacity.keyTimes = keyTimes
            let pulse = CAAnimationGroup()
            pulse.animations = [scale, opacity]
            let duration = 4.2 + Double((index * 5) % 9) * 0.325
            pulse.duration = duration
            scale.duration = duration
            opacity.duration = duration
            pulse.timeOffset = Double(index) * 1.6180339887 * 1.37
            pulse.repeatCount = .infinity
            pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            star.add(pulse, forKey: "record.star")
        }
    }

    private func updateRotation() {
        let animate = rotating && window != nil && !isHidden && !suspended && !UIAccessibility.isReduceMotionEnabled
        guard animate else {
            setTwinkling(false)
            freezeRotation()
            return
        }
        let layer = coverHost.layer
        if rotationStartTime != nil, layer.animation(forKey: "record.rotation") == nil {
            // If UIKit discarded the animation, its clock still identifies the phase.
            freezeRotation()
        }
        if rotationStartTime == nil {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            let offset = layer.timeOffset
            layer.speed = 1
            layer.timeOffset = 0
            layer.beginTime = 0
            layer.beginTime = layer.convertTime(CACurrentMediaTime(), from: nil) - offset
            let time = layer.convertTime(CACurrentMediaTime(), from: nil)
            rotationStartTime = time
            rotationStartAngle = atan2(layer.transform.m12, layer.transform.m11)
            let rotation = CABasicAnimation(keyPath: "transform.rotation.z")
            if #available(iOS 15, *) { rotation.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120) }
            rotation.fromValue = rotationStartAngle
            rotation.toValue = rotationStartAngle + .pi * 2
            rotation.duration = Self.rotationDuration
            rotation.beginTime = time
            rotation.repeatCount = .infinity
            rotation.timingFunction = CAMediaTimingFunction(name: .linear)
            layer.add(rotation, forKey: "record.rotation")
            CATransaction.commit()
        }
        // Twinkle only after the rotor clock runs, so child animations never
        // attach to the paused `speed = 0` clock.
        setTwinkling(true)
    }

    private func freezeRotation() {
        guard let startTime = rotationStartTime else { return }
        let layer = coverHost.layer
        let time = layer.convertTime(CACurrentMediaTime(), from: nil)
        let angle: CGFloat
        if layer.animation(forKey: "record.rotation") != nil, let visible = layer.presentation() {
            angle = atan2(visible.transform.m12, visible.transform.m11)
        } else {
            angle = rotationStartAngle + CGFloat((time - startTime) / Self.rotationDuration) * .pi * 2
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // The held pose belongs to the model, so animation removal cannot expose zero.
        layer.speed = 0
        layer.timeOffset = time
        layer.transform = CATransform3DMakeRotation(angle, 0, 0, 1)
        layer.removeAnimation(forKey: "record.rotation")
        CATransaction.commit()
        rotationStartTime = nil
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let scale = traitCollection.displayScale
        let scaleChanged = lastDisplayScale != scale
        let needsMask = bounds.width > 0 && bounds.height > 0 && sheenMask.contents == nil
        guard lastLayoutSize != bounds.size || lastShadowRadius != outerShadow.shadowRadius ||
              scaleChanged || needsMask else { return }
        lastLayoutSize = bounds.size
        lastShadowRadius = outerShadow.shadowRadius
        lastDisplayScale = scale
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // A rotating view's frame is undefined; keep its untransformed geometry fixed.
        coverHost.bounds = CGRect(origin: .zero, size: bounds.size)
        coverHost.center = CGPoint(x: bounds.midX, y: bounds.midY)
        sheen.frame = bounds
        glintsLayer.frame = coverHost.bounds
        glintsMask.frame = coverHost.bounds
        for (index, glint) in stars.enumerated() {
            let star = glint.layer
            let angle = CGFloat(index) * 2.399963 + 0.45
            let radius = bounds.width * (0.318 + CGFloat((index * 47) % 148) / 1000)
            let size = bounds.width * (0.017 + CGFloat(index % 4) * 0.003)
            star.bounds = CGRect(x: 0, y: 0, width: size, height: size)
            star.position = CGPoint(x: bounds.midX + cos(angle) * radius, y: bounds.midY + sin(angle) * radius)
            glint.halo.frame = star.bounds.insetBy(dx: -size * 0.45, dy: -size * 0.45)
            let shape = glint.shape
            shape.frame = star.bounds
            let points: [CGPoint] = [
                CGPoint(x: 0.5, y: 0), CGPoint(x: 0.61, y: 0.39),
                CGPoint(x: 1, y: 0.5), CGPoint(x: 0.61, y: 0.61),
                CGPoint(x: 0.5, y: 1), CGPoint(x: 0.39, y: 0.61),
                CGPoint(x: 0, y: 0.5), CGPoint(x: 0.39, y: 0.39)
            ]
            let path = UIBezierPath()
            path.move(to: CGPoint(x: points[0].x * size, y: points[0].y * size))
            for point in points.dropFirst() { path.addLine(to: CGPoint(x: point.x * size, y: point.y * size)) }
            path.close()
            shape.path = path.cgPath
        }
        let maskChanged = sheenMask.bounds.size != bounds.size || scaleChanged || sheenMask.contents == nil
        sheenMask.frame = bounds
        if maskChanged, bounds.width > 0, bounds.height > 0,
           let maskCG = textures.cachedRingMask(bounds: bounds, scale: traitCollection.displayScale) {
            sheenMask.contents = maskCG
            glintsMask.contents = maskCG
        }
        // CSS outer box-shadow excludes the disc interior, even through transparent covers.
        let shadowPadding = outerShadow.shadowRadius * 3 + abs(outerShadow.shadowOffset.height)
        outerShadow.frame = bounds.insetBy(dx: -shadowPadding, dy: -shadowPadding)
        let discPath = UIBezierPath(ovalIn: outerShadow.bounds.insetBy(dx: shadowPadding, dy: shadowPadding))
        outerShadow.shadowPath = discPath.cgPath
        shadowMask.frame = outerShadow.bounds
        let outside = UIBezierPath(rect: outerShadow.bounds)
        outside.append(discPath)
        shadowMask.path = outside.cgPath
        CATransaction.commit()
    }

    override func draw(_ rect: CGRect) {
        guard let context = UIGraphicsGetCurrentContext(),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return }
        let material = MusicRecordMaterials(colors: theme.palette, dark: theme.dark)
        let ring = UIColor(material.ring)
        let colors = [ring.withAlphaComponent(0), ring, UIColor(material.tone), UIColor(material.mist),
                      UIColor(material.mist).withAlphaComponent(0)].map(\.cgColor)
        guard let gradient = CGGradient(colorsSpace: space, colors: colors as CFArray,
                                        locations: [0.36, 0.41, 0.53, 0.63, 0.71]) else { return }
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        context.saveGState()
        context.addEllipse(in: bounds)
        let coverInset = bounds.width * (1 - 0.548) / 2
        context.addEllipse(in: bounds.insetBy(dx: coverInset, dy: coverInset))
        context.clip(using: .evenOdd)
        context.drawRadialGradient(gradient, startCenter: center, startRadius: 0,
                                   endCenter: center, endRadius: bounds.width / sqrt(2), options: [])
        context.setStrokeColor(UIColor(PageColor(rgba: theme.dark ? 0xcfc6e11c : 0xcfc6e12b)).cgColor)
        context.setLineWidth(1)
        context.strokeEllipse(in: bounds.insetBy(dx: 0.5, dy: 0.5))
        context.restoreGState()
    }
}
#endif
