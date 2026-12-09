import PiSwiftAI
@testable import PiSwiftCodingAgent
import Testing
@testable import PiSwiftCodingAgentTui

@MainActor @Suite struct CT1PrefillTests {
    @Test func treeLabelAppendsToCurrentLabel() {
        let message = UserMessage(content: .text("first message"), timestamp: 0)
        let entry = SessionMessageEntry(id: "u1", parentId: nil, timestamp: "2026-01-01T00:00:00Z",
                                       message: .user(message))
        let node = SessionTreeNode(entry: .message(entry), children: [], label: "Old")
        var savedID: String?
        var savedLabel: String?
        let selector = TreeSelectorComponent(tree: [node], currentLeafId: entry.id, terminalHeight: 24,
            onSelect: { _ in }, onCancel: {}, onLabelChange: { savedID = $0; savedLabel = $1 })
        selector.handleInput("l")
        selector.handleInput("X")
        selector.handleInput("\r")
        #expect(savedID == entry.id)
        #expect(savedLabel == "OldX")
    }

    @Test func extensionInputAppendsToExplicitInitialValue() {
        var submitted: String?
        let dialog = HookInputComponent(title: "Name", placeholder: "Example", initialValue: "Old",
            onSubmit: { submitted = $0 }, onCancel: {})
        dialog.handleInput("X")
        dialog.handleInput("\r")
        #expect(submitted == "OldX")
    }
}
