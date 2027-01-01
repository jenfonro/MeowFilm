#if os(iOS)
import UIKit
import CoreText
import MeowUI

extension NovelContent {
    var hasImageBlocks: Bool { blocks.contains { $0.type == "image" } }
}

public struct NovelReaderElement {
    public let blockIndex: Int
    public let range: NSRange?
    public let frame: CGRect
    public let imageOffset: CGFloat
    public let imageHeight: CGFloat
    public let inkHeight: CGFloat
    let chapterStart: Double
    let chapterWeight: Double
    let chapterTotal: Double
    let line: CTLine?
    let ascent: CGFloat
}

public struct NovelReaderPage {
    public var elements: [NovelReaderElement]
    public var height: CGFloat

    // Lines, paragraph gaps and images occupy ordered non-overlapping vertical intervals.
    func lowerBound(_ predicate: (NovelReaderElement) -> Bool) -> Int {
        var low = 0, high = elements.count
        while low < high {
            let middle = (low + high) / 2
            if predicate(elements[middle]) { high = middle } else { low = middle + 1 }
        }
        return low
    }
    func slice(_ top: CGFloat, _ bottom: CGFloat) -> ArraySlice<NovelReaderElement> {
        let start = lowerBound { $0.frame.maxY > top }
        let end = lowerBound { $0.frame.minY >= bottom }
        return elements[start..<end]
    }
    var titleHeight: CGFloat {
        let firstBody = lowerBound { $0.blockIndex >= 0 }
        return firstBody == 0 ? 0 : elements[firstBody - 1].frame.maxY
    }
}

public enum NovelReaderLayout {
    public static func pages(content: NovelContent, settings: NovelReadingSettings, size: CGSize,
                             imageSizes: [Int: CGSize] = [:]) -> [NovelReaderPage] {
        let width = max(1, min(size.width - CGFloat(settings.margin) * 2, CGFloat(settings.contentWidth)))
        let left = (size.width - width) / 2
        let height = max(1, size.height)
        let scrolling = settings.mode == .scroll
        let body = font(settings: settings)
        var pages: [NovelReaderPage] = [], elements: [NovelReaderElement] = [], y: CGFloat = 0
        let weights = content.blocks.map { Double($0.type == "image" ? 1 : max(1, ($0.text ?? "").utf16.count)) }
        let total = max(1, weights.reduce(0, +))
        var consumed: Double = 0
        func finish() {
            pages.append(.init(elements: elements, height: scrolling ? max(1, y) : height))
            elements = []; y = 0
        }
        func appendText(_ rawText: String, index: Int, font: UIFont, weight: Double) {
            let isTitle = index == -1
            let nsRaw = rawText as NSString
            let trimmedRange: NSRange
            if isTitle {
                trimmedRange = NSRange(location: 0, length: nsRaw.length)
            } else {
                let ws = CharacterSet.whitespacesAndNewlines
                var loc = 0
                var end = nsRaw.length
                while loc < end, let scalar = Unicode.Scalar(nsRaw.character(at: loc)), ws.contains(scalar) {
                    loc += 1
                }
                while end > loc, let scalar = Unicode.Scalar(nsRaw.character(at: end - 1)), ws.contains(scalar) {
                    end -= 1
                }
                guard end > loc else { return }
                trimmedRange = NSRange(location: loc, length: end - loc)
            }
            let text = isTitle ? rawText : nsRaw.substring(with: trimmedRange)
            let style = NSMutableParagraphStyle()
            style.alignment = isTitle ? .left : .natural
            style.firstLineHeadIndent = isTitle ? 0 : CGFloat(settings.fontSize) * 2
            let value = NSAttributedString(string: text, attributes: [
                .font: font,
                .paragraphStyle: style,
                NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true
            ])
            let setter = CTTypesetterCreateWithAttributedString(value)
            var start = 0
            while start < value.length {
                let indent: CGFloat = (!isTitle && start == 0) ? min(width * 0.5, CGFloat(settings.fontSize) * 2) : 0
                let availableWidth = max(1, width - indent)
                let suggested = CTTypesetterSuggestLineBreak(setter, start, Double(availableWidth))
                let length = suggested > 0 ? suggested : (text as NSString).rangeOfComposedCharacterSequence(at: start).length
                let line = CTTypesetterCreateLine(setter, CFRange(location: start, length: length))
                var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
                CTLineGetTypographicBounds(line, &ascent, &descent, &leading)
                let ink = ceil(max(font.lineHeight, ascent + descent + leading))
                if !scrolling, !elements.isEmpty, y + ink > height { finish() }
                let lineStride = max(ink, ceil(CGFloat(settings.fontSize) * CGFloat(settings.lineSpacing)))
                let gap = start + length == value.length ? (isTitle ? 24 : settings.paragraphSpacing) : 0
                let frame = CGRect(x: left + indent, y: y, width: availableWidth, height: lineStride + CGFloat(gap))
                elements.append(.init(blockIndex: index, range: NSRange(location: trimmedRange.location + start, length: length), frame: frame,
                    imageOffset: 0, imageHeight: 0, inkHeight: ink, chapterStart: consumed, chapterWeight: weight,
                    chapterTotal: total, line: line, ascent: ascent))
                start += length; y = frame.maxY
            }
        }
        if !content.title.isEmpty {
            y = 12
            appendText(content.title, index: -1, font: .systemFont(ofSize: CGFloat(settings.fontSize) + 5), weight: 0)
        }
        for (index, block) in content.blocks.enumerated() {
            let weight = weights[index]
            if block.type == "image" {
                let natural = imageSizes[index] ?? CGSize(width: width, height: width)
                let full = max(1, width * natural.height / max(1, natural.width))
                var offset: CGFloat = 0
                while offset < full {
                    if !scrolling, height - y < 1 { finish() }
                    let part = scrolling ? full : min(full - offset, height - y)
                    elements.append(.init(blockIndex: index, range: nil,
                        frame: CGRect(x: left, y: y, width: width, height: part), imageOffset: offset,
                        imageHeight: full, inkHeight: part, chapterStart: consumed, chapterWeight: weight, chapterTotal: total,
                        line: nil, ascent: 0))
                    y += part; offset += part
                    if !scrolling, offset < full { finish() }
                }
            } else {
                appendText(block.text ?? "", index: index, font: body, weight: weight)
            }
            consumed += weight
        }
        if !elements.isEmpty || pages.isEmpty { finish() }
        return pages
    }
    static func font(settings: NovelReadingSettings) -> UIFont {
        let weights: [UIFont.Weight] = [.ultraLight, .thin, .light, .regular, .medium, .semibold, .bold, .heavy, .black]
        let step = Double(min(900, max(100, settings.fontWeight))) / 100.0 - 1.0
        let lower = Int(step), upper = min(lower + 1, weights.count - 1)
        let value = weights[lower].rawValue + CGFloat(step - Double(lower)) * (weights[upper].rawValue - weights[lower].rawValue)
        guard !settings.fontName.isEmpty, let selected = UIFont(name: settings.fontName, size: settings.fontSize) else {
            return UIFont.systemFont(ofSize: settings.fontSize, weight: .init(rawValue: value))
        }
        let descriptor = UIFontDescriptor(fontAttributes: [.family: selected.familyName,
            .traits: [UIFontDescriptor.TraitKey.weight: value]])
        return UIFont(descriptor: descriptor, size: settings.fontSize)
    }

    public static func page(for anchor: NovelAnchor, pages: [NovelReaderPage]) -> Int {
        if anchor.inTitleZone { return 0 }
        for (index, page) in pages.enumerated() {
            let i = page.lowerBound { follows($0, anchor) }
            if i < page.elements.count { return index }
        }
        return max(0, pages.count - 1)
    }
    private static func follows(_ item: NovelReaderElement, _ anchor: NovelAnchor) -> Bool {
        if item.blockIndex != anchor.blockIndex { return item.blockIndex > anchor.blockIndex }
        if let range = item.range { return NSMaxRange(range) > anchor.utf16Offset }
        return imageY(anchor, item) < item.imageOffset + item.frame.height
    }
    private static func imageY(_ anchor: NovelAnchor, _ item: NovelReaderElement) -> CGFloat {
        CGFloat(min(1, max(0, (anchor.ratio * item.chapterTotal - item.chapterStart) / item.chapterWeight))) * item.imageHeight
    }
    static func anchor(at y: CGFloat, page: NovelReaderPage, chapter: NovelChapter) -> NovelAnchor {
        var anchor = NovelAnchor(chapterUrl: chapter.chapterUrl, chapterTitle: chapter.name, chapterIndex: chapter.index)
        guard !page.elements.isEmpty else { return anchor }
        let index = min(page.elements.count - 1, page.lowerBound { $0.line == nil ? ($0.frame.maxY > y) : ($0.frame.minY + $0.inkHeight * 0.65 > y) })
        let item = page.elements[index]
        if item.blockIndex < 0 {
            anchor.inTitleZone = true
            anchor.sublineRatio = Double(min(1, max(0, y / page.titleHeight)))
            return anchor
        }
        anchor.blockIndex = item.blockIndex
        let local = min(item.frame.height, max(0, y - item.frame.minY))
        anchor.sublineRatio = Double(local / item.frame.height)
        let offset: Double
        if let range = item.range {
            anchor.utf16Offset = range.location
            offset = Double(range.location) + Double(range.length) * anchor.sublineRatio
        } else {
            offset = Double((item.imageOffset + local) / item.imageHeight) * item.chapterWeight
        }
        anchor.ratio = min(1, max(0, (item.chapterStart + offset) / item.chapterTotal))
        return anchor
    }
    static func y(for anchor: NovelAnchor, page: NovelReaderPage) -> CGFloat {
        if anchor.inTitleZone { return page.titleHeight * CGFloat(anchor.sublineRatio) }
        let i = page.lowerBound { follows($0, anchor) }
        guard i < page.elements.count else { return page.height }
        let item = page.elements[i]
        if item.range == nil { return item.frame.minY + imageY(anchor, item) - item.imageOffset }
        return item.frame.minY + item.frame.height * CGFloat(anchor.sublineRatio)
    }
}

struct NovelReaderScrollSection {
    let chapterIndex: Int
    let chapterUrl: String
    let originY: CGFloat
    let height: CGFloat
    let page: NovelReaderPage
    let images: [Int: UIImage]
}

struct NovelReaderRasterSection: @unchecked Sendable {
    let originY: CGFloat
    let height: CGFloat
    let page: NovelReaderPage
    let images: [Int: CGImage]
}

@MainActor
final class NovelReaderTileView: UIView {
    static let tileHeight: CGFloat = 384
    private enum DrawContent {
        case empty
        case single(page: NovelReaderPage, originY: CGFloat, images: [Int: UIImage])
        case sections([NovelReaderScrollSection], originY: CGFloat)
    }
    private let edgeShadow = CAGradientLayer()
    private var content: DrawContent = .empty
    private var ink = UIColor.label

    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = true
        edgeShadow.colors = [UIColor.black.withAlphaComponent(0.18).cgColor, UIColor.clear.cgColor]
        edgeShadow.locations = [0, 1]
        edgeShadow.startPoint = CGPoint(x: 1, y: 0.5)
        edgeShadow.endPoint = CGPoint(x: 0, y: 0.5)
        edgeShadow.opacity = 0
        layer.addSublayer(edgeShadow)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
    override func layoutSubviews() {
        super.layoutSubviews()
        edgeShadow.frame = CGRect(x: bounds.width - 10, y: 0, width: 10, height: bounds.height)
    }
    func setPageShadowVisible(_ visible: Bool) { edgeShadow.opacity = visible ? 1 : 0 }

    func clear() {
        isHidden = true
        layer.contents = nil
        content = .empty
    }
    func configure(page: NovelReaderPage, originY: CGFloat, images: [Int: UIImage], ink: UIColor) {
        layer.contents = nil
        content = .single(page: page, originY: originY, images: images)
        self.ink = ink
        setNeedsDisplay()
    }
    func configure(sections: [NovelReaderScrollSection], originY: CGFloat, ink: UIColor) {
        layer.contents = nil
        content = .sections(sections, originY: originY)
        self.ink = ink
        setNeedsDisplay()
    }
    nonisolated static func rasterize(page: NovelReaderPage, originY: CGFloat, size: CGSize, scale: CGFloat, images: [Int: CGImage], ink: CGColor) -> CGImage? {
        rasterize(sections: [NovelReaderRasterSection(originY: 0, height: page.height, page: page, images: images)],
                  originY: originY, size: size, scale: scale, ink: ink)
    }
    nonisolated static func rasterize(sections: [NovelReaderRasterSection], originY: CGFloat, size: CGSize, scale: CGFloat, ink: CGColor) -> CGImage? {
        let width = max(1, Int((size.width * scale).rounded(.up))), height = max(1, Int((size.height * scale).rounded(.up)))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.scaleBy(x: scale, y: scale)
        context.translateBy(x: 0, y: size.height)
        context.scaleBy(x: 1, y: -1)
        context.setFillColor(ink)
        let sliceTop = originY
        let sliceBottom = originY + size.height
        for section in sections {
            let sectionBottom = section.originY + section.height
            guard sectionBottom > sliceTop && section.originY < sliceBottom else { continue }
            let localTop = max(0, sliceTop - section.originY)
            let localBottom = min(section.height, sliceBottom - section.originY)
            guard localBottom > localTop else { continue }
            context.saveGState()
            context.translateBy(x: 0, y: section.originY - originY)
            for item in section.page.slice(localTop, localBottom) {
                if let line = item.line {
                    context.saveGState()
                    context.translateBy(x: item.frame.minX, y: item.frame.minY + item.ascent)
                    context.scaleBy(x: 1, y: -1)
                    context.textMatrix = .identity; context.textPosition = .zero
                    CTLineDraw(line, context)
                    context.restoreGState()
                } else if let image = section.images[item.blockIndex] {
                    context.saveGState(); context.clip(to: item.frame)
                    context.draw(image, in: CGRect(x: item.frame.minX, y: item.frame.minY - item.imageOffset,
                        width: item.frame.width, height: item.imageHeight))
                    context.restoreGState()
                }
            }
            context.restoreGState()
        }
        return context.makeImage()
    }
    override func draw(_ rect: CGRect) {
        guard let context = UIGraphicsGetCurrentContext() else { return }
        context.setFillColor(ink.cgColor)
        switch content {
        case .empty:
            return
        case .single(let page, let originY, let images):
            context.saveGState()
            context.translateBy(x: 0, y: -originY)
            for item in page.slice(rect.minY + originY, rect.maxY + originY) {
                if let line = item.line {
                    context.saveGState()
                    context.translateBy(x: item.frame.minX, y: item.frame.minY + item.ascent)
                    context.scaleBy(x: 1, y: -1)
                    context.textMatrix = .identity; context.textPosition = .zero
                    CTLineDraw(line, context)
                    context.restoreGState()
                } else if let image = images[item.blockIndex] {
                    context.saveGState(); context.clip(to: item.frame)
                    image.draw(in: CGRect(x: item.frame.minX, y: item.frame.minY - item.imageOffset,
                        width: item.frame.width, height: item.imageHeight))
                    context.restoreGState()
                }
            }
            context.restoreGState()
        case .sections(let sections, let tileOriginY):
            let sliceTop = rect.minY + tileOriginY
            let sliceBottom = rect.maxY + tileOriginY
            for section in sections {
                let sectionBottom = section.originY + section.height
                guard sectionBottom > sliceTop && section.originY < sliceBottom else { continue }
                let localTop = max(0, sliceTop - section.originY)
                let localBottom = min(section.height, sliceBottom - section.originY)
                guard localBottom > localTop else { continue }
                context.saveGState()
                context.translateBy(x: 0, y: section.originY - tileOriginY)
                for item in section.page.slice(localTop, localBottom) {
                    if let line = item.line {
                        context.saveGState()
                        context.translateBy(x: item.frame.minX, y: item.frame.minY + item.ascent)
                        context.scaleBy(x: 1, y: -1)
                        context.textMatrix = .identity; context.textPosition = .zero
                        CTLineDraw(line, context)
                        context.restoreGState()
                    } else if let image = section.images[item.blockIndex] {
                        context.saveGState(); context.clip(to: item.frame)
                        image.draw(in: CGRect(x: item.frame.minX, y: item.frame.minY - item.imageOffset,
                            width: item.frame.width, height: item.imageHeight))
                        context.restoreGState()
                    }
                }
                context.restoreGState()
            }
        }
    }
}

extension PageColor {
    init(novelHex: String) {
        let text = novelHex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        let value = UInt64(text, radix: 16) ?? 0
        self.init(rgb: UInt32(truncatingIfNeeded: value))
    }
}

extension UIColor {
    convenience init(novelHex: String) {
        self.init(PageColor(novelHex: novelHex))
    }
}
#endif
