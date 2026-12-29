import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif

/// Seals notifications for one iPhone, which made the key: the relay and Apple carry them unread.
/// ChaCha20-Poly1305, as nonce + text + tag in base64.
public enum PushSeal {
    public static let keySize = 32
    /// Of the plain text: sealed and in base64 it has to fit Apple's 4 KB with what is around it.
    public static let maxText = 2400

    public static func newKey() -> Data { random(keySize) }

    static func random(_ count: Int) -> Data {
        var g = SystemRandomNumberGenerator()
        return Data((0..<count).map { _ in UInt8.random(in: .min ... .max, using: &g) })
    }

    /// nil: no usable key, or too long.
    public static func seal(_ text: Data, key: Data) -> String? {
        guard key.count == keySize, text.count <= maxText else { return nil }
        let nonce = random(12)
        #if canImport(CryptoKit)
        guard let n = try? ChaChaPoly.Nonce(data: nonce) else { return nil }
        return try? ChaChaPoly.seal(text, using: SymmetricKey(data: key), nonce: n).combined.base64EncodedString()
        #else
        return (nonce + ChaCha.seal([UInt8](text), key: [UInt8](key), nonce: [UInt8](nonce))).base64EncodedString()
        #endif
    }

    /// The same for the same `text` and phone, and nothing anyone else can tell from another (HMAC-SHA256).
    public static func mark(_ text: String, key: Data) -> String {
        func pad(_ x: UInt8) -> [UInt8] { (0..<64).map { ($0 < key.count ? [UInt8](key)[$0] : 0) ^ x } }
        let inner = SHA256Digest.hash(pad(0x36) + Array(text.utf8))
        return String(SHA256Digest.hex(pad(0x5c) + inner).prefix(32))
    }

    #if canImport(CryptoKit)
    public static func open(_ sealed: String, key: Data) -> Data? {
        guard key.count == keySize, let data = Data(base64Encoded: sealed), let box = try? ChaChaPoly.SealedBox(combined: data) else { return nil }
        return try? ChaChaPoly.open(box, using: SymmetricKey(data: key))
    }
    #endif
}

/// RFC 8439 for Linux servers, which have no CryptoKit; seals only. Checked against the RFC and CryptoKit.
enum ChaCha {
    /// The text sealed, then its tag.
    static func seal(_ text: [UInt8], key: [UInt8], nonce: [UInt8]) -> Data {
        var out = text
        for block in stride(from: 0, to: text.count, by: 64) {
            let stream = self.block(key, UInt32(block / 64 + 1), nonce)
            for i in block..<min(block + 64, text.count) { out[i] ^= stream[i - block] }
        }
        var mac = out + [UInt8](repeating: 0, count: (16 - out.count % 16) % 16)
        // No additional data: its length is 0.
        mac += [UInt8](repeating: 0, count: 8) + (0..<8).map { UInt8(truncatingIfNeeded: UInt64(text.count) >> (8 * $0)) }
        return Data(out + poly1305(mac, key: Array(block(key, 0, nonce)[0..<32])))
    }

    static func block(_ key: [UInt8], _ counter: UInt32, _ nonce: [UInt8]) -> [UInt8] {
        func word(_ b: [UInt8], _ i: Int) -> UInt32 { (0..<4).reduce(0) { $0 | UInt32(b[i * 4 + $1]) << (8 * UInt32($1)) } }
        let start: [UInt32] = [0x6170_7865, 0x3320_646e, 0x7962_2d32, 0x6b20_6574] + (0..<8).map { word(key, $0) } + [counter] + (0..<3).map { word(nonce, $0) }
        var s = start
        func quarter(_ a: Int, _ b: Int, _ c: Int, _ d: Int) {
            func turn(_ x: UInt32, _ n: UInt32) -> UInt32 { x << n | x >> (32 - n) }
            s[a] &+= s[b]; s[d] = turn(s[d] ^ s[a], 16)
            s[c] &+= s[d]; s[b] = turn(s[b] ^ s[c], 12)
            s[a] &+= s[b]; s[d] = turn(s[d] ^ s[a], 8)
            s[c] &+= s[d]; s[b] = turn(s[b] ^ s[c], 7)
        }
        for _ in 0..<10 {
            quarter(0, 4, 8, 12); quarter(1, 5, 9, 13); quarter(2, 6, 10, 14); quarter(3, 7, 11, 15)
            quarter(0, 5, 10, 15); quarter(1, 6, 11, 12); quarter(2, 7, 8, 13); quarter(3, 4, 9, 14)
        }
        return zip(s, start).flatMap { a, b in (0..<4).map { UInt8(truncatingIfNeeded: (a &+ b) >> (8 * UInt32($0))) } }
    }

    /// In 26-bit limbs, so products fit 64 bits.
    static func poly1305(_ text: [UInt8], key: [UInt8]) -> [UInt8] {
        func word(_ b: ArraySlice<UInt8>, _ i: Int) -> UInt64 { (0..<4).reduce(0) { $0 | UInt64(b[b.startIndex + i + $1]) << (8 * UInt64($1)) } }
        let k = key[...], m26: UInt64 = 0x3ff_ffff
        let r = [word(k, 0) & 0x3ff_ffff, word(k, 3) >> 2 & 0x3ff_ff03, word(k, 6) >> 4 & 0x3ff_c0ff, word(k, 9) >> 6 & 0x3f0_3fff, word(k, 12) >> 8 & 0xf_ffff]
        var h = [UInt64](repeating: 0, count: 5)
        for at in stride(from: 0, to: text.count, by: 16) {
            let part = text[at..<min(at + 16, text.count)]
            let b = (part + [1] + [UInt8](repeating: 0, count: 16 - part.count))[...]
            h[0] += word(b, 0) & m26
            h[1] += word(b, 3) >> 2 & m26
            h[2] += word(b, 6) >> 4 & m26
            h[3] += word(b, 9) >> 6 & m26
            h[4] += word(b, 12) >> 8 | UInt64(b[b.startIndex + 16]) << 24
            var d = [UInt64](repeating: 0, count: 5)
            for i in 0..<5 { for j in 0..<5 { d[(i + j) % 5] += h[i] * r[j] * (i + j >= 5 ? 5 : 1) } }
            var carry: UInt64 = 0
            for i in 0..<5 { d[i] += carry; carry = d[i] >> 26; h[i] = d[i] & m26 }
            h[0] += carry * 5
            h[1] += h[0] >> 26
            h[0] &= m26
        }
        for _ in 0..<2 {
            var carry: UInt64 = 0
            for i in 0..<5 { h[i] += carry; carry = h[i] >> 26; h[i] &= m26 }
            h[0] += carry * 5
        }
        // Less the prime, if it is that much.
        var g = h, carry: UInt64 = 5
        for i in 0..<5 { g[i] += carry; carry = g[i] >> 26; g[i] &= m26 }
        if carry > 0 { h = g }
        let words = [h[0] | h[1] << 26, h[1] >> 6 | h[2] << 20, h[2] >> 12 | h[3] << 14, h[3] >> 18 | h[4] << 8].map { $0 & 0xffff_ffff }
        var out: [UInt8] = [], over: UInt64 = 0
        for i in 0..<4 {
            over += words[i] + word(k, 16 + i * 4)
            out += (0..<4).map { UInt8(truncatingIfNeeded: over >> (8 * UInt64($0))) }
            over >>= 32
        }
        return out
    }
}
