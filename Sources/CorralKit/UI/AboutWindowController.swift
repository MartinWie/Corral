import AppKit

/// About Corral: icon, name, version, the tagline, links and the credits that must show.
final class AboutWindowController: NSWindowController {
    static let repository = URL(string: "https://github.com/MartinWie/Corral")!
    let version = NSTextField(labelWithString: "")
    let acknowledgements = NSButton(title: "Acknowledgements", target: nil, action: nil)
    let website = NSButton(title: "GitHub", target: nil, action: nil)
    private let bundle: Bundle

    init(bundle: Bundle = .main) {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 330),
                              styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: true)
        window.title = "About Corral"
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        self.bundle = bundle
        super.init(window: window)

        let icon = NSImageView(image: NSApp?.applicationIconImage ?? NSImage())
        icon.imageScaling = .scaleProportionallyUpOrDown
        let name = NSTextField(labelWithString: "Corral")
        name.font = .systemFont(ofSize: 20, weight: .semibold)
        let short = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
        let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        version.stringValue = "Version \(short)" + (build.map { " (\($0))" } ?? "")
        version.font = .systemFont(ofSize: 12)
        version.textColor = .secondaryLabelColor
        version.isSelectable = true
        let tagline = NSTextField(labelWithString: "A session manager that stays out of your way.")
        tagline.font = .systemFont(ofSize: 12)
        tagline.textColor = .secondaryLabelColor

        for (b, action) in [(website, #selector(openWebsite(_:))), (acknowledgements, #selector(openAcknowledgements(_:)))] {
            b.bezelStyle = .push
            b.controlSize = .regular
            b.target = self
            b.action = action
        }
        let buttons = NSStackView(views: [website, acknowledgements])
        buttons.spacing = 8

        let credits = NSTextField(wrappingLabelWithString:
            "Terminals by Ghostty · Updates by Sparkle\nPortions of this software are copyright © 2023 The FreeType Project (www.freetype.org). All rights reserved.")
        credits.font = .systemFont(ofSize: 10)
        credits.textColor = .tertiaryLabelColor
        credits.alignment = .center
        credits.preferredMaxLayoutWidth = 290

        let stack = NSStackView(views: [icon, name, version, tagline, buttons, credits])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 6
        stack.setCustomSpacing(12, after: icon)
        stack.setCustomSpacing(2, after: name)
        stack.setCustomSpacing(18, after: tagline)
        stack.setCustomSpacing(18, after: buttons)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        content.addSubview(stack)
        window.contentView = content
        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: 96),
            icon.heightAnchor.constraint(equalToConstant: 96),
            credits.widthAnchor.constraint(equalToConstant: 290),
            stack.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 36),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -22),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: content.leadingAnchor, constant: 24),
        ])
        window.setContentSize(content.fittingSize)
        window.center()
    }

    required init?(coder: NSCoder) { fatalError() }

    @objc func openWebsite(_ sender: Any?) { NSWorkspace.shared.open(Self.repository) }

    override func cancelOperation(_ sender: Any?) { window?.close() }

    /// The licenses of everything Corral ships, in the default text editor.
    @objc func openAcknowledgements(_ sender: Any?) {
        guard let url = bundle.url(forResource: "THIRD_PARTY_NOTICES", withExtension: "txt") else { return NSSound.beep() }
        NSWorkspace.shared.open(url)
    }
}
