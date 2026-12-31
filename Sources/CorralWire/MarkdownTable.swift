import Foundation

/// A table as agents write it (GitHub's Markdown): a header, a line of dashes, rows.
public struct MarkdownTable: Equatable, Sendable {
    public enum Align: Sendable { case left, center, right }

    public var header: [String]
    public var align: [Align]
    /// Each as long as the header.
    public var rows: [[String]]

    /// The table that begins at `at`, and the first line after it.
    public static func read<S: StringProtocol>(_ lines: [S], at: Int) -> (table: MarkdownTable, end: Int)? {
        guard at + 1 < lines.count, lines[at].contains("|"), let align = dashes(lines[at + 1]) else { return nil }
        let header = cells(lines[at])
        guard header.count == align.count else { return nil }
        var rows: [[String]] = [], i = at + 2
        while i < lines.count, lines[i].contains("|"), !lines[i].trimmingCharacters(in: .whitespaces).hasPrefix("```") {
            let row = cells(lines[i]).prefix(header.count)
            rows.append(row + Array(repeating: "", count: header.count - row.count))
            i += 1
        }
        return (MarkdownTable(header: header, align: align, rows: rows), i)
    }

    private static func dashes(_ line: some StringProtocol) -> [Align]? {
        guard line.contains("-"), line.allSatisfy({ "|:- \t\r".contains($0) }), line.contains("|") else { return nil }
        let marks = cells(line)
        guard marks.allSatisfy({ $0.contains("-") }) else { return nil }
        return marks.map { m in m.hasSuffix(":") ? m.hasPrefix(":") ? .center : .right : .left }
    }

    /// Split at each `|` that isn't escaped; those at the ends are only a frame.
    private static func cells(_ line: some StringProtocol) -> [String] {
        var out: [String] = [], cell = "", escaped = false
        for c in line.trimmingCharacters(in: .whitespaces) {
            if escaped {
                cell += c == "|" ? "|" : "\\\(c)"
                escaped = false
            } else if c == "\\" {
                escaped = true
            } else if c == "|" {
                out.append(cell)
                cell = ""
            } else {
                cell.append(c)
            }
        }
        if escaped { cell += "\\" }
        out.append(cell)
        out = out.map { $0.trimmingCharacters(in: .whitespaces) }
        if out.count > 1, out.first == "" { out.removeFirst() }
        if out.count > 1, out.last == "" { out.removeLast() }
        return out
    }
}

/// An agent's text cut into what is drawn differently.
public enum MarkdownBlock: Equatable, Sendable {
    case prose(String)
    case code(String)
    case table(MarkdownTable)

    public static func split(_ text: String) -> [MarkdownBlock] {
        var out: [MarkdownBlock] = [], code = false, current: [Substring] = [], i = 0
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        func flush() {
            let t = current.joined(separator: "\n").trimmingCharacters(in: .newlines)
            if !t.isEmpty { out.append(code ? .code(t) : .prose(t)) }
            current = []
        }
        while i < lines.count {
            if lines[i].trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                flush()
                code.toggle()
            } else if !code, let (table, end) = MarkdownTable.read(lines, at: i) {
                flush()
                out.append(.table(table))
                i = end
                continue
            } else {
                current.append(lines[i])
            }
            i += 1
        }
        flush()
        return out
    }
}
