import Foundation
import Synchronization
import MiniTui
import PiSwiftCodingAgent
import PiSwiftSchema

public typealias KeybindingsConfig = [String: [KeyId]]

public let DEFAULT_APP_KEYBINDINGS: [AppAction: [KeyId]] = [
    .interrupt: [Key.escape],
    .clear: [Key.ctrl("c")],
    .exit: [Key.ctrl("d")],
    .suspend: [Key.ctrl("z")],
    .cycleThinkingLevel: [Key.shift("tab")],
    .cycleModelForward: [Key.ctrl("p")],
    .cycleModelBackward: [Key.shiftCtrl("p")],
    .selectModel: [Key.ctrl("l")],
    .expandTools: [Key.ctrl("o")],
    .toggleThinking: [Key.ctrl("t")],
    .externalEditor: [Key.ctrl("g")],
    .followUp: [Key.alt("enter")],
    .dequeue: [Key.alt("up")],
    .pasteImage: [Key.ctrl("v")],
    .copyMessage: [Key.ctrl("x")],
]

let appActionsByKeybinding: [String: AppAction] = [
    "app.interrupt": .interrupt, "app.clear": .clear, "app.exit": .exit,
    "app.suspend": .suspend, "app.thinking.cycle": .cycleThinkingLevel,
    "app.model.cycleForward": .cycleModelForward, "app.model.cycleBackward": .cycleModelBackward,
    "app.model.select": .selectModel, "app.tools.expand": .expandTools,
    "app.thinking.toggle": .toggleThinking, "app.editor.external": .externalEditor,
    "app.message.followUp": .followUp, "app.message.dequeue": .dequeue,
    "app.clipboard.pasteImage": .pasteImage, "app.message.copy": .copyMessage,
]

public let DEFAULT_SELECTOR_KEYBINDINGS: KeybindingsConfig = [
    "app.session.rename": [Key.ctrl("r")],
    "app.models.save": [Key.ctrl("s")],
    "app.thinking.save": [Key.ctrl("s")],
    "app.models.enableAll": [Key.ctrl("a")],
    "app.models.clearAll": [Key.ctrl("x")],
    "app.models.toggleProvider": [Key.ctrl("p")],
    "app.models.reorderUp": [Key.alt("up")],
    "app.models.reorderDown": [Key.alt("down")],
]

private let activeSelectorHintKeys = Mutex<KeybindingsConfig>(DEFAULT_SELECTOR_KEYBINDINGS)

public func selectorKeyText(_ action: String) -> String {
    formatKeys(activeSelectorHintKeys.withLock { $0[action] ?? [] })
}

public func selectorKeyMatches(_ data: String, _ action: String) -> Bool {
    activeSelectorHintKeys.withLock { $0[action] ?? [] }.contains { matchesKey(data, $0) }
}

// Keep an immutable snapshot for hints without changing manager isolation.
private let activeAppHintKeys = Mutex<[AppAction: [KeyId]]>(DEFAULT_APP_KEYBINDINGS)

func currentAppHintKeys(_ action: AppAction) -> [KeyId] {
    activeAppHintKeys.withLock { $0[action] ?? [] }
}

func appKeyMatches(_ data: String, _ action: AppAction) -> Bool {
    currentAppHintKeys(action).contains { matchesKey(data, $0) }
}

public final class KeybindingsManager {
    private let config: KeybindingsConfig
    private let appActionToKeys: [AppAction: [KeyId]]
    private let loadError: String?

    private init(config: KeybindingsConfig, loadError: String? = nil) {
        self.config = config
        self.loadError = loadError
        self.appActionToKeys = KeybindingsManager.buildMaps(config: config)
    }

    public static func create(agentDir: String = getAgentDir()) -> KeybindingsManager {
        let manager = load(agentDir: agentDir)
        manager.activate()
        return manager
    }

    public static func load(agentDir: String) -> KeybindingsManager {
        let file = URL(fileURLWithPath: agentDir).appendingPathComponent("keybindings.json")
        do {
            let data = try Data(contentsOf: file)
            let json = data.starts(with: [0xef, 0xbb, 0xbf]) ? data.dropFirst(3) : data
            guard case .object(let object) = try SchemaValue.parse(json: json) else {
                return KeybindingsManager(config: [:], loadError: "Invalid keybindings file \(file.path): expected a JSON object")
            }
            return KeybindingsManager(config: bindings(from: object))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return KeybindingsManager(config: [:])
        } catch {
            let detail = error is SchemaJSONError ? String(describing: error) : error.localizedDescription
            return KeybindingsManager(config: [:], loadError: "Invalid keybindings file \(file.path): \(detail)")
        }
    }

    public func getLoadError() -> String? {
        loadError
    }

    public func activate() {
        activeAppHintKeys.withLock { $0 = appActionToKeys }
        activeSelectorHintKeys.withLock { $0 = DEFAULT_SELECTOR_KEYBINDINGS.merging(config) { _, configured in configured } }

        var tuiBindings: [String: [KeyId]?] = [:]
        let definitions = TUIKeybindingsManager()
        for (action, keys) in config where definitions.getDefinition(action) != nil {
            tuiBindings[action] = keys
        }
        setKeybindings(TUIKeybindingsManager(userBindings: tuiBindings))

        var editorBindings: [EditorAction: [KeyId]] = [:]
        for (action, keys) in config {
            if let editorAction = EditorAction(rawValue: action) {
                editorBindings[editorAction] = keys
            }
        }
        setEditorKeybindings(EditorKeybindingsManager(config: EditorKeybindingsConfig(editorBindings)))
    }

    public static func inMemory(config: KeybindingsConfig = [:]) -> KeybindingsManager {
        let manager = KeybindingsManager(config: config)
        activeSelectorHintKeys.withLock { $0 = DEFAULT_SELECTOR_KEYBINDINGS.merging(config) { _, configured in configured } }
        return manager
    }

    private static func bindings(from object: SchemaObject) -> KeybindingsConfig {
        var result: KeybindingsConfig = [:]
        for (action, value) in object where action != "$schema" {
            if case .string(let key) = value, isValidFileKey(key) {
                result[action] = [key]
            } else if case .array(let entries) = value {
                let keys = entries.compactMap { entry -> String? in
                    guard case .string(let key) = entry, isValidFileKey(key) else { return nil }
                    return key
                }
                if keys.count == entries.count { result[action] = keys }
            }
        }
        return result
    }

    private static func isValidFileKey(_ keyId: KeyId) -> Bool {
        var key = keyId[...]
        var modifiers: Set<String> = []
        let names = ["ctrl", "shift", "alt", "super", "cmd", "meta"]
        while let name = names.first(where: { key.hasPrefix($0 + "+") }) {
            // Swift accepts cmd and meta as names for the Super modifier.
            let modifier = (name == "cmd" || name == "meta") ? "super" : name
            guard modifiers.insert(modifier).inserted else { return false }
            key = key.dropFirst(name.count + 1)
        }

        if key.utf8.count == 1, let byte = key.utf8.first {
            return (97...122).contains(byte) || (48...57).contains(byte)
                || "`-=[]\\;',./!@#$%^&*()_+|~{}:<>?".contains(key)
        }
        return fileBaseKeys.contains(String(key))
    }

    private static let fileBaseKeys: Set<String> = [
        "escape", "esc", "enter", "return", "tab", "space", "backspace",
        "delete", "insert", "clear", "home", "end", "pageUp", "pageDown",
        "up", "down", "left", "right",
        "f1", "f2", "f3", "f4", "f5", "f6", "f7", "f8", "f9", "f10", "f11", "f12",
    ]

    private static func buildMaps(config: KeybindingsConfig) -> [AppAction: [KeyId]] {
        var map = DEFAULT_APP_KEYBINDINGS
        for (keybinding, action) in appActionsByKeybinding {
            if let keys = config[keybinding] ?? config[action.rawValue] {
                map[action] = keys
            }
        }
        return map
    }

    public func matches(_ data: String, _ action: AppAction) -> Bool {
        guard let keys = appActionToKeys[action] else { return false }
        for key in keys {
            if matchesKey(data, key) { return true }
        }
        return false
    }

    public func getKeys(_ action: AppAction) -> [KeyId] {
        return appActionToKeys[action] ?? []
    }

    public func getDisplayString(_ action: AppAction) -> String {
        let keys = getKeys(action)
        if keys.isEmpty { return "" }
        if keys.count == 1 { return keys[0] }
        return keys.joined(separator: "/")
    }

    public func getEffectiveConfig() -> KeybindingsConfig {
        var result = config
        for (action, defaults) in DEFAULT_EDITOR_KEYBINDINGS {
            // activate() applies legacy editor bindings after namespaced bindings.
            let override = config[action.rawValue] ?? config[action.keybinding]
            result[action.keybinding] = override ?? TUI_KEYBINDINGS[action.keybinding]?.defaultKeys
            result[action.rawValue] = override ?? defaults
        }
        for (keybinding, action) in appActionsByKeybinding {
            let keys = getKeys(action)
            result[keybinding] = keys
            result[action.rawValue] = keys
        }
        return result
    }
}

extension KeybindingsManager: HookKeybindings {}
