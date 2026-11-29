import Foundation
import MiniTui
import PiSwiftCodingAgent

@MainActor
public final class HookEditorComponent: Container, SystemCursorAware {
    private let editor: Editor
    private let onSubmitCallback: (String) -> Void
    private let onCancelCallback: () -> Void
    private let tui: TUI
    private let keybindings: KeybindingsManager?
    private let usesLegacyShortcuts: Bool
    private let externalEditorCommand: String
    private let editorFailure = Text("")
    public var usesSystemCursor: Bool {
        get { editor.usesSystemCursor }
        set { editor.usesSystemCursor = newValue }
    }

    public init(
        tui: TUI,
        title: String,
        prefill: String? = nil,
        description: String? = nil,
        onSubmit: @escaping (String) -> Void,
        onCancel: @escaping () -> Void,
        externalEditorCommand: String? = nil,
        keybindings: KeybindingsManager? = nil,
        usesLegacyShortcuts: Bool = false
    ) {
        self.tui = tui
        self.onSubmitCallback = onSubmit
        self.onCancelCallback = onCancel
        self.keybindings = keybindings
        self.usesLegacyShortcuts = usesLegacyShortcuts
        self.externalEditorCommand = externalEditorCommand
            ?? ProcessInfo.processInfo.environment["VISUAL"]
            ?? ProcessInfo.processInfo.environment["EDITOR"]
            ?? "nano"
        self.editor = Editor(theme: getEditorTheme())

        super.init()

        addChild(DynamicBorder())
        addChild(Spacer(1))
        addChild(Text(theme.fg(.accent, title), paddingX: 1, paddingY: 0))
        addChild(Spacer(1))
        if let description, !description.isEmpty {
            addChild(Text(theme.fg(.dim, description), paddingX: 1, paddingY: 0))
            addChild(Spacer(1))
        }

        if let prefill {
            editor.setText(prefill)
        }
        if !usesLegacyShortcuts { editor.onSubmit = onSubmit }
        addChild(editor)
        addChild(editorFailure)

        addChild(Spacer(1))
        let externalKeys = keybindings?.getKeys(.externalEditor) ?? currentAppHintKeys(.externalEditor)
        let hint = usesLegacyShortcuts ? theme.fg(.dim, "ctrl+enter submit  esc cancel  ctrl+g external editor") : [
            keyHint(.submit, "submit"),
            keyHint(.newLine, "newline"),
            keyHint(.selectCancel, "cancel"),
            rawKeyHint(keyDisplayText(externalKeys), "external editor")
        ].joined(separator: "  ")
        addChild(Text(hint, paddingX: 1, paddingY: 0))
        addChild(Spacer(1))
        addChild(DynamicBorder())
    }

    public override func handleInput(_ keyData: String) {
        let tuiKeys = getKeybindings()
        let acceptsLegacySubmit = usesLegacyShortcuts || tuiKeys.getKeys(TUIKeybinding.inputSubmit) == [Key.enter]
        if acceptsLegacySubmit && matchesKey(keyData, Key.ctrl("enter")) {
            onSubmitCallback(editor.getText())
            return
        }
        let cancel = usesLegacyShortcuts ? isEscape(keyData) || isCtrlC(keyData) : tuiKeys.matches(keyData, TUIKeybinding.selectCancel)
        if cancel {
            onCancelCallback()
            return
        }
        let external = usesLegacyShortcuts ? isCtrlG(keyData)
            : keybindings?.matches(keyData, .externalEditor) ?? appKeyMatches(keyData, .externalEditor)
        if external {
            openExternalEditor()
            return
        }
        editor.handleInput(keyData)
    }

    private func openExternalEditor() {
        tui.stop()
        let result = editInExternalEditor(command: externalEditorCommand, content: editor.getText())
        tui.start()
        switch result {
        case .complete(let content):
            editor.setText(content)
            editorFailure.setText("")
        case .failed(let message):
            editorFailure.setText(theme.fg(.warning, message))
        }
        tui.requestRender()
    }
}
