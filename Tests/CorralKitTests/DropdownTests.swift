import AppKit
import Carbon.HIToolbox
import Testing
@testable import CorralKit

/// Corral's dropdowns and fields. The list's panel is never put on screen (`Presenter.list`).
@MainActor
@Suite(.ownsGlobals)
final class DropdownTests: NSObject {
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled], backing: .buffered, defer: true)
    var sent: [String] = []

    @objc func chose(_ sender: NSControl) { sent.append((sender as? NSPopUpButton)?.titleOfSelectedItem ?? sender.stringValue) }

    func key(_ code: Int, _ chars: String = "", _ flags: NSEvent.ModifierFlags = []) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 1, windowNumber: window.windowNumber, context: nil,
                         characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: UInt16(code))!
    }

    func offscreen(_ body: () throws -> Void) rethrows {
        let shown = Presenter.list
        defer { Presenter.list = shown }
        Presenter.list = { _, _ in }
        try body()
    }

    func dropdown(_ titles: [String]) -> Dropdown {
        let d = Dropdown()
        d.addItems(withTitles: titles)
        d.frame = NSRect(x: 100, y: 200, width: 220, height: FieldBox.height)
        d.target = self
        d.action = #selector(chose(_:))
        window.contentView!.addSubview(d)
        return d
    }

    @Test func aChoiceIsMadeWithTheKeyboard() throws {
        try offscreen {
            let d = dropdown(["Left", "Right", "Rear", "Top"])
            #expect(d.cell is DropdownCell && d.intrinsicContentSize.height == FieldBox.height)
            d.itemArray[1].isEnabled = false
            d.performClick(nil)
            let list = try #require(d.list)
            #expect(DropList.current === list && list.view.highlighted == 0 && list.view.rows.map(\.isOn) == [true, false, false, false])
            // The disabled one is skipped, the ends hold.
            #expect(list.handle(key(kVK_DownArrow)) && list.view.highlighted == 2)
            #expect(list.handle(key(kVK_End)) && list.view.highlighted == 3)
            #expect(list.handle(key(kVK_DownArrow)) && list.view.highlighted == 3)
            // Typing finds a title.
            #expect(list.handle(key(kVK_ANSI_R, "r")) && list.view.highlighted == 2)
            #expect(list.handle(key(kVK_Return)))
            #expect(d.list == nil && DropList.current == nil && d.indexOfSelectedItem == 2 && sent == ["Rear"])
            // Esc changes nothing; a shortcut closes it and goes on to the window.
            d.openList()
            #expect(d.list?.handle(key(kVK_Escape)) == true && d.list == nil)
            d.openList()
            #expect(d.list?.handle(key(kVK_ANSI_W, "w", .command)) == false && d.list == nil && sent.count == 1)
            d.isEnabled = false
            d.performClick(nil)
            #expect(d.list == nil)
        }
    }

    @Test func theListOpensUnderItsBoxAndClosesWithIt() throws {
        try offscreen {
            let d = dropdown(["Left", "Right"])
            let other = dropdown(["Up", "Down"])
            d.openList()
            let panel = try #require(d.list?.panel), box = window.convertToScreen(d.convert(d.bounds, to: nil))
            #expect(panel.frame.width == d.frame.width && panel.frame.minX == box.minX && !panel.canBecomeKey && panel.worksWhenModal)
            #expect(panel.frame.maxY < box.minY || panel.frame.minY > box.maxY)
            // Released over a row (press, drag, release) takes it.
            let row = try #require(d.list?.view), at = panel.convertPoint(toScreen: row.convert(NSPoint(x: 20, y: row.rect(1).midY), to: nil))
            d.list?.hover(at: at)
            #expect(row.highlighted == 1)
            d.list?.released(at: at)
            #expect(sent == ["Right"] && d.list == nil)
            // One at a time, and none without its box.
            d.openList()
            other.openList()
            #expect(d.list == nil && other.list != nil)
            other.removeFromSuperview()
            #expect(other.list == nil && DropList.current == nil)
        }
    }

    @Test func aMenuFilledAgainMeanwhileChoosesNothing() throws {
        try offscreen {
            let d = dropdown(["A", "B"])
            d.openList()
            let list = try #require(d.list)
            _ = list.handle(key(kVK_DownArrow))
            d.removeAllItems()
            d.addItems(withTitles: ["C", "D"])
            _ = list.handle(key(kVK_Return))
            #expect(sent.isEmpty && d.titleOfSelectedItem == "C")
        }
    }

    @Test func aPullDownListsAllButItsTitle() throws {
        try offscreen {
            let d = Dropdown(frame: NSRect(x: 0, y: 0, width: 120, height: 28), pullsDown: true)
            d.addItems(withTitles: ["Earlier versions", "Monday", "Tuesday"])
            d.target = self
            d.action = #selector(chose(_:))
            window.contentView!.addSubview(d)
            d.openList()
            #expect(d.list?.view.rows.map(\.title) == ["Monday", "Tuesday"] && d.list?.view.rows.contains(where: \.isOn) == false)
            _ = d.list?.handle(key(kVK_DownArrow))
            _ = d.list?.handle(key(kVK_Return))
            #expect(d.indexOfSelectedItem == 1 && sent.count == 1)
        }
    }

    @Test func aFieldOffersWhatContainsTheText() throws {
        try offscreen {
            let field = ModelField()
            field.offerModels(["opus", "sonnet", "sonnet-long"])
            field.frame = NSRect(x: 20, y: 100, width: 220, height: 28)
            field.target = self
            field.action = #selector(chose(_:))
            field.cell?.sendsActionOnEndEditing = true
            window.contentView!.addSubview(field)
            #expect(window.makeFirstResponder(field))
            let editor = try #require(field.currentEditor() as? NSTextView)
            // The text sits inside the box, clear of the arrow.
            let text = editor.convert(editor.bounds, to: field)
            #expect(text.minX >= 7 && text.minX <= 11 && text.maxX <= 220 - FieldBox.chevronWidth + 1)
            #expect(abs(text.midY - 14) <= 1.5)
            editor.insertText("son", replacementRange: NSRange(location: 0, length: 0))
            #expect(field.list?.view.rows.map(\.title) == ["sonnet", "sonnet-long"])
            // Letters stay the field's; the arrows move in the list.
            #expect(field.list?.handle(key(kVK_ANSI_N, "n")) == false && field.isOpen)
            #expect(field.list?.handle(key(kVK_DownArrow)) == true)
            #expect(field.list?.handle(key(kVK_Return)) == true)
            #expect(field.model == "sonnet" && editor.string == "sonnet" && !field.isOpen && sent == ["sonnet"])
            editor.selectAll(nil)
            editor.insertText("mine", replacementRange: editor.selectedRange())
            #expect(!field.isOpen)
            #expect(field.control(field, textView: editor, doCommandBy: #selector(NSResponder.moveDown(_:))))
            #expect(field.list?.view.rows.count == 4)
            window.makeFirstResponder(nil)
            #expect(!field.isOpen && field.model == "mine")
        }
    }
}
