// The README's picture (assets/header.png): name, Mac window and iPhone, all with made-up data.
//   CORRAL_SITE_SHOTS=dist/site scripts/test.sh --filter SnapshotTests/siteShots
//   CORRAL_LOOK=dark CORRAL_LIVE=testTheListNarrowsToAState CORRAL_SWIPES=1 scripts/ios-demo.sh
//   swift scripts/make-header.swift dist/site/main-dark.png dist/ios-demo/list-all.png
import AppKit

let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
guard CommandLine.arguments.count == 3 else { fatalError("usage: make-header.swift <Mac window> <iPhone screen>") }
func load(_ path: String) -> CGImage {
    guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { fatalError("cannot read \(path)") }
    return image
}
func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255, blue: CGFloat(hex & 255) / 255, alpha: alpha)
}

let size = CGSize(width: 2400, height: 960)
let c = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
// From the top left, like the numbers below.
c.translateBy(x: 0, y: size.height)
c.scaleBy(x: 1, y: -1)
c.interpolationQuality = .high

func shape(_ r: CGRect, _ radius: CGFloat) -> CGPath { CGPath(roundedRect: r, cornerWidth: radius, cornerHeight: radius, transform: nil) }
func draw(_ image: CGImage, in r: CGRect, radius: CGFloat) {
    c.saveGState()
    c.addPath(shape(r, radius))
    c.clip()
    c.translateBy(x: r.minX, y: r.maxY)
    c.scaleBy(x: 1, y: -1)
    c.draw(image, in: CGRect(origin: .zero, size: r.size))
    c.restoreGState()
}
/// A filled shape with a soft shadow below it.
func plate(_ r: CGRect, _ radius: CGFloat, _ fill: CGColor, shadow: CGFloat) {
    c.saveGState()
    c.setShadow(offset: CGSize(width: 0, height: -shadow / 3), blur: shadow, color: color(0x5A1408, 0.45))
    c.addPath(shape(r, radius))
    c.setFillColor(fill)
    c.fillPath()
    c.restoreGState()
}
func text(_ s: String, _ font: NSFont, at p: CGPoint, alpha: CGFloat = 1) {
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: c, flipped: true)
    (s as NSString).draw(at: p, withAttributes: [.font: font, .foregroundColor: NSColor.white.withAlphaComponent(alpha), .kern: font.pointSize * -0.02])
    NSGraphicsContext.restoreGraphicsState()
}

let gradient = CGGradient(colorsSpace: nil, colors: [color(0xFF6F61), color(0xFF8D7A), color(0xFFA78D)] as CFArray, locations: [0, 0.5, 1])!
c.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: size.width, y: size.height), options: [])

let icon = CGRect(x: 104, y: 150, width: 260, height: 260)
plate(icon, 60, color(0xFF6F61), shadow: 30)
draw(load(root.appendingPathComponent("assets/icon-art.png").path), in: icon, radius: 60)
text("Corral", .systemFont(ofSize: 150, weight: .heavy), at: CGPoint(x: 100, y: 470))
text("A session manager that", .systemFont(ofSize: 50, weight: .semibold), at: CGPoint(x: 106, y: 672), alpha: 0.95)
text("stays out of your way.", .systemFont(ofSize: 50, weight: .semibold), at: CGPoint(x: 106, y: 736), alpha: 0.95)

let mac = load(CommandLine.arguments[1]), phone = load(CommandLine.arguments[2])
let window = CGRect(x: 800, y: 92, width: 1380, height: 1380 * CGFloat(mac.height) / CGFloat(mac.width))
plate(window, 20, color(0x181825), shadow: 60)
draw(mac, in: window, radius: 20)
// A window that isn't in front has gray buttons.
let scale = window.width / 1240
for (i, hex) in [UInt32(0xFF5F57), 0xFEBC2E, 0x28C840].enumerated() {
    c.setFillColor(color(hex))
    c.fillEllipse(in: CGRect(x: window.minX + (19 + CGFloat(i) * 23 - 7) * scale, y: window.minY + (20 - 7) * scale, width: 14 * scale, height: 14 * scale))
}

let screen = CGRect(x: 1936, y: 150, width: 350, height: 350 * CGFloat(phone.height) / CGFloat(phone.width))
plate(screen.insetBy(dx: -13, dy: -13), 63, color(0x3A3A3E), shadow: 70)
c.addPath(shape(screen.insetBy(dx: -11, dy: -11), 61))
c.setFillColor(color(0x050506))
c.fillPath()
draw(phone, in: screen, radius: 50)
c.addPath(shape(CGRect(x: screen.midX - 52, y: screen.minY + 11, width: 104, height: 30), 15))
c.setFillColor(color(0x000000))
c.fillPath()

let out = root.appendingPathComponent("assets/header.png")
let dest = CGImageDestinationCreateWithURL(out as CFURL, "public.png" as CFString, 1, nil)!
CGImageDestinationAddImage(dest, c.makeImage()!, nil)
guard CGImageDestinationFinalize(dest) else { fatalError("cannot write \(out.path)") }
print("wrote assets/header.png")
