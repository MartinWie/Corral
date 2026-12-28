import AppKit
import CorralCore
import Quartz

/// A file of a message: a picture of images and videos, else its symbol and name. A click looks at it.
final class BotFileTile: NSControl {
    enum State: Equatable {
        case here(String)
        case coming
        case gone
    }

    let file: AttachedFile
    let state: State
    private let picture = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private let isLarge: Bool
    var onOpen: ((BotFileTile) -> Void)?
    var path: String? { if case .here(let p) = state { p } else { nil } }

    /// `alone`: the message's only one.
    init(_ file: AttachedFile, _ state: State, alone: Bool) {
        (self.file, self.state) = (file, state)
        isLarge = file.kind != .document
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.masksToBounds = true
        label.font = Fonts.compact
        label.lineBreakMode = .byTruncatingMiddle
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.stringValue = file.name + (state == .coming ? ", on its way…" : state == .gone ? ", not here" : "")
        for v in [picture, label] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        let width: NSLayoutConstraint
        if isLarge {
            // Its size never depends on the picture: the chat must not move when that comes.
            picture.imageScaling = .scaleProportionallyUpOrDown
            for axis in [NSLayoutConstraint.Orientation.horizontal, .vertical] {
                picture.setContentHuggingPriority(.init(1), for: axis)
                picture.setContentCompressionResistancePriority(.init(1), for: axis)
            }
            width = widthAnchor.constraint(equalToConstant: alone ? 260 : 150)
            NSLayoutConstraint.activate([
                heightAnchor.constraint(equalToConstant: alone ? 170 : 100),
                picture.topAnchor.constraint(equalTo: topAnchor), picture.bottomAnchor.constraint(equalTo: bottomAnchor),
                picture.leadingAnchor.constraint(equalTo: leadingAnchor), picture.trailingAnchor.constraint(equalTo: trailingAnchor),
                label.centerXAnchor.constraint(equalTo: centerXAnchor), label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
                label.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -16),
            ])
        } else {
            width = widthAnchor.constraint(lessThanOrEqualToConstant: 320)
            NSLayoutConstraint.activate([
                heightAnchor.constraint(equalToConstant: 32),
                picture.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10), picture.centerYAnchor.constraint(equalTo: centerYAnchor),
                picture.widthAnchor.constraint(equalToConstant: 16),
                label.leadingAnchor.constraint(equalTo: picture.trailingAnchor, constant: 7), label.centerYAnchor.constraint(equalTo: centerYAnchor),
                label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            ])
        }
        width.priority = .defaultHigh
        width.isActive = true
        toolTip = file.name
        setAccessibilityElement(true)
        setAccessibilityRole(path == nil ? .staticText : .button)
        setAccessibilityLabel(label.stringValue)
        applyColors()
        guard isLarge, let path else { return }
        if let made = FilePreview.image(path) { show(made) } else {
            FilePreview.make(path, side: 260) { [weak self] in if let i = $0 { self?.show(i) } }
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    private var hasPreview = false

    private func show(_ image: NSImage) {
        hasPreview = true
        picture.image = image
        picture.contentTintColor = nil
        label.isHidden = file.kind != .video
        needsDisplay = true
    }

    func applyColors() {
        let r = Theme.ramp(.card)
        label.textColor = r.secondary
        layer?.backgroundColor = r.sunken.cgColor
        guard !hasPreview else { return }
        picture.contentTintColor = r.secondary
        picture.image = NSImage(systemSymbolName: file.kind == .image ? "photo" : file.kind == .video ? "film" : "doc", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: isLarge ? 22 : 13, weight: .regular))
        picture.imageScaling = isLarge ? .scaleNone : .scaleProportionallyDown
    }

    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) { if bounds.contains(convert(event.locationInWindow, from: nil)) { open() } }
    override func resetCursorRects() { if path != nil { addCursorRect(bounds, cursor: .pointingHand) } }
    override func accessibilityPerformPress() -> Bool { open() }

    @discardableResult
    func open() -> Bool {
        guard path != nil else { return false }
        onOpen?(self)
        return true
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard path != nil else { return nil }
        let menu = NSMenu()
        menu.addItem(withTitle: "Quick Look", action: #selector(look), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Show in Finder", action: #selector(reveal), keyEquivalent: "").target = self
        return menu
    }

    @objc private func look() { open() }
    @objc private func reveal() { if let path { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) } }
}

/// What Quick Look shows of a message. Never opened with an app from here: a bot's file could be a program.
final class BotFileLook: NSObject, QLPreviewPanelDataSource {
    private(set) var paths: [String] = []
    private var first = 0
    /// Tests put none on screen.
    static var show: () -> Void = { QLPreviewPanel.shared()?.makeKeyAndOrderFront(nil) }

    func open(_ paths: [String], at path: String) {
        self.paths = paths
        first = paths.firstIndex(of: path) ?? 0
        if QLPreviewPanel.sharedPreviewPanelExists(), let panel = QLPreviewPanel.shared(), panel.isVisible, panel.dataSource === self { return take(panel) }
        Self.show()
    }

    func take(_ panel: QLPreviewPanel) {
        panel.dataSource = self
        panel.reloadData()
        panel.currentPreviewItemIndex = first
    }

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { paths.count }
    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! { URL(fileURLWithPath: paths[index]) as NSURL }
}
