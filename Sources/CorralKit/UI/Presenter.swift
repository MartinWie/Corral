import AppKit
import UniformTypeIdentifiers

/// All sheets and panels go through here so tests can answer them without putting UI on screen.
enum Presenter {
    /// Shows `alert` as a sheet on `window` (modal without a window); reports the button.
    static var alert: (NSAlert, NSWindow?, @escaping (NSApplication.ModalResponse) -> Void) -> Void = { alert, window, done in
        let keys = AlertKeys(alert)
        if let window {
            alert.beginSheetModal(for: window) { keys.stop(); done($0) }
            keys.start()
        } else {
            keys.start()
            let r = alert.runModal()
            keys.stop()
            done(r)
        }
    }

    /// One action and Cancel; `then` runs only for the action.
    static func confirm(_ title: String, _ text: String, button: String, destructive: Bool = false, on window: NSWindow?,
                        then: @escaping () -> Void) {
        let a = NSAlert(title, text, buttons: [button, "Cancel"])
        if destructive { a.buttons.first?.hasDestructiveAction = true }
        alert(a, window) { if $0 == .alertFirstButtonReturn { then() } }
    }

    /// A message with OK.
    static func tell(_ title: String, _ text: String, on window: NSWindow?) { alert(NSAlert(title, text), window) { _ in } }

    /// Shows an open panel; reports the chosen URL or nil.
    static var openPanel: (NSOpenPanel, NSWindow?, @escaping (URL?) -> Void) -> Void = { panel, window, done in
        if let window {
            panel.beginSheetModal(for: window) { done($0 == .OK ? panel.url : nil) }
        } else {
            done(panel.runModal() == .OK ? panel.url : nil)
        }
    }

    /// Puts one of Corral's own panels (the launch picker) in front, key.
    static var panel: (NSWindow) -> Void = { $0.makeKeyAndOrderFront(nil) }

    /// Shows `popover` anchored to `rect` in `view`.
    static var popover: (NSPopover, NSRect, NSView, NSRectEdge) -> Void = { popover, rect, view, edge in
        popover.show(relativeTo: rect, of: view, preferredEdge: edge)
    }

    /// Shows an open dropdown's list over its window.
    static var list: (NSPanel, NSWindow) -> Void = { list, window in window.addChildWindow(list, ordered: .above) }

    static func chooseImage(window: NSWindow?, done: @escaping (URL?) -> Void) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.prompt = "Choose"
        openPanel(panel, window, done)
    }

    static func chooseDirectory(start: String?, prompt: String, message: String? = nil, files: Bool = false,
                                accessory: NSView? = nil, window: NSWindow?, done: @escaping (URL?) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = files
        panel.prompt = prompt
        if let message { panel.message = message }
        panel.directoryURL = start.map { URL(fileURLWithPath: $0) }
        if let accessory {
            panel.accessoryView = accessory
            panel.isAccessoryViewDisclosed = true
        }
        openPanel(panel, window, done)
    }
}

public extension NSAlert {
    /// An alert with its title, text and buttons (the first is the default; none gives AppKit's OK).
    convenience init(_ title: String, _ text: String = "", buttons: [String] = []) {
        self.init()
        messageText = title
        informativeText = text
        buttons.forEach { addButton(withTitle: $0) }
    }
}

/// Arrow keys move an alert's default button (Return presses it) and Esc presses Cancel: on its own
/// NSAlert moves only with Tab, and only under Full Keyboard Access.
final class AlertKeys {
    let alert: NSAlert
    let cancel: NSButton?
    private var monitor: Any?

    init(_ alert: NSAlert) {
        self.alert = alert
        cancel = alert.buttons.first { $0.keyEquivalent == "\u{1b}" }
    }

    func start() {
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            guard let self, DropList.current == nil, e.window === self.alert.window, !(e.window?.firstResponder is NSText),
                  e.modifierFlags.intersection([.command, .option, .control]).isEmpty, self.handle(e.keyCode) else { return e }
            return nil
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    /// Buttons as shown: top to bottom, left to right (side by side, AppKit puts the first on the right).
    var order: [NSButton] {
        alert.buttons.enumerated().sorted { a, b in
            let fa = a.element.frame, fb = b.element.frame
            if fa.midY != fb.midY { return fa.midY > fb.midY }
            if fa.midX != fb.midX { return fa.midX < fb.midX }
            return a.offset < b.offset
        }.map(\.element)
    }

    var selected: NSButton? { alert.buttons.first { $0.keyEquivalent == "\r" } }

    /// True when the key was taken.
    func handle(_ key: UInt16) -> Bool {
        switch key {
        case 125, 124: move(1)  // down, right
        case 126, 123: move(-1) // up, left
        case 53:
            guard let cancel else { return false }
            cancel.performClick(nil)
        default: return false
        }
        return true
    }

    private func move(_ step: Int) {
        let order = order
        guard order.count > 1 else { return }
        let at = selected.flatMap { s in order.firstIndex { $0 === s } } ?? -step
        let next = order[min(max(at + step, 0), order.count - 1)]
        for b in alert.buttons { b.keyEquivalent = b === next ? "\r" : (b === cancel ? "\u{1b}" : "") }
        if alert.window.firstResponder is NSButton { alert.window.makeFirstResponder(next) }
    }
}

/// The restart question's words, the same everywhere sessions restart.
enum ServerRestart {
    static let afterRestart = "Agents continue their conversation. Shells start new."

    static func text(sessions n: Int) -> String {
        n == 0 ? "No sessions run in it." : "\(n == 1 ? "Its session restarts" : "Its \(n) sessions restart") with it. \(afterRestart)"
    }
}
