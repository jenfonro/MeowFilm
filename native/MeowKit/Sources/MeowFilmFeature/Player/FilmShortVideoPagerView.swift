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

    func mount(previous: PlaybackVideoLease.WarmSlot?, next: PlaybackVideoLease.WarmSlot?) {
        mount(previous?.output.presentationViewObject as? UIView, in: previousSlot)
        mount(next?.output.presentationViewObject as? UIView, in: nextSlot)
    }

    private func mount(_ view: UIView?, in container: UIView) {
        guard let view else {
            container.subviews.forEach { $0.removeFromSuperview() }
            return
        }
        guard view.superview !== container else { return }
        view.removeFromSuperview()
        container.addSubview(view)
        view.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            view.topAnchor.constraint(equalTo: container.topAnchor),
            view.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let height = bounds.height
        previousSlot.frame = CGRect(x: 0, y: -height, width: bounds.width, height: height)
        currentSlot.frame = bounds
        nextSlot.frame = CGRect(x: 0, y: height, width: bounds.width, height: height)
    }

    func follow(_ dy: CGFloat) {
        let available = dy > 0 ? canPrevious : canNext
        let offset = available ? dy : dy * 0.25
        transform = CGAffineTransform(translationX: 0, y: offset)
    }

    func settle(forward: Bool?, completion: @escaping () -> Void) {
        let height = bounds.height
        let target: CGFloat
        if let forward {
            target = forward ? -height : height
        } else { target = 0 }
        UIView.animate(withDuration: 0.26, delay: 0,
                       usingSpringWithDamping: 0.92, initialSpringVelocity: 0,
                       options: [.beginFromCurrentState, .allowUserInteraction]) {
            self.transform = CGAffineTransform(translationX: 0, y: target)
        } completion: { _ in
            self.transform = .identity
            completion()
        }
    }
}
#endif
