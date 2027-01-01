#if os(iOS)
import Foundation
import UIKit
import Vision

@MainActor
final class FilmEpisodeFocalCache {
    private var values: [URL: CGFloat] = [:]
    private var order: [URL] = []
    private var tasks: [URL: Task<CGFloat, Never>] = [:]
    private let capacity = 128

    func cachedFocalY(for url: URL) -> CGFloat? { values[url] }

    func focalY(for url: URL, image: UIImage) async -> CGFloat {
        if let value = values[url] {
            order.removeAll { $0 == url }
            order.append(url)
            return value
        }
        if let task = tasks[url] { return await task.value }
        guard let cgImage = image.cgImage else { return 0.38 }
        let task = Task.detached(priority: .utility) { Self.detect(cgImage) }
        tasks[url] = task
        let value = await task.value
        guard !task.isCancelled else { return value }
        tasks[url] = nil
        values[url] = value
        order.removeAll { $0 == url }
        order.append(url)
        while order.count > capacity { values[order.removeFirst()] = nil }
        return value
    }

    func clear() {
        tasks.values.forEach { $0.cancel() }
        tasks.removeAll()
        values.removeAll()
        order.removeAll()
    }

    nonisolated private static func detect(_ cgImage: CGImage) -> CGFloat {
        let face = VNDetectFaceRectanglesRequest()
        try? VNImageRequestHandler(cgImage: cgImage).perform([face])
        if let box = face.results?.max(by: { $0.boundingBox.width < $1.boundingBox.width })?.boundingBox {
            return min(0.50, max(0.12, 1 - box.midY - 0.06))
        }
        let attention = VNGenerateAttentionBasedSaliencyImageRequest()
        try? VNImageRequestHandler(cgImage: cgImage).perform([attention])
        if let box = attention.results?.first?.salientObjects?.max(by: { $0.confidence < $1.confidence })?.boundingBox {
            return min(0.50, max(0.12, 1 - box.midY))
        }
        return gradientFocalY(cgImage)
    }

    nonisolated private static func gradientFocalY(_ image: CGImage) -> CGFloat {
        let width = 48
        let height = 72
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        pixels.withUnsafeMutableBytes { bytes in
            guard let context = CGContext(data: bytes.baseAddress, width: width, height: height,
                                          bitsPerComponent: 8, bytesPerRow: width * 4,
                                          space: colorSpace,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
            context.interpolationQuality = .low
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        var weightedY: CGFloat = 0
        var total: CGFloat = 0
        for y in 0..<Int(Double(height) * 0.8) {
            for x in 0..<width {
                let i = (y * width + x) * 4
                let right = (y * width + min(width - 1, x + 1)) * 4
                let below = (min(height - 1, y + 1) * width + x) * 4
                let luminance = CGFloat(pixels[i]) * 0.2126 + CGFloat(pixels[i + 1]) * 0.7152 + CGFloat(pixels[i + 2]) * 0.0722
                let rightLuminance = CGFloat(pixels[right]) * 0.2126 + CGFloat(pixels[right + 1]) * 0.7152 + CGFloat(pixels[right + 2]) * 0.0722
                let belowLuminance = CGFloat(pixels[below]) * 0.2126 + CGFloat(pixels[below + 1]) * 0.7152 + CGFloat(pixels[below + 2]) * 0.0722
                let energy = abs(luminance - rightLuminance) + abs(luminance - belowLuminance) + 0.01
                total += energy
                weightedY += ((CGFloat(y) + 0.5) / CGFloat(height)) * energy
            }
        }
        return min(0.50, max(0.12, weightedY / total))
    }
}
#endif
