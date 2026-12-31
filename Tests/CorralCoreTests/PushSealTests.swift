@testable import CorralWire
import CryptoKit
import Foundation
import Testing

struct PushSealTests {
    func bytes(_ hex: String) -> [UInt8] {
        let h = Array(hex.filter { !$0.isWhitespace })
        return stride(from: 0, to: h.count, by: 2).map { UInt8(String(h[$0...$0 + 1]), radix: 16)! }
    }

    /// RFC 8439: 2.3.2, 2.5.2, and the tag's edge cases of A.3.
    @Test func itFollowsTheStandard() {
        let key = (0..<32).map(UInt8.init)
        #expect(ChaCha.block(key, 1, bytes("000000090000004a00000000")) == bytes("""
            10f1e7e4d13b5915500fdd1fa32071c4c7d1f4c733c068030422aa9ac3d46c4e
            d2826446079faa0914c2d705d98b02a2b5129cd1de164eb9cbd083e8a2503c4e
            """))
        #expect(ChaCha.poly1305(Array("Cryptographic Forum Research Group".utf8), key: bytes("85d6be7857556d337f4452fe42d506a80103808afb0db2fd4abff6af4149f51b"))
            == bytes("a8061dc1305136c6c22b8baf0c0127a9"))
        let two = [2] + [UInt8](repeating: 0, count: 31), full = [UInt8](repeating: 255, count: 16)
        #expect(ChaCha.poly1305(full, key: two) == [3] + [UInt8](repeating: 0, count: 15))
        #expect(ChaCha.poly1305([2] + [UInt8](repeating: 0, count: 15), key: [2] + [UInt8](repeating: 0, count: 15) + full) == [3] + [UInt8](repeating: 0, count: 15))
        let one = [1] + [UInt8](repeating: 0, count: 31)
        #expect(ChaCha.poly1305(full + [0xf0] + [UInt8](repeating: 255, count: 15) + [0x11] + [UInt8](repeating: 0, count: 15), key: one) == [5] + [UInt8](repeating: 0, count: 15))
    }

    /// What a Linux server seals, the iPhone opens.
    @Test func bothWaysAreTheSame() throws {
        for size in Array(0...130) + [255, 256, 1000, PushSeal.maxText] {
            let key = PushSeal.newKey(), nonce = PushSeal.random(12), text = PushSeal.random(size)
            let theirs = try ChaChaPoly.seal(text, using: SymmetricKey(data: key), nonce: .init(data: nonce)).combined
            #expect(nonce + ChaCha.seal([UInt8](text), key: [UInt8](key), nonce: [UInt8](nonce)) == theirs, "\(size)")
        }
    }

    @Test func onlyTheKeyOpensIt() throws {
        let key = PushSeal.newKey(), text = Data("Ada: done".utf8), sealed = try #require(PushSeal.seal(text, key: key))
        #expect(PushSeal.open(sealed, key: key) == text && PushSeal.open(sealed, key: PushSeal.newKey()) == nil && PushSeal.seal(text, key: key) != sealed)
        var changed = try #require(Data(base64Encoded: sealed))
        changed[14] ^= 1
        #expect(PushSeal.open(changed.base64EncodedString(), key: key) == nil && PushSeal.open("no", key: key) == nil)
        #expect(PushSeal.seal(text, key: Data([1])) == nil && PushSeal.seal(Data(count: PushSeal.maxText + 1), key: key) == nil)
        #expect(try #require(PushSeal.seal(Data(count: PushSeal.maxText), key: key)).count <= 3400)
    }
}
