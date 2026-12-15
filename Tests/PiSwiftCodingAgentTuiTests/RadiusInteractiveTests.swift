import Foundation
import MiniTui
import PiSwiftAI
import PiSwiftAgent
import PiSwiftCodingAgent
import Testing
@testable import PiSwiftCodingAgentTui

@MainActor
@Suite("Radius Interactive TUI")
struct RadiusInteractiveTests {
    @Test func preferredOrderPlacesRadiusBeforeOpenRouterBeforeAlphabetical() {
        let providers = [
            LoginProviderInfo(id: "anthropic", name: "Anthropic",
                              apiKey: ApiKeyAuthMethod(name: "Anthropic API key", envVars: [])),
            LoginProviderInfo(id: "openrouter", name: "OpenRouter",
                              apiKey: ApiKeyAuthMethod(name: "OpenRouter API key", envVars: [])),
            LoginProviderInfo(id: RADIUS_PROVIDER_ID, name: "Radius",
                              apiKey: ApiKeyAuthMethod(name: "Radius API key", envVars: ["RADIUS_API_KEY"])),
        ]
        let ordered = getLoginProviderOptions(providers, authType: .apiKey)
        #expect(ordered.map(\.id) == [RADIUS_PROVIDER_ID, "openrouter", "anthropic"])
    }

    @Test func radiusShimmerProducesAnsiAndPreservesVisibleText() {
        initTheme("dark")
        let t0 = radiusShimmer("Sign in with Radius", elapsedMilliseconds: 0)
        let t1 = radiusShimmer("Sign in with Radius", elapsedMilliseconds: 250)
        #expect(t0.contains("\u{1b}["))
        #expect(t0 != t1)
        #expect(stripTerminalSequences(t0) == "Sign in with Radius")
        #expect(stripTerminalSequences(t1) == "Sign in with Radius")
    }

    @Test func topLevelLoginMenuShowsRadiusShimmerOption() async throws {
        initTheme("dark")
        let registry = ModelRegistry(.inMemory(), nil, modelsStore: InMemoryModelsStore(), networkEnabled: false)
        let session = t3aSession(registry: registry)
        defer { session.dispose() }
        let tui = TUI(terminal: ToolTestTerminal())
        let editor = CustomEditor(ui: tui, theme: getEditorTheme(), keybindings: .inMemory())
        let mode = InteractiveMode(session: session, tui: tui, editor: editor)

        await mode.handleLoginCommand(nil)
        let menu = try #require(mode.editorContainer?.children.first as? RadiusLoginMenuComponent)
        let initial = stripTerminalSequences(menu.render(width: 120).joined(separator: "\n"))
        #expect(initial.contains("Sign in with an account"))
        #expect(initial.contains("Sign in with an API key"))
        #expect(initial.contains("Sign in with Radius"))

        // Move selection to the 3rd option ("Sign in with Radius") and confirm shimmer renders.
        menu.handleInput("\u{001B}[B")
        menu.handleInput("\u{001B}[B")
        let highlighted = menu.render(width: 120).joined(separator: "\n")
        #expect(stripTerminalSequences(highlighted).contains("→ Sign in with Radius"))
        menu.handleInput("\u{001B}")
        #expect(mode.editorContainer?.children.first === editor)
    }

    @Test func oauthSelectorBadgesAndHighlightsRadius() {
        initTheme("dark")
        let options = [
            AuthSelectorProvider(id: RADIUS_PROVIDER_ID, name: "Radius", authType: .oauth),
            AuthSelectorProvider(id: "openrouter", name: "OpenRouter", authType: .oauth),
            AuthSelectorProvider(id: "anthropic", name: "Anthropic", authType: .oauth),
        ]
        let selector = OAuthSelectorComponent(mode: .login, providers: options, onSelect: { _, _ in }, onCancel: {})
        defer { selector.closeSelector() }
        let rendered = stripTerminalSequences(selector.render(width: 120).joined(separator: "\n"))
        #expect(rendered.contains("→ Radius ✦"))
        #expect(rendered.contains("OpenRouter ✦"))
        #expect(!rendered.contains("Anthropic ✦"))
    }

    @Test func offerRadiusMcpServerWritesMcpJsonWhenAccepted() async throws {
        initTheme("dark")
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("radius-tui-mcp-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let registry = ModelRegistry(.inMemory(), nil, modelsStore: InMemoryModelsStore(), networkEnabled: false)
        let session = t3aSession(registry: registry)
        defer { session.dispose() }
        let tui = TUI(terminal: ToolTestTerminal())
        let editor = CustomEditor(ui: tui, theme: getEditorTheme(), keybindings: .inMemory())
        let mode = InteractiveMode(session: session, tui: tui, editor: editor)
        mode.radiusMcpAgentDirProvider = { dir }

        mode.offerRadiusMcpServer(providerId: RADIUS_PROVIDER_ID, providerName: "Radius")
        let selector = try #require(mode.editorContainer?.children.first as? HookSelectorComponent)
        let screen = stripTerminalSequences(selector.render(width: 120).joined(separator: "\n"))
        #expect(screen.contains("Configure Radius MCP in"))
        selector.handleInput("\r") // Yes

        let mcpPath = dir.appendingPathComponent("mcp.json")
        #expect(FileManager.default.fileExists(atPath: mcpPath.path))
        let content = try String(contentsOf: mcpPath, encoding: .utf8)
        #expect(content.contains(RADIUS_MCP_URL))
        #expect(content.contains("\"provider\""))
        #expect(content.contains("\"radius\""))
    }

    @Test func rpcClientDecodesPiMessagesApi() throws {
        let modelDict: [String: Any] = [
            "id": "deepseek-v4.1-flash",
            "name": "DeepSeek V4.1 Flash",
            "api": "pi-messages",
            "provider": "radius",
            "baseUrl": "https://radius.pi.dev/v1",
            "reasoning": true,
            "input": ["text"],
            "cost": ["input": 0.1, "output": 0.2, "cacheRead": 0.01, "cacheWrite": 0.02],
            "contextWindow": 128000,
            "maxTokens": 16384,
        ]
        let decoded = try #require(decodeModel(modelDict))
        #expect(decoded.api == .piMessages)
        #expect(decoded.provider == "radius")
        #expect(decoded.id == "deepseek-v4.1-flash")
    }
}
