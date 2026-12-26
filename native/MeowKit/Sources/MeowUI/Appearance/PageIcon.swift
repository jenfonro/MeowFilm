// SPDX-License-Identifier: GPL-3.0-only
#if os(iOS)
import UIKit

/// Reference-stable geometry rendered once as a native template image.
@MainActor
public enum PageIcon {
    public enum Kind: Hashable, Sendable {
        case home, channels, film, novel, person, menu, search, plus, append, more, play, pause, queue, down
        case previous, next
        case heart, translation, image, remove, reorder, multiSelect, selection, selectionChecked
        case back, close, list, grid, settings
        case sort, folder, edit, refresh, episodes, shortVideo, shortVideoExit
    }
    public enum SystemSymbol: String, Sendable {
        case speakerSlashFill = "speaker.slash.fill", speakerWave2Fill = "speaker.wave.2.fill", scope, doc, link
        case arrowClockwise = "arrow.clockwise", chevronRight = "chevron.right", chevronForward = "chevron.forward"
        case chevronUpChevronDown = "chevron.up.chevron.down", checkmark
        case textLineFirstArrowtriangleForward = "text.line.first.and.arrowtriangle.forward"
        case sliderHorizontal3 = "slider.horizontal.3", musicNoteList = "music.note.list"
        case checkmarkCircleFill = "checkmark.circle.fill", circle
        case checkmarkSquareFill = "checkmark.square.fill", square, arrowUp = "arrow.up", arrowDown = "arrow.down", lock
        case lockFill = "lock.fill", lockOpen = "lock.open", bookClosed = "book.closed", externaldrive
        case arrowUturnBackward = "arrow.uturn.backward", infoCircle = "info.circle"
        case rectanglePortraitRotate = "rectangle.portrait.rotate", backwardEndFill = "backward.end.fill"
        case forwardEndFill = "forward.end.fill", pip
        case bookmark, bookmarkFill = "bookmark.fill", safari
        case arrowTriangle2Circlepath = "arrow.triangle.2.circlepath", moon, sunMax = "sun.max", textformatSize = "textformat.size"
        case personCropCircle = "person.crop.circle", musicNote = "music.note", musicNoteHouse = "music.note.house"
        case speakerSlash = "speaker.slash", magnifyingglass, playCircle = "play.circle", textAlignLeft = "text.alignleft"
        case waveform, headphones
    }
    public static func system(_ symbol: SystemSymbol, pointSize: CGFloat = 18, weight: UIImage.SymbolWeight = .regular) -> UIImage {
        UIImage(systemName: symbol.rawValue, withConfiguration: UIImage.SymbolConfiguration(pointSize: pointSize, weight: weight))!
    }
    private struct CacheKey: Hashable {
        let kind: Kind
        let filled: Bool
        let sizeCentis: Int
    }
    private static var cache: [CacheKey: UIImage] = [:]

    public static func image(_ kind: Kind, filled: Bool = false, size: CGFloat) -> UIImage {
        let key = CacheKey(kind: kind, filled: filled, sizeCentis: Int((size * 100).rounded()))
        if let cached = cache[key] { return cached }
        let rendered = UIGraphicsImageRenderer(size: CGSize(width: size, height: size)).image { renderer in
            let context = renderer.cgContext
            context.scaleBy(x: size / 24, y: size / 24)
            context.setFillColor(UIColor.black.cgColor)
            context.setStrokeColor(UIColor.black.cgColor)
            context.setLineCap(.round)
            context.setLineJoin(.round)
            context.setLineWidth(strokeWidth(kind))
            let path = shape(kind)
            switch kind {
            case .play:
                context.addPath(path); context.fillPath()
                context.setAlpha(0.2); context.setLineWidth(0.55); context.addPath(path); context.strokePath()
            case .pause, .more:
                context.addPath(path); context.fillPath()
            default:
                let solid = kind == .previous || kind == .next || kind == .heart && filled
                if solid || filled {
                    context.setAlpha(solid ? 1 : 0.12)
                    context.addPath(kind == .selectionChecked ? shape(.selection) : path)
                    context.fillPath()
                    context.setAlpha(1)
                }
                context.addPath(path); context.strokePath()
                if kind == .queue {
                    let marker = CGMutablePath()
                    marker.move(to: CGPoint(x: 2, y: 4))
                    marker.addLine(to: CGPoint(x: 5, y: 6))
                    marker.addLine(to: CGPoint(x: 2, y: 8)); marker.closeSubpath()
                    context.addPath(marker); context.fillPath()
                }
            }
        }.withRenderingMode(.alwaysTemplate)
        cache[key] = rendered
        return rendered
    }
    private static func strokeWidth(_ kind: Kind) -> CGFloat {
        switch kind {
        case .previous, .next: 2
        case .down: 1.75
        case .translation, .image: 1.6
        default: 1.7
        }
    }
    private static func shape(_ kind: Kind) -> CGPath {
        let p = CGMutablePath()
        func line(_ points: [(CGFloat, CGFloat)], close: Bool = false) {
            guard let first = points.first else { return }
            p.move(to: .init(x: first.0, y: first.1))
            for point in points.dropFirst() { p.addLine(to: .init(x: point.0, y: point.1)) }
            if close { p.closeSubpath() }
        }
        switch kind {
        case .home: line([(3,10),(12,3),(21,10),(21,21),(15,21),(15,14),(9,14),(9,21),(3,21)], close: true)
        case .channels, .grid:
            for x in [3.0, 14.0] { for y in [3.0, 14.0] {
                p.addRoundedRect(in: .init(x: x, y: y, width: 7, height: 7), cornerSize: .init(width: 2, height: 2))
            } }
        case .list:
            for y in [4.0, 14.0] {
                p.addRoundedRect(in: .init(x: 3, y: y, width: 6, height: 6),
                                 cornerSize: .init(width: 1, height: 1))
                line([(12, y + 1), (21, y + 1)])
                line([(12, y + 5), (19, y + 5)])
            }
        case .film:
            p.addRoundedRect(in: .init(x: 3, y: 3, width: 18, height: 18), cornerSize: .init(width: 2, height: 2))
            line([(7,3),(7,21)]); line([(17,3),(17,21)])
            for y in [8.0, 16.0] { line([(3,y),(7,y)]); line([(17,y),(21,y)]) }
            line([(7,12),(17,12)])
        case .novel:
            p.addRoundedRect(in: .init(x: 4, y: 3, width: 16, height: 18), cornerSize: .init(width: 2, height: 2))
            line([(8,3),(8,21)])
            line([(11,8),(17,8)])
            line([(11,12),(17,12)])
        case .person:
            p.addEllipse(in: .init(x: 8, y: 3, width: 8, height: 8))
            p.move(to: .init(x: 4, y: 22)); p.addLine(to: .init(x: 4, y: 19))
            p.addCurve(to: .init(x: 20, y: 19), control1: .init(x: 4, y: 8.33), control2: .init(x: 20, y: 8.33))
            p.addLine(to: .init(x: 20, y: 22))
        case .menu:
            for y in [6.0,12.0,18.0] { line([(4,y),(20,y)]) }
        case .search:
            p.addEllipse(in: .init(x: 3, y: 3, width: 15, height: 15)); line([(16,16),(21,21)])
        case .plus: line([(12,4),(12,20)]); line([(4,12),(20,12)])
        case .append:
            line([(4,3),(17,11),(4,19)], close: true); line([(18,15),(18,22)]); line([(15,18.5),(21,18.5)])
        case .more:
            for y in [4.5,12.0,19.5] { p.addEllipse(in: .init(x: 10.5, y: y - 1.5, width: 3, height: 3)) }
        case .play:
            p.move(to: .init(x: 6.5, y: 4.5)); p.addLine(to: .init(x: 19.5, y: 12)); p.addLine(to: .init(x: 6.5, y: 19.5)); p.closeSubpath()
        case .pause:
            p.addRoundedRect(in: .init(x: 6, y: 4.5, width: 4, height: 15), cornerSize: .init(width: 1, height: 1)); p.addRoundedRect(in: .init(x: 14, y: 4.5, width: 4, height: 15), cornerSize: .init(width: 1, height: 1))
        case .queue:
            for y in [6.0,12.0,18.0] { line([(8,y),(21,y)]) }
            line([(2,4),(5,6),(2,8)], close: true)
        case .down: line([(5.5,9),(12,15.5),(18.5,9)])
        case .sort:
            line([(7,4),(7,20)]); line([(4,7),(7,4),(10,7)])
            line([(17,20),(17,4)]); line([(14,17),(17,20),(20,17)])
        case .folder:
            p.move(to: .init(x: 3, y: 7))
            p.addQuadCurve(to: .init(x: 5, y: 5), control: .init(x: 3, y: 5))
            p.addLine(to: .init(x: 9.5, y: 5))
            p.addLine(to: .init(x: 11.5, y: 7))
            p.addLine(to: .init(x: 19, y: 7))
            p.addQuadCurve(to: .init(x: 21, y: 9), control: .init(x: 21, y: 7))
            p.addLine(to: .init(x: 21, y: 17))
            p.addQuadCurve(to: .init(x: 19, y: 19), control: .init(x: 21, y: 19))
            p.addLine(to: .init(x: 5, y: 19))
            p.addQuadCurve(to: .init(x: 3, y: 17), control: .init(x: 3, y: 19))
            p.closeSubpath()
        case .edit:
            line([(5,19),(6,15),(17,4),(20,7),(9,18),(5,19)], close: true); line([(15,6),(18,9)])
        case .refresh:
            p.addArc(center: .init(x: 12, y: 12), radius: 8, startAngle: .pi * 0.1, endAngle: .pi * 1.75, clockwise: false)
            let tip = p.currentPoint
            line([(tip.x - 4.5, tip.y), (tip.x, tip.y), (tip.x, tip.y - 4.5)])
        case .episodes:
            for y: CGFloat in [6.0, 12.0, 18.0] {
                line([(4.2, y), (5.0, y)])
                line([(9.2, y), (19.8, y)])
            }
        case .shortVideo:
            p.addRoundedRect(in: CGRect(x: 6, y: 3, width: 12, height: 18), cornerWidth: 2.5, cornerHeight: 2.5)
            line([(10.2, 9.2), (14.8, 12.0), (10.2, 14.8)], close: true)
        case .shortVideoExit:
            p.addRoundedRect(in: CGRect(x: 3, y: 6, width: 18, height: 12), cornerWidth: 2.2, cornerHeight: 2.2)
            line([(6.5, 12.5), (6.5, 9.5), (9.5, 9.5)])
            line([(14.5, 14.5), (17.5, 14.5), (17.5, 11.5)])
        case .previous: line([(19,20),(9,12),(19,4)], close: true); line([(5,19),(5,5)])
        case .next: line([(5,4),(15,12),(5,20)], close: true); line([(19,5),(19,19)])
        case .heart:
            // Symmetric four-segment cubic heart: round lobes and curved lower flanks.
            p.move(to: .init(x: 12, y: 6.6))
            p.addCurve(to: .init(x: 21, y: 9.6), control1: .init(x: 13.6, y: 3.8), control2: .init(x: 21, y: 4.2))
            p.addCurve(to: .init(x: 12, y: 20.4), control1: .init(x: 21, y: 14.5), control2: .init(x: 16.2, y: 17.6))
            p.addCurve(to: .init(x: 3, y: 9.6), control1: .init(x: 7.8, y: 17.6), control2: .init(x: 3, y: 14.5))
            p.addCurve(to: .init(x: 12, y: 6.6), control1: .init(x: 3, y: 4.2), control2: .init(x: 10.4, y: 3.8))
            p.closeSubpath()
        case .translation:
            line([(3,5),(15,5)]); line([(9,3),(9,5)])
            p.move(to: .init(x: 12, y: 5))
            p.addCurve(to: .init(x: 3, y: 16), control1: .init(x: 11, y: 11), control2: .init(x: 8, y: 14))
            p.move(to: .init(x: 5, y: 8))
            p.addCurve(to: .init(x: 12, y: 16), control1: .init(x: 6, y: 12), control2: .init(x: 9, y: 14))
            line([(13,21),(17,10),(21,21)]); line([(14.5,17),(19.5,17)])
        case .image:
            p.addRoundedRect(in: .init(x: 3, y: 3, width: 18, height: 18), cornerSize: .init(width: 5, height: 5))
            p.addEllipse(in: .init(x: 6.5, y: 6.5, width: 3, height: 3))
            line([(3,17),(9,11),(13,15),(16,12),(21,17)])
        case .remove:
            line([(4,7),(20,7)]); line([(9,3),(15,3)])
            line([(6,7),(7,21),(17,21),(18,7)])
            line([(10,11),(10,17)]); line([(14,11),(14,17)])
        case .reorder:
            for y in [7.0, 12.0, 17.0] { line([(5,y),(19,y)]) }
        case .selection:
            p.addEllipse(in: .init(x: 3, y: 3, width: 18, height: 18))
        case .selectionChecked:
            p.addEllipse(in: .init(x: 3, y: 3, width: 18, height: 18))
            line([(7.2, 12.2), (10.5, 15.5), (17.2, 8.8)])
        case .multiSelect:
            line([(3,6),(5,8),(8,4)])
            line([(11,6),(21,6)])
            line([(3,12),(21,12)])
            line([(3,18),(21,18)])
        case .back:
            line([(15,5),(8,12),(15,19)])
        case .close:
            line([(6,6),(18,18)]); line([(18,6),(6,18)])
        case .settings:
            // Clean 6-tooth gear outline on the 24x24 grid matching desktop Settings (U+E713).
            p.addEllipse(in: .init(x: 8.9, y: 8.9, width: 6.2, height: 6.2))
            let outerR: CGFloat = 9.4
            let innerR: CGFloat = 6.9
            let teeth = 6
            let step = CGFloat.pi * 2 / CGFloat(teeth)
            let rootHalf: CGFloat = 15.5 * .pi / 180
            let tipHalf: CGFloat = 10.5 * .pi / 180
            let center = CGPoint(x: 12, y: 12)
            for i in 0..<teeth {
                let base = -CGFloat.pi / 2 + CGFloat(i) * step
                let nextBase = base + step
                let pt0 = CGPoint(x: 12 + cos(base - rootHalf) * innerR, y: 12 + sin(base - rootHalf) * innerR)
                let pt1 = CGPoint(x: 12 + cos(base - tipHalf) * outerR, y: 12 + sin(base - tipHalf) * outerR)
                let pt2 = CGPoint(x: 12 + cos(base + tipHalf) * outerR, y: 12 + sin(base + tipHalf) * outerR)
                let pt3 = CGPoint(x: 12 + cos(base + rootHalf) * innerR, y: 12 + sin(base + rootHalf) * innerR)
                if i == 0 { p.move(to: pt0) } else { p.addLine(to: pt0) }
                p.addLine(to: pt1)
                p.addLine(to: pt2)
                p.addLine(to: pt3)
                p.addArc(center: center, radius: innerR,
                         startAngle: base + rootHalf, endAngle: nextBase - rootHalf, clockwise: false)
            }
            p.closeSubpath()
        }
        return p
    }
}

private extension CGMutablePath {
    func addRoundedRect(in rect: CGRect, cornerSize: CGSize) {
        addRoundedRect(in: rect, cornerWidth: cornerSize.width, cornerHeight: cornerSize.height)
    }
}
#endif
