import Foundation

/// A message typed into an agent as the user would (Mac's `corral send`, the iPhone's message field):
/// text without control characters, as one paste when it has several lines, then Return after
/// `submitDelay` so the agent doesn't read both as one paste.
public enum TypedMessage {
    public static let submitDelay: TimeInterval = 0.15

    /// Line breaks as "\n" (CRLF and CR too), tabs kept, every other control character dropped: an
    /// escape of its own (an end-of-paste) would let the rest through as keys.
    public static func clean(_ text: String) -> String {
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        return String(String.UnicodeScalarView(lines.unicodeScalars.filter {
            $0 == "\n" || $0 == "\t" || !CharacterSet.controlCharacters.contains($0)
        }))
    }

    /// What to type for cleaned text: several lines as a bracketed paste when the terminal takes one,
    /// else each line break as Return.
    public static func payload(_ cleaned: String, bracketedPaste: Bool) -> String {
        // Scalars: "\r\n" is one Character, so String.contains("\n") misses it.
        guard cleaned.unicodeScalars.contains("\n") else { return cleaned }
        return bracketedPaste ? "\u{1b}[200~" + cleaned + "\u{1b}[201~" : cleaned.replacingOccurrences(of: "\n", with: "\r")
    }
}
