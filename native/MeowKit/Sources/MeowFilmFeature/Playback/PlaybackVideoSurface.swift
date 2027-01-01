#if os(iOS)
import UIKit
import AVFoundation
import MeowPlayback

/// Presentation only. Inline/fullscreen move this same view; neither creates a
/// player or changes the playback owner. PiP retains the core's display layer.
@MainActor
public final class PlaybackVideoSurface: UIView {
    public enum Aspect: Sendable { case fit, fill, stretch, aspect16x9, aspect4x3 }
    public var aspect: Aspect = .fit { didSet { reapplyGravity() } }
    private var activeView: UIView?
    private var candidateView: UIView?
    private weak var activeOutput: (any PlaybackVideoOutput)?
    private weak var candidateOutput: (any PlaybackVideoOutput)?

    public init() {
        super.init(frame: .zero)
        backgroundColor = .black
        clipsToBounds = true
    }
    public required init?(coder: NSCoder) { super.init(coder: coder) }

    public override func layoutSubviews() {
        super.layoutSubviews()
        activeView?.frame = targetFrame(in: bounds)
        candidateView?.frame = targetFrame(in: bounds)
    }

    public func stage(_ output: any PlaybackVideoOutput) {
        guard let display = output.presentationViewObject as? UIView else { return }
        candidateView?.removeFromSuperview()
        candidateView = display
        candidateOutput = output
        display.alpha = 0
        if let activeView { insertSubview(display, belowSubview: activeView) }
        else { addSubview(display) }
        display.frame = targetFrame(in: bounds)
        output.setVideoGravity(currentGravity)
    }

    public func commit(_ output: any PlaybackVideoOutput) {
        guard let display = output.presentationViewObject as? UIView, candidateView === display else { return }
        let old = activeView
        activeView = display
        candidateView = nil
        activeOutput = candidateOutput
        candidateOutput = nil
        old?.removeFromSuperview()
        display.alpha = 1
        activeOutput?.setVideoGravity(currentGravity)
    }

    public func commitPromoted(_ output: any PlaybackVideoOutput) {
        guard let display = output.presentationViewObject as? UIView else { return }
        activeView?.removeFromSuperview()
        candidateView?.removeFromSuperview()
        candidateView = nil
        candidateOutput = nil
        activeView = display
        activeOutput = output
        display.translatesAutoresizingMaskIntoConstraints = true
        addSubview(display)
        display.frame = targetFrame(in: bounds)
        display.alpha = 1
        applyGravity(to: output)
    }

    public func applyGravity(to output: any PlaybackVideoOutput) {
        output.setVideoGravity(currentGravity)
    }

    public func remove(_ output: any PlaybackVideoOutput) {
        guard let display = output.presentationViewObject as? UIView else { return }
        if candidateView === display { candidateView = nil; candidateOutput = nil }
        if activeView === display { activeView = nil; activeOutput = nil }
        display.removeFromSuperview()
    }

    public func displayRect(in container: CGRect, videoSize: CGSize) -> CGRect {
        let scale: FilmVideoScale
        switch aspect {
        case .fit: scale = .fit
        case .fill: scale = .fill
        case .stretch: scale = .stretch
        case .aspect16x9: scale = .aspect16x9
        case .aspect4x3: scale = .aspect4x3
        }
        return scale.displayRect(in: container, videoSize: videoSize)
    }

    public func targetFrame(in container: CGRect) -> CGRect {
        let scale: FilmVideoScale
        switch aspect { case .fit: scale = .fit; case .fill: scale = .fill; case .stretch: scale = .stretch; case .aspect16x9: scale = .aspect16x9; case .aspect4x3: scale = .aspect4x3 }
        return scale == .aspect16x9 || scale == .aspect4x3 ? scale.displayRect(in: container, videoSize: CGSize(width: 16, height: 9)) : container
    }

    public func reapplyGravity() {
        setNeedsLayout()
        let gravity = currentGravity
        activeOutput?.setVideoGravity(gravity)
        candidateOutput?.setVideoGravity(gravity)
    }

    private var currentGravity: AVLayerVideoGravity {
        switch aspect {
        case .fit: return .resizeAspect
        case .fill: return .resizeAspectFill
        case .stretch, .aspect16x9, .aspect4x3: return .resize
        }
    }
}
#endif
