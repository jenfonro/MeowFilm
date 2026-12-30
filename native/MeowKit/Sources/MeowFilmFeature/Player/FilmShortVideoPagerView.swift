#if os(iOS)
import UIKit
import MeowPlayback

/// Three vertically arranged presentation slots for short-video navigation.
/// Playback ownership remains in FilmPlaybackMedia; this view only animates the
/// already-owned display surface and keeps the adjacent presentation positions.
@MainActor
final class FilmShortVideoPagerView: UIView {
    let previousSlot = UIView()
    let currentSlot = UIView()
    let nextSlot = UIView()
    private(set) var canPrevious = false
    private(set) var canNext = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        for slot in [previousSlot, currentSlot, nextSlot] {
            slot.backgroundColor = .black
            addSubview(slot)
        }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func install(_ view: UIView) {
        guard view.superview !== currentSlot else { return }
        view.removeFromSuperview()
        currentSlot.addSubview(view)
        view.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: currentSlot.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: currentSlot.trailingAnchor),
            view.topAnchor.constraint(equalTo: currentSlot.topAnchor),
            view.bottomAnchor.constraint(equalTo: currentSlot.bottomAnchor),
        ])
    }

    func setNeighbors(previous: Bool, next: Bool) {
        canPrevious = previous; canNext = next
    }

    func mount(_ view: UIView, direction: Int) {
        let container = direction > 0 ? nextSlot : previousSlot
        guard view.superview !== container else { return }
        view.translatesAutoresizingMaskIntoConstraints = true
        view.frame = container.bounds
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        container.addSubview(view)
        view.layoutIfNeeded()
    }

    private var settlement: UUID?
    private(set) var heldSettlement: UUID?
    var isSettling: Bool { settlement != nil || heldSettlement != nil }

    func resetSettledTransform() {
        settlement = nil
        heldSettlement = nil
        layer.removeAllAnimations()
        transform = .identity
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let height = bounds.height
        previousSlot.frame = CGRect(x: 0, y: -height, width: bounds.width, height: height)
        currentSlot.frame = bounds
        nextSlot.frame = CGRect(x: 0, y: height, width: bounds.width, height: height)
    }

    func follow(_ dy: CGFloat) {
        if isSettling { resetSettledTransform() }
        let available = dy > 0 ? canPrevious : canNext
        let offset = available ? dy : dy * 0.25
        transform = CGAffineTransform(translationX: 0, y: offset)
    }

    func settle(forward: Bool?, holdAtTarget: Bool = false, completion: @escaping () -> Void) {
        let height = bounds.height
        let target: CGFloat
        if let forward {
            target = forward ? -height : height
        } else { target = 0 }
        let token = UUID()
        settlement = token
        UIView.animate(withDuration: 0.26, delay: 0,
                       usingSpringWithDamping: 0.92, initialSpringVelocity: 0,
                       options: [.beginFromCurrentState, .allowUserInteraction]) {
            self.transform = CGAffineTransform(translationX: 0, y: target)
        } completion: { finished in
            guard self.settlement == token else { return }
            self.settlement = nil
            guard finished else { self.resetSettledTransform(); return }
            self.heldSettlement = holdAtTarget && forward != nil ? token : nil
            if self.heldSettlement == nil { self.transform = .identity }
            completion()
        }
    }
}
#endif
