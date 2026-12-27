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
}
