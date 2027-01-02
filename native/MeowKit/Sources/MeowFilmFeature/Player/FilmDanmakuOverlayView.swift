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
        let centerY: CGFloat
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
    private var lastRate: Double?
    private var lastSamplePosition: Double?
    private var correction = 0.0
    private lazy var font = Self.font(for: preferences)
    private let shadow: NSShadow = {
        let shadow = NSShadow()
        shadow.shadowColor = UIColor.black.withAlphaComponent(0.80)
        shadow.shadowOffset = CGSize(width: 0, height: 1)
        shadow.shadowBlurRadius = 2
        return shadow
    }()

    private static func font(for preferences: FilmDanmakuPreferences) -> UIFont {
        .systemFont(ofSize: 19 * CGFloat(preferences.fontScale) / 100, weight: .regular)
    }
    private var lastSize = CGSize.zero
    var contentInsets: UIEdgeInsets = .zero {
        didSet {
            if abs(oldValue.top - contentInsets.top) > 0.5 || abs(oldValue.bottom - contentInsets.bottom) > 0.5 {
                reset()
                setNeedsLayout()
            }
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if !isHidden, clock == nil, lastRate != nil, lastTime == nil || lastSize != bounds.size {
            drawMessages(at: basePosition)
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
            if preferences.fontScale != owner.preferences.fontScale { font = Self.font(for: owner.preferences) }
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
        syncPlaybackClock(state: state)
        if !owner.personMask { maskEngine.stop() }
    }

    func syncPlaybackClock(state: FilmMediaState) {
        guard !isHidden, let loaded, loaded.sessionID == state.sessionID, loaded.occurrenceID == state.occurrenceID else { return }
        let rate = state.paused || state.buffering ? 0 : state.rate
        let sampleChanged = lastSamplePosition != state.position || lastRate != rate
        if sampleChanged {
            let now = CACurrentMediaTime()
            let projected = playbackTime(at: now)
            let drift = state.position - projected
            if rate == 0 || lastRate != rate || abs(drift) > 0.15 {
                basePosition = state.position
                correction = 0
            } else {
                basePosition = projected
                correction = min(0.02, max(-0.02, drift / 0.25))
            }
            baseTime = now
            lastRate = rate
            lastSamplePosition = state.position
        }
        if rate == 0 {
            if clock != nil { clock?.invalidate(); clock = nil; maskEngine.stop() }
            if sampleChanged || lastTime == nil { drawMessages(at: basePosition) }
        } else {
            let currentTime = playbackTime(at: CACurrentMediaTime())
            if needsDisplayLink(at: currentTime) {
                if clock == nil {
                    let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
                    link.add(to: .main, forMode: .common)
                    clock = link
                }
            } else if clock != nil {
                clock?.invalidate()
                clock = nil
                maskEngine.stop()
            }
        }
    }

    private func isBlocked(_ message: Message, by p: FilmDanmakuPreferences) -> Bool {
        (p.blockFixed && (message.mode == .top || message.mode == .bottom))
            || (p.blockScroll && message.mode == .scroll)
            || (p.blockAdvanced && message.mode == .advanced)
            || (p.blockColor && message.color != 0xffffff)
    }

    private func firstIndex(startingAt minStart: Double) -> Int {
        var low = 0, high = messages.count
        while low < high {
            let mid = (low + high) / 2
            if messages[mid].start < minStart { low = mid + 1 } else { high = mid }
        }
        return low
    }

    private func nextUnblockedMessageTime(from index: Int) -> Double? {
        let p = preferences
        if p.blockFixed && p.blockScroll && p.blockAdvanced { return nil }
        var i = index
        while i < messages.count {
            if !isBlocked(messages[i], by: p) { return messages[i].start }
            i += 1
        }
        return nil
    }

    private func needsDisplayLink(at time: Double) -> Bool {
        guard !messages.isEmpty else { return false }
        if !tracks.isEmpty { return true }
        let searchStart: Int
        if lastTime == nil || time < (lastTime ?? 0) - 0.3 || time - (lastTime ?? 0) > 1 {
            searchStart = firstIndex(startingAt: time - 6)
        } else {
            searchStart = nextIndex
        }
        guard let nextStart = nextUnblockedMessageTime(from: searchStart) else { return false }
        return nextStart - time <= 0.5
    }

    private func playbackTime(at time: Double) -> Double {
        basePosition + max(0, time - baseTime) * (lastRate ?? 0) * (1 + correction)
    }

    func stop() {
        clock?.invalidate(); clock = nil
        lastRate = nil; lastSamplePosition = nil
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
                    guard let item = value.filmObject,
                          let timeMs = item["timeMs"]?.filmNumber, timeMs.isFinite, timeMs >= 0,
                          let text = item["text"]?.filmText,
                          let modeRaw = item["mode"]?.filmText,
                          let mode = Mode(rawValue: modeRaw),
                          let colorNum = item["color"]?.filmNumber, colorNum.isFinite, colorNum >= 0, colorNum <= 9_007_199_254_740_991 else {
                        continue
                    }
                    let time = timeMs / 1000
                    let key = MergeKey(text: text, mode: mode, color: Int(colorNum))
                    if let i = byContent[key], time - merged[i].start <= 3 {
                        merged[i].count += 1
                    } else {
                        byContent[key] = merged.count
                        merged.append(Message(start: time, mode: mode, color: key.color, text: text))
                    }
                }
                messages = merged
                if !isHidden { reset(); update(model, visible: true) }
            } catch { DebugRuntime.logError(.runtimeBridge, sub: "film", event: "danmaku", error: error) }
        }
    }

    @objc private func tick(_ clock: CADisplayLink) {
        guard let model, let loaded, loaded == model.controlIdentity else { stop(); return }
        let state = model.mediaState
        drawMessages(at: playbackTime(at: clock.targetTimestamp))
        guard self.clock != nil, !tracks.isEmpty, model.preferencesStore.danmaku.personMask, !state.paused, !state.buffering,
              let output = model.media.videoOutput, output.rate > 0,
              state.videoWidth > 0, state.videoHeight > 0 else { maskEngine.stop(); return }
        let scale = model.media.effectiveVideoScale
        let rect = scale.displayRect(in: bounds, videoSize: CGSize(width: state.videoWidth, height: state.videoHeight))
        maskEngine.sample(output: output, target: layer, rect: rect, time: clock.timestamp)
    }

    private func drawMessages(at time: Double) {
        guard !bounds.isEmpty else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        if lastSize != bounds.size { reset(); lastSize = bounds.size }
        if lastTime == nil || time < (lastTime ?? 0) - 0.3 || time - (lastTime ?? 0) > 1 {
            reset()
            nextIndex = firstIndex(startingAt: time - 6)
        }
        lastTime = time
        let p = preferences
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
            if isBlocked(message, by: p) { continue }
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
            label.attributedText = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color, .shadow: shadow])
            let width = label.intrinsicContentSize.width
            label.bounds = CGRect(x: 0, y: 0, width: width, height: height)
            let centerY = effectiveTop + CGFloat(lane) * height + height * 0.5
            addSubview(label)
            tracks.append(Track(label: label, start: message.start, lane: lane, centerY: centerY, scrolling: scrolling))
        }
        for track in tracks {
            let width = track.label.bounds.width
            let x = track.scrolling ? bounds.width - (bounds.width + width) * CGFloat((time - track.start) / 6) : (bounds.width - width) / 2
            track.label.layer.position = CGPoint(x: x + width * 0.5, y: track.centerY)
        }
        if tracks.isEmpty, clock != nil {
            let nextStart = nextUnblockedMessageTime(from: nextIndex)
            if nextStart.map({ $0 - time > 0.5 }) ?? true {
                clock?.invalidate()
                clock = nil
                maskEngine.stop()
            }
        }
    }
}
#endif
