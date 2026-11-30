import AppKit

/// App updates. The app target backs this with Sparkle; a build without a feed has none and shows
/// no update UI.
public protocol AppUpdater: AnyObject {
    /// Daily background checks.
    var automaticallyChecks: Bool { get set }
    var lastCheck: Date? { get }
    /// Shows Sparkle's window: up to date, or the update with Install.
    func checkForUpdates()
}

public enum UpdateText {
    /// "0.1.0 (12)" from an Info.plist.
    static func version(_ info: [String: Any]) -> String {
        let short = info["CFBundleShortVersionString"] as? String ?? "?"
        guard let build = info["CFBundleVersion"] as? String else { return short }
        return "\(short) (\(build))"
    }

    static func caption(lastCheck: Date?, now: Date = Date()) -> String {
        "Once a day, from GitHub. Last checked: "
            + (lastCheck.map { SearchHitCell.ago($0, now: now) } ?? "never") + "."
    }

    /// The appcast's notes cover every release, each under a "Corral 1.2.3" line (newest first):
    /// only the ones newer than `installed` stay, their headings bold. Nil keeps the text as it is
    /// (no headings found, or nothing newer).
    public static func releaseNotes(_ text: NSAttributedString, since installed: String) -> NSAttributedString? {
        let string = text.string as NSString
        var sections: [(version: [Int], start: Int, heading: NSRange)] = []
        string.enumerateSubstrings(in: NSRange(location: 0, length: string.length), options: .byParagraphs) { line, range, _, _ in
            guard let line, line.hasPrefix(headingPrefix), let v = versionParts(String(line.dropFirst(headingPrefix.count))) else { return }
            sections.append((v, range.location, range))
        }
        guard !sections.isEmpty, let mine = versionParts(installed) else { return nil }
        let out = NSMutableAttributedString()
        for (i, section) in sections.enumerated() where mine.lexicographicallyPrecedes(section.version) {
            let end = i + 1 < sections.count ? sections[i + 1].start : string.length
            let start = out.length
            out.append(text.attributedSubstring(from: NSRange(location: section.start, length: end - section.start)))
            let font = text.attribute(.font, at: section.heading.location, effectiveRange: nil) as? NSFont ?? .systemFont(ofSize: NSFont.systemFontSize)
            out.addAttribute(.font, value: NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask),
                             range: NSRange(location: start, length: section.heading.length))
        }
        guard out.length > 0 else { return nil }
        while out.string.last?.isNewline == true { out.deleteCharacters(in: NSRange(location: out.length - 1, length: 1)) }
        return out
    }

    static let headingPrefix = "Corral "

    /// [0, 2, 8] for "0.2.8"; nil for anything else.
    static func versionParts(_ s: String) -> [Int]? {
        let parts = s.trimmingCharacters(in: .whitespaces).split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
        guard !parts.isEmpty, parts.allSatisfy({ $0 != nil }) else { return nil }
        return parts.compactMap { $0 }
    }
}
