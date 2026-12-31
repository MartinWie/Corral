import Foundation
#if canImport(ImageIO)
import ImageIO

/// Makes images smaller, without decoding them whole.
public enum ImageScaler {
    /// Upright, at most `side` on its longer one, as JPEG.
    public static func jpeg(_ data: Data, side: Int) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int,
              ImageSize(w, h)?.isSafe == true,
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: side,
              ] as CFDictionary) else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        return CGImageDestinationFinalize(dest) ? out as Data : nil
    }
}
#endif

/// An image's size from the first bytes of its file, also where there is no ImageIO.
public struct ImageSize: Equatable, Sendable {
    public var width: Int
    public var height: Int

    /// A small file can still decode to gigabytes.
    var isSafe: Bool { width <= 100_000_000 / height }

    public init?(_ width: Int, _ height: Int) {
        guard width > 0, height > 0 else { return nil }
        self.width = width
        self.height = height
    }

    /// PNG, JPEG, GIF and WebP.
    public init?(header data: Data) {
        let b = [UInt8](data)
        func big(_ i: Int) -> Int { Int(b[i]) << 8 | Int(b[i + 1]) }
        func little(_ i: Int) -> Int { Int(b[i + 1]) << 8 | Int(b[i]) }
        func ascii(_ i: Int, _ s: String) -> Bool { b.count >= i + s.utf8.count && b[i...].starts(with: s.utf8) }
        if ascii(1, "PNG"), b.count >= 24 {
            self.init(big(16) << 16 | big(18), big(20) << 16 | big(22))
        } else if ascii(0, "GIF8"), b.count >= 10 {
            self.init(little(6), little(8))
        } else if ascii(0, "RIFF"), ascii(8, "WEBP"), b.count >= 30 {
            if ascii(12, "VP8X") {
                self.init((little(24) | Int(b[26]) << 16) + 1, (little(27) | Int(b[29]) << 16) + 1)
            } else if ascii(12, "VP8L") {
                let bits = little(21) | little(23) << 16
                self.init(bits & 0x3FFF + 1, bits >> 14 & 0x3FFF + 1)
            } else {
                self.init(little(26) & 0x3FFF, little(28) & 0x3FFF)
            }
        } else if b.starts(with: [0xFF, 0xD8]) {
            var i = 2
            while i + 9 <= b.count, b[i] == 0xFF {
                // A frame header; C4, C8 and CC are tables.
                if (0xC0...0xCF).contains(b[i + 1]), ![0xC4, 0xC8, 0xCC].contains(b[i + 1]) {
                    self.init(big(i + 7), big(i + 5))
                    return
                }
                i += b[i + 1] == 0xFF ? 1 : 2 + big(i + 2)
            }
            return nil
        } else {
            return nil
        }
    }
}
