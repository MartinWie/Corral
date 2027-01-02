// The iPhone app's other icons (AppIconSection): the coral of assets/icon-art.png without its terminal, in three colors,
// each with the small preview its Settings show. And the coral alone, for the Mac's menu bar (StatusBar).
//   swift scripts/make-phone-icons.swift
import AppKit

let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
let side = 1024, full = CGRect(x: 0, y: 0, width: side, height: side)

func context(_ px: Int, opaque: Bool = false) -> CGContext {
    CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: px * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
              bitmapInfo: (opaque ? CGImageAlphaInfo.noneSkipLast : .premultipliedLast).rawValue)!
}

func save(_ image: CGImage, _ path: String) { write(image, "ios/Corral/Assets.xcassets/\(path)/icon.png") }

func write(_ image: CGImage, _ path: String) {
    let url = root.appendingPathComponent(path)
    try! FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, image, nil)
    guard CGImageDestinationFinalize(dest) else { fatalError("cannot write \(path)") }
}

// Coordinates are the art's pixels from its top left.
let art = context(side)
let source = CGImageSourceCreateWithURL(root.appendingPathComponent("assets/icon-art.png") as CFURL, nil)!
art.draw(CGImageSourceCreateImageAtIndex(source, 0, nil)!, in: full)
let pixels = art.data!.assumingMemoryBound(to: UInt8.self)
func channel(_ x: Int, _ y: Int, _ c: Int) -> Double { Double(pixels[(y * side + x) * 4 + c]) }

// The white coral on its even background: how far a pixel's blue is from the background's there.
let coral = context(side), alpha = coral.data!.assumingMemoryBound(to: UInt8.self)
let corners = [channel(8, 8, 2), channel(1015, 8, 2), channel(8, 1015, 2), channel(1015, 1015, 2)]
/// The terminal and the red around it.
let terminal = [CGRect(x: 439, y: 431, width: 147, height: 134), CGRect(x: 457, y: 565, width: 113, height: 49), CGRect(x: 453, y: 353, width: 119, height: 78)]
for y in 0..<side {
    for x in 0..<side {
        let u = Double(x) / 1023, v = Double(y) / 1023
        let back = max(corners[0] * (1 - u) * (1 - v) + corners[1] * u * (1 - v) + corners[2] * (1 - u) * v + corners[3] * u * v, 90) + 14
        let a = terminal.contains { $0.contains(CGPoint(x: x, y: y)) } ? 0 : max(0, min(1, (channel(x, y, 2) - back) / (250 - back)))
        for c in 0..<4 { alpha[(y * side + x) * 4 + c] = UInt8(a * 255) }
    }
}

// A stem where the terminal was, with two twigs that widen towards their tips as the others do.
coral.saveGState()
coral.translateBy(x: 0, y: CGFloat(side))
coral.scaleBy(x: 1, y: -1)
coral.setFillColor(.white)
let stem = CGMutablePath()
stem.move(to: CGPoint(x: 496, y: 345))
stem.addCurve(to: CGPoint(x: 494, y: 500), control1: CGPoint(x: 498, y: 390), control2: CGPoint(x: 496, y: 450))
stem.addCurve(to: CGPoint(x: 459, y: 614), control1: CGPoint(x: 492, y: 560), control2: CGPoint(x: 474, y: 622))
stem.addLine(to: CGPoint(x: 490, y: 700))
stem.addLine(to: CGPoint(x: 534, y: 700))
stem.addLine(to: CGPoint(x: 565, y: 614))
stem.addCurve(to: CGPoint(x: 530, y: 500), control1: CGPoint(x: 550, y: 622), control2: CGPoint(x: 532, y: 560))
stem.addCurve(to: CGPoint(x: 532, y: 345), control1: CGPoint(x: 528, y: 450), control2: CGPoint(x: 526, y: 390))
stem.closeSubpath()
coral.addPath(stem)
coral.fillPath()
for (from, over, to) in [(CGPoint(x: 508, y: 545), CGPoint(x: 470, y: 520), CGPoint(x: 464, y: 466)),
                         (CGPoint(x: 516, y: 500), CGPoint(x: 556, y: 480), CGPoint(x: 560, y: 428))] {
    for i in 0...200 {
        let t = CGFloat(i) / 200, s = 1 - t, r = 9 + 5.5 * t * t
        let x = s * s * from.x + 2 * s * t * over.x + t * t * to.x, y = s * s * from.y + 2 * s * t * over.y + t * t * to.y
        coral.fillEllipse(in: CGRect(x: x - r, y: y - r, width: 2 * r, height: 2 * r))
    }
}
coral.restoreGState()

// What was drawn or cut there gets the round corners and soft edges of the rest: blurred, then sharp again.
let middle = (x: 449..<576, y: 325..<640), sigma = 5.0, reach = 15
let weights = (-reach...reach).map { exp(-Double($0 * $0) / (2 * sigma * sigma)) }, sum = weights.reduce(0, +)
func blurred(_ at: (Int) -> Double) -> Double { (-reach...reach).reduce(0) { $0 + at($1) * weights[$1 + reach] } / sum }
let before = (0..<side * side).map { Double(alpha[$0 * 4 + 3]) / 255 }
var across = before
for y in middle.y.lowerBound - reach..<middle.y.upperBound + reach { for x in middle.x { across[y * side + x] = blurred { before[y * side + x + $0] } } }
for y in middle.y {
    for x in middle.x {
        let a = max(0, min(1, (blurred { across[(y + $0) * side + x] } - 0.5) * sigma * 2.5 + 0.5))
        for c in 0..<4 { alpha[(y * side + x) * 4 + c] = UInt8(a * 255) }
    }
}
let mask = coral.makeImage()!

func color(_ rgb: Int) -> CGColor {
    CGColor(srgbRed: CGFloat(rgb >> 16 & 255) / 255, green: CGFloat(rgb >> 8 & 255) / 255, blue: CGFloat(rgb & 255) / 255, alpha: 1)
}
func fill(_ c: CGContext, _ colors: (Int, Int)) {
    let g = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB)!, colors: [color(colors.0), color(colors.1)] as CFArray, locations: [0, 1])!
    c.drawLinearGradient(g, start: CGPoint(x: 0, y: side), end: CGPoint(x: side, y: 0), options: [])
}
func rgb(_ at: Int) -> Int { (0..<3).reduce(0) { $0 << 8 | Int(channel(at, at, $1)) } }
let red = (rgb(10), rgb(1013))

for (name, back, front) in [("OnlyCoral", red, (0xFFFFFF, 0xFFFFFF)), ("OnlyCoralLight", (0xFFFFFF, 0xF4F1EF), red), ("OnlyCoralBlack", (0x17181B, 0x000000), red)] {
    let tinted = context(side), icon = context(side, opaque: true), small = context(180, opaque: true)
    tinted.draw(mask, in: full)
    tinted.setBlendMode(.sourceIn)
    fill(tinted, front)
    fill(icon, back)
    icon.draw(tinted.makeImage()!, in: full)
    save(icon.makeImage()!, name + ".appiconset")
    small.interpolationQuality = .high
    small.draw(icon.makeImage()!, in: CGRect(x: 0, y: 0, width: 180, height: 180))
    save(small.makeImage()!, "Preview\(name).imageset")
}

// The coral alone, as high as its square.
let solid = (0..<side * side).filter { alpha[$0 * 4 + 3] > 127 }
let (left, right) = (solid.map { $0 % side }.min()!, solid.map { $0 % side }.max()!), (top, bottom) = (solid.first! / side, solid.last! / side)
let height = bottom - top + 1, bar = context(144)
bar.interpolationQuality = .high
bar.draw(mask.cropping(to: CGRect(x: (left + right + 1 - height) / 2, y: top, width: height, height: height))!, in: CGRect(x: 0, y: 0, width: 144, height: 144))
write(bar.makeImage()!, "Resources/app/icons/menu-bar.png")
