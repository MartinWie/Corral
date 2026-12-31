import Foundation
#if canImport(Glibc)
import Glibc
#endif

extension Data {
    /// The non-empty lines, as slices with this data's indices: `split(separator: 0x0A)`, but scanned
    /// with `memchr` (the generic split goes byte by byte, most of a transcript's reading time).
    func lineSlices() -> [Data] {
        var ranges: [Range<Int>] = []
        withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            var from = 0
            while from < bytes.count {
                let end = memchr(base + from, 0x0A, bytes.count - from).map { UnsafeRawPointer($0) - base } ?? bytes.count
                if end > from { ranges.append(from..<end) }
                from = end + 1
            }
        }
        return ranges.map { self[(startIndex + $0.lowerBound)..<(startIndex + $0.upperBound)] }
    }
}
