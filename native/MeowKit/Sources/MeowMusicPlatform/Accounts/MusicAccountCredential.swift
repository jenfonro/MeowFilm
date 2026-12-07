import Foundation

public enum MusicAccountCredentialError: Error, Equatable, Sendable {
    case emptySiteKey, emptyUserID, emptyCookie
}

public struct AccountCredential: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public let siteKey: String
    public let userID: String
    public let cookie: String
    public init(siteKey: String, userID: String, cookie: String) throws {
        guard !siteKey.isEmpty else { throw MusicAccountCredentialError.emptySiteKey }
        guard !userID.isEmpty else { throw MusicAccountCredentialError.emptyUserID }
        guard !cookie.isEmpty else { throw MusicAccountCredentialError.emptyCookie }
        self.siteKey = siteKey; self.userID = userID; self.cookie = cookie
    }
    public var description: String { "AccountCredential(<redacted>)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: ["value": "<redacted>"]) }
}
