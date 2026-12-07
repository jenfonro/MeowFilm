#if os(iOS)
import UIKit
import Combine
import MeowUI

@MainActor
final class NovelReaderClock: NSObject {
    var onTick: ((CADisplayLink) -> Void)?
    @objc func tick(_ link: CADisplayLink) { onTick?(link) }
}

#endif
