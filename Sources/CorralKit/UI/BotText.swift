import AppKit
import CorralCore

/// A chat message's Markdown as attributed text: inline styles, headings, lists, quotes and code blocks.
enum BotText {
    static let font = NSFont.systemFont(ofSize: 13)
    /// With its font: a blank line without one has another height in each text engine.
    private static let newline = NSAttributedString(string: "\n", attributes: [.font: font])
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
            if out.length > 0 { out.append(newline) }
            out.append(line)
        }
        func flush() {
            guard let lines = code else { return }
            code = nil
            add(NSAttributedString(string: lines.joined(separator: "\n"), attributes: [.font: mono, .foregroundColor: r.primary, .backgroundColor: r.sunken]))
        }
        let lines = text.components(separatedBy: "\n")
        var next = 0
        while next < lines.count {
            let line = lines[next], t = line.trimmingCharacters(in: .whitespaces)
            if code == nil, let (table, end) = MarkdownTable.read(lines, at: next) {
                if out.length > 0 { out.append(newline) }
                out.append(render(table, r))
                next = end
                continue
            }
            next += 1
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

    private static func render(_ table: MarkdownTable, _ r: Ramp) -> NSAttributedString {
        let out = NSMutableAttributedString(), grid = NSTextTable(), rows = [table.header] + table.rows
        grid.numberOfColumns = table.header.count
        grid.collapsesBorders = true
        // By what is in them: left to itself every column is as wide as the next.
        let wide = table.header.indices.map { x in CGFloat(min(max(rows.map { $0[x].count }.max() ?? 0, 5), 40)) }, all = wide.reduce(0, +)
        grid.setContentWidth(min(100, all * 1.8), type: .percentageValueType)
        for (y, cells) in rows.enumerated() {
            for (x, cell) in cells.enumerated() {
                let block = NSTextTableBlock(table: grid, startingRow: y, rowSpan: 1, startingColumn: x, columnSpan: 1)
                block.setContentWidth(wide[x] / all * 100, type: .percentageValueType)
                block.setWidth(1, type: .absoluteValueType, for: .border)
                block.setWidth(5, type: .absoluteValueType, for: .padding)
                block.setBorderColor(r.tertiary.withAlphaComponent(0.4))
                if y == 0 { block.backgroundColor = r.sunken }
                let p = NSMutableParagraphStyle()
                p.textBlocks = [block]
                p.alignment = switch table.align[x] { case .left: .left; case .center: .center; case .right: .right }
                let text = NSMutableAttributedString(attributedString: inline(cell.isEmpty ? " " : cell, r, base: y == 0 ? .systemFont(ofSize: 13, weight: .semibold) : font))
                text.append(NSAttributedString(string: "\n", attributes: [.font: font]))
                text.addAttribute(.paragraphStyle, value: p, range: NSRange(location: 0, length: text.length))
                out.append(text)
            }
        }
        // The next line's own break ends the last cell.
        out.deleteCharacters(in: NSRange(location: out.length - 1, length: 1))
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
            let text = String(parsed[run.range].characters)
            var real: String?
            if let link = run.link, WebLink.isWeb(link) {
                real = WebLink.realHost(text, link)
                a[.link] = link
                a[.underlineStyle] = NSUnderlineStyle.single.rawValue
            }
            out.append(NSAttributedString(string: text + (real.map { " (\($0))" } ?? ""), attributes: a))
        }
        return out
    }
}

/// A message's text. A label leaves out a table's lines and header color until a click puts a text view in its place,
/// so one with a table is drawn here, the way that text view does it.
final class BotBody: NSTextField {
    private var table: (storage: NSTextStorage, layout: NSLayoutManager, box: NSTextContainer)?

    override var attributedStringValue: NSAttributedString {
        didSet {
            table = nil
            guard Self.hasTable(attributedStringValue) else { return }
            let storage = NSTextStorage(attributedString: attributedStringValue), layout = NSLayoutManager(), box = NSTextContainer()
            box.lineFragmentPadding = 2
            layout.addTextContainer(box)
            storage.addLayoutManager(layout)
            table = (storage, layout, box)
        }
    }

    override class var cellClass: AnyClass? {
        get { Cell.self }
        set {}
    }

    /// Tables need the older text engine; the clicked text may start in the newer one, which stacks the cells.
    private final class Cell: NSTextFieldCell {
        override func setUpFieldEditorAttributes(_ editor: NSText) -> NSText {
            let editor = super.setUpFieldEditorAttributes(editor)
            if (controlView as? BotBody)?.table != nil { _ = (editor as? NSTextView)?.layoutManager }
            return editor
        }
    }

    private static func hasTable(_ s: NSAttributedString) -> Bool {
        var found = false
        s.enumerateAttribute(.paragraphStyle, in: NSRange(location: 0, length: s.length)) { v, _, stop in
            guard (v as? NSParagraphStyle)?.textBlocks.isEmpty == false else { return }
            found = true
            stop.pointee = true
        }
        return found
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let table, currentEditor() == nil else { return super.draw(dirtyRect) }
        let size = NSSize(width: bounds.width, height: .greatestFiniteMagnitude)
        if table.box.size != size { table.box.size = size }
        let glyphs = table.layout.glyphRange(for: table.box)
        table.layout.drawBackground(forGlyphRange: glyphs, at: .zero)
        table.layout.drawGlyphs(forGlyphRange: glyphs, at: .zero)
    }
}
