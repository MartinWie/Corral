import AppKit
import CorralCore
import ImageIO

/// Bots' round profile pictures: the sea creatures Corral ships (drawn and as pixel art), an image the
/// user picked, or an emoji.
@MainActor
enum BotPictures {
    static let creatures = ["octopus", "shark", "crab", "pufferfish", "jellyfish", "seahorse", "whale", "turtle", "anglerfish", "manta", "lobster", "walrus"]
    /// Drawn ones, then the same as pixel art.
    static let shipped = creatures.map { "art:\($0)" } + creatures.map { "art:\($0)-pixel" }
    /// Where the shipped ones are (tests set the repo's).
    static var folder = Bundle.main.resourceURL?.appendingPathComponent("avatars", isDirectory: true)
    static let side = 256

    private static var cache: [String: NSImage] = [:]
    private static let cacheCap = 128

    static func name(_ picture: String) -> String {
        let name = picture.dropFirst(4)
        return name.hasSuffix("-pixel") ? "\(name.dropLast(6).capitalized), pixel art" : name.capitalized
    }

    static func image(_ bot: Bot?, _ store: BotStore, size: CGFloat) -> NSImage {
        image(bot?.picture, emoji: bot?.emoji ?? "🤖", store, size: size)
    }

    /// The picture, or the emoji when there is none (or its file is gone).
    static func image(_ picture: String?, emoji: String, _ store: BotStore, size: CGFloat) -> NSImage {
        let key = "\(picture ?? "")|\(emoji)@\(size)"
        if let hit = cache[key] { return hit }
        let file = picture.flatMap { p in p.hasPrefix("art:") ? folder?.appendingPathComponent("\(p.dropFirst(4)).png") : store.pictureFile(p) }
        let made = file.flatMap(NSImage.init(contentsOf:)).map { round($0, size: size, pixels: picture?.hasSuffix("-pixel") == true) }
            ?? text(emoji, size: size)
        if cache.count >= cacheCap { cache.removeAll() }
        cache[key] = made
        return made
    }

    static func round(_ image: NSImage, size: CGFloat, pixels: Bool = false) -> NSImage {
        NSImage(size: NSSize(width: size, height: size), flipped: false) { r in
            // Pixel art stays crisp only where a pixel gets at least one of the screen's.
            NSGraphicsContext.current?.imageInterpolation = pixels && size >= 48 ? .none : .high
            NSBezierPath(ovalIn: r).addClip()
            image.draw(in: r)
            return true
        }
    }

    static func text(_ s: String, size: CGFloat) -> NSImage {
        NSImage(size: NSSize(width: size, height: size), flipped: false) { r in
            let str = NSAttributedString(string: s, attributes: [.font: NSFont.systemFont(ofSize: size * 0.72), .foregroundColor: NSColor.labelColor])
            let b = str.size()
            str.draw(at: NSPoint(x: (r.width - b.width) / 2, y: (r.height - b.height) / 2))
            return true
        }
    }

    /// The middle square of a picked image as a small PNG (turned upright, without its metadata).
    static func square(_ url: URL) -> Data? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let info = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = info[kCGImagePropertyPixelWidth] as? Int, let h = info[kCGImagePropertyPixelHeight] as? Int, min(w, h) > 0 else { return nil }
        // The short side fills the square; a very long image gets a coarser one.
        let long = min(4_096, max(side, side * max(w, h) / min(w, h)))
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                        kCGImageSourceThumbnailMaxPixelSize: long]
        guard let small = CGImageSourceCreateThumbnailAtIndex(src, 0, options as CFDictionary),
              let ctx = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let scale = CGFloat(side) / CGFloat(min(small.width, small.height))
        let size = CGSize(width: CGFloat(small.width) * scale, height: CGFloat(small.height) * scale)
        ctx.interpolationQuality = .high
        ctx.draw(small, in: CGRect(x: (CGFloat(side) - size.width) / 2, y: (CGFloat(side) - size.height) / 2, width: size.width, height: size.height))
        return ctx.makeImage().flatMap { NSBitmapImageRep(cgImage: $0).representation(using: .png, properties: [:]) }
    }
}

/// The form's picture choice: the shipped creatures, the emoji, and an image of the user's.
final class BotPicturePicker: NSView {
    private(set) var picture: String?
    /// Picked in this form, kept only when it is saved.
    private(set) var picked: Data?
    var emoji: String { didSet { refresh() } }
    var onEmoji: (() -> Void)?
    private let store: BotStore
    private(set) var tiles: [BotPictureTile] = []
    private let emojiTile = BotPictureTile(), ownTile = BotPictureTile()
    static let tile: CGFloat = 34, gap: CGFloat = 5, perRow = 8

    init(_ store: BotStore, picture: String?, emoji: String) {
        self.store = store
        self.picture = picture
        self.emoji = emoji
        super.init(frame: .zero)
        let grid = NSStackView()
        grid.orientation = .vertical
        grid.alignment = .leading
        grid.spacing = Self.gap
        grid.translatesAutoresizingMaskIntoConstraints = false
        addSubview(grid)
        for p in BotPictures.shipped {
            let t = BotPictureTile()
            t.picture = p
            t.image = BotPictures.image(p, emoji: "🤖", store, size: Self.tile - 6)
            t.setAccessibilityLabel(BotPictures.name(p))
            t.toolTip = BotPictures.name(p)
            t.onClick = { [weak self] in self?.choose(p) }
            tiles.append(t)
        }
        emojiTile.toolTip = "Emoji"
        emojiTile.setAccessibilityLabel("Emoji")
        emojiTile.onClick = { [weak self] in
            self?.choose(nil)
            self?.onEmoji?()
        }
        ownTile.toolTip = "Choose an image…"
        ownTile.setAccessibilityLabel("Choose an image")
        ownTile.onClick = { [weak self] in self?.pick() }
        let all = tiles + [emojiTile, ownTile]
        for start in stride(from: 0, to: all.count, by: Self.perRow) {
            let row = NSStackView(views: Array(all[start..<min(start + Self.perRow, all.count)]))
            row.spacing = Self.gap
            grid.addArrangedSubview(row)
        }
        NSLayoutConstraint.activate([
            grid.topAnchor.constraint(equalTo: topAnchor), grid.bottomAnchor.constraint(equalTo: bottomAnchor),
            grid.leadingAnchor.constraint(equalTo: leadingAnchor), grid.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
        ])
        refresh()
    }

    required init?(coder: NSCoder) { fatalError() }

    func choose(_ picture: String?) {
        self.picture = picture
        picked = nil
        refresh()
    }

    func use(_ png: Data) {
        picture = nil
        picked = png
        refresh()
    }

    func pick() {
        // On top of the form's sheet: no window to attach to.
        Presenter.chooseImage(window: nil) { [weak self] url in
            guard let url else { return }
            guard let png = BotPictures.square(url) else { return NSSound.beep() }
            self?.use(png)
        }
    }

    private func refresh() {
        for t in tiles { t.selected = picked == nil && t.picture == picture }
        emojiTile.image = BotPictures.text(emoji, size: Self.tile - 6)
        emojiTile.selected = picked == nil && picture == nil
        let own = picture?.hasPrefix("file:") == true ? BotPictures.image(picture, emoji: "🤖", store, size: Self.tile - 6)
            : picked.flatMap(NSImage.init(data:)).map { BotPictures.round($0, size: Self.tile - 6) }
        ownTile.image = own ?? NSImage(systemSymbolName: "photo.badge.plus", accessibilityDescription: nil)
        ownTile.selected = own != nil
    }

    /// What the bot's `picture` is once saved.
    func save() throws -> String? {
        guard let picked else { return picture }
        let saved = try store.addPicture(picked)
        choose(saved)
        return saved
    }
}

/// One picture to choose, ringed while it is the bot's.
final class BotPictureTile: NSButton {
    var picture: String?
    var onClick: (() -> Void)?
    var selected = false { didSet { needsDisplay = true; setAccessibilityValue(selected ? "selected" : "") } }

    init() {
        super.init(frame: .zero)
        title = ""
        isBordered = false
        imagePosition = .imageOnly
        target = self
        action = #selector(clicked)
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: BotPicturePicker.tile).isActive = true
        heightAnchor.constraint(equalToConstant: BotPicturePicker.tile).isActive = true
    }

    required init?(coder: NSCoder) { fatalError() }

    @objc private func clicked() { onClick?() }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard selected else { return }
        let ring = NSBezierPath(ovalIn: bounds.insetBy(dx: 1, dy: 1))
        ring.lineWidth = 2
        NSColor.controlAccentColor.setStroke()
        ring.stroke()
    }
}
