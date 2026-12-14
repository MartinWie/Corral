import Foundation

/// Claude's AskUserQuestion: its questions, and the keys that answer them in Claude's menu.
public enum ClaudeQuestion {
    public struct Question: Equatable, Sendable {
        public var question: String
        public var header: String
        public var multiSelect: Bool
        public var options: [String]
    }

    /// The tool input's questions; nil unless each has 1…9 options (digits pick them).
    public static func parse(_ json: String) -> [Question]? {
        guard let o = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
              let list = o["questions"] as? [[String: Any]], !list.isEmpty else { return nil }
        let questions = list.compactMap { q -> Question? in
            guard let text = q["question"] as? String,
                  let options = (q["options"] as? [[String: Any]])?.compactMap({ $0["label"] as? String }),
                  (1...9).contains(options.count) else { return nil }
            return Question(question: text, header: q["header"] as? String ?? "", multiSelect: q["multiSelect"] as? Bool == true,
                            options: options)
        }
        return questions.count == list.count ? questions : nil
    }

    static let down = Data("\u{1b}[B".utf8), next = Data("\u{1b}[C".utf8), enter = Data("\r".utf8)

    /// The keys, one write each, that pick `picks` (option indexes per question): a digit picks a single
    /// choice and moves on, or toggles a multiple one. One question alone has no tabs: a multiple one
    /// ends on its Submit row (↓ stops there). Several end on the Submit tab, whose first item submits.
    /// Nil when the picks don't fit the questions.
    public static func keys(_ questions: [Question], picks: [[Int]]) -> [Data]? {
        guard picks.count == questions.count else { return nil }
        var keys: [Data] = []
        for (q, p) in zip(questions, picks) {
            guard !p.isEmpty, Set(p).count == p.count, p.allSatisfy(q.options.indices.contains),
                  q.multiSelect || p.count == 1 else { return nil }
            keys += p.map { Data(String($0 + 1).utf8) }
            if q.multiSelect {
                keys += questions.count == 1 ? Array(repeating: down, count: q.options.count + 2) + [enter] : [next]
            }
        }
        if questions.count > 1 { keys.append(Data("1".utf8)) }
        return keys
    }
}
