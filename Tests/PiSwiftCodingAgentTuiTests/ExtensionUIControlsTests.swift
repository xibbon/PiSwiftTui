import Foundation
import MiniTui
import PiSwiftAI
@testable import PiSwiftAgent
import PiSwiftCodingAgent
import Synchronization
import Testing
@testable import PiSwiftCodingAgentTui

private final class ControlsResourceLoader: ResourceLoader {
    private let reloadDiagnostic: ResourceDiagnostic?
    private let currentDiagnostics = Mutex<[ResourceDiagnostic]>([])
    init(reloadDiagnostic: ResourceDiagnostic? = nil) { self.reloadDiagnostic = reloadDiagnostic }
    func getExtensions() -> ExtensionsResult {
        ExtensionsResult(paths: [], diagnostics: currentDiagnostics.withLock { $0 })
    }
    func getSkills() -> (skills: [Skill], diagnostics: [ResourceDiagnostic]) { ([], []) }
    func getPrompts() -> (prompts: [PromptTemplate], diagnostics: [ResourceDiagnostic]) { ([], []) }
    func getThemes() -> (themes: [HookThemeInfo], diagnostics: [ResourceDiagnostic]) { ([], []) }
    func getAgentsFiles() -> [ContextFile] { [] }
    func getSystemPrompt() -> String? { nil }
    func getAppendSystemPrompt() -> [String] { [] }
    func getPathMetadata() -> [String: PathMetadata] { [:] }
    func extendResources(_ paths: ResourceExtensionPaths) {}
    func reload() async {
        if let reloadDiagnostic { currentDiagnostics.withLock { $0.append(reloadDiagnostic) } }
    }
}

private final class ControlsTerminal: Terminal {
    var columns = 100
    var rows = 24
    var kittyProtocolActive = false
    func start(onInput: @escaping (String) -> Void, onResize: @escaping () -> Void) {}
    func stop() {}
    func drainInput(maxMs: Int, idleMs: Int) {}
    func write(_ data: String) {}
    func moveBy(lines: Int) {}
    func hideCursor() {}
    func showCursor() {}
    func clearLine() {}
    func clearFromCursor() {}
    func clearScreen() {}
    func setTitle(_ title: String) {}
}

@MainActor
private final class ControlsRenderRequester: RenderRequesting {
    private let onRequest: () -> Void

    init(onRequest: @escaping () -> Void) {
        self.onRequest = onRequest
    }

    func requestRender() {
        onRequest()
    }
}

private final class ControlsProvider: AutocompleteProvider {
    let base: any AutocompleteProvider
    let value: String

    init(base: any AutocompleteProvider, value: String) {
        self.base = base
        self.value = value
    }

    func getSuggestions(lines: [String], cursorLine: Int, cursorCol: Int, signal: CancellationSignal?) -> (items: [AutocompleteItem], prefix: String)? {
        let previous = base.getSuggestions(lines: lines, cursorLine: cursorLine, cursorCol: cursorCol, signal: signal)
        return ((previous?.items ?? []) + [AutocompleteItem(value: value, label: value)], previous?.prefix ?? "")
    }

    func applyCompletion(lines: [String], cursorLine: Int, cursorCol: Int, item: AutocompleteItem, prefix: String) -> (lines: [String], cursorLine: Int, cursorCol: Int) {
        base.applyCompletion(lines: lines, cursorLine: cursorLine, cursorCol: cursorCol, item: item, prefix: prefix)
    }
}

@MainActor
private struct ControlsHost {
    let session: AgentSession
    let runner: HookRunner
    let mode: InteractiveMode
    let editor: CustomEditor

    init(streaming: Bool = false, embedded: Bool = false, reloadExtensions: (@Sendable () async -> LoadExtensionsResult)? = nil) {
        let model = Model(id: "test", name: "test", api: .anthropicMessages, provider: "anthropic", baseUrl: "https://example.invalid", reasoning: true, input: [.text], cost: ModelCost(input: 0, output: 0, cacheRead: 0, cacheWrite: 0), contextWindow: 200_000, maxTokens: 20_000)
        let state = AgentState(systemPrompt: "", model: model, thinkingLevel: .off, tools: [], messages: [], isStreaming: streaming, streamingMessage: nil, pendingToolCalls: [], errorMessage: nil)
        let manager = SessionManager.inMemory("/tmp")
        let registry = ModelRegistry(AuthStorage.inMemory(), nil, modelsStore: InMemoryModelsStore(), networkEnabled: false)
        runner = HookRunner([], "/tmp", manager, registry)
        session = AgentSession(config: AgentSessionConfig(agent: Agent(AgentOptions(initialState: state)), sessionManager: manager, settingsManager: .inMemory(), resourceLoader: ControlsResourceLoader(), hookRunner: runner, modelRegistry: registry, reloadExtensionsHook: reloadExtensions))
        let tui = TUI(terminal: ControlsTerminal())
        editor = CustomEditor(ui: tui, theme: getEditorTheme(), keybindings: .inMemory(), embedWorkingStatus: embedded)
        mode = InteractiveMode(session: session, tui: tui, editor: editor)
    }

    func close() {
        mode.handleAgentEvent(.agentEnd(messages: []))
        session.dispose()
    }

    var transcript: String { mode.chatContainer.render(width: 160).joined(separator: "\n") }
    var status: String { mode.statusContainer?.render(width: 160).joined(separator: "\n") ?? "" }
    var editorText: String { editor.render(width: 100).joined(separator: "\n") }
    var suggestions: [String] {
        mode.stackedAutocompleteProvider?.getSuggestions(lines: [""], cursorLine: 0, cursorCol: 0)?.items.map(\.value) ?? []
    }
}

private func controlsThinkingMessage() -> AssistantMessage {
    AssistantMessage(content: [.thinking(ThinkingContent(thinking: "private thought")), .text(TextContent(text: "answer"))], api: .anthropicMessages, provider: "anthropic", model: "test", usage: Usage(input: 0, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: 0), stopReason: .stop)
}

private func diagnosticControlsSession(_ manager: SessionManager, diagnostics: [ResourceDiagnostic],
                                       runner: HookRunner? = nil, loader: ResourceLoader? = nil) -> AgentSession {
    let model = t3aModel()
    let state = AgentState(systemPrompt: "", model: model, tools: [])
    let settings = SettingsManager.inMemory()
    let registry = ModelRegistry(AuthStorage.inMemory(), nil, modelsStore: InMemoryModelsStore(), networkEnabled: false)
    return AgentSession(config: AgentSessionConfig(agent: Agent(AgentOptions(initialState: state)),
        sessionManager: manager, settingsManager: settings, resourceLoader: loader ?? ControlsResourceLoader(),
        hookRunner: runner, modelRegistry: registry, diagnostics: diagnostics))
}

private struct PT1EventFailure: LocalizedError {
    var errorDescription: String? { "handler failed" }
}

@MainActor
@Suite struct ExtensionUIControlsTests {
    // Manual regression from v1.7.0 commit 8c1afaae5: extensions change editor text after an await.
    @Test(arguments: [false, true])
    func asyncEditorMutationRequestsRenderAfterUpdatingText(_ isPaste: Bool) async throws {
        let host = ControlsHost()
        defer { host.close() }
        await host.mode.initializeHooksAndCustomTools()
        let ui = host.runner.getUIContext()
        host.editor.setText("Draft: ")
        var renderedText: [String] = []
        host.mode.ui = ControlsRenderRequester { renderedText.append(host.editor.getExpandedText()) }

        await Task.yield()
        if isPaste {
            ui.pasteToEditor("Extension text")
        } else {
            ui.setEditorText("Extension text")
        }

        let deadline = ContinuousClock.now + .seconds(1)
        while renderedText.isEmpty && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(renderedText == [isPaste ? "Draft: Extension text" : "Extension text"])
    }

    @Test("renders startup diagnostics inside the transcript")
    func startupDiagnosticsStayInTranscript() {
        let diagnostics = [ResourceDiagnostic(type: "error", message: "startup error"),
            ResourceDiagnostic(type: "warning", message: "startup warning"),
            ResourceDiagnostic(type: "info", message: "startup info")]
        let session = diagnosticControlsSession(.inMemory("/tmp"), diagnostics: diagnostics)
        let runtime = AgentSessionRuntime(agentDir: "/tmp", factory: { args in
            diagnosticControlsSession(args.sessionManager, diagnostics: diagnostics)
        }, initialSession: session)
        defer { runtime.dispose() }
        let mode = InteractiveMode(session: session, version: "test", runtime: runtime,
            startupDiagnostics: diagnostics)
        mode.renderStartupDiagnostics()
        for diagnostic in diagnostics {
            #expect(mode.chatContainer.render(width: 160).joined().components(separatedBy: diagnostic.message).count == 2)
        }
        #expect(runtime.takeUnreportedDiagnostics().isEmpty)
    }

    @Test("returns each diagnostic once, at startup and after replacements")
    func runtimeDiagnosticsAppearOnceAfterNewSession() async throws {
        let startup = ResourceDiagnostic(type: "warning", message: "startup warning")
        let replacement = ResourceDiagnostic(type: "error", message: "replacement error")
        let session = diagnosticControlsSession(.inMemory("/tmp"), diagnostics: [startup])
        let runtime = AgentSessionRuntime(agentDir: "/tmp", factory: { args in
            diagnosticControlsSession(args.sessionManager, diagnostics: [replacement])
        }, initialSession: session)
        defer { runtime.dispose() }
        let tui = TUI(terminal: ControlsTerminal())
        let editor = CustomEditor(ui: tui, theme: getEditorTheme(), keybindings: .inMemory())
        let mode = InteractiveMode(session: session, tui: tui, editor: editor, runtime: runtime)
        mode.renderStartupDiagnostics()
        #expect(mode.chatContainer.render(width: 160).joined().contains(startup.message))
        let (events, continuation) = AsyncStream<ResourceDiagnostic>.makeStream()
        mode.didShowRuntimeDiagnosticForTesting = { diagnostic in _ = continuation.yield(diagnostic) }
        mode.handleNewSessionCommand()
        var iterator = events.makeAsyncIterator()
        let observed = try #require(await iterator.next())
        #expect(observed.message == replacement.message)
        #expect(runtime.takeUnreportedDiagnostics().isEmpty)
        #expect(mode.chatContainer.render(width: 160).joined().contains(replacement.message))
    }

    @Test func keybindingsWarningFollowsDiagnosticsAndClearsOnReload() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("keybindings.json")
        try Data("[]".utf8).write(to: file)
        let settings = ResourceDiagnostic(type: "warning", message: "Invalid settings file /tmp/settings.json: malformed JSON")
        let session = diagnosticControlsSession(.inMemory("/tmp"), diagnostics: [settings])
        let runtime = AgentSessionRuntime(agentDir: directory.path, factory: { args in
            diagnosticControlsSession(args.sessionManager, diagnostics: [])
        }, initialSession: session)
        defer { runtime.dispose() }
        let tui = TUI(terminal: ControlsTerminal())
        let editor = CustomEditor(ui: tui, theme: getEditorTheme(), keybindings: .inMemory())
        let mode = InteractiveMode(session: session, tui: tui, editor: editor, runtime: runtime)
        let expected = "Warning: Invalid keybindings file \(file.path): expected a JSON object"
        func rows() -> [String] {
            mode.chatContainer.render(width: 300).map { stripTerminalSequences($0).trimmingCharacters(in: .whitespaces) }
        }
        mode.renderStartupDiagnostics(keybindingsError: KeybindingsManager.load(agentDir: directory.path).getLoadError())
        #expect(rows().filter { !$0.isEmpty } == ["Warning: " + settings.message, expected])

        await mode.handleReloadCommand()
        let reload = rows()
        #expect(reload.filter { $0 == expected }.count == 1)
        let warningIndex = try #require(reload.firstIndex(of: expected))
        let statusIndex = try #require(reload.firstIndex { $0.hasPrefix("Reloaded ") })
        #expect(warningIndex < statusIndex)

        try Data("{}".utf8).write(to: file)
        await mode.handleReloadCommand()
        #expect(!rows().contains(expected))
    }

    @Test func mcpNotificationKeepsIndentedProblemLines() async throws {
        let host = ControlsHost()
        defer { host.close() }
        await host.mode.initializeHooksAndCustomTools()
        let problem = "  docs: vector only reachable from codemode (parameter names providers reject)"
        host.runner.getUIContext().notify("MCP servers need attention:\n\(problem)\nRun /mcp to fix.", .warning)
        let deadline = ContinuousClock.now + .seconds(2)
        while !host.transcript.contains("Run /mcp to fix.") && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(1))
        }
        let rows = stripTerminalSequences(host.transcript).components(separatedBy: "\n")
        let first = try #require(rows.firstIndex { $0.hasPrefix(" Warning: MCP servers need attention:") })
        let lines = rows.dropFirst(first).prefix(3).map { $0.replacingOccurrences(of: " +$", with: "", options: .regularExpression) }
        #expect(lines == [" Warning: MCP servers need attention:", " " + problem, " Run /mcp to fix."])
    }

    @Test("reports unmatched enabledModels patterns once at startup, not again on new_session")
    func repeatedModelScopeWarningAppearsOnce() async throws {
        let warning = ResourceDiagnostic(type: "warning",
            message: "No models match pattern \"github-copilot/missing-model\"")
        let session = diagnosticControlsSession(.inMemory("/tmp"), diagnostics: [warning])
        let runtime = AgentSessionRuntime(agentDir: "/tmp", factory: { args in
            diagnosticControlsSession(args.sessionManager, diagnostics: [warning])
        }, initialSession: session)
        defer { runtime.dispose() }
        let tui = TUI(terminal: ControlsTerminal())
        let editor = CustomEditor(ui: tui, theme: getEditorTheme(), keybindings: .inMemory())
        let mode = InteractiveMode(session: session, tui: tui, editor: editor, runtime: runtime)
        let shown = Mutex(0)
        mode.didShowRuntimeDiagnosticForTesting = { _ in shown.withLock { $0 += 1 } }
        mode.renderStartupDiagnostics()
        #expect(shown.withLock { $0 } == 1)
        _ = try await runtime.newSessionRebinding()
        mode.renderStartupDiagnostics()
        #expect(shown.withLock { $0 } == 1)
        #expect(runtime.takeUnreportedDiagnostics().isEmpty)
    }

    @Test("shows newly discovered reload diagnostics in the chat once")
    func reloadDiagnosticsAppearOnce() async throws {
        let warning = ResourceDiagnostic(type: "warning", message: "reload package warning")
        let loader = ControlsResourceLoader(reloadDiagnostic: warning)
        let session = diagnosticControlsSession(.inMemory("/tmp"), diagnostics: [], loader: loader)
        let runtime = AgentSessionRuntime(agentDir: "/tmp", factory: { args in
            diagnosticControlsSession(args.sessionManager, diagnostics: [], loader: loader)
        }, initialSession: session)
        defer { runtime.dispose() }
        let tui = TUI(terminal: ControlsTerminal())
        let editor = CustomEditor(ui: tui, theme: getEditorTheme(), keybindings: .inMemory())
        let mode = InteractiveMode(session: session, tui: tui, editor: editor, runtime: runtime)
        await mode.handleReloadCommand()
        let output = mode.chatContainer.render(width: 160).joined()
        #expect(output.components(separatedBy: warning.message).count == 2)
        #expect(runtime.takeUnreportedDiagnostics().isEmpty)
    }

    @Test("reports a throwing handler to the extension error listener instead of stderr")
    func piEventsErrorsReachChat() async throws {
        let manager = SessionManager.inMemory("/tmp")
        let bus = EventBusImpl()
        let loaded = ExtensionLoader.load(InlineExtension(name: "boom") { api in
            api.events.on("test:boom") { _ in throw PT1EventFailure() }
        }, cwd: "/tmp", eventBus: bus)
        let hook = try #require(loaded.hook)
        let runner = HookRunner([hook], "/tmp", manager,
            ModelRegistry(AuthStorage.inMemory(), nil, modelsStore: InMemoryModelsStore(), networkEnabled: false))
        let session = diagnosticControlsSession(manager, diagnostics: [], runner: runner)
        defer { session.dispose() }
        let tui = TUI(terminal: ControlsTerminal())
        let editor = CustomEditor(ui: tui, theme: getEditorTheme(), keybindings: .inMemory())
        let mode = InteractiveMode(session: session, tui: tui, editor: editor)
        await mode.initializeHooksAndCustomTools()
        let (events, continuation) = AsyncStream<HookError>.makeStream()
        mode.didShowExtensionErrorForTesting = { error in _ = continuation.yield(error) }
        bus.emit("test:boom", nil)
        var iterator = events.makeAsyncIterator()
        let report = try #require(await iterator.next())
        #expect(report.event == "events:test:boom")
        #expect(mode.chatContainer.render(width: 160).joined().contains(
            "Extension \"<inline:boom>\" error: handler failed"))
    }

    @Test(arguments: [false, true])
    func visibilityRemovesAndRestoresIndicator(_ embedded: Bool) async throws {
        let host = ControlsHost(streaming: true, embedded: embedded)
        defer { host.close() }
        await host.mode.initializeHooksAndCustomTools()
        let ui = host.runner.getUIContext()
        host.mode.handleAgentEvent(.turnStart)
        let loader = try #require(host.mode.loadingAnimation)
        #expect(host.editorText.contains("Working") == embedded)
        #expect(host.status.contains("Working") == !embedded)

        ui.setWorkingVisible(false)
        #expect(!host.editorText.contains("Working"))
        #expect(!host.status.contains("Working"))
        #expect(host.mode.loadingAnimation === loader)
        ui.setWorkingVisible(true)
        #expect(host.mode.loadingAnimation === loader)
        #expect(host.editorText.contains("Working") == embedded)
        #expect(host.status.contains("Working") == !embedded)

        ui.setWorkingVisible(false)
        host.mode.handleAgentEvent(.agentEnd(messages: []))
        host.mode.handleAgentEvent(.turnStart)
        #expect(host.mode.loadingAnimation != nil)
        #expect(!host.mode.activeWorkingIndicatorEmbedded)
        #expect(!host.editorText.contains("Working"))
        #expect(!host.status.contains("Working"))
    }

    @Test func indicatorChangesAndRestoresDefaults() async throws {
        let host = ControlsHost(streaming: true, embedded: true)
        defer { host.close() }
        await host.mode.initializeHooksAndCustomTools()
        let ui = host.runner.getUIContext()
        host.mode.handleAgentEvent(.turnStart)
        let defaultIndicator = try #require(host.mode.loadingAnimation).getRenderedIndicator()
        ui.setWorkingIndicator(WorkingIndicatorOptions(frames: ["a", "b"], intervalMs: 60_000))
        #expect(host.mode.loadingAnimation?.getRenderedIndicator() == "a")
        #expect(host.editorText.contains("a"))
        host.mode.handleAgentEvent(.agentEnd(messages: []))
        host.mode.handleAgentEvent(.turnStart)
        #expect(host.mode.loadingAnimation?.getRenderedIndicator() == "a")
        ui.setWorkingIndicator(nil)
        #expect(host.mode.loadingAnimation?.getRenderedIndicator() == defaultIndicator)
        #expect(host.mode.workingIndicatorOptions == nil)
        #expect(host.mode.activeWorkingIndicatorEmbedded)
    }

    @Test func thinkingLabelUpdatesExistingAndStreamingMessages() async throws {
        let host = ControlsHost()
        defer { host.close() }
        await host.mode.initializeHooksAndCustomTools()
        host.mode.toggleThinkingBlockVisibility()
        let message = controlsThinkingMessage()
        _ = host.session.sessionManager.appendMessage(.assistant(message))
        host.mode.renderInitialMessages()
        host.mode.handleAgentEvent(.messageStart(message: .assistant(message)))
        let components = host.mode.chatContainer.children.compactMap { $0 as? AssistantMessageComponent }
        #expect(components.count == 2)
        host.runner.getUIContext().setHiddenThinkingLabel("Pondering")
        for component in components {
            let output = component.render(width: 120).joined()
            #expect(output.contains("Pondering"))
            #expect(!output.contains("Thinking..."))
        }
        host.runner.getUIContext().setHiddenThinkingLabel(nil)
        for component in components {
            let output = component.render(width: 120).joined()
            #expect(output.contains("Thinking..."))
            #expect(!output.contains("Pondering"))
        }
    }

    @Test func newAssistantMessagesUseStoredThinkingLabel() async {
        let host = ControlsHost()
        defer { host.close() }
        await host.mode.initializeHooksAndCustomTools()
        host.mode.toggleThinkingBlockVisibility()
        host.runner.getUIContext().setHiddenThinkingLabel("Pondering")
        let message = controlsThinkingMessage()
        _ = host.session.sessionManager.appendMessage(.assistant(message))
        host.mode.renderInitialMessages()
        host.mode.handleAgentEvent(.messageStart(message: .assistant(message)))
        let components = host.mode.chatContainer.children.compactMap { $0 as? AssistantMessageComponent }
        #expect(components.count == 2)
        for component in components {
            #expect(component.render(width: 120).joined().contains("Pondering"))
        }
    }

    @Test func autocompleteFactoriesStackInOrder() async {
        let host = ControlsHost()
        defer { host.close() }
        await host.mode.initializeHooksAndCustomTools()
        let ui = host.runner.getUIContext()
        ui.addAutocompleteProvider { base in
            guard let provider = base as? any AutocompleteProvider else { return base }
            return ControlsProvider(base: provider, value: "first-wrapper")
        }
        ui.addAutocompleteProvider { base in
            guard let provider = base as? any AutocompleteProvider else { return base }
            return ControlsProvider(base: provider, value: "second-wrapper")
        }
        #expect(Array(host.suggestions.suffix(2)) == ["first-wrapper", "second-wrapper"])
    }

    @Test func invalidAutocompleteFactoryKeepsProviderAndShowsWarning() async {
        let host = ControlsHost()
        defer { host.close() }
        await host.mode.initializeHooksAndCustomTools()
        let ui = host.runner.getUIContext()
        ui.addAutocompleteProvider { base in
            guard let provider = base as? any AutocompleteProvider else { return base }
            return ControlsProvider(base: provider, value: "valid-wrapper")
        }
        let before = host.suggestions
        ui.addAutocompleteProvider { _ in "wrong type" }
        #expect(host.suggestions == before)
        #expect(host.transcript.lowercased().contains("autocomplete"))
        #expect(host.transcript.lowercased().contains("warning"))
    }

    @Test func reloadResetsExtensionControlsAndLiveLoader() async throws {
        let reloadCount = Mutex(0)
        let host = ControlsHost(reloadExtensions: {
            reloadCount.withLock { $0 += 1 }
            return LoadExtensionsResult(hooks: [])
        })
        defer { host.close() }
        host.mode.defaultWorkingIndicatorFramesForTesting = ["fixed-default"]
        await host.mode.initializeHooksAndCustomTools()
        let ui = host.runner.getUIContext()
        host.mode.handleAgentEvent(.turnStart)
        let defaultIndicator = try #require(host.mode.loadingAnimation).getRenderedIndicator()
        #expect(defaultIndicator == "fixed-default")
        ui.setWorkingVisible(false)
        ui.setWorkingIndicator(WorkingIndicatorOptions(frames: ["custom-frame"], intervalMs: 60_000))
        ui.setWorkingMessage("Extension work")
        ui.setHiddenThinkingLabel("Pondering")
        ui.addAutocompleteProvider { base in
            guard let provider = base as? any AutocompleteProvider else { return base }
            return ControlsProvider(base: provider, value: "reload-wrapper")
        }
        for _ in 0..<20 where host.mode.loadingAnimation?.render(width: 120).joined().contains("Extension work") != true {
            await Task.yield()
        }
        #expect(host.mode.loadingAnimation?.render(width: 120).joined().contains("Extension work") == true)
        #expect(host.suggestions.contains("reload-wrapper"))
        await host.mode.handleReloadCommand()
        #expect(reloadCount.withLock { $0 } == 1)
        #expect(host.session.hookRunner === host.runner)
        #expect(host.mode.workingVisible)
        #expect(host.mode.workingIndicatorOptions == nil)
        #expect(host.mode.hiddenThinkingLabel == nil)
        #expect(host.mode.loadingAnimation?.getRenderedIndicator() == defaultIndicator)
        #expect(host.mode.loadingAnimation?.render(width: 120).joined().contains("Working") == true)
        #expect(host.mode.loadingAnimation?.render(width: 120).joined().contains("Extension work") == false)
        #expect(!host.suggestions.contains("reload-wrapper"))
        host.mode.handleAgentEvent(.agentEnd(messages: []))
        host.mode.handleAgentEvent(.turnStart)
        #expect(host.status.contains("Working"))
        #expect(host.mode.loadingAnimation?.getRenderedIndicator() == defaultIndicator)
    }
}
