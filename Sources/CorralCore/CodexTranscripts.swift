#if canImport(Darwin)
import Foundation

extension TranscriptIndexer {
    static func indexCodex(db: SQLiteDB, root: URL, changed: [String]?, chunkSize: Int) throws {
        let fm = FileManager.default
        func index(_ file: URL) throws {
            let name = file.deletingPathExtension().lastPathComponent
            guard file.pathExtension == "jsonl", name.hasPrefix("rollout-"),
                  UUID(uuidString: String(name.suffix(36))) != nil,
                  (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return }
            try autoreleasepool {
                try indexJSONL(db: db, file: file, agent: .codex, sessionId: String(name.suffix(36)),
                               chunkSize: chunkSize, host: nil)
            }
        }
        if let changed, !changed.isEmpty, changed.allSatisfy({ $0.hasSuffix(".jsonl") }) {
            let base = root.resolvingSymlinksInPath().path + "/"
            for path in Set(changed) {
                let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
                if url.path.hasPrefix(base) { try index(url) }
            }
        } else if let entries = fm.enumerator(at: root.resolvingSymlinksInPath(), includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]) {
            for case let file as URL in entries { try index(file) }
        }
    }

    /// What a line worth parsing holds; most of a rollout's bytes (tool output, reasoning) has none of these.
    private static let codexKinds = ["session_meta", "user_message", "agent_message", "item_completed"].map { Data("\"\($0)\"".utf8) }

    static func parseCodex(db: SQLiteDB, lines: [Data], key: String, state: inout ParseState) throws {
        for line in lines where codexKinds.contains(where: { line.range(of: $0) != nil }) {
            guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let payload = obj["payload"] as? [String: Any] else { continue }
            if obj["type"] as? String == "session_meta" {
                state.cwd = payload["cwd"] as? String
                continue
            }
            guard obj["type"] as? String == "event_msg" else { continue }
            let role: String
            let text: String?
            switch payload["type"] as? String {
            case "user_message":
                role = "user"
                text = payload["message"] as? String
            case "agent_message":
                role = "assistant"
                text = payload["message"] as? String
            case "item_completed":
                guard let item = payload["item"] as? [String: Any],
                      let type = item["type"] as? String, type == "UserMessage" || type == "AgentMessage",
                      let blocks = item["content"] as? [[String: Any]] else { continue }
                role = type == "UserMessage" ? "user" : "assistant"
                text = blocks.compactMap { $0["text"] as? String }.joined(separator: "\n")
            default: continue
            }
            guard let text, !text.isEmpty else { continue }
            let ts = Conversation.timestamp(obj["timestamp"]) ?? 0
            if ts > 0 {
                state.created = min(ts, state.created ?? ts)
                state.updated = max(ts, state.updated ?? ts)
            }
            if role == "user", state.firstPrompt == nil { state.firstPrompt = firstLine(text) }
            try SearchIndex.insertDoc(db: db, key: key, role: role, ts: ts, text: text)
        }
    }
}
#endif
