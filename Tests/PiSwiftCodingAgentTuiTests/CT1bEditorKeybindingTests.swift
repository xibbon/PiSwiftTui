import Foundation
import MiniTui
import Testing
@testable import PiSwiftCodingAgent
@testable import PiSwiftCodingAgentTui

private struct FollowUpFileCompletion: AutocompleteProvider {
    func getSuggestions(lines: [String], cursorLine: Int, cursorCol: Int,
                        signal: CancellationSignal?) -> (items: [AutocompleteItem], prefix: String)? {
        let beforeCursor = String(lines[cursorLine].prefix(cursorCol))
        guard let prefix = beforeCursor.split(separator: " ").last, prefix.hasPrefix("@") else { return nil }
        return ([AutocompleteItem(value: "@src/foo.ts", label: "src/foo.ts")], String(prefix))
    }

    func applyCompletion(lines: [String], cursorLine: Int, cursorCol: Int,
                         item: AutocompleteItem, prefix: String) -> (lines: [String], cursorLine: Int, cursorCol: Int) {
        var updated = lines
        let line = lines[cursorLine]
        let start = line.index(line.startIndex, offsetBy: cursorCol - prefix.count)
        let end = line.index(line.startIndex, offsetBy: cursorCol)
        let replacement = item.value + " "
        updated[cursorLine].replaceSubrange(start..<end, with: replacement)
        return (updated, cursorLine, cursorCol - prefix.count + replacement.count)
    }
}

@MainActor
@Suite(.serialized)
struct CT1bEditorKeybindingTests {
    // Upstream v1.7.0 custom-editor-keybindings.test.ts:82.
    @Test("completes a suggested slash command before running follow-up on Alt+Enter")
    func followUpCompletesSlashCommand() {
        let editor = CustomEditor(theme: getEditorTheme(), keybindings: .inMemory(config: ["app.message.followUp": ["alt+enter"]]))
        var followUps: [String] = []
        editor.onAction(.followUp) {
            followUps.append(editor.getText().trimmingCharacters(in: .whitespacesAndNewlines))
            editor.setText("")
        }
        editor.setAutocompleteProvider(CombinedAutocompleteProvider(commands: [SlashCommand(name: "proof")]))
        for character in "/pro" { editor.handleInput(String(character)) }
        #expect(editor.isShowingAutocomplete())
        editor.handleInput("\u{001B}\r")
        #expect(!editor.isShowingAutocomplete())
        #expect(followUps == ["/proof"])
    }

    // Upstream v1.7.0 custom-editor-keybindings.test.ts:120.
    @Test("applies non-command autocomplete without submitting follow-up on Alt+Enter")
    func followUpCompletesFileBeforeSubmitting() async throws {
        let editor = CustomEditor(theme: getEditorTheme(), keybindings: .inMemory(config: ["app.message.followUp": ["alt+enter"]]))
        var followUps: [String] = []
        editor.onAction(.followUp) {
            followUps.append(editor.getText().trimmingCharacters(in: .whitespacesAndNewlines))
            editor.setText("")
        }
        editor.setAutocompleteProvider(FollowUpFileCompletion())
        for character in "check @src/fo" { editor.handleInput(String(character)) }
        let deadline = ContinuousClock.now + .seconds(10)
        while !editor.isShowingAutocomplete() && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(editor.isShowingAutocomplete())
        editor.handleInput("\u{001B}\r")
        #expect(!editor.isShowingAutocomplete())
        #expect(editor.getText() == "check @src/foo.ts ")
        #expect(followUps.isEmpty)
        editor.handleInput("\u{001B}\r")
        #expect(followUps == ["check @src/foo.ts"])
    }

    // Upstream v1.7.0 extension-editor.test.ts:17.
    @Test("names the key that submits the editor")
    func extensionEditorConfiguredSubmit() {
        let previous = getKeybindings()
        setKeybindings(TUIKeybindingsManager(userBindings: [
            TUIKeybinding.inputSubmit: ["ctrl+s"], TUIKeybinding.inputNewLine: ["ctrl+n"],
            TUIKeybinding.selectCancel: ["ctrl+q"],
        ]))
        defer { setKeybindings(previous) }
        var submissions: [String] = []
        let editor = HookEditorComponent(tui: TUI(terminal: ToolTestTerminal()), title: "Title", prefill: "text",
            onSubmit: { submissions.append($0) }, onCancel: {}, keybindings: .inMemory(config: ["app.editor.external": ["ctrl+e"]]))
        #expect(toolTestText(editor).contains("ctrl+s submit  ctrl+n newline  ctrl+q cancel  ctrl+e external editor"))
        editor.handleInput("\u{001B}[115;5u")
        #expect(submissions == ["text"])
    }

    // Upstream v1.7.0 interactive-mode.ts:7165–7166.
    @Test func hotkeysShowsSeparateAutocompleteCancelAndInterrupt() {
        let previous = getKeybindings()
        setKeybindings(TUIKeybindingsManager(userBindings: [TUIKeybinding.selectCancel: ["ctrl+q"]]))
        defer { setKeybindings(previous) }
        let mode = InteractiveMode(chatContainer: Container(), ui: KeybindingTestUI())
        mode.handleHotkeysCommand()
        let output = toolTestText(mode.chatContainer)
        #expect(output.contains("Ctrl+Q"))
        #expect(output.contains("Cancel autocomplete"))
        #expect(output.contains("Escape"))
        #expect(output.contains("Abort streaming or running bash command"))
    }

    // Upstream v1.7.0 config-selector.ts:198–201.
    @Test func configSelectorShowsConfiguredCloseAndModeKeys() {
        let previous = getKeybindings()
        setKeybindings(TUIKeybindingsManager(userBindings: [
            TUIKeybinding.inputTab: ["ctrl+t"], TUIKeybinding.selectCancel: ["ctrl+q"],
        ]))
        defer { setKeybindings(previous) }
        var closed = false
        let selector = ConfigSelectorComponent(resolvedPaths: ResolvedPaths(), settingsManager: .inMemory(),
            cwd: "/project", agentDir: "/agent", onClose: { closed = true }, onExit: {}, requestRender: {})
        #expect(toolTestText(selector).contains("ctrl+t switch mode · space toggle · ctrl+q close"))
        selector.handleInput("\u{0014}")
        #expect(toolTestText(selector).contains("ctrl+t switch mode · space cycle inherit/+/- · ctrl+q close"))
        selector.handleInput("\u{0011}")
        #expect(closed)
    }

    // The tag's expanded startup help (interactive-mode.ts:1188–1211) and /hotkeys table (:7204–7215)
    // list no character deletion, so only the configuration and the behavior are checked.
    @Test func shiftedDeleteBindingsInConfig() async {
        // Host activation replaces process-wide app, selector, and editor bindings.
        await #expect(processExitsWith: .success) {
            try await Self.checkDeleteBindings()
        }
    }

    private static func checkDeleteBindings() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("keybindings.json")
        let overridePrefixes: [String?] = [nil, "tui.editor.", ""]
        for prefix in overridePrefixes {
            if let prefix {
                let config = [prefix + "deleteCharBackward": ["backspace"], prefix + "deleteCharForward": ["delete"]]
                try JSONEncoder().encode(config).write(to: url)
            }
            let manager = KeybindingsManager.create(agentDir: directory.path)
            let defaults = prefix == nil
            let config = manager.getEffectiveConfig()
            for (action, keys) in [
                (EditorAction.deleteCharBackward, defaults ? ["backspace", "shift+backspace"] : ["backspace"]),
                (.deleteCharForward, defaults ? ["delete", "shift+delete", "ctrl+d"] : ["delete"]),
            ] {
                try #require(config[action.rawValue] == keys)
                try #require(config[action.keybinding] == keys)
                try #require(getKeybindings().getKeys(action.keybinding) == keys)
            }
            var submitted: String?
            let dialog = HookInputComponent(title: "Name", placeholder: nil, initialValue: "abc",
                onSubmit: { submitted = $0 }, onCancel: {})
            dialog.handleInput("\u{1b}[127;2u") // Shift+Backspace
            dialog.handleInput("\u{1}") // Ctrl+A
            dialog.handleInput("\u{1b}[3;2~") // Shift+Delete
            dialog.handleInput("\r")
            try #require(submitted == (defaults ? "b" : "abc"))
        }
    }
}

@MainActor
private final class KeybindingTestUI: RenderRequesting {
    func requestRender() {}
}
