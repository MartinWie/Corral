import CorralWire
import Testing

struct TypedMessageTests {
    @Test func cleanKeepsLinesAndTabsOnly() {
        #expect(TypedMessage.clean("a\r\nb\rc\nd\te") == "a\nb\nc\nd\te")
        #expect(TypedMessage.clean("x\u{1b}[201~\u{3}\u{7f}y") == "x[201~y")
        #expect(TypedMessage.clean("Grüße 👋") == "Grüße 👋")
    }

    @Test func severalLinesAreOnePaste() {
        #expect(TypedMessage.payload("one", bracketedPaste: true) == "one")
        #expect(TypedMessage.payload("a\nb", bracketedPaste: true) == "\u{1b}[200~a\nb\u{1b}[201~")
        #expect(TypedMessage.payload("a\nb", bracketedPaste: false) == "a\rb")
    }
}
