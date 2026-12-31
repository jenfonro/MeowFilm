#if os(iOS)
import UIKit
import MeowPlayback
import MeowRuntime
import MeowDebug

@MainActor
final class FilmDanmakuOverlayView: UIView {
    private enum Mode: String { case scroll, top, bottom, advanced }
    private struct MergeKey: Hashable {
        let text: String
        let mode: Mode
        let color: Int
    }
    private struct Message {
        let start: Double
        let mode: Mode
        let color: Int
        let text: String
        var count = 1
    }
    private struct Track {
        let label: UILabel
        let start: Double
        let lane: Int
        let scrolling: Bool
    }
    private weak var model: FilmPlaybackModel?
    private var loaded: FilmPlayerControlIdentity?
    private var messages: [Message] = []
    private var nextIndex = 0
    private var lastTime: Double?
    private var tracks: [Track] = []
    private var pool: [UILabel] = []
    private var clock: CADisplayLink?
    private let maskEngine = FilmDanmakuPersonMaskEngine()
    private var preferences = FilmDanmakuPreferences()
    private var basePosition = 0.0
    private var baseTime = 0.0
    private var lastSize = CGSize.zero
    var contentInsets: UIEdgeInsets = .zero {
        didSet {
            if abs(oldValue.top - contentInsets.top) > 0.5 || abs(oldValue.bottom - contentInsets.bottom) > 0.5 { reset() }
        }
    }

    override func willMove(toWindow newWindow: UIWindow?) {
        if newWindow == nil { stop() }
        super.willMove(toWindow: newWindow)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil, let model, requestedVisible { update(model, visible: true) }
    }

    private var requestedVisible = false

    func update(_ model: FilmPlaybackModel, visible: Bool) {
        requestedVisible = visible
        self.model = model
        let owner = model.preferencesStore.danmaku
        if preferences != owner.preferences || loaded == nil {
            preferences = owner.preferences
            layer.opacity = Float(preferences.opacity) / 100
            reset()
        }
        let state = model.mediaState
        guard visible, window != nil, preferences.enabled, let identity = model.controlIdentity,
              identity.occurrenceID == state.occurrenceID, identity.sessionID == state.sessionID else {
            stop()
            return
        }
        if loaded != identity {
            stop()
            loaded = identity
            messages = []
            load(identity, transport: model.transport)
        }
        isHidden = false
        if state.position != basePosition || clock == nil {
            baseTime = CACurrentMediaTime()
            basePosition = state.position
        }
        if !owner.personMask || state.paused || state.buffering { maskEngine.stop() }
        if state.paused || state.buffering {
            clock?.invalidate(); clock = nil
            drawMessages(at: basePosition)
        } else if clock == nil, !messages.isEmpty {
            let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
            link.add(to: .main, forMode: .common)
            clock = link
        }
    }

    func stop() {
        clock?.invalidate(); clock = nil
        maskEngine.stop()
        reset()
        isHidden = true
    }
    private func reset() {
        for track in tracks { recycle(track) }
        tracks.removeAll()
        lastTime = nil
    }
    private func recycle(_ track: Track) {
        track.label.removeFromSuperview()
        if pool.count < 64 { pool.append(track.label) }
    }
    private func load(_ identity: FilmPlayerControlIdentity, transport: FilmPlaybackTransport) {
        Task { [weak self] in
            do {
                let reply = try await transport.call("play.danmaku", parameters: .object([
                    "sessionId": .string(identity.sessionID.uuidString.lowercased()), "occurrenceId": .string(identity.occurrenceID)
                ])).filmRequiredObject()
                guard let self, loaded == identity, let model, model.controlIdentity == identity,
                      UUID(uuidString: try reply.filmString("sessionId")) == identity.sessionID,
                      try reply.filmString("occurrenceId") == identity.occurrenceID else { return }
                var merged: [Message] = []
                var byContent: [MergeKey: Int] = [:]
                for value in try reply.filmArray("items") {
                    let item = try value.filmRequiredObject()
                    let time = try item.filmNumber("timeMs") / 1000
                    let text = try item.filmString("text")
                    guard let mode = Mode(rawValue: try item.filmString("mode")) else { throw FilmPlaybackError.invalidResponse }
                    let key = MergeKey(text: text, mode: mode, color: Int(try item.filmNumber("color")))
                    if let i = byContent[key], time - merged[i].start <= 3 {
                        merged[i].count += 1
                    } else {
                        byContent[key] = merged.count
                        merged.append(Message(start: time, mode: mode, color: key.color, text: text))
                    }
                }
                messages = merged
                if !isHidden { update(model, visible: true) }
            } catch { DebugRuntime.logError(.runtimeBridge, sub: "film", event: "danmaku", error: error) }
        }
    }

    @objc private func tick(_ clock: CADisplayLink) {
        guard let model, let loaded, loaded == model.controlIdentity else { stop(); return }
        let state = model.mediaState
        let time = basePosition + max(0, clock.timestamp - baseTime) * Double(model.media.videoOutput?.rate ?? 0)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        drawMessages(at: time)
        guard model.preferencesStore.danmaku.personMask, !state.paused, !state.buffering,
              let output = model.media.videoOutput, output.rate > 0,
              state.videoWidth > 0, state.videoHeight > 0 else { maskEngine.stop(); return }
        var rect = bounds
        let scale = model.playerPreferences.videoScale
        if scale != .stretch {
            let sx = bounds.width / CGFloat(state.videoWidth), sy = bounds.height / CGFloat(state.videoHeight)
            let factor = scale == .fit ? min(sx, sy) : max(sx, sy)
            let width = CGFloat(state.videoWidth) * factor, height = CGFloat(state.videoHeight) * factor
            rect = CGRect(x: bounds.midX - width/2, y: bounds.midY - height/2, width: width, height: height)
        }
        maskEngine.sample(output: output, target: layer, rect: rect, time: clock.timestamp)
    }

    private func drawMessages(at time: Double) {
        guard !bounds.isEmpty else { return }
        if lastSize != bounds.size { reset(); lastSize = bounds.size }
        if lastTime == nil || time < (lastTime ?? 0) - 0.3 || time - (lastTime ?? 0) > 1 {
            reset()
            var low = 0, high = messages.count
            while low < high {
                let mid = (low + high) / 2
                if messages[mid].start < time - 6 { low = mid + 1 } else { high = mid }
            }
            nextIndex = low
        }
        lastTime = time
        let p = preferences
        let font = UIFont.systemFont(ofSize: 19 * CGFloat(p.fontScale) / 100, weight: .regular)
        let height = ceil(font.lineHeight) + 6
        let effectiveTop = max(0, contentInsets.top)
        let effectiveBottom = max(effectiveTop + height, bounds.height - max(0, contentInsets.bottom))
        let effectiveHeight = max(height, effectiveBottom - effectiveTop)
        let lanes = max(1, Int(effectiveHeight * CGFloat(p.displayArea) / 100 / height))
        for i in tracks.indices.reversed() where time - tracks[i].start >= 6 {
            recycle(tracks.remove(at: i))
        }
        while nextIndex < messages.count && messages[nextIndex].start <= time {
            let message = messages[nextIndex]; nextIndex += 1
            if p.blockFixed && (message.mode == .top || message.mode == .bottom) ||
                p.blockScroll && message.mode == .scroll || p.blockAdvanced && message.mode == .advanced ||
                p.blockColor && message.color != 0xffffff { continue }
            let bottom = message.mode == .bottom
            let scrolling = message.mode == .scroll || message.mode == .advanced
            guard let offset = (0..<lanes).first(where: { index in
                !tracks.contains { $0.lane == (bottom ? lanes - index - 1 : index) &&
                    (!scrolling || !$0.scrolling || message.start - $0.start < 3) }
            }) else { continue }
            let lane = bottom ? lanes - offset - 1 : offset
            let text = message.text + (!p.blockRepeatCount && message.count > 1 ? " ×\(message.count)" : "")
            let label = pool.popLast() ?? UILabel()
            label.font = font
            let color = UIColor(red: CGFloat((message.color >> 16) & 255)/255, green: CGFloat((message.color >> 8) & 255)/255,
                                blue: CGFloat(message.color & 255)/255, alpha: 1)
            let shadow = NSShadow()
            shadow.shadowColor = UIColor.black.withAlphaComponent(0.80)
            shadow.shadowOffset = CGSize(width: 0, height: 1)
            shadow.shadowBlurRadius = 2
            label.attributedText = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color, .shadow: shadow])
            label.sizeToFit()
            label.frame.size.height = height
            addSubview(label)
            tracks.append(Track(label: label, start: message.start, lane: lane, scrolling: scrolling))
        }
        for track in tracks {
            let width = track.label.bounds.width
            let x = track.scrolling ? bounds.width - (bounds.width + width) * CGFloat((time - track.start) / 6) : (bounds.width - width) / 2
            track.label.frame.origin = CGPoint(x: x, y: effectiveTop + CGFloat(track.lane) * height)
        }
    }
}
#endif
