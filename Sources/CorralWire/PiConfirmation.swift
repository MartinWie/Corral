import Foundation

/// Pi's confirm hook carries only the title. Review the actual selector in the live viewport,
/// never the conversation or scrollback. Both the phone and server must see the same request.
public struct PiConfirmation: Equatable, Sendable {
    public let text: String
    public let yesSelected: Bool

    /// Only a fixed-length decimal nonce may appear in the private CSI reply.
    public static func nonce(_ token: String) -> String? {
        let parts = token.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0].utf8.count == 30, parts[0].utf8.allSatisfy({ (48...57).contains($0) }),
              parts[1].utf8.count == 64, parts[1].utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        return String(parts[0])
    }

    public static func request(lines: [String], token: String) -> Self? {
        let rows = lines.map { $0.trimmingCharacters(in: .whitespaces) }
        let borders = rows.indices.filter { rows[$0].hasPrefix("────────") && rows[$0].allSatisfy { $0 == "─" } }
        guard let bottom = borders.last, let top = borders.dropLast().last, bottom - top >= 10,
              rows[bottom - 1].isEmpty, rows[bottom - 3].isEmpty,
              rows[bottom - 6].isEmpty, rows[top + 1].isEmpty else { return nil }
        let yesSelected = rows[bottom - 5] == "→ Yes" && rows[bottom - 4] == "No"
        guard yesSelected || (rows[bottom - 5] == "Yes" && rows[bottom - 4] == "→ No") else { return nil }
        // Enter only approves when Yes is selected. Don't guess at remapped keys.
        let hints = rows[bottom - 2].split(separator: " ")
        guard hints.count == 6, hints.prefix(4).elementsEqual(["↑↓", "navigate", "enter", "select"]),
              ["escape/ctrl+c", "escape", "esc/ctrl+c", "esc"].contains(String(hints[4])), hints[5] == "cancel" else { return nil }
        // Preserve indentation inside the request, removing just Pi's one-column padding.
        let body = lines[(top + 2)..<(bottom - 6)].map { line in
            var text = line[...]
            if text.first == " " { text = text.dropFirst() }
            while text.last == " " { text = text.dropLast() }
            return String(text)
        }.joined(separator: "\n")
        guard !body.isEmpty, body.utf8.count <= 32_768, nonce(token) != nil,
              token.suffix(64) == SHA256Digest.hex(Array(body.utf8)) else { return nil }
        return Self(text: body, yesSelected: yesSelected)
    }
}
