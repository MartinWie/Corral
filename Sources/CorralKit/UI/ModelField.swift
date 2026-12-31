import AppKit

/// A model's name: the ones the agent offers in a list, any other typed.
final class ModelField: ChoiceField {
    static let standard = "Agent's default"

    override init(frame: NSRect) {
        super.init(frame: frame)
        placeholderString = Self.standard
        offerModels([])
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Empty: the agent's default.
    var model: String {
        get {
            let name = stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            return name == Self.standard ? "" : name
        }
        set { stringValue = newValue }
    }

    func offerModels(_ models: [String]) { offer([Self.standard] + models) }
}
