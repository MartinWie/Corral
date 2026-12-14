import Foundation
import Testing
@testable import CorralCore

/// The keys that answer Claude's question menu (checked against Claude Code by hand: a digit picks a single
/// choice and moves on or toggles a multiple one, → leaves a tab, ↓ stops on Submit, "1" submits the review).
struct ClaudeQuestionTests {
    private func q(_ multi: Bool = false, _ n: Int = 3) -> ClaudeQuestion.Question {
        .init(question: "Q", header: "H", multiSelect: multi, options: (1...n).map { "o\($0)" })
    }
    private func text(_ keys: [Data]?) -> [String]? { keys?.map { String(decoding: $0, as: UTF8.self) } }

    @Test func picksBecomeKeys() {
        #expect(text(ClaudeQuestion.keys([q()], picks: [[1]])) == ["2"])
        #expect(text(ClaudeQuestion.keys([q(true)], picks: [[0, 2]])) == ["1", "3"] + Array(repeating: "\u{1b}[B", count: 5) + ["\r"])
        #expect(text(ClaudeQuestion.keys([q(), q(true)], picks: [[1], [0, 2]])) == ["2", "1", "3", "\u{1b}[C", "1"])
        #expect(text(ClaudeQuestion.keys([q(true), q()], picks: [[2], [0]])) == ["3", "\u{1b}[C", "1", "1"])
    }

    @Test func picksThatDontFitAreRefused() {
        #expect(ClaudeQuestion.keys([q()], picks: []) == nil)
        #expect(ClaudeQuestion.keys([q()], picks: [[]]) == nil)
        #expect(ClaudeQuestion.keys([q()], picks: [[0, 1]]) == nil, "one choice only")
        #expect(ClaudeQuestion.keys([q()], picks: [[3]]) == nil)
        #expect(ClaudeQuestion.keys([q(true)], picks: [[1, 1]]) == nil)
    }

    @Test func toolInputParses() {
        let json = #"{"questions":[{"question":"Pick","header":"P","multiSelect":true,"options":[{"label":"A","description":"a"},{"label":"B"}]}]}"#
        #expect(ClaudeQuestion.parse(json) == [.init(question: "Pick", header: "P", multiSelect: true, options: ["A", "B"])])
        #expect(ClaudeQuestion.parse(#"{"questions":[{"question":"Pick","options":[]}]}"#) == nil)
        #expect(ClaudeQuestion.parse("{") == nil)
    }
}
