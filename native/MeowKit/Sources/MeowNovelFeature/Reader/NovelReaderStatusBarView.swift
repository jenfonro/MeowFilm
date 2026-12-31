#if os(iOS)
import UIKit
import MeowUI

@MainActor
final class NovelReaderTopBarView: UIControl {
    private let chevron = UIImageView(image: PageIcon.image(.back, size: 11))
    private let title = UILabel()
    var onBack: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        title.font = .systemFont(ofSize: 12, weight: .regular)
        title.lineBreakMode = .byTruncatingTail
        let row = UIStackView(arrangedSubviews: [chevron, title, UIView()])
        row.alignment = .center
        row.spacing = 4
        row.isUserInteractionEnabled = false
        addSubview(row)
        row.pinEdges(to: self, insets: .init(top: 0, left: 16, bottom: 0, right: 16))
        chevron.setContentCompressionResistancePriority(.required, for: .horizontal)
        isAccessibilityElement = true
        accessibilityTraits = .button
        accessibilityIdentifier = "novel.reader.position"
        addAction(UIAction { [weak self] _ in self?.onBack?() }, for: .touchUpInside)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func update(title text: String, ink: UIColor) {
        title.text = text
        title.textColor = ink.withAlphaComponent(0.50)
        chevron.tintColor = title.textColor
        accessibilityLabel = text
    }
}

@MainActor
final class NovelReaderBatteryView: UIView {
    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        backgroundColor = .clear
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    var ink: UIColor = .label { didSet { if oldValue != ink { setNeedsDisplay() } } }
    private var level: Float = -1
    private var charging = false

    func update(level: Float, state: UIDevice.BatteryState) {
        self.level = level
        charging = state == .charging || state == .full
        setNeedsDisplay()
    }

    override func draw(_ rect: CGRect) {
        guard let context = UIGraphicsGetCurrentContext() else { return }
        let outline = ink.withAlphaComponent(0.45)
        let shell = UIBezierPath(roundedRect: CGRect(x: 0.5, y: 0.5, width: 18, height: 10), cornerRadius: 2.5)
        context.setStrokeColor(outline.cgColor)
        context.setLineWidth(1)
        context.addPath(shell.cgPath)
        context.strokePath()
        outline.setFill()
        UIBezierPath(roundedRect: CGRect(x: 20, y: 3.5, width: 1.5, height: 4), cornerRadius: 0.75).fill()
        let fill = charging ? UIColor(novelHex: "#14B870") : (level >= 0 && level <= 0.20 ? UIColor(novelHex: "#E5484D") : outline)
        fill.setFill()
        UIBezierPath(roundedRect: CGRect(x: 2, y: 2, width: 15 * CGFloat(level < 0 ? 1 : level), height: 7), cornerRadius: 1.2).fill()
        if charging {
            let bolt = UIBezierPath()
            bolt.move(to: CGPoint(x: 10.5, y: 1.5))
            bolt.addLine(to: CGPoint(x: 6.5, y: 6))
            bolt.addLine(to: CGPoint(x: 9, y: 6))
            bolt.addLine(to: CGPoint(x: 8.5, y: 9.5))
            bolt.addLine(to: CGPoint(x: 12.5, y: 4.75))
            bolt.addLine(to: CGPoint(x: 10, y: 4.75))
            bolt.close()
            UIColor(novelHex: "#16362B").setFill()
            bolt.fill()
        }
    }
}

@MainActor
final class NovelBatteryMonitor: NSObject {
    static let shared = NovelBatteryMonitor()
    private var observers: [UUID: () -> Void] = [:]
    private var wasEnabled = false
    private override init() { super.init() }

    func acquire(_ update: @escaping () -> Void) -> UUID {
        let id = UUID()
        let first = observers.isEmpty
        observers[id] = update
        if first {
            wasEnabled = UIDevice.current.isBatteryMonitoringEnabled
            UIDevice.current.isBatteryMonitoringEnabled = true
            for name in [UIDevice.batteryLevelDidChangeNotification, UIDevice.batteryStateDidChangeNotification,
                         UIApplication.significantTimeChangeNotification] {
                NotificationCenter.default.addObserver(self, selector: #selector(changed(_:)), name: name, object: nil)
            }
        }
        update()
        return id
    }

    func release(_ id: UUID) {
        observers.removeValue(forKey: id)
        if observers.isEmpty {
            NotificationCenter.default.removeObserver(self)
            UIDevice.current.isBatteryMonitoringEnabled = wasEnabled
        }
    }

    @objc private func changed(_ note: Notification) {
        for update in observers.values { update() }
    }
}

@MainActor
final class NovelReaderBottomStatusBarView: UIView {
    private let progress = UILabel(), time = UILabel()
    private let battery = NovelReaderBatteryView()
    private let autoReadEntryButton = UIButton(type: .system)
    private let timeFormatter = DateFormatter()
    private nonisolated(unsafe) var minuteTimer: Timer?
    private nonisolated(unsafe) var batteryLease: UUID?
    var onAutoReadSettings: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        timeFormatter.locale = Locale(identifier: "en_US_POSIX")
        timeFormatter.timeZone = .autoupdatingCurrent
        timeFormatter.dateFormat = "HH:mm"
        for label in [progress, time] {
            label.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
            label.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        progress.accessibilityIdentifier = "novel.reader.chapterProgress"
        time.accessibilityIdentifier = "novel.reader.time"
        let right = UIStackView(arrangedSubviews: [time, battery])
        right.alignment = .center
        right.spacing = 6
        var config = UIButton.Configuration.plain()
        config.title = "设置自动阅读"
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer {
            var attributes = $0
            attributes.font = .systemFont(ofSize: 12, weight: .regular)
            return attributes
        }
        config.image = UIImage(systemName: "chevron.up", withConfiguration: UIImage.SymbolConfiguration(pointSize: 9, weight: .regular))
        config.imagePlacement = .trailing
        config.imagePadding = 3
        config.contentInsets = .zero
        autoReadEntryButton.configuration = config
        autoReadEntryButton.isHidden = true
        autoReadEntryButton.accessibilityIdentifier = "novel.reader.autoReadSettings"
        autoReadEntryButton.addAction(UIAction { [weak self] _ in self?.onAutoReadSettings?() }, for: .touchUpInside)
        for child in [progress, right, autoReadEntryButton] {
            addSubview(child)
            child.translatesAutoresizingMaskIntoConstraints = false
        }
        let centered = autoReadEntryButton.centerXAnchor.constraint(equalTo: centerXAnchor)
        centered.priority = .defaultHigh
        NSLayoutConstraint.activate([
            progress.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            progress.centerYAnchor.constraint(equalTo: centerYAnchor),
            right.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            right.centerYAnchor.constraint(equalTo: centerYAnchor),
            battery.widthAnchor.constraint(equalToConstant: 22), battery.heightAnchor.constraint(equalToConstant: 11),
            autoReadEntryButton.leadingAnchor.constraint(greaterThanOrEqualTo: progress.trailingAnchor, constant: 8),
            autoReadEntryButton.trailingAnchor.constraint(lessThanOrEqualTo: right.leadingAnchor, constant: -8),
            autoReadEntryButton.topAnchor.constraint(equalTo: topAnchor), autoReadEntryButton.bottomAnchor.constraint(equalTo: bottomAnchor),
            centered
        ])
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func update(ink: UIColor, automatic: Bool) {
        let tint = ink.withAlphaComponent(0.55)
        progress.textColor = tint
        time.textColor = tint
        battery.ink = ink
        autoReadEntryButton.configuration?.baseForegroundColor = tint
        autoReadEntryButton.isHidden = !automatic
    }

    func updateProgress(_ percent: Double) {
        let text = String(format: "%.1f%%", percent)
        if progress.text != text { progress.text = text }
    }

    func start() {
        guard batteryLease == nil else { return }
        batteryLease = NovelBatteryMonitor.shared.acquire { [weak self] in
            guard let self else { return }
            battery.update(level: UIDevice.current.batteryLevel, state: UIDevice.current.batteryState)
            updateTime()
        }
    }
    func stop() {
        minuteTimer?.invalidate()
        minuteTimer = nil
        if let batteryLease {
            self.batteryLease = nil
            NovelBatteryMonitor.shared.release(batteryLease)
        }
    }
    private func updateTime() {
        let now = Date()
        time.text = timeFormatter.string(from: now)
        minuteTimer?.invalidate()
        let next = Calendar.current.nextDate(after: now, matching: DateComponents(second: 0, nanosecond: 0), matchingPolicy: .nextTime)!
        let timer = Timer(fire: next, interval: 0, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateTime() }
        }
        minuteTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }
    deinit {
        minuteTimer?.invalidate()
        if let batteryLease { Task { @MainActor in NovelBatteryMonitor.shared.release(batteryLease) } }
    }
}
#endif
