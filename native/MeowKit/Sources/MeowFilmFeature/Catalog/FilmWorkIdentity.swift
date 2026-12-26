import Foundation

public enum FilmWorkIdentity {
    /// Canonical work identity shared with film-playback identity.js.
    public static func workTargetID(keyword: String) -> String {
        let normalized = keyword.precomposedStringWithCanonicalMapping
            .folding(options: [.diacriticInsensitive, .widthInsensitive], locale: .current)
            .lowercased()
        let scalars = normalized.unicodeScalars.filter { scalar in
            !CharacterSet.controlCharacters.contains(scalar) &&
            !CharacterSet.whitespacesAndNewlines.contains(scalar) &&
            !CharacterSet.punctuationCharacters.contains(scalar)
        }
        return "work:" + String(String.UnicodeScalarView(scalars))
    }
}
