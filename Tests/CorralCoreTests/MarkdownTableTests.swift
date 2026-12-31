@testable import CorralWire
import Testing

@Suite struct MarkdownTableTests {
    @Test func aTableIsReadBetweenProse() {
        let blocks = MarkdownBlock.split("Prices:\n\n| Name | Cost |\n|:-----|-----:|\n| Tea | 2 |\n| `a \\| b` |\n\nDone.")
        #expect(blocks == [.prose("Prices:"),
                           .table(.init(header: ["Name", "Cost"], align: [.left, .right], rows: [["Tea", "2"], ["`a | b`", ""]])),
                           .prose("Done.")])
    }

    @Test func framesAreOptionalAndExtraCellsGo() {
        guard case .table(let t)? = MarkdownBlock.split("a | b\n--- | :-:\n1 | 2 | 3").first else { return #expect(Bool(false)) }
        #expect(t == .init(header: ["a", "b"], align: [.left, .center], rows: [["1", "2"]]))
    }

    @Test(arguments: ["a | b\nc | d", "one\n---\ntwo", "| a | b |\n|---|", "```\n| a |\n|---|\n```", "| a |"])
    func whatOnlyLooksLikeOneStays(_ text: String) {
        #expect(!MarkdownBlock.split(text).contains { if case .table = $0 { true } else { false } })
    }

    @Test func aTableEndsAtACodeBlock() {
        #expect(MarkdownBlock.split("| a |\n|---|\n| 1 |\n```\nx | y\n```").count == 2)
        #expect(MarkdownBlock.split("a \\ b\\").first == .prose("a \\ b\\"))
    }

    @Test func headingsListsQuotesAndRules() {
        let blocks = MarkdownBlock.split("## What changed\nTwo things:\n- **one**\n  goes on\n  1. inner\n- [x] two\n\n- three\n\nAfter.\n> said\n> twice\n---\n#tag and -5 stay")
        #expect(blocks == [.heading(2, "What changed"), .prose("Two things:"),
                           .list([.init(depth: 0, mark: .bullet, text: "**one**\ngoes on"), .init(depth: 1, mark: .number("1."), text: "inner"),
                                  .init(depth: 0, mark: .box(true), text: "two"), .init(depth: 0, mark: .bullet, text: "three")]),
                           .prose("After."), .quote("said\ntwice"), .rule, .prose("#tag and -5 stay")])
        // Code keeps its marks, also in a list.
        #expect(MarkdownBlock.split("1. run\n   ```\n   - x\n   ```\n2. done")
            == [.list([.init(depth: 0, mark: .number("1."), text: "run")]), .code("   - x"), .list([.init(depth: 0, mark: .number("2."), text: "done")])])
        #expect(MarkdownBlock.split("**bold** start\n2026. was a year\n-") == [.prose("**bold** start\n2026. was a year\n-")])
    }
}
