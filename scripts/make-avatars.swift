// Bots' profile pictures from generated art: swift scripts/make-avatars.swift <folder with a-<name>.png and b-<name>.png>
// a-: drawn, scaled to 256 px. b-: pixel art, read back to one real pixel per block with few colors.
// Re-encoded either way, so no C2PA/EXIF chunks remain.
import AppKit

let from = URL(fileURLWithPath: CommandLine.arguments[1])
let to = URL(fileURLWithPath: "Resources/app/avatars")
try FileManager.default.createDirectory(at: to, withIntermediateDirectories: true)

struct Pixels {
    let side: Int
    var data: [UInt8]
    init(side: Int, data: [UInt8]? = nil) { self.side = side; self.data = data ?? [UInt8](repeating: 255, count: side * side * 4) }
    init(_ image: CGImage, side: Int) {
        self.init(side: side)
        data.withUnsafeMutableBytes { raw in
            let ctx = CGContext(data: raw.baseAddress, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            ctx.interpolationQuality = .high
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
        }
    }
    func at(_ x: Int, _ y: Int) -> SIMD3<Float> { let i = (y * side + x) * 4; return [Float(data[i]), Float(data[i + 1]), Float(data[i + 2])] }
    func write(_ url: URL) throws {
        var copy = data
        let png = copy.withUnsafeMutableBytes { raw in
            CGContext(data: raw.baseAddress, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!.makeImage()!
        }
        // AppKit adds an eXIf chunk of its own: only what the picture needs stays.
        let made = [UInt8](NSBitmapImageRep(cgImage: png).representation(using: .png, properties: [:])!)
        var out = Array(made[..<8]), i = 8
        while i < made.count {
            let length = made[i..<i + 4].reduce(0) { $0 << 8 | Int($1) } + 12
            if made[i + 4..<i + 8].elementsEqual("eXIf".utf8) == false { out += made[i..<i + length] }
            i += length
        }
        try Data(out).write(to: url)
    }
}

func distance(_ a: SIMD3<Float>, _ b: SIMD3<Float>) -> Float { let d = a - b; return (d * d).sum() }

/// Block size and offset along one axis: where the color changes pile up.
func grid(_ change: [Float]) -> (size: Double, offset: Double) {
    let n = change.count, mean = change.reduce(0, +) / Float(n)
    var best = (score: -Double.infinity, size: 20.0, offset: 0.0)
    for size in stride(from: 14.0, through: 40.0, by: 0.05) {
        for offset in stride(from: 0.0, to: size, by: 1) {
            var sum = 0.0, count = 0.0, x = offset
            while x < Double(n) - 1 {
                let i = Int(x.rounded())
                if i > 0 { sum += Double(max(change[i], change[max(0, i - 1)], change[min(n - 1, i + 1)]) - mean); count += 1 }
                x += size
            }
            // Half the size fits as well with every second line empty: the average per line decides.
            let score = sum / count.squareRoot()
            if score > best.score { best = (score, size, offset) }
        }
    }
    return (best.size, best.offset)
}

/// `count` colors (k-means from the most frequent ones).
func palette(_ colors: [SIMD3<Float>], count: Int) -> [SIMD3<Float>] {
    var bins: [SIMD3<Int>: Int] = [:]
    for c in colors { bins[SIMD3(Int(c.x) / 24, Int(c.y) / 24, Int(c.z) / 24), default: 0] += 1 }
    var centers: [SIMD3<Float>] = []
    for (b, _) in bins.sorted(by: { ($0.value, $0.key.x, $0.key.y, $0.key.z) > ($1.value, $1.key.x, $1.key.y, $1.key.z) }) {
        let c = SIMD3<Float>(Float(b.x), Float(b.y), Float(b.z)) * 24 + 12
        if centers.allSatisfy({ distance($0, c) > 900 }) { centers.append(c) }
        if centers.count == count { break }
    }
    for _ in 0..<12 {
        var sums = [SIMD3<Float>](repeating: .zero, count: centers.count), n = [Float](repeating: 0, count: centers.count)
        for c in colors { let i = centers.indices.min { distance(centers[$0], c) < distance(centers[$1], c) }!; sums[i] += c; n[i] += 1 }
        for i in centers.indices where n[i] > 0 { centers[i] = sums[i] / n[i] }
    }
    return centers
}

func pixelArt(_ image: CGImage) -> Pixels {
    let side = 1024, p = Pixels(image, side: side)
    var across = [Float](repeating: 0, count: side), down = across
    for y in 0..<side { for x in 1..<side { across[x] += distance(p.at(x, y), p.at(x - 1, y)).squareRoot(); down[x] += distance(p.at(y, x), p.at(y, x - 1)).squareRoot() } }
    let gx = grid(across), gy = grid(down)
    let n = Int((Double(side) / ((gx.size + gy.size) / 2)).rounded())
    var cells: [SIMD3<Float>] = []
    for row in 0..<n { for col in 0..<n {
        // The first block may be cut by the edge.
        let cx = (gx.offset > gx.size / 2 ? gx.offset - gx.size : gx.offset) + (Double(col) + 0.5) * gx.size
        let cy = (gy.offset > gy.size / 2 ? gy.offset - gy.size : gy.offset) + (Double(row) + 0.5) * gy.size
        var r: [Float] = [], g: [Float] = [], b: [Float] = []
        let reach = Int(gx.size / 4)
        for dy in -reach...reach { for dx in -reach...reach {
            let c = p.at(min(side - 1, max(0, Int(cx) + dx)), min(side - 1, max(0, Int(cy) + dy)))
            r.append(c.x); g.append(c.y); b.append(c.z)
        } }
        r.sort(); g.sort(); b.sort()
        cells.append([r[r.count / 2], g[g.count / 2], b[b.count / 2]])
    } }
    let colors = palette(cells, count: 14)
    var out = Pixels(side: n)
    for (i, c) in cells.enumerated() {
        let near = colors.min { distance($0, c) < distance($1, c) }!
        for k in 0..<3 { out.data[i * 4 + k] = UInt8(max(0, min(255, near[k].rounded()))) }
    }
    print(String(format: "  blocks %.2f × %.2f → %d px", gx.size, gy.size, n))
    return out
}

for file in try FileManager.default.contentsOfDirectory(at: from, includingPropertiesForKeys: nil).sorted(by: { $0.path < $1.path }) where file.pathExtension == "png" {
    let stem = file.deletingPathExtension().lastPathComponent
    guard stem.hasPrefix("a-") || stem.hasPrefix("b-"), let src = NSImage(contentsOf: file)?.cgImage(forProposedRect: nil, context: nil, hints: nil) else { continue }
    print(stem)
    if stem.hasPrefix("a-") { try Pixels(src, side: 256).write(to.appendingPathComponent("\(stem.dropFirst(2)).png")) }
    else { try pixelArt(src).write(to.appendingPathComponent("\(stem.dropFirst(2))-pixel.png")) }
}
