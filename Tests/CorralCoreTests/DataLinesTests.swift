@testable import CorralCore
import Foundation
import Testing

struct DataLinesTests {
    @Test(arguments: ["", "\n", "\n\n", "a", "a\n", "\na", "a\nb", "a\n\n\nb\n", "a\r\nb\r\n\r\n", "{\"a\":1}\n{\"cut", "ü→\n\u{0}\n"])
    func sameAsSplit(_ text: String) {
        let whole = Data(text.utf8)
        // A slice too: its indices don't start at 0, and callers count offsets with them.
        let slice = Data("xx\n\(text)\nyy".utf8)[3..<(3 + whole.count)]
        for data in [whole, slice] {
            let want = data.split(separator: 0x0A), got = data.lineSlices()
            #expect(got == want)
            #expect(got.map(\.startIndex) == want.map(\.startIndex))
            #expect(got.map(\.endIndex) == want.map(\.endIndex))
        }
    }
}
