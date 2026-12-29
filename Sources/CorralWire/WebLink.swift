import Foundation

/// Links in what agents and bots write: they may repeat what a stranger wrote.
public enum WebLink {
    /// Only the web: a click must not open files or other apps.
    public static func isWeb(_ url: URL) -> Bool { ["http", "https"].contains(url.scheme?.lowercased() ?? "") }

    /// Where a link leads, when its text names another address.
    public static func realHost(_ text: String, _ url: URL) -> String? {
        func plain(_ s: some StringProtocol) -> String { s.lowercased().hasPrefix("www.") ? String(s.lowercased().dropFirst(4)) : s.lowercased() }
        guard let host = url.host.map({ plain($0) }) else { return nil }
        for word in text.split(whereSeparator: \.isWhitespace) {
            let from = word.range(of: "://").map { word[$0.upperBound...] } ?? word[...]
            // "name@host" leads to the host too.
            let named = from.prefix { !"/?#:".contains($0) }.split(separator: "@").last.map { plain($0) } ?? ""
            let parts = named.split(separator: ".", omittingEmptySubsequences: false)
            guard parts.count > 1, let end = parts.last, end.count > 1, end.allSatisfy(\.isLetter), parts.allSatisfy({ !$0.isEmpty }) else { continue }
            if named != host { return host }
        }
        return nil
    }
}
