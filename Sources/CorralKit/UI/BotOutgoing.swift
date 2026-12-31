import AppKit
import CorralCore

/// The files that go with the next message, above its field: copied (`BotManager.unsent`) when they are added, so a
/// screenshot's or another app's temporary file may go meanwhile.
final class BotOutgoing: NSScrollView {
    final class Item {
        let file: AttachedFile
        fileprivate enum State { case copying, ready, failed }
        fileprivate var state = State.copying
        var isReady: Bool { state == .ready }
        fileprivate init(_ file: AttachedFile) { self.file = file }
    }

    private let store: AttachmentStore
    private let row = NSStackView()
    private var tall: NSLayoutConstraint!
    private(set) var items: [Item] = []
    /// Files came, went or are copied.
    var onChange: (() -> Void)?
    /// One couldn't be added, and why.
    var onProblem: ((String) -> Void)?
    var isReady: Bool { items.allSatisfy(\.isReady) }
    private static let queue = DispatchQueue(label: "corral.bots.outgoing", qos: .userInitiated)
    static let rowHeight: CGFloat = 40
    private static let full = "A message takes up to \(BotFiles.maxFiles) files."

    init(_ store: AttachmentStore) {
        self.store = store
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        drawsBackground = false
        hasHorizontalScroller = true
        autohidesScrollers = true
        scrollerStyle = .overlay
        automaticallyAdjustsContentInsets = false
        row.spacing = 6
        row.translatesAutoresizingMaskIntoConstraints = false
        documentView = row
        tall = heightAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([tall, row.leadingAnchor.constraint(equalTo: contentView.leadingAnchor), row.topAnchor.constraint(equalTo: contentView.topAnchor),
                                     row.heightAnchor.constraint(equalToConstant: 32)])
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Those of another chat, as they were left.
    func show(_ next: [Item]) {
        // One may have failed while another chat was shown.
        items = next.filter { $0.state != .failed }
        refresh()
    }

    /// What was sent stays with its message.
    func clear() { show([]) }

    // MARK: Adding

    /// Files, or a picture, from the clipboard or dropped. False: it holds text, which goes into the field.
    func add(_ board: NSPasteboard) -> Bool {
        let urls = (board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        if !urls.isEmpty {
            add(urls)
            return true
        }
        // Tables and web pages come as text and as a picture of it: the text counts.
        guard board.string(forType: .string)?.isEmpty != false else { return false }
        if let pdf = board.data(forType: .pdf) {
            add("Pasted.pdf") { pdf }
        } else if let png = board.data(forType: .png) {
            add("Pasted-picture.png") { png }
        } else if let tiff = board.data(forType: .tiff) {
            add("Pasted-picture.png") { NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) }
        } else { return false }
        return true
    }

    func add(_ urls: [URL]) {
        let room = BotFiles.maxFiles - items.count
        if urls.count > room { onProblem?(Self.full) }
        for url in urls.prefix(max(0, room)) {
            add(url.lastPathComponent) { [store] file in
                guard (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory != true else { throw BotFiles.Refusal("it is a folder") }
                try store.adopt(BotFiles.resolve(url.path, folder: "/", home: "/", reach: .anywhere), as: file)
            }
        }
    }

    private func add(_ name: String, _ data: @escaping () -> Data?) {
        add(name) { [store] file in
            guard let data = data(), !data.isEmpty else { throw BotFiles.Refusal("it can't be read") }
            guard data.count <= AttachedFile.maxSize else { throw BotFiles.Refusal("it is larger than \(AttachedFile.maxSize >> 20) MB") }
            try store.adopt(data, as: file)
        }
    }

    private func add(_ name: String, _ copy: @escaping (AttachedFile) throws -> Void) {
        guard items.count < BotFiles.maxFiles else { onProblem?(Self.full); return }
        guard let file = AttachedFile(root: store.root, id: AttachedFile.newId(), name: AttachedFile.clean(name)) else { return }
        let item = Item(file)
        items.append(item)
        refresh()
        Self.queue.async { [weak self] in
            let r = Result { try copy(file) }
            DispatchQueue.main.async {
                guard case .failure(let e) = r else {
                    item.state = .ready
                    self?.refresh()
                    return
                }
                item.state = .failed
                self?.items.removeAll { $0 === item }
                // First: a message that waits for it doesn't go without it.
                self?.onProblem?("“\(name)” can't be sent: \(e.localizedDescription).")
                self?.refresh()
            }
        }
    }

    /// Nobody has seen the copy: it goes too.
    func remove(_ item: Item) {
        items.removeAll { $0 === item }
        refresh()
        let folder = store.root.appendingPathComponent(item.file.id, isDirectory: true)
        Self.queue.async { try? FileManager.default.removeItem(at: folder) }
    }

    // MARK: Showing

    func refresh() {
        row.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for item in items {
            let chip = BotOutgoingChip(item)
            chip.remove.target = self
            chip.remove.action = #selector(removeClicked(_:))
            row.addArrangedSubview(chip)
        }
        tall.constant = items.isEmpty ? 0 : Self.rowHeight
        onChange?()
    }

    @objc private func removeClicked(_ sender: NSView) { (sender.superview as? BotOutgoingChip).map { remove($0.item) } }
}

/// A small picture or symbol, the name, and a button that takes it out again.
final class BotOutgoingChip: NSView {
    let item: BotOutgoing.Item
    let remove = GhostButton(symbol: "xmark", size: 9, frame: NSRect(x: 0, y: 0, width: 20, height: 20))
    private let picture = NSImageView()

    init(_ item: BotOutgoing.Item) {
        self.item = item
        super.init(frame: .zero)
        wantsLayer = true
        let r = Theme.ramp(.card), label = NSTextField(labelWithString: item.file.name)
        layer?.cornerRadius = 8
        layer?.backgroundColor = r.selected.cgColor
        label.font = Fonts.compact
        label.textColor = item.isReady ? r.primary : r.secondary
        label.lineBreakMode = .byTruncatingMiddle
        picture.contentTintColor = r.secondary
        picture.wantsLayer = true
        picture.layer?.cornerRadius = 4
        picture.layer?.masksToBounds = true
        picture.imageScaling = .scaleProportionallyUpOrDown
        let symbol = switch item.file.kind { case .image: "photo"; case .video: "film"; case .document: "doc" }
        picture.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        remove.surface = .card
        remove.toolTip = "Remove"
        remove.setAccessibilityLabel("Remove \(item.file.name)")
        toolTip = item.file.name
        for v in [picture, label, remove] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 32),
            picture.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 5), picture.centerYAnchor.constraint(equalTo: centerYAnchor),
            picture.widthAnchor.constraint(equalToConstant: 24), picture.heightAnchor.constraint(equalToConstant: 24),
            label.leadingAnchor.constraint(equalTo: picture.trailingAnchor, constant: 6), label.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.widthAnchor.constraint(lessThanOrEqualToConstant: 180),
            remove.leadingAnchor.constraint(equalTo: label.trailingAnchor, constant: 4), remove.centerYAnchor.constraint(equalTo: centerYAnchor),
            remove.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
        ])
        guard item.isReady, item.file.kind != .document else { return }
        if let made = FilePreview.image(item.file.path) { picture.image = made } else {
            FilePreview.make(item.file.path, side: 260) { [weak self] in if let i = $0 { self?.picture.image = i } }
        }
    }

    required init?(coder: NSCoder) { fatalError() }
}
