/// The name in the Installation Assistant: it follows the choice of the system until the user types one.
struct SuggestedName: Equatable {
    var text: String
    private var suggested: String

    init(_ name: String) { text = name; suggested = name }

    mutating func suggest(_ name: String) {
        guard text == suggested || text.isEmpty else { return }
        text = name
        suggested = name
    }
}
