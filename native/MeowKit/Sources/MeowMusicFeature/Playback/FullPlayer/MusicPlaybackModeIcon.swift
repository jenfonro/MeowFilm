// SPDX-License-Identifier: GPL-3.0-only
// iWebPlus-derived mode and FM scene paths retain Apache-2.0 attribution; see LICENSES/NOTICE.md.
#if os(iOS)
import UIKit

@MainActor
enum MusicPlaybackModeIcon {
    enum Kind: String, CaseIterable {
        case loop = "repeat", single, shuffle, heartbeat, fm, recommendations = "sparkles", `return`
    }
    private struct Shape {
        let path: String
        var width: CGFloat = 0
        var round = true
        var text = ""
        var x: CGFloat = 0
        var baseline: CGFloat = 0
        var size: CGFloat = 0
        var rotation: CGFloat = 0
        var center = CGPoint.zero
    }
    private struct Icon {
        let viewport: CGFloat
        let shapes: [Shape]
        init(_ viewport: CGFloat, _ shapes: [Shape]) {
            self.viewport = viewport
            self.shapes = shapes
        }
    }
    private static func Fill(_ path: String) -> Shape { .init(path: path) }
    private static func Stroke(_ path: String, _ width: CGFloat, _ round: Bool = true) -> Shape {
        .init(path: path, width: width, round: round)
    }
    private static func Text(_ text: String, _ x: CGFloat, _ baseline: CGFloat, _ size: CGFloat,
                             _ rotation: CGFloat = 0, _ cx: CGFloat = 0, _ cy: CGFloat = 0) -> Shape {
        .init(path: "", text: text, x: x, baseline: baseline, size: size, rotation: rotation, center: .init(x: cx, y: cy))
    }
    private static var cache: [String: UIImage] = [:]
    static func image(_ kind: Kind) -> UIImage { render(kind.rawValue, size: 24)! }
    static func sceneImage(code: String, size: CGFloat = 32) -> UIImage? { render(code, size: size) }
    private static func render(_ key: String, size: CGFloat) -> UIImage? {
        let cacheKey = key + ":" + String(Double(size))
        if let image = cache[cacheKey] { return image }
        guard let icon = icons[key] else { return nil }
        let image = UIGraphicsImageRenderer(size: .init(width: size, height: size)).image { renderer in
            let context = renderer.cgContext
            context.scaleBy(x: size / icon.viewport, y: size / icon.viewport)
            context.setFillColor(UIColor.black.cgColor)
            context.setStrokeColor(UIColor.black.cgColor)
            for shape in icon.shapes {
                if !shape.text.isEmpty {
                    context.saveGState()
                    context.translateBy(x: shape.center.x, y: shape.center.y)
                    context.rotate(by: shape.rotation * .pi / 180)
                    context.translateBy(x: -shape.center.x, y: -shape.center.y)
                    let font = UIFont.systemFont(ofSize: shape.size, weight: .regular)
                    let text = shape.text as NSString
                    let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: UIColor.black]
                    text.draw(at: .init(x: shape.x - text.size(withAttributes: attributes).width / 2,
                        y: shape.baseline - font.ascender), withAttributes: attributes)
                    context.restoreGState()
                } else {
                    let path = parse(shape.path)
                    path.lineWidth = shape.width
                    path.lineCapStyle = shape.round ? .round : .butt
                    path.lineJoinStyle = shape.round ? .round : .miter
                    if shape.width > 0 { path.stroke() } else { path.fill() }
                }
            }
        }.withRenderingMode(.alwaysTemplate)
        cache[cacheKey] = image
        return image
    }
    private static func parse(_ data: String) -> UIBezierPath {
        let scanner = Scanner(string: data)
        scanner.charactersToBeSkipped = .whitespacesAndNewlines
        let path = UIBezierPath()
        func number() -> CGFloat { CGFloat(scanner.scanDouble()!) }
        func point() -> CGPoint { .init(x: number(), y: number()) }
        while !scanner.isAtEnd {
            let command = scanner.scanCharacters(from: .letters)!.first!
            switch command {
            case "F": path.usesEvenOddFillRule = number() == 0
            case "M": path.move(to: point())
            case "L": path.addLine(to: point())
            case "Q":
                let control = point()
                path.addQuadCurve(to: point(), controlPoint: control)
            case "C":
                let first = point()
                let second = point()
                path.addCurve(to: point(), controlPoint1: first, controlPoint2: second)
            case "A":
                let radii = point()
                let rotation = number() * .pi / 180
                let large = number() != 0
                let sweep = number() != 0
                let end = point()
                let start = path.currentPoint
                let cosine = cos(rotation)
                let sine = sin(rotation)
                let dx = (start.x - end.x) / 2
                let dy = (start.y - end.y) / 2
                let x = cosine * dx + sine * dy
                let y = -sine * dx + cosine * dy
                let scale = max(1, sqrt(x * x / (radii.x * radii.x) + y * y / (radii.y * radii.y)))
                let rx = radii.x * scale
                let ry = radii.y * scale
                let factor = (large == sweep ? CGFloat(-1) : 1) * sqrt(max(0,
                    (rx * rx * ry * ry - rx * rx * y * y - ry * ry * x * x) / (rx * rx * y * y + ry * ry * x * x)))
                let cx = factor * rx * y / ry
                let cy = -factor * ry * x / rx
                let center = CGPoint(x: cosine * cx - sine * cy + (start.x + end.x) / 2,
                    y: sine * cx + cosine * cy + (start.y + end.y) / 2)
                let first = atan2((y - cy) / ry, (x - cx) / rx)
                var delta = atan2((-y - cy) / ry, (-x - cx) / rx) - first
                if sweep && delta < 0 { delta += 2 * .pi }
                if !sweep && delta > 0 { delta -= 2 * .pi }
                let joined = path.cgPath.mutableCopy()!
                joined.addArc(center: .zero, radius: 1, startAngle: first, endAngle: first + delta,
                    clockwise: !sweep, transform: CGAffineTransform(a: cosine * rx, b: sine * rx,
                        c: -sine * ry, d: cosine * ry, tx: center.x, ty: center.y))
                path.cgPath = joined
            case "Z": path.close()
            default: preconditionFailure("Unsupported icon path command")
            }
        }
        return path
    }
    private static let icons: [String: Icon] = {
        let repeatPath = Stroke("M 20.11 14.17 A 8.4 8.4 0 1 1 17.94 6.06", 1.8)
        let repeatArrow = Stroke("M 14.54 6.06 L 17.94 6.06 L 17.94 2.66", 1.8)
        let singleOne = Stroke("M 10.6 9.6 L 12 8.5 L 12 15.5 M 10.4 15.5 L 13.6 15.5", 1.6)
        let fm = Stroke("M 12 12 C 9 7 7 7 5 8 C 1 10 1 14 5 16 C 7 17 9 17 12 12 C 15 7 17 7 19 8 C 23 10 23 14 19 16 C 17 17 15 17 12 12 Z", 1.8, false)

        return [
            "repeat": Icon(24, [repeatPath, repeatArrow]),
            "single": Icon(24, [repeatPath, repeatArrow, singleOne]),
            "shuffle": Icon(24, [ Stroke("M 2 20 L 4 20 C 12 20 12 4 20 4 M 2 4 L 4 4 C 7 4 8.4 6 9.8 8.4 M 14.2 15.6 C 15.6 18 17 20 20 20", 1.6), Fill("F1 M 18 1 L 22 4 L 18 7 Z M 18 17 L 22 20 L 18 23 Z")]),
            "heartbeat": Icon(24, [ Stroke("M 12 6.6 C 13.6 3.8 21 4.2 21 9.6 C 21 14.5 16.2 17.6 12 20.4 C 7.8 17.6 3 14.5 3 9.6 C 3 4.2 10.4 3.8 12 6.6 Z M 2 12 L 7 12 L 9 8 L 13 16 L 15 12 L 22 12", 1.65)]),
            "fm": Icon(24, [fm]),
            "sparkles": Icon(24, [ Fill("F1 M 12 3 Q 13.4 9.6 20 11 Q 13.4 12.4 12 19 Q 10.6 12.4 4 11 Q 10.6 9.6 12 3 Z M 20 1 Q 20.5 3.5 23 4 Q 20.5 4.5 20 7 Q 19.5 4.5 17 4 Q 19.5 3.5 20 1 Z M 4 17 Q 4.7 20.3 8 21 Q 4.7 21.7 4 24 Q 3.3 21.7 0 21 Q 3.3 20.3 4 17 Z")]),
            "return": Icon(24, [Stroke("M 8 4 L 3 9 L 8 14 M 3 9 L 15 9 A 6 6 0 0 1 15 21 L 11 21", 1.8)]),
            "EXERCISE": Icon(32, [ Fill("F1 M 23 5 A 3 3 0 1 0 17 5 A 3 3 0 1 0 23 5 Z"), Stroke("M 19 11 L 15 18 L 20 22 L 22 28 M 14 19 L 10 24 L 5 24 M 19 11 L 12 9 L 7 12 M 19 11 L 23 14 L 28 11", 3.5)]),
            "SLEEP_HELP": Icon(32, [ Fill("F1 M 28 18 A 12 12 0 0 1 14 4 A 12 12 0 1 0 28 18 Z"), Stroke("M 22 4 L 28 4 L 22 11 L 28 11", 2)]),
            "RELAX": Icon(32, [ Fill("F1 M 20 7 A 3 3 0 1 0 14 7 A 3 3 0 1 0 20 7 Z"), Stroke("M 17 13 L 13 20 L 21 19 L 23 14 M 17 13 L 11 14 L 6 8 M 17 13 L 23 10 L 27 4 M 3 10 C 9 23 23 25 29 8 M 13 25 L 11 29 M 22 24 L 23 29", 2.8)]),
            "FOCUS": Icon(32, [ Fill("F1 M 7 6 L 21 9 L 21 29 L 7 26 Q 4 25.5 4 22 L 4 10 Q 4 6 7 6 Z"), Stroke("M 7 6 L 7 4 L 25 7 Q 27 7.3 27 9 L 27 25", 2.5)]),
            "SWEET": Icon(32, [ Stroke("M 13 22 L 5 15 C -1 9 7 3 12 8 L 13 9 L 14 8 C 18 4 24 8 22 13", 2.5), Fill("F1 M 22 28 L 14 20 C 9 15 16 9 20 13 L 22 15 L 24 13 C 28 9 34 15 29 20 Z")]),
            "RHYTHM_BLUES": Icon(32, [ Fill("F1 M 27 8 A 6 6 0 1 0 15 8 A 6 6 0 1 0 27 8 Z"), Stroke("M 16 12 L 7 22 L 11 25 L 22 15 M 9 26 C 6 30 11 31 14 28 L 21 20 Q 25 16 28 19", 2.5)]),
            "GAMES": Icon(32, [ Fill("F0 M 10 7 L 22 7 C 27 7 29 12 30 22 C 31 29 25 30 22 24 L 20 21 L 12 21 L 10 24 C 7 30 1 29 2 22 C 3 12 5 7 10 7 Z M 8 12 L 8 15 L 5 15 L 5 18 L 8 18 L 8 21 L 11 21 L 11 18 L 14 18 L 14 15 L 11 15 L 11 12 Z M 21 12 A 1.5 1.5 0 1 0 21 15 A 1.5 1.5 0 0 0 21 12 Z M 26 17 A 1.5 1.5 0 1 0 26 20 A 1.5 1.5 0 0 0 26 17 Z")]),
            "RAP": Icon(32, [ Stroke("M 7 3 C 8 13 22 15 25 3 M 3 14 L 27 9 L 30 25 L 6 30 Z", 2.5), Text("RICH", 17, 23, 8, -12, 17, 20)]),
            "K_POP": Icon(32, [ Text("한", 16, 26, 28)]),
            "ELECTRONIC": Icon(32, [ Fill("F1 M 4 17 L 10 17 L 10 22 L 4 22 Z M 4 24 L 10 24 L 10 29 L 4 29 Z M 4 10 L 10 10 L 10 15 L 4 15 Z M 13 24 L 19 24 L 19 29 L 13 29 Z M 13 17 L 19 17 L 19 22 L 13 22 Z M 22 24 L 28 24 L 28 29 L 22 29 Z M 22 17 L 28 17 L 28 22 L 22 22 Z M 22 10 L 28 10 L 28 15 L 22 15 Z M 22 3 L 28 3 L 28 8 L 22 8 Z")]),
            "COMMUTE": Icon(32, [ Fill("F0 M 9 3 L 23 3 A 5 5 0 0 1 28 8 L 28 25 A 3 3 0 0 1 25 28 L 25 30 L 21 30 L 21 28 L 11 28 L 11 30 L 7 30 L 7 28 A 3 3 0 0 1 4 25 L 4 8 A 5 5 0 0 1 9 3 Z M 11 5 L 11 7 L 21 7 L 21 5 Z M 7 10 L 7 19 Q 16 22 25 19 L 25 10 Z M 7 23 L 7 25 L 12 25 L 12 23 Z M 20 23 L 20 25 L 25 25 L 25 23 Z")]),
            "ROCK": Icon(32, [ Stroke("M 6 18 L 6 9 A 2 2 0 0 1 10 9 L 10 17 A 2 2 0 0 0 14 17 L 14 14 A 2 2 0 0 0 10 14 M 14 17 A 2 2 0 0 0 18 17 L 18 13 A 2 2 0 0 0 14 13 M 18 15 L 18 4 A 2 2 0 0 1 22 4 L 22 16 M 6 18 C 6 25 9 29 15 29 C 22 29 25 24 27 17 C 28 14 24 12 22 15 L 17 20", 2.3)]),
            "CHINESE": Icon(32, [ Stroke("M 7 3 L 25 3 A 3 3 0 0 1 28 6 L 28 26 A 3 3 0 0 1 25 29 L 7 29 A 3 3 0 0 1 4 26 L 4 6 A 3 3 0 0 1 7 3 Z", 2), Text("中", 16, 24, 23)]),
            "ENGLISH": Icon(32, [ Text("En", 16, 26, 25)]),
            "YUEYU": Icon(32, [ Text("勁", 16, 26, 28)]),
            "MANYAO": Icon(32, [ Text("DJ", 16, 26, 27)]),
            "JINGDIAN": Icon(32, [ Fill("F0 M 5 5 L 27 5 A 3 3 0 0 1 30 8 L 30 25 A 3 3 0 0 1 27 28 L 5 28 A 3 3 0 0 1 2 25 L 2 8 A 3 3 0 0 1 5 5 Z M 10 11 A 5 5 0 1 0 10 21 L 22 21 A 5 5 0 1 0 22 11 Z"), Fill("F1 M 12.5 16 A 2.5 2.5 0 1 0 7.5 16 A 2.5 2.5 0 1 0 12.5 16 Z"), Fill("F1 M 24.5 16 A 2.5 2.5 0 1 0 19.5 16 A 2.5 2.5 0 1 0 24.5 16 Z")]),
            "LIGHT": Icon(32, [ Fill("F1 M 28 3 C 9 3 3 11 7 21 L 22 9 L 10 24 C 21 26 27 17 28 3 Z"), Stroke("M 5 29 C 8 21 14 15 22 9", 2.2)]),
            "GUOFENG": Icon(32, [ Fill("F0 M 2 14 Q 16 -4 30 14 L 16 27 Z M 9 15 L 14 23 L 11 13 Z M 15 11 L 15 23 L 17 23 L 17 11 Z M 23 13 L 18 23 L 25 15 Z")]),
            "FOLK": Icon(32, [ Fill("F0 M 13 13 C 9 8 3 12 5 16 C 0 18 1 24 5 27 C 10 31 16 28 17 24 C 22 25 25 19 20 16 L 27 9 L 24 6 Z M 12 16 A 3 3 0 1 0 12 22 A 3 3 0 0 0 12 16 Z"), Fill("F1 M 24 6 L 28 2 L 30 4 L 26 8 Z")]),
            "ACG": Icon(32, [ Fill("F1 M 2 28 L 12 4 L 22 4 L 27 13 L 21 13 L 18 8 L 15 8 L 8 28 Z"), Stroke("M 22 17 L 15 17 L 11 28 L 18 28 M 27 17 L 23 17 L 21 28 L 29 28 L 27 22 L 24 22", 2.4)]),
            "GUDIAN": Icon(32, [ Fill("F0 M 5 15 L 27 15 A 3 3 0 0 1 30 18 L 30 23 L 2 23 L 2 18 A 3 3 0 0 1 5 15 Z M 5 18 L 5 20 L 27 20 L 27 18 Z"), Stroke("M 4 15 L 23 3 M 20 5 L 26 15 M 7 24 L 7 29 M 24 24 L 24 29", 2.7)]),
            "JAZZ": Icon(32, [ Fill("F1 M 24 3 C 19 1 16 4 16 10 L 16 21 A 3 3 0 0 1 10 21 L 10 14 L 2 14 L 5 24 C 7 32 21 32 22 22 L 22 10 C 22 8 24 8 25 9 L 25 12 L 29 12 L 29 8 C 29 6 27 3 24 3 Z")]),
            "JAPANESE": Icon(32, [ Fill("F1 M 16 13 C 9 7 13 0 16 5 C 19 0 23 7 16 13 Z M 19 15 C 22 6 30 8 26 12 C 32 13 26 20 19 15 Z M 18 19 C 27 19 27 28 23 25 C 24 31 16 28 18 19 Z M 14 19 C 16 28 8 31 9 25 C 5 28 5 19 14 19 Z M 13 15 C 6 20 0 13 6 12 C 2 8 10 6 13 15 Z"), Fill("F1 M 17.5 16 A 1.5 1.5 0 1 0 14.5 16 A 1.5 1.5 0 1 0 17.5 16 Z")]),
            "GLOBAL": Icon(32, [ Stroke("M 28 16 A 12 12 0 1 0 4 16 A 12 12 0 1 0 28 16 Z", 2.5), Fill("F1 M 9 6 L 15 4 L 16 9 L 11 12 L 12 17 L 6 15 L 5 11 Z M 17 14 L 24 15 L 27 20 L 21 27 L 18 24 L 18 20 L 14 18 Z")]),
            "FRANCH": Icon(32, [ Fill("F0 M 15 2 L 17 2 L 18 11 L 21 19 L 30 30 L 23 30 L 19 24 L 13 24 L 9 30 L 2 30 L 11 19 L 14 11 Z M 16 11 L 14 18 L 18 18 Z M 13 20 L 12 22 L 20 22 L 19 20 Z"), Stroke("M 10 19 L 22 19 M 13 11 L 19 11", 1.8)]),
            "BLUE": Icon(32, [ Fill("F0 M 7 5 L 25 5 L 30 14 L 30 25 L 2 25 L 2 14 Z M 8 8 L 5 14 L 27 14 L 24 8 Z M 5 17 L 5 22 L 8 22 L 8 17 Z M 10 17 L 10 22 L 13 22 L 13 17 Z M 15 17 L 15 22 L 18 22 L 18 17 Z M 20 17 L 20 22 L 23 22 L 23 17 Z M 25 17 L 25 22 L 27 22 L 27 17 Z")]),
            "DANCE": Icon(32, [ Fill("F1 M 21 5 A 3 3 0 1 0 15 5 A 3 3 0 1 0 21 5 Z"), Stroke("M 17 11 L 14 18 M 17 11 L 10 13 L 6 9 M 17 11 L 24 6 L 26 2 M 15 24 L 13 30 M 18 24 L 22 28", 2.8), Fill("F1 M 14 16 L 23 23 C 18 27 12 26 8 22 Z")]),
            "LATIN": Icon(32, [ Fill("F1 M 12 3 L 5 22 L 25 22 L 25 19 L 10 19 L 16 3 Z"), Text("ATIN", 16, 30, 8)]),
            "PUNK": Icon(32, [ Fill("F0 M 3 17 L 17 10 L 20 13 L 27 3 L 30 5 L 21 15 L 17 30 L 12 20 Z M 13 15 L 18 20 L 20 15 L 17 12 Z")]),
            "COUNTRY": Icon(32, [ Fill("F0 M 2 13 L 13 3 L 24 13 L 21 13 L 21 29 L 5 29 L 5 13 Z M 10 19 L 10 29 L 16 29 L 16 19 Z"), Fill("F1 M 27 9 L 23 17 L 25 17 L 22 24 L 26 24 L 26 29 L 28 29 L 28 24 L 31 24 L 28 17 L 30 17 Z"), Stroke("M 2 29 L 30 29", 2)]),
            "YINGSHI": Icon(32, [ Fill("F0 M 3 14 L 29 14 L 29 27 A 2 2 0 0 1 27 29 L 5 29 A 2 2 0 0 1 3 27 Z M 13 17 L 13 25 L 20 21 Z"), Fill("F1 M 3 6 L 8 5 L 13 11 L 5 13 Z M 11 4 L 16 3 L 21 9 L 16 10 Z M 19 3 L 27 2 L 29 8 L 24 9 Z")]),
        ]
    }()
}
#endif
