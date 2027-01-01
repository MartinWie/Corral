import AppKit

/// App updates. The app target backs this with Sparkle; a build without a feed has none and shows
/// no update UI.
public protocol AppUpdater: AnyObject {
    /// Daily background checks.
    var automaticallyChecks: Bool { get set }
    var lastCheck: Date? { get }
    /// Shows Sparkle's window: up to date, or the update with Install.
    func checkForUpdates()
    /// A downloaded update installs when Corral quits (a restart waits for it).
    var installsOnQuit: Bool { get }
    /// The user chose Install: Sparkle quits Corral now to replace it.
    var installing: Bool { get }
}

public extension AppUpdater {
    var installsOnQuit: Bool { false }
    var installing: Bool { false }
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
    /// only the ones newer than `installed` stay, or the newest when none is (a test build of the same version), laid
    /// out by `styled`. Nil keeps the text as it is (no versions found).
    public static func releaseNotes(_ text: NSAttributedString, since installed: String) -> NSAttributedString? {
        let lines = text.string.components(separatedBy: .newlines)
        var keep: [String] = []
        var inNewer = false, found = false, newest: [String] = []
        var section: [String] = []
        let mine = versionParts(installed)
        for line in lines {
            if line.hasPrefix(headingPrefix), let v = versionParts(String(line.dropFirst(headingPrefix.count))) {
                inNewer = mine.map { $0.lexicographicallyPrecedes(v) } ?? false
                if found, newest.isEmpty { newest = section }
                (found, section) = (true, [])
            }
            if found { section.append(line) }
            if inNewer { keep.append(line) }
        }
        if keep.isEmpty { keep = newest.isEmpty ? section : newest }
        guard found, keep.contains(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) else { return nil }
        let font = text.length > 0 ? text.attribute(.font, at: 0, effectiveRange: nil) as? NSFont : nil
        return styled(keep, font: font ?? .systemFont(ofSize: NSFont.systemFontSize))
    }

    /// Release notes laid out to read: version headings larger with room above, every point its own
    /// paragraph (hanging bullet, space below), `code` in monospace. Blank lines go (spacing does it).
    static func styled(_ lines: [String], font: NSFont) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let heading = NSFont.systemFont(ofSize: font.pointSize + 2, weight: .semibold)
        let code = NSFont.monospacedSystemFont(ofSize: font.pointSize - 0.5, weight: .regular)
        let indent: CGFloat = 16
        for raw in lines {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            let p = NSMutableParagraphStyle()
            p.lineSpacing = 2
            var body = line, f = font
            if line.hasPrefix(headingPrefix), versionParts(String(line.dropFirst(headingPrefix.count))) != nil {
                p.paragraphSpacingBefore = out.length == 0 ? 0 : 18
                p.paragraphSpacing = 6
                f = heading
            } else if isHeading(line) {
                p.paragraphSpacingBefore = 10
                p.paragraphSpacing = 4
                f = .systemFont(ofSize: font.pointSize, weight: .semibold)
            } else if line.hasPrefix("• ") || line.hasPrefix("- ") {
                body = "•\t" + line.dropFirst(2)
                p.tabStops = [NSTextTab(textAlignment: .left, location: indent)]
                p.headIndent = indent
                p.paragraphSpacing = 8
            } else {
                p.paragraphSpacing = 10
            }
            if out.length > 0 { out.append(NSAttributedString(string: "\n")) }
            let start = out.length
            // `code` spans: every other piece between backticks (unbalanced ones stay as they are).
            let pieces = body.components(separatedBy: "`")
            let balanced = pieces.count % 2 == 1
            for (i, piece) in (balanced ? pieces : [body]).enumerated() {
                out.append(NSAttributedString(string: piece, attributes: [.font: balanced && i % 2 == 1 ? code : f,
                                                                          .foregroundColor: NSColor.textColor]))
            }
            out.addAttribute(.paragraphStyle, value: p, range: NSRange(location: start, length: out.length - start))
        }
        return out
    }

    static let headingPrefix = "Corral "

    /// "Bots" above its points: no point itself, and no sentence.
    static func isHeading(_ line: String) -> Bool {
        !line.hasPrefix("• ") && !line.hasPrefix("- ") && !(line.last.map { ".!?:;,".contains($0) } ?? true)
    }

    /// [0, 2, 8] for "0.2.8"; nil for anything else.
    static func versionParts(_ s: String) -> [Int]? {
        let parts = s.trimmingCharacters(in: .whitespaces).split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
        guard !parts.isEmpty, parts.allSatisfy({ $0 != nil }) else { return nil }
        return parts.compactMap { $0 }
    }
}
