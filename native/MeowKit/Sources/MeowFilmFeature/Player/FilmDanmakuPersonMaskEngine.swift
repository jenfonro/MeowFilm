#if os(iOS)
import UIKit
import Vision
import CoreImage
import MeowPlayback
import MeowDebug

private actor PersonSegmentation {
    private lazy var context = CIContext(options: [.cacheIntermediates: false])
    private lazy var request: VNGeneratePersonSegmentationRequest = {
        let request = VNGeneratePersonSegmentationRequest()
        request.qualityLevel = .fast
        request.outputPixelFormat = kCVPixelFormatType_OneComponent8
        return request
    }()

    func mask(_ frame: CIImage) throws -> CGImage? {
        try autoreleasepool {
            try Task.checkCancellation()
            let scale = min(1, 384 / max(frame.extent.width, frame.extent.height))
            let input = frame.transformed(by: .init(scaleX: scale, y: scale))
            try VNImageRequestHandler(ciImage: input, options: [:]).perform([request])
            guard !Task.isCancelled, let result = request.results?.first else { return nil }
            let image = CIImage(cvPixelBuffer: result.pixelBuffer, options: [.colorSpace: NSNull()])
                .applyingFilter("CIColorInvert")
                .applyingFilter("CIMaskToAlpha")
            return context.createCGImage(image, from: image.extent)
        }
    }
}

@MainActor
final class FilmDanmakuPersonMaskEngine {
    private var segmentation: PersonSegmentation?
    private var work: Task<Void, Never>?
    private var lastSample: CFTimeInterval = 0
    private let mask = CAShapeLayer()
    private let videoMask = CALayer()
    private var failed = false
    private weak var target: CALayer?

    func sample(output: any PlaybackVideoOutput, target: CALayer, rect: CGRect, time: CFTimeInterval) {
        guard !failed else { return }
        self.target = target
        let bounds = target.bounds
        if mask.frame != bounds || videoMask.frame != rect {
            mask.frame = bounds
            mask.bounds = bounds
            mask.fillRule = .evenOdd
            let border = UIBezierPath(rect: bounds)
            border.append(UIBezierPath(rect: rect))
            mask.path = border.cgPath
            mask.masksToBounds = true
            videoMask.frame = rect
            if videoMask.superlayer == nil { mask.addSublayer(videoMask) }
        }
        guard work == nil, time - lastSample >= 1.0 / 6,
              let image = autoreleasepool(invoking: { output.copyCurrentVideoFrame() }) else { return }
        lastSample = time
        let processor = segmentation ?? PersonSegmentation()
        segmentation = processor
        work = Task { [weak self, weak processor] in
            defer { self?.work = nil }
            guard !Task.isCancelled, let processor else { return }
            do {
                let result = try await processor.mask(image)
                guard !Task.isCancelled, let self else { return }
                self.apply(result)
            } catch {
                guard !Task.isCancelled, let self else { return }
                DebugRuntime.logError(.filmPlayback, sub: "danmaku", event: "mask.failed", error: error)
                self.failed = true
                self.segmentation = nil
                self.apply(nil)
            }
        }
    }

    private func apply(_ image: CGImage?) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        videoMask.contents = image
        target?.mask = image == nil ? nil : mask
        CATransaction.commit()
    }

    func stop() {
        guard target != nil || segmentation != nil || failed else { return }
        // Do not admit another frame until any synchronous Vision call has returned.
        work?.cancel()
        segmentation = nil
        apply(nil)
        target = nil
        failed = false
    }
}
#endif
