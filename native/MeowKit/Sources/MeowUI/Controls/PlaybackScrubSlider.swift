// SPDX-License-Identifier: GPL-3.0-only
#if os(iOS)
import UIKit

/// Shared scrub slider for music and video playback: played/buffered tracks,
/// chapter or chorus markers, draggable thumb scaling, 44pt vertical hit area,
/// and `.touchCancel` settlement.
@MainActor
public final class PlaybackScrubSlider: UIControl {
    public var onBegin: (() -> Void)?
    public var onMove: ((Double, CGPoint) -> Void)?
    public var onFinish: (((value: Double, point: CGPoint, dragging: Bool)?) -> Void)?
    public var onStep: ((Bool) -> Void)?

    public var duration: Double = 0 { didSet { if duration != oldValue { setNeedsLayout() } } }
    public var value: Double = 0 { didSet { if value != oldValue { setNeedsLayout() } } }
    public var buffered: Double = 0 { didSet { if buffered != oldValue { setNeedsLayout() } } }
    public var buffers: [Range<Double>] = [] { didSet { if buffers != oldValue { setNeedsLayout() } } }
    public var chorus: Double? { didSet { if chorus != oldValue { setNeedsLayout() } } }
    public var trackHeight: CGFloat = 4
    public var thumbDiameter: CGFloat = 12
    public var accentColor: UIColor = UIColor(PageColor(rgb: PageBrandTokens.defaultAccentRGB)) {
        didSet { if accentColor != oldValue { setNeedsLayout() } }
    }
    public var trackColor: UIColor = UIColor.white.withAlphaComponent(0.25) {
        didSet { if trackColor != oldValue { setNeedsLayout() } }
    }
    public var bufferColor: UIColor = UIColor.white.withAlphaComponent(0.60) {
        didSet { if bufferColor != oldValue { setNeedsLayout() } }
    }
    public var markerColor: UIColor? { didSet { if markerColor != oldValue { setNeedsLayout() } } }

    private let track = UIView(), buffer = UIView(), fill = UIView(), thumb = UIView()
    private let bufferedLayer = CAShapeLayer()
    private let marker = CALayer()
    private var start: CGPoint?
    private var dragging = false
    private var highlightsThumb = false

    public override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = false
        for part in [track, buffer, fill, thumb] {
            part.isUserInteractionEnabled = false
            addSubview(part)
        }
        layer.insertSublayer(bufferedLayer, above: buffer.layer)
        layer.insertSublayer(marker, above: fill.layer)
        layer.insertSublayer(marker, below: thumb.layer)
        marker.isHidden = true
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    public override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: 28)
    }

    public override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        let vertical = max(0, (PageIconMetrics.hitTarget - bounds.height) / 2)
        let horizontal = thumbDiameter / 2 + 4
        return bounds.insetBy(dx: -horizontal, dy: -vertical).contains(point)
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        let width = bounds.width
        let played = duration > 0 ? CGFloat(min(1, max(0, value / duration))) : 0
        let cached = duration > 0 ? CGFloat(min(1, max(0, buffered / duration))) : 0
        let trackY = bounds.midY - trackHeight / 2
        track.frame = CGRect(x: 0, y: trackY, width: width, height: trackHeight)
        buffer.frame = CGRect(x: 0, y: trackY, width: width * cached, height: trackHeight)
        let centerX = width * played
        fill.frame = CGRect(x: 0, y: trackY, width: centerX, height: trackHeight)
        let diameter = highlightsThumb ? thumbDiameter + 4 : thumbDiameter
        thumb.frame = CGRect(x: centerX - diameter / 2,
                             y: bounds.midY - diameter / 2, width: diameter, height: diameter)
        track.backgroundColor = trackColor
        buffer.backgroundColor = bufferColor
        fill.backgroundColor = accentColor
        thumb.backgroundColor = accentColor
        thumb.layer.cornerRadius = diameter / 2

        let path = CGMutablePath()
        if duration > 0, !buffers.isEmpty {
            for range in buffers {
                let x = width * CGFloat(min(1, max(0, range.lowerBound)))
                let w = width * CGFloat(min(1, max(0, range.upperBound - range.lowerBound)))
                path.addRect(CGRect(x: x, y: trackY, width: w, height: trackHeight))
            }
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        bufferedLayer.frame = bounds
        bufferedLayer.path = path
        bufferedLayer.fillColor = accentColor.withAlphaComponent(0.24).cgColor
        CATransaction.commit()
        if let chorus, duration > 0 {
            let ratio = CGFloat(min(1, max(0, chorus)))
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            marker.isHidden = false
            marker.frame = CGRect(x: width * ratio - 2.5, y: bounds.midY - 2.5, width: 5, height: 5)
            marker.cornerRadius = 2.5
            marker.backgroundColor = (markerColor ?? accentColor).cgColor
            CATransaction.commit()
        } else {
            marker.isHidden = true
        }
    }

    public override func accessibilityIncrement() { onStep?(true) }
    public override func accessibilityDecrement() { onStep?(false) }

    public override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard isEnabled, let touch = touches.first else { return }
        start = touch.location(in: self)
        dragging = false
        highlightsThumb = true
        setNeedsLayout()
        onBegin?()
    }

    private func move(_ point: CGPoint) {
        guard let start else { return }
        value = Double(min(1, max(0, point.x / max(1, bounds.width)))) * duration
        if hypot(point.x - start.x, point.y - start.y) >= 4 { dragging = true }
        if dragging { onMove?(value, point) }
    }

    public override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        if let touch = touches.first { move(touch.location(in: self)) }
    }

    public override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard start != nil, let touch = touches.first else { return }
        let location = touch.location(in: self)
        move(location)
        let wasDragging = dragging
        start = nil
        dragging = false
        highlightsThumb = false
        setNeedsLayout()
        onFinish?((value: value, point: location, dragging: wasDragging))
    }

    public override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        start = nil
        dragging = false
        highlightsThumb = false
        setNeedsLayout()
        onFinish?(nil)
    }
}
#endif
