#if os(iOS)
import UIKit

@MainActor
final class NovelReaderPageSlotView: UIView {
    enum Mode: Equatable {
        case empty
        case page
        case intro
        case loading
    }

    let tileView = NovelReaderTileView()
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let edgeShadow = CAGradientLayer()
    private let edgeLine = CALayer()
    private weak var mountedIntro: NovelReaderIntroView?
    private(set) var mode: Mode = .empty

    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = false
        isUserInteractionEnabled = false

        tileView.isUserInteractionEnabled = false
        tileView.isHidden = true
        addSubview(tileView)

        spinner.hidesWhenStopped = true
        spinner.isUserInteractionEnabled = false
        addSubview(spinner)

        edgeShadow.colors = [UIColor.black.withAlphaComponent(0.22).cgColor, UIColor.clear.cgColor]
        edgeShadow.locations = [0, 1]
        edgeShadow.startPoint = CGPoint(x: 0, y: 0.5)
        edgeShadow.endPoint = CGPoint(x: 1, y: 0.5)
        edgeShadow.opacity = 0
        layer.addSublayer(edgeShadow)

        edgeLine.backgroundColor = UIColor(red: 86 / 255, green: 72 / 255, blue: 48 / 255, alpha: 0.28).cgColor
        edgeLine.opacity = 0
        layer.addSublayer(edgeLine)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        tileView.frame = bounds
        mountedIntro?.frame = bounds
        spinner.center = CGPoint(x: bounds.midX, y: bounds.midY)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        edgeShadow.frame = CGRect(x: bounds.width, y: 0, width: 14, height: bounds.height)
        edgeLine.frame = CGRect(x: bounds.width - 1, y: 0, width: 1, height: bounds.height)
        CATransaction.commit()
    }

    func setEdgeShadow(progress: CGFloat, visible: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if visible {
            let clamped = min(1, max(0, progress))
            let opacity = Float(0.24 + clamped * 0.36)
            edgeShadow.opacity = opacity
            edgeLine.opacity = opacity
        } else {
            edgeShadow.opacity = 0
            edgeLine.opacity = 0
        }
        CATransaction.commit()
    }

    func clear() {
        mode = .empty
        isHidden = true
        isUserInteractionEnabled = false
        tileView.clear()
        spinner.stopAnimating()
        if let mountedIntro, mountedIntro.superview === self {
            mountedIntro.removeFromSuperview()
        }
        mountedIntro = nil
        setEdgeShadow(progress: 0, visible: false)
    }

    func showPage(_ page: NovelReaderPage, images: [Int: UIImage], ink: UIColor, paper: UIColor, hasBackdrop: Bool) {
        mode = .page
        isHidden = false
        isUserInteractionEnabled = false
        if let mountedIntro, mountedIntro.superview === self {
            mountedIntro.removeFromSuperview()
        }
        mountedIntro = nil
        spinner.stopAnimating()
        isOpaque = !hasBackdrop
        backgroundColor = hasBackdrop ? .clear : paper
        tileView.isHidden = false
        tileView.isOpaque = !hasBackdrop
        tileView.backgroundColor = hasBackdrop ? .clear : paper
        tileView.frame = bounds
        tileView.configure(page: page, originY: 0, images: images, ink: ink)
    }

    func showIntro(_ introView: NovelReaderIntroView, interactive: Bool, paper: UIColor, hasBackdrop: Bool) {
        mode = .intro
        isHidden = false
        isUserInteractionEnabled = interactive
        tileView.clear()
        spinner.stopAnimating()
        isOpaque = !hasBackdrop
        backgroundColor = hasBackdrop ? .clear : paper
        if introView.superview !== self {
            addSubview(introView)
        }
        introView.isHidden = false
        introView.frame = bounds
        mountedIntro = introView
    }

    func showLoading(ink: UIColor, paper: UIColor, hasBackdrop: Bool) {
        mode = .loading
        isHidden = false
        isUserInteractionEnabled = false
        if let mountedIntro, mountedIntro.superview === self {
            mountedIntro.removeFromSuperview()
        }
        mountedIntro = nil
        tileView.clear()
        isOpaque = !hasBackdrop
        backgroundColor = hasBackdrop ? .clear : paper
        spinner.color = ink.withAlphaComponent(0.6)
        spinner.center = CGPoint(x: bounds.midX, y: bounds.midY)
        spinner.startAnimating()
    }
}
#endif
