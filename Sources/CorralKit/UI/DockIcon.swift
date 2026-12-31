import AppKit
import CorralCore

/// Corral's icon in the Dock and the app switcher while it is open: its own, a cuter one, or a bot picture on the same
/// shape. The bundle is never changed (its signature covers the icon), so the Finder and a closed app keep the first one.
@MainActor
enum DockIcon {
    static let cute = "corral-cute"
    /// Where the cute one is (tests set the repo's).
    static var folder = Bundle.main.resourceURL?.appendingPathComponent("icons", isDirectory: true)
    static let groups = [BotPictures.Mood(title: "Corral", pictures: [nil, cute])] + BotPictures.moods

    static func name(_ icon: String?) -> String {
        switch icon {
        case nil: "Corral"
        case cute?: "Corral, cute"
        case let icon?: BotPictures.name(icon)
        }
    }

    /// nil: the bundle's, or its picture is gone.
    static func image(_ icon: String?, side: CGFloat = 512) -> NSImage? {
        guard let icon else { return nil }
        let url = icon == cute ? folder?.appendingPathComponent("cute.png") : icon.hasPrefix("art:") ? BotPictures.folder?.appendingPathComponent("\(icon.dropFirst(4)).png") : nil
        guard let art = url.flatMap(NSImage.init(contentsOf:)) else { return nil }
        // As scripts/make-icon.swift: an 824 px body on a 1024 px canvas.
        return NSImage(size: NSSize(width: side, height: side), flipped: false) { r in
            let unit = r.width / 1024, body = r.insetBy(dx: 100 * unit, dy: 100 * unit)
            let shape = NSBezierPath(roundedRect: body, xRadius: 186 * unit, yRadius: 186 * unit)
            NSGraphicsContext.saveGraphicsState()
            let shadow = NSShadow()
            shadow.shadowOffset = NSSize(width: 0, height: -12 * unit)
            shadow.shadowBlurRadius = 28 * unit
            shadow.shadowColor = NSColor(white: 0, alpha: 0.35)
            shadow.set()
            NSColor.black.setFill()
            shape.fill()
            NSGraphicsContext.restoreGraphicsState()
            NSGraphicsContext.saveGraphicsState()
            shape.addClip()
            NSGraphicsContext.current?.imageInterpolation = icon.hasSuffix("-pixel") ? .none : .high
            art.draw(in: body)
            NSGraphicsContext.restoreGraphicsState()
            return true
        }
    }

    static func choose(_ manager: SessionManager, on window: NSWindow?) {
        let size = BotPicturePicker.tile - 2
        let picker = BotPicturePicker(manager.bots.store, picture: manager.workspace.settings.appIcon, own: false, moods: groups,
                                      draw: { image($0, side: size) ?? shipped(size) }, name: name)
        picker.translatesAutoresizingMaskIntoConstraints = true
        picker.setFrameSize(picker.fittingSize)
        let alert = NSAlert("App icon", "The Dock shows it while Corral is open.", buttons: ["Save", "Cancel"])
        alert.accessoryView = picker
        Presenter.alert(alert, window) { if $0 == .alertFirstButtonReturn { manager.setAppIcon(picker.picture) } }
    }

    /// The bundle's own, whatever the Dock shows.
    static func shipped(_ size: CGFloat) -> NSImage {
        let image = Bundle.main.image(forResource: "AppIcon") ?? NSImage(named: NSImage.applicationIconName) ?? NSImage()
        return NSImage(size: NSSize(width: size, height: size), flipped: false) { image.draw(in: $0); return true }
    }
}
