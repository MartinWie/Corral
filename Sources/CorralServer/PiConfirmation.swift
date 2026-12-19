import CorralCore
import Foundation

/// Pi's confirm hook carries only the title. The server reads the actual selector from the live viewport,
/// never the conversation or scrollback, and offers it to phones as an ordinary prompt.
struct PiConfirmation: Equatable, Sendable {
    let text: String
    let yesSelected: Bool

    /// Only a fixed-length decimal nonce may appear in the private CSI reply.
    static func nonce(_ token: String) -> String? {
        let parts = token.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0].utf8.count == 30, parts[0].utf8.allSatisfy({ (48...57).contains($0) }),
              parts[1].utf8.count == 64, parts[1].utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        return String(parts[0])
    }

    static func request(lines: [String], token: String) -> Self? {
        guard nonce(token) != nil else { return nil }
        let rows = lines.map { $0.trimmingCharacters(in: .whitespaces) }
        let borders = rows.indices.filter { rows[$0].hasPrefix("────────") && rows[$0].allSatisfy { $0 == "─" } }
        guard let bottom = borders.last, bottom >= 10, rows[bottom - 1].isEmpty, rows[bottom - 3].isEmpty,
              rows[bottom - 6].isEmpty else { return nil }
        let yesSelected = rows[bottom - 5] == "→ Yes" && rows[bottom - 4] == "No"
        guard yesSelected || (rows[bottom - 5] == "Yes" && rows[bottom - 4] == "→ No") else { return nil }
        // Enter only approves when Yes is selected. Don't guess at remapped keys.
        let hints = rows[bottom - 2].split(separator: " ")
        guard hints.count == 6, hints.prefix(4).elementsEqual(["↑↓", "navigate", "enter", "select"]),
              ["escape/ctrl+c", "escape", "esc/ctrl+c", "esc"].contains(String(hints[4])), hints[5] == "cancel" else { return nil }
        // A rule inside the body looks like the top border: the digest tells which one is.
        for top in borders.dropLast().reversed() where bottom - top >= 10 && rows[top + 1].isEmpty {
            // Preserve indentation inside the request, removing just Pi's one-column padding.
            let body = lines[(top + 2)..<(bottom - 6)].map { line in
                var text = line[...]
                if text.first == " " { text = text.dropFirst() }
                while text.last == " " { text = text.dropLast() }
                return String(text)
            }.joined(separator: "\n")
            guard body.utf8.count <= 32_768 else { return nil }
            if !body.isEmpty, token.suffix(64) == SHA256Digest.hex(Array(body.utf8)) {
                return Self(text: body, yesSelected: yesSelected)
            }
        }
        return nil
    }

    /// Kitty key releases, focus and mouse reports, and replies to the program's queries (`CSI ?`/`CSI >`
    /// reports, OSC, DCS): the terminal speaking, not the user choosing. No key starts that way.
    static func passive(_ bytes: Data) -> Bool {
        guard let s = String(data: bytes, encoding: .utf8) else { return false }
        if s == "\u{1b}[I" || s == "\u{1b}[O" { return true }
        if s.hasPrefix("\u{1b}]") || s.hasPrefix("\u{1b}P") { return s.hasSuffix("\u{1b}\\") || s.hasSuffix("\u{7}") }
        guard s.hasPrefix("\u{1b}["), let final = s.last else { return false }
        let params = s.dropFirst(2).dropLast()
        if params.first == "?" || params.first == ">" {
            return final.isASCII && final.isLetter && params.dropFirst().allSatisfy { $0.isASCII && ($0.isNumber || ";:$".contains($0)) }
        }
        if params.first == "<" {
            return (final == "M" || final == "m") && params.dropFirst().allSatisfy { $0.isASCII && ($0.isNumber || $0 == ";") }
        }
        return (final.isASCII && final.isLetter || final == "~") && params.hasSuffix(":3")
            && params.allSatisfy { $0.isASCII && ($0.isNumber || $0 == ";" || $0 == ":") }
    }
}
