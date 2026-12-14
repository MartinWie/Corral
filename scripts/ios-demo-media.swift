// Made-up images for the iPhone tour's media view (scripts/ios-demo.sh): a settings screen in light and
// dark, and a benchmark chart. Usage: swift scripts/ios-demo-media.swift OUTDIR
import AppKit

let out = CommandLine.arguments[1]

func png(_ name: String, _ size: NSSize, _ draw: () -> Void) {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height), bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    draw()
    NSGraphicsContext.restoreGraphicsState()
    try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out + "/" + name))
}

func text(_ s: String, _ at: NSPoint, size: CGFloat, weight: NSFont.Weight = .regular, color: NSColor) {
    (s as NSString).draw(at: at, withAttributes: [.font: NSFont.systemFont(ofSize: size, weight: weight), .foregroundColor: color])
}

func settings(dark: Bool) {
    let w: CGFloat = 750, h: CGFloat = 1500
    let bg = dark ? NSColor(white: 0, alpha: 1) : NSColor(calibratedRed: 0.95, green: 0.95, blue: 0.97, alpha: 1)
    let card = dark ? NSColor(white: 0.11, alpha: 1) : .white
    let fg = dark ? NSColor.white : .black
    let dim = dark ? NSColor(white: 0.6, alpha: 1) : NSColor(white: 0.45, alpha: 1)
    bg.setFill()
    NSRect(x: 0, y: 0, width: w, height: h).fill()
    text("Settings", NSPoint(x: 40, y: h - 190), size: 68, weight: .bold, color: fg)
    let groups: [[(String, String)]] = [
        [("Account", "Signed In"), ("Appearance", dark ? "Dark" : "Light"), ("Text Size", "Default")],
        [("Notifications", "On"), ("Sounds", "Off")],
        [("About", "Version 2.4"), ("Privacy", "")],
    ]
    var y = h - 290
    for group in groups {
        let height = CGFloat(group.count) * 96
        card.setFill()
        NSBezierPath(roundedRect: NSRect(x: 32, y: y - height, width: w - 64, height: height), xRadius: 26, yRadius: 26).fill()
        for (i, row) in group.enumerated() {
            let rowY = y - CGFloat(i + 1) * 96
            text(row.0, NSPoint(x: 64, y: rowY + 30), size: 34, color: fg)
            let value = NSAttributedString(string: row.1, attributes: [.font: NSFont.systemFont(ofSize: 34), .foregroundColor: dim])
            value.draw(at: NSPoint(x: w - 110 - value.size().width, y: rowY + 30))
            text("›", NSPoint(x: w - 88, y: rowY + 26), size: 40, color: dim)
            if i > 0 {
                dim.withAlphaComponent(0.3).setFill()
                NSRect(x: 64, y: rowY + 96, width: w - 96, height: 1).fill()
            }
        }
        y -= height + 50
    }
}

png("settings-light.png", NSSize(width: 750, height: 1500)) { settings(dark: false) }
png("settings-dark.png", NSSize(width: 750, height: 1500)) { settings(dark: true) }
png("benchmarks.png", NSSize(width: 1200, height: 800)) {
    NSColor.white.setFill()
    NSRect(x: 0, y: 0, width: 1200, height: 800).fill()
    text("Nightly benchmarks", NSPoint(x: 60, y: 700), size: 44, weight: .semibold, color: .black)
    let bars: [(String, CGFloat, CGFloat)] = [("cold start", 412, 388), ("search", 38, 21), ("sync", 920, 905), ("memory", 84, 86)]
    for (i, b) in bars.enumerated() {
        let x = 90 + CGFloat(i) * 270, scale = 480 / max(b.1, b.2)
        NSColor(calibratedWhite: 0.78, alpha: 1).setFill()
        NSBezierPath(roundedRect: NSRect(x: x, y: 120, width: 80, height: b.1 * scale), xRadius: 10, yRadius: 10).fill()
        NSColor(calibratedRed: 0.79, green: 0.24, blue: 0.15, alpha: 1).setFill()
        NSBezierPath(roundedRect: NSRect(x: x + 95, y: 120, width: 80, height: b.2 * scale), xRadius: 10, yRadius: 10).fill()
        text(b.0, NSPoint(x: x, y: 70), size: 28, color: .darkGray)
    }
}
