import Foundation

/// An agent's text cut into what is drawn differently.
public enum MarkdownBlock: Equatable, Sendable {
    case prose(String)
    case code(String)
    case table(MarkdownTable)
    case heading(Int, String)
    case list([MarkdownItem])
    case quote(String)
    case rule

    public static func split(_ text: String) -> [MarkdownBlock] {
        var out: [MarkdownBlock] = [], code = false, current: [Substring] = [], i = 0
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        func flush() {
            let t = current.joined(separator: "\n").trimmingCharacters(in: .newlines)
            if !t.isEmpty { out.append(code ? .code(t) : .prose(t)) }
            current = []
        }
        func add(_ block: MarkdownBlock, to end: Int) {
            flush()
            out.append(block)
            i = end
        }
        while i < lines.count {
            let line = lines[i].trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("```") {
                flush()
                code.toggle()
            } else if code {
                current.append(lines[i])
            } else if let (table, end) = MarkdownTable.read(lines, at: i) {
                add(.table(table), to: end)
                continue
            } else if let (items, end) = MarkdownItem.read(lines, at: i) {
                add(.list(items), to: end)
                continue
            } else if let (level, title) = heading(line) {
                add(.heading(level, title), to: i + 1)
                continue
            } else if line.hasPrefix(">") {
                var said: [String] = [], end = i
                while end < lines.count, case let l = lines[end].trimmingCharacters(in: .whitespaces), l.hasPrefix(">") {
                    said.append(l.dropFirst().trimmingCharacters(in: .whitespaces))
                    end += 1
                }
                add(.quote(said.joined(separator: "\n")), to: end)
                continue
            } else if line.count >= 3, let mark = line.first, "-*_".contains(mark), line.allSatisfy({ $0 == mark }) {
                add(.rule, to: i + 1)
                continue
            } else {
                current.append(lines[i])
            }
            i += 1
        }
        flush()
        return out
    }

    private static func heading(_ line: String) -> (Int, String)? {
        let level = line.prefix { $0 == "#" }.count
        guard (1...6).contains(level), line.dropFirst(level).first == " " else { return nil }
        let title = line.dropFirst(level).trimmingCharacters(in: .whitespaces)
        return title.isEmpty ? nil : (level, title)
    }
}

/// A line of a list.
public struct MarkdownItem: Equatable, Sendable {
    public enum Mark: Equatable, Sendable { case bullet, number(String), box(Bool) }

    /// How many lists it is in, from 0.
    public var depth: Int
    public var mark: Mark
    public var text: String

    public init(depth: Int, mark: Mark, text: String) {
        self.depth = depth
        self.mark = mark
        self.text = text
    }

    /// The list that begins at `at`, and the first line after it.
    static func read(_ lines: [Substring], at: Int) -> (items: [MarkdownItem], end: Int)? {
        var out: [MarkdownItem] = [], indents: [Int] = [], i = at, end = at
        while i < lines.count {
            if let (indent, mark, text) = item(lines[i]) {
                while let last = indents.last, last > indent { indents.removeLast() }
                if indents.last != indent { indents.append(indent) }
                out.append(MarkdownItem(depth: indents.count - 1, mark: mark, text: text))
            } else if out.isEmpty {
                return nil
            } else {
                let line = lines[i].trimmingCharacters(in: .whitespaces)
                if !line.isEmpty {
                    // An item goes on in indented lines; code has its own look.
                    guard lines[i].first == " " || lines[i].first == "\t", !line.hasPrefix("```"), i == end else { break }
                    out[out.count - 1].text += "\n" + line
                } else {
                    // Between items, or the end: the next line tells.
                    i += 1
                    continue
                }
            }
            i += 1
            end = i
        }
        return out.isEmpty ? nil : (out, end)
    }

    private static func item(_ line: Substring) -> (indent: Int, mark: Mark, text: String)? {
        let indent = line.prefix { $0 == " " || $0 == "\t" }
        var rest = line.dropFirst(indent.count), mark = Mark.bullet
        if let c = rest.first, "-*+•".contains(c) {
            rest = rest.dropFirst()
        } else {
            let digits = rest.prefix { $0.isASCII && $0.isNumber }
            guard (1...3).contains(digits.count), let dot = rest.dropFirst(digits.count).first, dot == "." || dot == ")" else { return nil }
            mark = .number(digits + ".")
            rest = rest.dropFirst(digits.count + 1)
        }
        guard rest.first == " " else { return nil }
        var text = rest.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return nil }
        for (box, done) in [("[ ] ", false), ("[x] ", true), ("[X] ", true)] where text.hasPrefix(box) {
            mark = .box(done)
            text = String(text.dropFirst(box.count))
        }
        return (indent.reduce(0) { $0 + ($1 == "\t" ? 4 : 1) }, mark, text)
    }
}
