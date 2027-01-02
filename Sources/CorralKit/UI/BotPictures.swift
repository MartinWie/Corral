import AppKit
import CorralCore
import ImageIO

/// Bots' round profile pictures: the sea creatures Corral ships (drawn and as pixel art) or an image the
/// user picked.
@MainActor
enum BotPictures {
    nonisolated static let creatures = ["octopus", "shark", "crab", "pufferfish", "jellyfish", "seahorse", "whale", "turtle", "anglerfish", "manta", "lobster", "walrus"]
    /// Shipped ones that belong together.
    struct Mood: Sendable { let title: String, pictures: [String?] }
    /// The friendly ones first: a new bot gets one of them.
    nonisolated static let moods = ["Happy", "Calm", "Curious"].map { m in Mood(title: m, pictures: creatures.map { "art:\(m.lowercased())-\($0)" }) }
        + [Mood(title: "Cool", pictures: creatures.map { "art:\($0)" }), Mood(title: "Pixel art", pictures: creatures.map { "art:\($0)-pixel" })]
    static let shipped = moods.flatMap(\.pictures).compactMap { $0 }
    /// Of these a bot without a picture has one by its id: adding to them would change it.
    private static let standIns = creatures.map { "art:\($0)" } + creatures.map { "art:\($0)-pixel" }
    /// Where the shipped ones are (tests set the repo's).
    static var folder = Bundle.main.resourceURL?.appendingPathComponent("avatars", isDirectory: true)
    nonisolated static let side = 256

    private static var cache: [String: NSImage] = [:]
    private static let cacheCap = 128

    static func name(_ picture: String) -> String {
        let name = picture.dropFirst(4)
        if name.hasSuffix("-pixel") { return "\(name.dropLast(6).capitalized), pixel art" }
        let parts = name.split(separator: "-")
        return parts.count == 2 ? "\(parts[1].capitalized), \(parts[0])" : name.capitalized
    }

    /// A creature none of them has, for a new one.
    static func free(_ bots: [Bot]) -> String? {
        let taken = Set(bots.compactMap(\.picture))
        return shipped.first { !taken.contains($0) }
    }

    /// Its own, or the creature it has until it gets one: always the same.
    static func picture(_ bot: Bot) -> String { bot.picture ?? standIn(bot.id) }

    private static func standIn(_ id: UUID) -> String {
        let b = id.uuid
        return standIns[(Int(b.0) << 8 | Int(b.15)) % standIns.count]
    }

    /// nil: a bot that is gone.
    static func image(_ bot: Bot?, _ store: BotStore, size: CGFloat) -> NSImage {
        image(bot.map(picture), else: bot.map { standIn($0.id) }, store, size: size)
    }

    static func me(_ store: BotStore, size: CGFloat) -> NSImage { image(store.state.me, store, size: size) }

    private static func file(_ picture: String, _ store: BotStore) -> URL? {
        picture.hasPrefix("art:") ? folder?.appendingPathComponent("\(picture.dropFirst(4)).png") : store.pictureFile(picture)
    }

    /// Its file; nil once that is gone.
    static func url(_ bot: Bot, _ store: BotStore) -> URL? {
        [picture(bot), standIn(bot.id)].lazy.compactMap { file($0, store) }.first { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// For the phone.
    static func png(_ picture: String, _ store: BotStore, side: Int) -> Data? { file(picture, store).flatMap { square($0, side: side) } }

    /// The picture; `other` once its file is gone; else a plain figure.
    static func image(_ picture: String?, else other: String? = nil, _ store: BotStore, size: CGFloat) -> NSImage {
        let key = "\(picture ?? "")|\(other ?? "")@\(size)"
        if let hit = cache[key] { return hit }
        let made = [picture, other].lazy.compactMap { $0 }.compactMap { p in
            file(p, store).flatMap(NSImage.init(contentsOf:)).map { round($0, size: size, pixels: p.hasSuffix("-pixel")) }
        }.first ?? person(size: size)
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

    /// Head and shoulders in gray, readable on light and dark.
    static func person(size: CGFloat) -> NSImage {
        NSImage(size: NSSize(width: size, height: size), flipped: false) { r in
            NSBezierPath(ovalIn: r).addClip()
            NSColor(white: 0.52, alpha: 1).setFill()
            r.fill()
            NSColor(white: 0.93, alpha: 1).setFill()
            let w = r.width
            NSBezierPath(ovalIn: NSRect(x: w * 0.33, y: w * 0.45, width: w * 0.34, height: w * 0.36)).fill()
            NSBezierPath(ovalIn: NSRect(x: w * 0.17, y: -w * 0.29, width: w * 0.66, height: w * 0.66)).fill()
            return true
        }
    }

    /// The middle square of a picked image as a small PNG (turned upright, without its metadata).
    static func square(_ url: URL, side: Int = side) -> Data? {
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

/// The user's own picture in the chats.
@MainActor
enum MyPicture {
    static func choose(_ bots: BotManager, on window: NSWindow?) {
        let picker = BotPicturePicker(bots.store, picture: bots.store.state.me, optional: true)
        picker.translatesAutoresizingMaskIntoConstraints = true
        picker.setFrameSize(picker.fittingSize)
        let alert = NSAlert("Your picture", "Shown next to your messages.", buttons: ["Save", "Cancel"])
        alert.accessoryView = picker
        Presenter.alert(alert, window) { answer in
            guard answer == .alertFirstButtonReturn else { return }
            do { bots.setMyPicture(try picker.save()) } catch {
                Presenter.tell("Couldn't save your picture", error.localizedDescription, on: window)
            }
        }
    }
}

/// The form's picture choice, a mood at a time: the shipped creatures, an image of the user's and, when `optional`, none.
/// Also the app icon's (`DockIcon`), with groups of its own.
final class BotPicturePicker: NSView {
    private(set) var picture: String?
    /// Picked in this form, kept only when it is saved.
    private(set) var picked: Data?
    private let store: BotStore
    /// The chosen mood's.
    private(set) var tiles: [BotPictureTile] = []
    let mood = Dropdown()
    private let moods: [BotPictures.Mood], optional: Bool, own: Bool
    private let draw: (String?) -> NSImage, name: (String?) -> String
    private let grid = NSStackView()
    let plainTile = BotPictureTile(), ownTile = BotPictureTile()
    static let tile: CGFloat = 34, gap: CGFloat = 5, perRow = 8

    /// `draw`, `name`: of other pictures than bots'.
    init(_ store: BotStore, picture: String?, optional: Bool = false, own: Bool = true, moods: [BotPictures.Mood] = BotPictures.moods,
         draw: ((String?) -> NSImage)? = nil, name: ((String?) -> String)? = nil) {
        (self.store, self.picture, self.optional, self.own, self.moods) = (store, picture, optional, own, moods)
        self.draw = draw ?? { BotPictures.image($0, store, size: Self.tile - 6) }
        self.name = name ?? { $0.map(BotPictures.name) ?? "" }
        super.init(frame: .zero)
        mood.addItems(withTitles: moods.map(\.title))
        mood.setAccessibilityLabel("Mood")
        mood.target = self
        mood.action = #selector(moodChosen)
        mood.selectItem(at: moods.firstIndex { $0.pictures.contains(picture) } ?? 0)
        grid.orientation = .vertical
        grid.alignment = .leading
        grid.spacing = Self.gap
        grid.translatesAutoresizingMaskIntoConstraints = false
        addSubview(grid)
        plainTile.toolTip = "No picture"
        plainTile.setAccessibilityLabel(plainTile.toolTip)
        plainTile.image = BotPictures.person(size: Self.tile - 6)
        plainTile.onClick = { [weak self] in self?.choose(nil) }
        ownTile.toolTip = "Choose an image…"
        ownTile.setAccessibilityLabel("Choose an image")
        ownTile.onClick = { [weak self] in self?.pick() }
        fill()
        // The same height whatever the mood: a dialog doesn't grow while it is open.
        let most = moods.map(\.pictures.count).max()! + (optional ? 1 : 0) + (own ? 1 : 0), rows = CGFloat((most + Self.perRow - 1) / Self.perRow)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: FieldBox.height + rows * (Self.tile + Self.gap)),
            widthAnchor.constraint(greaterThanOrEqualToConstant: CGFloat(Self.perRow) * (Self.tile + Self.gap) - Self.gap),
            mood.widthAnchor.constraint(equalToConstant: 140),
            grid.topAnchor.constraint(equalTo: topAnchor),
            grid.leadingAnchor.constraint(equalTo: leadingAnchor), grid.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    @objc private func moodChosen() { fill() }

    private func fill() {
        tiles = moods[max(0, mood.indexOfSelectedItem)].pictures.map { p in
            let t = BotPictureTile()
            t.picture = p
            t.image = draw(p)
            t.isRound = own
            t.setAccessibilityLabel(name(p))
            t.toolTip = name(p)
            t.onClick = { [weak self] in self?.choose(p) }
            return t
        }
        let all = tiles + (optional ? [plainTile] : []) + (own ? [ownTile] : [])
        grid.arrangedSubviews.forEach { $0.removeFromSuperview() }
        grid.addArrangedSubview(mood)
        for start in stride(from: 0, to: all.count, by: Self.perRow) {
            let row = NSStackView(views: Array(all[start..<min(start + Self.perRow, all.count)]))
            row.spacing = Self.gap
            grid.addArrangedSubview(row)
        }
        refresh()
    }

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
        plainTile.selected = picked == nil && picture == nil
        let own = picture?.hasPrefix("file:") == true ? BotPictures.image(picture, store, size: Self.tile - 6)
            : picked.flatMap(NSImage.init(data:)).map { BotPictures.round($0, size: Self.tile - 6) }
        ownTile.image = own ?? NSImage(systemSymbolName: "photo.badge.plus", accessibilityDescription: nil)
        ownTile.selected = own != nil
    }

    /// The chosen picture, once saved.
    func save() throws -> String? {
        guard let picked else { return picture }
        let saved = try store.addPicture(picked)
        choose(saved)
        return saved
    }
}

/// One picture to choose, ringed while it is chosen.
final class BotPictureTile: NSButton {
    var picture: String?
    var onClick: (() -> Void)?
    var isRound = true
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
        let r = bounds.insetBy(dx: 1, dy: 1), ring = isRound ? NSBezierPath(ovalIn: r) : NSBezierPath(roundedRect: r, xRadius: 8, yRadius: 8)
        ring.lineWidth = 2
        NSColor.controlAccentColor.setStroke()
        ring.stroke()
    }
}
