import AppKit

/// A model's name: the ones the agent offers in a list, any other typed.
final class ModelField: NSComboBox {
    static let standard = "Agent's default"

    init() {
        super.init(frame: .zero)
        placeholderString = Self.standard
        completes = true
        numberOfVisibleItems = 14
        cell?.usesSingleLineMode = true
        cell?.isScrollable = true
        offer([])
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(opened), name: NSComboBox.willPopUpNotification, object: self)
        center.addObserver(self, selector: #selector(closed), name: NSComboBox.willDismissNotification, object: self)
    }

    /// Its list shows: Esc closes that first.
    private(set) var isOpen = false
    @objc private func opened() { isOpen = true }
    @objc private func closed() { isOpen = false }

    required init?(coder: NSCoder) { fatalError() }

    /// Empty: the agent's default.
    var model: String {
        get {
            let name = stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            return name == Self.standard ? "" : name
        }
        set { stringValue = newValue }
    }

    func offer(_ models: [String]) {
        let items = [Self.standard] + models
        guard objectValues as? [String] != items else { return }
        // Replacing the items may take the text with it.
        let typed = stringValue
        removeAllItems()
        addItems(withObjectValues: items)
        if stringValue != typed { stringValue = typed }
    }
}
