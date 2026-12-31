import AppKit

/// A chat message's Markdown as attributed text: inline styles, headings, lists, quotes and code blocks.
enum BotText {
    static let font = NSFont.systemFont(ofSize: 13)
    static let mono = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular)

    static func render(_ text: String, _ r: Ramp) -> NSAttributedString {
        let out = NSMutableAttributedString()
        var code: [String]?
        func add(_ s: NSAttributedString, indent: CGFloat = 0, gap: CGFloat = 2) {
            let line = NSMutableAttributedString(attributedString: s)
            let p = NSMutableParagraphStyle()
            p.headIndent = indent
            p.paragraphSpacing = gap
            p.lineSpacing = 1.5
            line.addAttribute(.paragraphStyle, value: p, range: NSRange(location: 0, length: line.length))
            if out.length > 0 { out.append(NSAttributedString(string: "\n")) }
            out.append(line)
        }
        func flush() {
            guard let lines = code else { return }
            code = nil
            add(NSAttributedString(string: lines.joined(separator: "\n"), attributes: [.font: mono, .foregroundColor: r.primary, .backgroundColor: r.sunken]))
        }
        for line in text.components(separatedBy: "\n") {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("```") {
                if code == nil { code = [] } else { flush() }
                continue
            }
            if code != nil { code?.append(line); continue }
            let marks = t.prefix { $0 == "#" }.count
            if (1...6).contains(marks), t.dropFirst(marks).hasPrefix(" ") {
                add(inline(String(t.dropFirst(marks + 1)), r, base: .systemFont(ofSize: marks < 3 ? 14.5 : 13, weight: .semibold)), gap: 4)
            } else if let bullet = ["- ", "* ", "+ "].first(where: t.hasPrefix) {
                let depth = CGFloat(line.prefix { $0 == " " || $0 == "\t" }.count / 2)
                add(inline(String(repeating: "    ", count: Int(depth)) + "•  " + t.dropFirst(bullet.count), r), indent: 14 + depth * 14)
            } else if t.hasPrefix("> ") {
                add(inline(String(t.dropFirst(2)), r, color: r.secondary), indent: 0)
            } else {
                add(inline(line, r))
            }
        }
        flush()
        return out
    }

    private static func inline(_ s: String, _ r: Ramp, base: NSFont = font, color: NSColor? = nil) -> NSAttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        guard let parsed = try? AttributedString(markdown: s, options: options) else {
            return NSAttributedString(string: s, attributes: [.font: base, .foregroundColor: color ?? r.primary])
        }
        let out = NSMutableAttributedString()
        for run in parsed.runs {
            var a: [NSAttributedString.Key: Any] = [.font: base, .foregroundColor: color ?? r.primary]
            let intent = run.inlinePresentationIntent ?? []
            if intent.contains(.code) {
                a[.font] = mono
                a[.backgroundColor] = r.sunken
            } else {
                var traits: NSFontTraitMask = []
                if intent.contains(.stronglyEmphasized) { traits.insert(.boldFontMask) }
                if intent.contains(.emphasized) { traits.insert(.italicFontMask) }
                if !traits.isEmpty { a[.font] = NSFontManager.shared.convert(base, toHaveTrait: traits) }
            }
            if intent.contains(.strikethrough) { a[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            // Web links only: a bot's text must not open files or other apps with a click.
            if let link = run.link, ["http", "https"].contains(link.scheme?.lowercased() ?? "") {
                a[.link] = link
                a[.underlineStyle] = NSUnderlineStyle.single.rawValue
            }
            out.append(NSAttributedString(string: String(parsed[run.range].characters), attributes: a))
        }
        return out
    }
}
