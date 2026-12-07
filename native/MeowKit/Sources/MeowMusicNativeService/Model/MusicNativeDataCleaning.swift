// SPDX-License-Identifier: GPL-3.0-only
// Current native locator and durable metadata cleaning.
import Foundation
import MeowMusicPlatform
import MeowStorage

extension MusicModel {
    static func firstText(_ values: String?...) -> String {
        for value in values {
            if let value, !value.isEmpty { return value }
        }
        return ""
    }

    static func durableString(_ s: String) -> String {
        if (s.range(of: "http://", options: [.anchored, .caseInsensitive]) != nil ||
            s.range(of: "https://", options: [.anchored, .caseInsensitive]) != nil || s.hasPrefix("/")) &&
            matches(MusicDurablePattern.secretQuery, s) {
            return ""
        }
        return s
    }

    static func durableTree(_ value: SQLiteTreeValue) -> SQLiteTreeValue {
        switch value {
        case .text(let s):
            return .text(durableString(s))
        case .array(let items):
            return .array(items.map(durableTree))
        case .object(let fields):
            return .object(fields.map { SQLiteTreeField($0.name, durableTree($0.value)) })
        default:
            return value
        }
    }
}

private enum MusicDurablePattern {
    static let secretQuery = try! NSRegularExpression(
        pattern: "[?&](?:access_token|token|signature|sign|auth|expires|x-amz-[^=]*|x-goog-[^=]*)=",
        options: [.caseInsensitive])
}
